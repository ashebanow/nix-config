# Tailscale-sidecar stacks run as a quadlet pod, one unit per container

Status: accepted (2026-12-01, BOX-361; pilot BOX-362)

> **The memory stack was removed in BOX-441** (2026-12-11): it stored no real content and its
> only consumer moved to a file-based memory. This ADR is kept as the record of the design, and
> memory remains its worked example — it was the pilot stack and the reason much of this exists.
> Read "memory" below as history where it describes the migration; bifrost and Open WebUI are
> the stacks the decision actually governs today. Nothing here should be read as requiring a
> memory stack to exist.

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
`podman` account already has `linger`, so the manager runs at boot. A role account's uid is
pinned in its host file (it is addressed by number, so it cannot be an allocation): every
headless server here runs its containers as the `podman` role account and pins 1001, so
`/run/user/1001` and the rootless subuid mappings are identical on each. A human account is
deliberately *not* pinned — its uid is whatever the installed system allocated.
Consequence: system units cannot order against these units. `memory-health-check` and
`memory-backup` drop their `after`/`requires` on the old compose unit; the health check is end to
end and fails loudly when the stack is absent.

**Secrets: podman secrets, shell driver, backed by tmpfs.** The BWS token is root-only and delivered
by `LoadCredential`, which a user-manager unit cannot read. So `<stack>-secrets.service` (a system
unit with `User=podman`; the system manager reads the token as root and passes it as a credential)
runs `secretspec run -P production -S <scope> --` a script that, per variable, removes any previous
`<stack>-<VAR>` podman secret and runs `podman secret create --driver shell` with the value on
**stdin** (a shell builtin, never a command line). The driver's `store` command writes the value to
`/run/<stack>-secrets/data/<id>` (the 0700 `RuntimeDirectory` owned by `podman`, on tmpfs); `lookup`
reads it back when a container starts; `list` and `delete` complete the driver.

The driver commands use absolute store paths, because the lookup runs under the user manager's
`podman`, not under this unit's `PATH`. `store` sets its own `umask 077`: podman runs it in its own
context, so the script's umask does not reach it (the files first came out 0644; they are 0600 now,
measured). `delete` must be `rm -f`: after a reboot the tmpfs files are gone but podman still knows
the secret, and a failing delete would make it impossible to remove or replace. The script removes
and re-creates rather than using `create --replace`, because with the shell driver podman 6.1.4 runs
`delete` for a not-yet-existing name with an empty id, and a delete that succeeds there made it drop
another secret. A readiness marker, `/run/<stack>-secrets/ready`, is written last.

Containers receive secrets through quadlet `Secret=<stack>-<VAR>,type=env,target=<NAME>`; there is
no `EnvironmentFile=` and no `Environment=<secret>` any more. The sidecar gets only its auth key,
the app only its own variables (`app.secrets`; `app.secretTargets` renames one, e.g. Open WebUI's
`OPENAI_API_KEY` from `VK_OPENWEBUI`). The sidecar's start script reads its key from the environment
by name. Containers `ExecStartPre` a bounded wait (120 s, logging why it gave up) for the marker,
because the user manager can start before the system unit has created the secrets; `TimeoutStartSec`
is 300 s and the start-limit window is disabled so late secrets are retried, not given up on.
Re-running the secrets unit while the stack is up bounces the pod (the driver is consulted only at
container start), so a rotated value reaches the containers; this includes a deploy that changes
`secretspec.toml` or the unit, which therefore also restarts the stack. At boot nothing is
restarted.

**Known window.** The marker is checked by `ExecStartPre`, but podman resolves `Secret=` a moment
later, at container creation. A secrets-unit rerun that lands in between (it removes and re-creates
each secret) can make that one start fail with "no such secret". `Restart=always` retries it, and
the rerun's own bounce restarts the pod anyway, so it self-heals.

Podman's default file driver was rejected: it keeps values (base64) in
`~/.local/share/containers/storage/secrets/filedriver/secretsdata.json`, on disk. The environment
variables of the previous design (`EnvironmentFile=` plus `Environment=NAME`) put every value in
`podman inspect` and podman's database; secrets do not. Where a value can be seen (tested on podman
6.1.4, rootless, with dummy values):

| Place | env file (before) | podman secret, shell driver (now) |
| --- | --- | --- |
| Nix store, unit text, process arguments | no | no |
| `podman inspect` | value | not shown |
| podman `db.sql` | value | not stored (secret name only) |
| podman secret metadata (`secrets.json`) | n/a | names and driver commands, no values |
| Secret store at rest | n/a | tmpfs files, 0600 in a 0700 dir, gone at reboot |
| OCI runtime spec `overlay-containers/<id>/userdata/config.json` | value | **value**, while the container exists |
| Container's own environment | value | value |

The residual is the OCI runtime spec: podman writes the final environment, secret values included,
into it for the runtime, whatever the driver. Quadlet runs containers with `--rm`, so it is removed
when the container stops. It is readable by `podman` and root, as the container's environment was.

**Every stack variable is required: a behaviour change.** Podman refuses an empty secret ("secret
data must be larger than 0"), and a container whose `Secret=` does not exist does not start. Under
compose, bifrost's four provider keys were `required = false` and an unset one was substituted as an
empty string, which never authenticated. They are now `required = true` in secretspec.toml, so a
missing key fails `bifrost-secrets.service` by name and the stack does not start, instead of a
provider silently receiving a non-key. A placeholder value was considered and rejected by the owner
as the quieter failure. All four are set on lumquat today. Dropping a provider means removing it
from `config.json` and the scope together. The contract test asserts every stack variable is
required.

**Restart on change.** Config changes the unit text, so quadlet-nix restarts the unit on switch: the
start script is a store path in the unit, the image tag carries the Dockerfile hash, and the secret
names and targets are in the text. The `restartTriggers` of the secrets unit (the manifest) bounce
the pod. A secret *value* rotated in BWS is picked up by `systemctl restart <stack>-secrets`.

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
  sidecar runs `--accept-dns=false` (`tsAcceptDns`) so aardvark resolves `qwen-35b-a3b`. Its
  provider keys are required in secretspec (see Secrets).
- *The vacuum stops only the app.* `bifrost-vacuum`, a root system unit, stops and starts
  `bifrost-app` through the stack's `userSystemctl` helper. This is a deliberate change from
  compose, where it stopped the whole `bifrost-compose.service` and the tailnet node went offline
  during maintenance: the database is the app's alone, and with the node up clients get a refused
  connection rather than a vanished host. The ownership restore of the sqlite files is unchanged.

**Helper defaults.** `mkStack` defines the tailscale pin (`tailscale:v1.98.4`, once) and returns
`userSystemctl`, a script that runs `systemctl --user` for the stack owner from any system unit (as
root through `runuser`, as the owner directly); it replaces the `XDG_RUNTIME_DIR=/run/user/<uid>`
idiom that the health check and the vacuum each carried. Pod retry is opt-in (`podRetry`; no
start-limit window, `Restart=on-failure`, `RestartSec=10s`): a pod that waits for a bridge that may
be late uses it. Since BOX-440 that includes any pod on its own network (`network`), which the
helper also treats as a reason to retry.

**Network mode (BOX-440).** memory and Open WebUI originally kept podman's rootless default,
`pasta`, which *copies* the host's interface and IP into the pod's netns rather than creating a
veth. That tied their uplinks to the host's physical link: on 2026-12-11 a host-side `eno1` flap
emptied memory's netns (only `lo` and `tailscale0` remained), tailscaled paused itself, and the
stack was dark for 3.5 hours while all three containers still reported `active (running)`
(BOX-439). Both then declared a dedicated bridge (`network = "<name>-internal"`), which the helper
creates with a system unit following `podman-network-llm-internal`'s shape, and the pod waits for
it, bounded. The wait *also creates* the network when it is missing: a network's system unit is
`WantedBy=multi-user.target`, which only acts at boot, so on the first switch that adds a network
nothing starts the unit (the target is already active) and a wait-only pre-start spins to its
timeout with the pod stuck in `start-pre`. That is what the first BOX-440 deploy did. A stack on
its own bridge still keeps MagicDNS (`tsAcceptDns` defaults true): unlike
bifrost, which must preserve aardvark for `qwen-35b-a3b`, nothing on these bridges needs resolving
by name. The bridges are deliberately per stack rather than shared, so Open WebUI is not on the
same L2 as the model containers and cannot reach `qwen-35b-a3b` past the gateway.

memory's `memory-internal` went away with the stack (BOX-441); Open WebUI keeps `openwebui-internal`,
and the `network` option remains the way any stack opts out of `pasta`.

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
- **Switches and the secrets units (learned at cutover, 2026-12-01).** `switch-to-configuration`
  stops changed system units, then restarts changed *user* units and waits for them, and only then
  starts system units. A container whose secrets wait was an `ExecStartPre=` was retried forever by
  `Restart=always` while its secrets unit had not been started yet, so the switch hung until the
  secrets units were started by hand. Three changes close this:
  - The wait is an `ExecCondition=`. On timeout the start is *skipped*, not failed, so it is not
    retried and the switch's job completes. `RestartPreventExitStatus=` does not work here: systemd
    applies it to the main process only, which was tested on calamansi.
  - The secrets unit has `stopIfChanged = false` and `RuntimeDirectoryPreserve = true`. A switch
    restarts it late instead of stopping it early, and the marker and backing files survive, so
    containers restarted mid-switch find their secrets.
  - When the secrets unit runs, it starts a stack whose containers are not running (`--no-block`).
    A start that was skipped comes back that way, at boot or after a switch. A running stack is
    still bounced onto the new values.
- **No host-side SQLite on a container's database.** Mnemosyne's database belongs to the container's
  user (a subuid). A host `sqlite3` that opened it while the app was down created `-wal`/`-shm` owned
  by `podman`, and the app then crash-looped on "attempt to write a readonly database". The memory
  health check and backup now run their SQLite step inside `memory-app` (`podman exec ... python3`).
  This is the same trap as bifrost's `logs.db`.
- **Built images pin every top-level package.** The `.build` unit rebuilds from scratch when the
  Dockerfile changes. An unpinned `mcp` jumped a major version on the first quadlet build and broke
  Mnemosyne, so the Dockerfile pins the versions the working image had.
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
  `VK_OPENWEBUI`. `mkStack`'s `app.secretTargets` (`VK_OPENWEBUI = "OPENAI_API_KEY"`) maps the
  podman secret `openwebui-VK_OPENWEBUI` onto that name inside the container.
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
