# Caching options for Forgejo CI jobs on calamansi

> Status: current. Background for `docs/adr/0009-forgejo-is-the-ci-control-plane.md`; the BOX-409 map is still open.

Resolves BOX-442 (map BOX-409)

Researched 2026-12-11. Claims carry a source. Anything marked **[inference]** is my reasoning, not a quoted statement. Anything marked **[unverified]** I could not confirm from a primary source and it needs a smoke test on calamansi.

## Fixed constraints (from BOX-433, BOX-423, BOX-432)

- Jobs run as the rootless `ci` user, with `container.privileged: true` (root only inside the CI user's namespace). The podman socket is not mounted. The host nix-daemon is not exposed. Job images are Nix-built (`ci-base`, `ci-nix`, `ci-buildah`) and loaded into the CI user's podman storage.
- 3 runner slots (`capacity: 3`), each capped at `--cpus=4 --memory=10g`. `/var/lib/ci` on the ext4 root holds podman storage and the runner workdir. Soft 400 GB budget, nightly `podman system prune` plus cache GC, Grafana alert at 400 GB.
- nftables matches `meta skuid ci`: jobs may reach the internet, Forgejo and (later) the local caches. Tailnet and RFC1918 are otherwise dropped.
- hyprblue's `Containerfile` is a single big stage: `FROM ghcr.io/ublue-os/bluefin-dx:latest`, then one `RUN` that bind-mounts `build_files`, has `--mount=type=cache,dst=/var/cache` and `/var/log`, and runs `build.sh` (read via `gh api repos/ashebanow/hyprblue/contents/Containerfile`). **[inference]** Layer caching therefore buys the pulled base image and the dnf download cache, not much else: any change to `build.sh` invalidates the one expensive layer.

## 1. Nix binary cache for jobs

### Package and module availability (nixpkgs unstable, via the NixOS MCP tool)

| Server | Package version | NixOS module | Notes |
|---|---|---|---|
| harmonia | 3.3.0 | `services.harmonia.cache.*`, `.daemon.*`, `.gc.*` | Module has `signKeyPaths`, `settings`, and a `gc` block (`ensureFree`, `keepRecent`, `deleteOlderThan`, `gcRootsDirs`). |
| attic (`attic-server`) | 0-unstable-2026-07-06 | `services.atticd` (`environmentFile`, `mode`, `settings`) | Modes: `monolithic`, `api-server`, `garbage-collector`. |
| ncps | 0.10.1 | `services.ncps` (`cache.allowPutVerb`, `cache.maxSize`, `cache.lru.schedule`, `cache.hostName`, `cache.databaseURL`, `cache.getTokenFile`, `cache.cdc.*`) | Pull-through proxy. |
| nix-serve-ng | 1.1.0-unstable-2026-03-26 | none of its own; `services.nix-serve` (`secretKeyFile`, `port`, `bindAddress`) takes a `package` | The module is the old nix-serve module. Using ng means setting `services.nix-serve.package`. **[inference]** |
| forgejo-runner | 13.3.0 | `services.gitea-actions-runner.instances.<name>` (has `settings.cache.external_secret_file`) | NixOS module name is still `gitea-actions-runner`. |
| buildah | 1.46.1 | n/a | |

### What each server can do

| | Serve host's store | Accept pushes from jobs | Signing | Retention / GC | Disk |
|---|---|---|---|---|---|
| **harmonia** | Yes. "serves your /nix/store as a binary cache over http", reads the Nix DB directly, no nix-daemon connection. `real_nix_store` / `virtual_nix_store` can point at another physical store. | **No push API documented.** The only hint is a config comment about populating a store with `nix copy --store /guest` and serving that. | Off by default; `sign_key_paths` / `services.harmonia.cache.signKeyPaths`. | Not an upload cache, so it relies on the store it serves. The module's `gc` block (`ensureFree`, `keepRecent`, `deleteOlderThan`) runs `harmonia-gc` on that store. | The store itself. zstd on the wire (`enable_compression`, default true). |
| **nix-serve-ng** | Yes, drop-in for nix-serve, faster, warp-based. | Not mentioned in its README. | Not mentioned in its README; key via the nix-serve module's `secretKeyFile`. | None of its own. | The store itself. |
| **attic** | No; it is its own store. | **Yes.** `attic push <cache> <paths>`; JWT tokens scoped per cache (`atticadm make-token --push X --pull X`); the token is a CI secret. | Server-side: "The user pushing store paths does not have access to the signing key." | Time-based per-cache `retention-period` (default off); orphan NARs then orphan chunks reaped; runs every `interval` (default 12 hours in the template). **No size cap.** | Content-defined chunking dedup across caches (default 16 KiB / 64 KiB / 256 KiB), zstd. Local or S3 storage. |
| **ncps** | Proxy: fetches from upstreams (cache.nixos.org) and stores locally. | **Yes, opt-in.** `--cache-allow-put-verb`, uploads under an `/upload` prefix; `--cache-require-trusted-signature` plus `--cache-trusted-upload-key` rejects unsigned uploads (fail-closed). | Signs cached paths; `--cache-sign-narinfo` default true; key auto-generated unless `--cache-secret-key-path`. | **Size-capped LRU:** `--cache-max-size` (default unlimited) and `--cache-lru-schedule` (no default). | Local filesystem or S3; SQLite, PostgreSQL or MySQL; optional experimental CDC. |

Sources:
- harmonia README: https://raw.githubusercontent.com/nix-community/harmonia/master/README.md
- nix-serve-ng README: https://raw.githubusercontent.com/aristanetworks/nix-serve-ng/main/README.md
- attic README, tutorial and GC source: https://raw.githubusercontent.com/zhaofengli/attic/main/README.md , https://raw.githubusercontent.com/zhaofengli/attic/main/book/src/tutorial.md , https://raw.githubusercontent.com/zhaofengli/attic/main/server/src/gc.rs , https://raw.githubusercontent.com/zhaofengli/attic/main/server/src/config-template.toml
- ncps reference: https://raw.githubusercontent.com/kalbasit/ncps/main/docs/docs/User%20Guide/Configuration/Reference.md and README
- Versions and module options: nixpkgs unstable queried with the NixOS MCP tool on 2026-12-11.

### Details that matter for this setup

**Attic.**
- The tutorial says "Simply run `atticd` ... in monolithic mode with a SQLite database and local storage", so a no-S3, no-Postgres deployment is the documented quick start. The config template says "For production use it's recommended to use PostgreSQL". The tutorial ends with: "Attic is an early prototype and everything is subject to change ... You might even be required to reset the entire database."
- GC works on three levels (tutorial): dropping a cache object only deletes the mapping; orphan NARs then become eligible; orphan chunks are finally freed. In `gc.rs`, time-based deletion removes objects where `created_at < cutoff` **and** (`last_accessed_at` is null **or** `< cutoff`). It is idle-time retention, not a byte budget. With the default retention of 0, time-based GC is off, so only orphan reaping runs. **[inference]** Without setting a retention period, nothing ever shrinks the cache, and capacity against the 400 GB budget would have to be watched.
- Push needs a token on the job. **[inference]** Any job that can read its secrets can push to the cache, so a compromised dependency can poison it. Attic's per-cache `--push` scoping limits the blast radius to the cache the token names; the caches themselves would need to be split by trust level.

**ncps.**
- Strong fit for "substitute from cache.nixos.org over the 10 Gb fiber, but locally": it is the only one that is a pull-through cache with a size-bounded LRU. The ncps docs describe `--cache-lru-schedule` as a cron string; the example is `0 2 * * *`.
- Pushing is optional. A job could `nix copy --to https://<host>/upload <path>` after `nix store sign` with a key that ncps is told to trust (ncps docs, "Trusted upload verification"). Without `allow-put-verb` it is read-only for jobs.
- The README's wording is "local network" accelerator; there is no claim about concurrency limits. Experimental CDC dedup is off by default.

**harmonia / nix-serve-ng.**
- Both serve what is already in a store. Because BOX-433 keeps jobs out of the host nix-daemon, the host's `/nix/store` holds calamansi's own closure and not job outputs. **[inference]** Used as-is they would only help jobs that want calamansi's own builds. Making them a CI cache means giving them a separate store that jobs fill, which neither project documents. The harmonia README's `nix copy --store /guest` comment, plus `real_nix_store`, points at the shape this would take; I have not verified it.
- harmonia 3.3.0's module has a daemon mode (`services.harmonia.daemon`) and gc options. These operate on the store harmonia is configured against.

**Client side in a job image (all options).**
- The Nix manual's HTTP binary cache store page lists `secret-key` and compression settings but never says that HTTP stores accept uploads; ncps's `/upload` and attic's API are what make HTTP pushes work. https://nix.dev/manual/nix/stable/store/types/http-binary-cache-store
- A job image's nix needs `substituters` and `trusted-public-keys` in its `nix.conf` (baked into `ci-nix`). Order matters: local first, `cache.nixos.org` second. For single-user nix in a container where the job runs as the namespace root, the user owns the store, so no `trusted-users` setup is needed. **[inference]**
- Reaching the cache requires the nftables rule BOX-433 already anticipates, plus the cache's listen address being routable from the CI user's network. For rootless podman this is the host or a published port. **[inference]**

### Per-runner `/nix` volume (no server)

- The job image carries its closure in its own layers. Anything nix downloads at job time lands in the container's writable layer and disappears with the job. A named volume mounted at `/nix` would persist it. The runner's `container.valid_volumes` (empty list allows no mounts; `'**'` allows any) and `container.options` (example in the config is a volume mount) are the knobs. https://code.forgejo.org/forgejo/runner/raw/branch/main/internal/pkg/config/config.example.yaml
- **Mounting an empty volume over `/nix` hides the image's own `/nix/store`** (including nix itself). Docker/podman populate a new named volume from the image on first mount, but only if the volume is empty. **[unverified]** whether that behaves the same under podman volume plus userns, and what happens to later image updates (a populated volume does not pick up new image content).
- Three concurrent jobs would share one store. **[unverified]** whether single-user nix tolerates three processes against one store from separate containers. I did not find a statement either way in the sources read. Per-slot volumes (3 volumes, one per slot) avoid the question at the cost of triple the disk.
- GC: nobody collects it. A `nix-collect-garbage` job or periodic volume deletion would be needed. Footprint is unbounded.

## 2. Container layer cache for hyprblue's buildah build

### What buildah offers

- `buildah build --layers` caches intermediate images; the default is **false**, overridable with `BUILDAH_LAYERS`. https://raw.githubusercontent.com/containers/buildah/main/docs/buildah-build.1.md
- `--cache-from` / `--cache-to` pull and push intermediate images to a remote repository. Both are "ignored unless `--layers` is specified". Buildah's design differs from Docker's: intermediate images are stored in the remote repository itself, "similar to kaniko". `--cache-ttl` limits cache use by age.
- `RUN --mount=type=cache` is supported (`buildah-run` man page): `sharing=shared` (default), `locked` (others wait), `private` (own copy). Only `private` and `locked` lock the directory. https://raw.githubusercontent.com/containers/buildah/main/docs/buildah-run.1.md
- Rootless default isolation is `rootless` (private IPC/PID/mount/user namespaces); `chroot` is available (shares the host's cgroup, network, IPC and PID namespaces). `BUILDAH_ISOLATION` overrides it.

### Storage layout inside a userns-privileged job container

- containers-storage: rootless graphroot is `$XDG_DATA_HOME/containers/storage` or `$HOME/.local/share/containers/storage` (`rootless_storage_path` changes it). Rootless drivers are limited to overlay, vfs and btrfs. For overlay, "rootless users may need a mount program" because many kernels block overlay mounts without CAP_SYS_ADMIN; `fuse-overlayfs` is the example `mount_program`. https://raw.githubusercontent.com/containers/storage/main/docs/containers-storage.conf.5.md
- The Red Hat guide for podman inside a container says the inner storage must be a non-overlay volume: "Overlay over overlay is often denied by the kernel." The Dockerfile declares `/var/lib/containers` and `/home/podman/.local/share/containers` as volumes. Rootless-in-container needs `--device /dev/fuse` for fuse-overlayfs, and no extra capabilities. It also shows an additional image store (`/var/lib/shared`) for pre-pulled images. https://www.redhat.com/en/blog/podman-inside-container and the containers `image_build/podman` README.
- So the persistent layer cache in this setup is a **volume mounted at the job container's graphroot**, on the ext4 root under `/var/lib/ci`. **[inference]** Matches the "volume" outcome in BOX-433 item 5.
- Because the job is already `privileged: true` inside the CI user's namespace, the inner buildah runs as the namespace's root with a full capability set. It would not need the extra `/dev/fuse` flag if native overlay works. **[unverified]** whether native overlay (or `fuse-overlayfs`, or `vfs` as the slow fallback) works inside that nested namespace on calamansi's kernel. Nothing documents buildah with forgejo-runner (BOX-432); the smoke test BOX-433 asked for covers it.
- `containers-storage.conf(5)` says nothing about locking or concurrent use of one graphroot by several processes or users, and I found no other primary statement. **[unverified]** concurrent builds against one shared graphroot. Two safer layouts follow from the docs read:
  1. **One graphroot per slot** (3 volumes). No sharing question. Disk is multiplied by 3, and each slot's cache warms independently.
  2. **Shared read-only `additionalimagestores`** holding the pre-pulled base image (`bluefin-dx`), with a per-job or per-slot writable graphroot on top. The base image is the one large, stable thing hyprblue pulls. `additionalimagestores` are "usually read-only".
- `transient_store` exists but loses data at reboot, so it suits per-job scratch, not a persistent cache.

### `--layers` / `--cache-from` against a local registry

- Forgejo has an OCI container registry (`docker push forgejo.example.com/{owner}/{image}:{tag}`), with cleanup rules that "keep the most recent versions or versions matching a regex" and a cleanup job that removes unreferenced blobs after `OLDER_THAN`. It always keeps `latest`. https://forgejo.org/docs/latest/user/packages/container/ and https://forgejo.org/docs/latest/user/packages/
- A job would pass `--layers --cache-to <forgejo>/ashebanow/hyprblue-cache --cache-from <same>`. Authentication is a personal access token (the docs say to use one with 2FA/OAuth). The docs do not describe token scopes, so the scope needs checking on the instance. **[unverified]** whether buildah's `--cache-to` pushes work well against Forgejo's registry (many small intermediate images, tag naming).
- **[inference]** The registry route also works on the overflow cloud runners (BOX-433 item 10) if they can reach Forgejo, which a local graphroot volume cannot. The cost is network and registry storage; the nftables rule already allows jobs to reach Forgejo.
- A plain `registry:2`/zot container for `--cache-from` is also possible but adds a service; I did not find a source comparing them.
- Given hyprblue's single-layer `RUN build.sh` (see constraints), expect `--layers` to save the base-image pull and little else unless the Containerfile is split. The `RUN --mount=type=cache,dst=/var/cache` already in the Containerfile caches dnf downloads only if that cache directory persists between jobs. **[inference]** Buildah keeps cache-mount contents in its own storage area, so they would persist only when the graphroot (or the relevant cache dir) is on a persistent volume.

## 3. Language caches: the runner's `actions/cache` server

Source: runner code (`act/artifactcache/*.go`, `act/cacheproxy/handler.go` on `main`; the nixpkgs package is 13.3.0, so behavior may differ) and the example config. https://code.forgejo.org/forgejo/runner/raw/branch/main/internal/pkg/config/config.example.yaml , https://code.forgejo.org/forgejo/runner/raw/branch/main/act/artifactcache/caches.go

- **Works with the decided setup in principle.** Config keys: `cache.enabled` (workflows get `ACTIONS_CACHE_URL`), `cache.dir` (data location; if empty `$HOME/.cache/actcache`), `cache.host` / `cache.port` / `cache.proxy_port`, `cache.external_server` (if set, the internal server is not started), `cache.secret`, `cache.actions_cache_url_override` ("for cases where the runner host is not reachable from [job] containers"). The example says the server "must be reachable from the job containers or host".
- **Stored where:** `cache.dir` on the runner host. The Forgejo admin docs: "The cache is stored by the runner itself and never sent to Forgejo." https://forgejo.org/docs/latest/admin/actions/ So it belongs on the CI user's path (e.g. under `/var/lib/ci`), outside the job containers. It is **shared by all three local slots** (one runner process), and not shared with other runners (overflow cloud VMs have their own).
- **Network reach.** The cache proxy listens on all interfaces on `proxy_port` and advertises `http://<outboundIP>:<port>` (`cacheproxy/handler.go`). Jobs reach the runner host via that address. **[inference]** The `ci` nftables rules (BOX-433 item 9) must allow jobs to reach that host address and port, or the cache silently fails (the action just warns on a miss). `actions_cache_url_override` exists for this case.
- **Isolation.** Entries are keyed by repository (the proxy checks a per-repo MAC, `validateMac`; `readCache` rejects a repo mismatch), and by a `WriteIsolationKey` that scopes writes (the handler returns 403 when a job writes a cache under a different key than the one it was authorized for). The Forgejo reference warns that `actions/cache` in `pull_request_target` "introduces an opportunity for executed untrusted code ... to poison cache contents." https://forgejo.org/docs/latest/user/actions/reference/ Fork PRs never run locally (BOX-433), which removes the main route.
- **Retention (this is the GC).** In `caches.go`: constants `keepUsed = 30 days`, `keepUnused = 7 days`, `keepTemp = 5 minutes`, and a GC that runs at most hourly. It deletes incomplete caches older than `keepTemp`, caches not used for 7 days, caches created more than 30 days ago, and superseded entries with the same key and version. **There is no size cap.** Footprint is bounded only by the churn within 30 days; the runner's cache is not subject to the "400 GB" budget except by external monitoring or the nightly prune. **[inference]**
- **`cache.dir` consumers.** The whole directory is a plain files-plus-bolt-DB layout (`storage.go` writes files by ID; metadata is a bolthold DB). Nothing in it is shareable with a Nix cache; it is separate from sections 1 and 2.
- **Which language caches can use it.** Anything keyed through `actions/cache` (a `code.forgejo.org/actions/cache` mirror exists, per BOX-432). Tools with their own remote caches (sccache, bun's, `rust-cache`) are separate. **[unverified]** whether suwiki's `setup-bun` path and pakage-platform's `rust-cache`/`sccache` each work with Forgejo's server; I did not read their code.

## 4. Host GC and the 400 GB budget

| Cache | Where it lives | Bound / GC | Size-based? | Who runs it |
|---|---|---|---|---|
| Runner `actions/cache` | `cache.dir` on the host | 30 days since creation, 7 days unused, dedup of superseded entries, hourly | No | Runner, built in |
| ncps (if chosen) | local FS + SQLite (or S3) | `cache-max-size` plus cron LRU (`cache.lru.schedule`) | **Yes** | ncps |
| attic (if chosen) | local FS or S3 + SQLite/Postgres | per-cache retention period (idle-time), orphan NAR and chunk reaping every `interval`; the module has a `garbage-collector` mode | No | atticd |
| harmonia / nix-serve-ng | the store they serve | store GC (harmonia module `gc.ensureFree` can free to a size) | Free-space target on the served store | `harmonia-gc` or `nix-collect-garbage` |
| Per-runner `/nix` volume | podman volume under `/var/lib/ci` | None; manual `nix-collect-garbage` or volume removal | No | Nothing built in |
| buildah graphroot / layer volume | podman volume under `/var/lib/ci` | `podman system prune` / `buildah rm`/`rmi` / `podman image prune --filter until=` (BOX-433 nightly prune) | Not by itself | Nightly job |
| Forgejo registry (`--cache-to`) | Forgejo's package storage | package cleanup rules (keep N, regex) plus unreferenced-blob cleanup after `OLDER_THAN`; always keeps `latest` | No | Forgejo |

- Only ncps has a built-in byte cap. Everything else is time-based or manual. **[inference]** A byte budget per cache therefore needs either ncps's `cache-max-size`, separate filesystem quotas, or the nightly prune with a `du`-based check. BOX-433 already decided against a loop-mounted image for a hard cap. Individual caches would need explicit `du` alerts if the 400 GB is to cover all of them.
- I/O pressure is the other budget: the headroom research (BOX-423) found 10 to 20% steady I/O pressure on the disk observability writes to. Cache GC (attic's orphan reaping, ncps's LRU, `podman system prune`) is heavy delete traffic and should share the `IOWeight=20` of `user-<ci-uid>.slice` only if it runs as the `ci` user. **[inference]** attic, ncps and harmonia as NixOS services run as their own users, outside the CI slice, unless the module's unit is given the same low `IOWeight`. A systemd drop-in on those units is a small change.

## Open questions that need a smoke test on calamansi (nothing here could be verified from docs)

1. Native overlay, `fuse-overlayfs` or `vfs` for buildah inside the privileged-in-userns job container, on a volume at the graphroot.
2. Whether two or three concurrent builds can share one graphroot (nothing in `containers-storage.conf(5)` covers it), versus one per slot.
3. Whether `buildah build --layers --cache-to/--cache-from` against Forgejo's registry is practical, given hyprblue's one-layer build.
4. Whether the runner cache URL (proxy on the host's outbound IP) is reachable from a job under the `ci` nftables rules.
5. Whether single-user nix tolerates a shared `/nix` volume across concurrent job containers.
6. If attic or ncps is picked: the job-side token handling (attic push token, or ncps upload signing key) as a secret, and how a push from a job reaches the server across the nftables rule.
