# Tailscale-sidecar stacks run as a quadlet pod, one unit per container

Status: accepted (2026-12-01, BOX-361; pilot BOX-362)

The memory, bifrost and Open WebUI stacks each pair an app with a Tailscale sidecar that
publishes it on the tailnet. They ran as `podman-compose` projects under one oneshot
`*-compose.service` (`RemainAfterExit`), with the app joined to the sidecar's network namespace
(`network_mode: service:tailscale`). On 2026-11-30 a `podman restart memory-ts` gave the sidecar a
new namespace and left `memory-app` in the old one; `tailscale serve` proxied to an empty
`localhost:8000` for 17 hours while the compose unit stayed `active (exited)`. systemd could not
help because it knew about one unit, not two containers, and nothing expressed that the app
belongs to the sidecar's namespace.

ADR 0002 already moved container workloads to `mirkolenz/quadlet-nix`. This records the design
settled by migrating the memory stack first (BOX-362), which bifrost (BOX-363) and Open WebUI
(BOX-364) reuse through `lib/tailscale-sidecar-stack.nix`.

## Decisions

**Netns ownership: a quadlet `.pod`.** The pod's infra container owns the namespace; `memory-ts`
and `memory-app` are both members. Restarting either container, by `systemctl restart` or by a bare
`podman restart` that bypasses systemd, leaves the namespace and the other container alone. The
alternative, `Network=memory-ts.container` plus `BindsTo`/`PartOf`, ties the app to the sidecar's
*container* namespace, so it protects only restarts that go through systemd. The incident was a
bare `podman restart`, so only a pod meets the acceptance criterion. Containers are also ordered
(`After=`/`Wants=` the sidecar) but deliberately not `Requires=` it, which would restart the app
whenever the sidecar restarts; the namespace no longer needs that.

**Rootless units are user-manager units.** quadlet-nix's `uid` option puts the unit in that
uid's systemd *user* manager (`systemd.user.*`), not a system service with `User=`. The
`podman` account already has `linger`, so the manager runs at boot. The uid is pinned in
`hosts/lumquat/configuration.nix` (it is addressed by number, so it cannot be an allocation).
Consequence: system units cannot order against these units. `memory-health-check` and
`memory-backup` drop their `after`/`requires` on the old compose unit; the health check is end to
end and fails loudly when the stack is absent.

**Secrets: a system unit writes a tmpfs env file.** The BWS token is root-only and delivered by
`LoadCredential`, which a user-manager unit cannot read. So `<stack>-secrets.service` (a system unit
with `User=podman`; the system manager reads the token as root and passes it as a credential) runs
`secretspec run -P production -S <scope> --` a script writing the scope's variables to
`/run/<stack>-secrets/env`: a 0700 `RuntimeDirectory` owned by `podman`, file 0400, renamed into
place atomically. Containers read it as `EnvironmentFile=-` and receive each variable by name only
(`Environment=NAME`). No `.env` at rest (tmpfs), no value in the store or any unit text
(`Environment=NAME`, never `NAME=value`), no secret in a process argument. **Caveat, no regression
from compose:** the environment a container is created with is stored in its config under
`~/.local/share/containers/` and shown by `podman inspect`, so the values do exist on disk inside
podman's own storage, as they did before. Podman's own secrets were rejected: the default file
driver stores values on disk. The sidecar's start script reads its auth key from the environment by
name. Containers `ExecStartPre` a bounded wait (120 s, logging why it gave up) for the file, because
the user manager can start before the system unit has written it; `TimeoutStartSec` is 300 s and the
start-limit window is disabled so a late secret is retried, not given up on. Re-running the secrets
unit while the stack is up bounces the pod, so a rotated value reaches the containers; this includes
a deploy that changes `secretspec.toml` or the unit, which therefore also restarts the stack. At
boot nothing is restarted.

**Restart on change.** Config changes the unit text, so quadlet-nix restarts the unit on switch:
the start script is a store path in the unit, the image tag carries the Dockerfile hash, and the
env var names are in the text. The `restartTriggers` of the secrets unit (the manifest) bounce the
pod. A secret *value* rotated in BWS is picked up by `systemctl restart <stack>-secrets`.

**Image build: a quadlet `.build` unit.** `mnemosyne-memory` was rebuilt on every start by an
`ExecStartPre`. It is now `mnemosyne.build`, tagged `localhost/mnemosyne-memory:<dockerfile hash>`
and required by `memory-app`. Editing the Dockerfile changes the tag, so both units change and
restart; unchanged, a start is a cached build. The mutable `:latest` tag is gone, and with it the
implicit refresh: the image now rebuilds only when the Dockerfile changes, so an unpinned `pip
install` no longer picks up new releases on start. The Dockerfile therefore pins
`mnemosyne-memory==3.12.2` (the version running when this migrated); bump it deliberately. The
sidecar image is pinned to `tailscale:v1.98.4` for the same reason (it was `:latest`, same image).
The health check, which is a system unit and cannot order against these, waits up to 60 s for
`memory-app` to be active (`systemctl --user` as `podman`) and fails with a logged reason otherwise.

**Restart policy: `Restart=always`.** quadlet-nix defaults long-running units to `on-failure`. A
bare `podman restart` ends the supervised process with a clean exit, which `on-failure` ignores.
`always` brings the unit back; `--replace` makes the second start safe.

**Identities and names are preserved.** The sidecar mounts the existing `memory_ts-state` named
volume (the tailnet identity; a new one would re-register the node under a new name) and the app
keeps its `/var/lib/mnemosyne` bind mount. `ContainerName=` keeps `memory-ts`/`memory-app`, and the
pod is `memory`, so the podman exporter's `name` label is unchanged. The infra container is
`memory-infra`.

**Observability.** The alert rules and dashboards select on the podman exporter's container
`name`, which did not change, so they need no edit. What does change: node_exporter's systemd
collector reads only the system manager, so `SystemdUnitFailed` no longer sees these units.
`memory.rules.yaml` alerts on `podman_container_state` of `memory-ts`/`memory-app` instead, and the
system-level `memory-health-check` remains the end-to-end signal.

## The pattern bifrost and Open WebUI follow

Call `mkStack` from `lib/tailscale-sidecar-stack.nix` with the stack's name, secretspec scope and
variable list, sidecar hostname, existing state volume and `serveTarget`, and an `app` container
config. It yields the pod, both containers and `<name>-secrets.service`; do not hand-roll them.
Keep the compose project's volume names (`<project>_<volume>`) verbatim, reference them as plain
volumes, and keep container names. Extra networks (bifrost's `llm-internal`) go in `podConfig`
(`Network=`) on the pod. Bifrost's weekly vacuum, which stops `bifrost-compose.service`, must
stop and start `bifrost-app` through the user manager instead. A new stack extends `stacks` in
`lib/tests/quadlet-stack-contract.nix`.

**Bifrost (BOX-363) settled three details.**

- *`llm-internal` stays a system-unit network.* It is `podman-network-llm-internal.service`
  (llm.nix), not a quadlet `.network`: the model container (`podman-qwen-35b-a3b`, an
  oci-containers *system* unit) orders and `Requires=` on the network, and a system unit cannot
  order against a user-manager unit. It is already in the `podman` user's podman namespace, as the
  stacks are. The bifrost pod joins it with `Network=llm-internal` and its unit waits, bounded, for
  the network to exist (`podServiceConfig`, with `podRetry` so a late bridge is retried). The
  sidecar runs `--accept-dns=false` (`tsAcceptDns`) so aardvark resolves `qwen-35b-a3b`. Provider
  keys that secretspec marks optional are written as empty strings, as compose's substitution did
  (`optionalVars`).
- *The vacuum stops only the app.* `bifrost-vacuum`, a root system unit, stops and starts
  `bifrost-app` through the stack's `userSystemctl` helper. This is a deliberate change from
  compose, where it stopped the whole `bifrost-compose.service` and the tailnet node went offline
  during maintenance: the database is the app's alone, and with the node up clients get a refused
  connection rather than a vanished host. The ownership restore of the sqlite files is unchanged.

**Helper defaults.** `mkStack` defines the tailscale pin (`tailscale:v1.98.4`, once) and returns
`userSystemctl`, a script that runs `systemctl --user` for the stack owner from any system unit (as
root through `runuser`, as the owner directly); it replaces the `XDG_RUNTIME_DIR=/run/user/<uid>`
idiom that the health check and the vacuum each carried. Pod retry is opt-in (`podRetry`; no
start-limit window, `Restart=on-failure`, `RestartSec=10s`): bifrost's pod, which waits for a
bridge that may be late, uses it, while memory's and Open WebUI's pods keep quadlet-nix's defaults.

## Consequences

- **Cutover, for each of the three stacks.** The old compose containers must be gone before the
  same-named quadlet containers start. Switching stops `<stack>-compose.service` (`podman-compose
  down`: removes the old `<stack>-ts`/`<stack>-app` containers and their pod, keeps the volumes)
  and starts the new pod; the sidecar reconnects with the same identity, with a short outage.
  Quadlet's `podman run --replace` removes a leftover same-named container, but not one that others
  depend on: the old app shares the sidecar's netns, so `--replace` of the sidecar fails with
  "dependent containers" if the compose stack was not fully stopped. Fallback, as `podman`:
  `podman-compose -f /etc/<stack>/compose.yml down` (or `podman pod rm -f pod_<stack>`; **never
  `-v`**, which would delete `<stack>_ts-state` and the app's data volume), then `systemctl --user
  restart <stack>-pod`. The `/etc/<stack>` symlinks are no longer managed and stay until removed by
  hand, after the old stack is gone.
- Acceptance is a runtime property the contract test cannot see; the steps are in BOX-362.
- Accepted risk from ADR 0002 stands: `quadlet-nix` is a one-maintainer module, pinned to a tag.

## Open WebUI (BOX-364)

`modules/features/openwebui.nix` (gated on `my.llmServe`) builds the `openwebui` pod with
`mkStack`; the existing volumes
`openwebui_ts-state` and `openwebui_webui-data` are reused, so the tailnet identity, users and
chats carry over. Differences from memory:

- **Route to bifrost.** The app calls `https://ai.fluffy-walleye.ts.net/v1` over the tailnet (not
  `llm-internal`), and MagicDNS does not resolve inside the shared netns, so the gateway node's
  address is pinned in `/etc/hosts`. Compose put `extra_hosts` on the sidecar because podman
  rejects it on a container that joins another's netns; with a pod it is the pod's `AddHost=`
  (`podConfig`), which the infra container's `/etc/hosts` shares with both members.
- **Env var rename.** The app reads its virtual key as `OPENAI_API_KEY`, the scope holds
  `VK_OPENWEBUI`. `mkStack` takes `secretAliases` (`OPENAI_API_KEY = "VK_OPENWEBUI"`): the secrets
  unit writes the alias to the tmpfs file too, and the container still receives it by name only.
  `WEBUI_SECRET_KEY` is the same BWS item as before, so sessions stay valid.
- **Pins (checked against the registry and lumquat, 2026-12-01).** Sidecar `tailscale:v1.98.4`:
  its digest `sha256:25cde9ad...` is the image the running sidecars use (`:latest` was the same).
  App: the running image is `open-webui:main` at
  `sha256:a26effeb220e132482bf7e0560b3404843e7bc40d23051144e062960df8df6b0`, built from commit
  `ecd48e2` (the `v0.10.2` source), but the `v0.10.2` *tag* resolves to a different build
  (`sha256:9fcea9c6...`, amd64 `1e65dff0...`), so pinning the tag would not keep the running
  image. The module pins the running digest; no behaviour changes. Open WebUI runs database
  migrations on upgrade, so bump deliberately, after a copy of `openwebui_webui-data`.
- **Flag.** The stack is still gated on `my.llmServe`. Giving it its own flag (e.g.
  `my.openwebuiServe`) is deferred because it touches host config.
