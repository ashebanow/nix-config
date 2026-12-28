# Secrets: BWS + SecretSpec

nix-config no longer uses sops-nix. All secrets live in **Bitwarden Secrets Manager
(BWS)** (project: **Homelab**), declared in the single repo-root
[`secretspec.toml`](./secretspec.toml) and resolved at runtime with **SecretSpec**.
Nothing in git or the Nix store holds a secret value.

## Architecture

```
┌────────────────────────────────────────────────────────────────┐
│ BWS — "Homelab" project (single source of truth)              │
│   lumquat-tailscale-auth-key, bifrost-tailscale-auth-key,     │
│   deepseek-api-key, anthropic-api-key-pi,                     │
│   minimax-api-key, ...                                        │
└───────────────────────────────┬────────────────────────────────┘
                                │ bws://vault.bitwarden.com@<project>
                                │
                    ┌───────────▼────────────┐
                    │  secretspec.toml (git) │  declarations + scopes only
                    │  [profiles.production] │
                    │  [scopes.*]            │
                    └───────────┬────────────┘
                                │ secretspec run -P production -S <scope>
                                │
        ┌───────────────────────┼───────────────────────────────┐
        │                       │
        ▼                       ▼
  host-secrets-populate   <stack>-secrets.service
  (root, -S host then     (podman user)
   -S dev)                secretspec run creates
  writes 3 files:         podman secrets (shell
  /run/secrets/tailscale  driver, tmpfs files)
  /run/secrets/flakehub           │
  /run/secrets/linear-api-key     │
        │                         ▼
        ▼                 bifrost / openwebui /
  tailscale authKeyFile   openwebui / bifrost containers
  determinate-nixd token
  `linear` CLI wrapper (operator user)
```

### Profiles (environments)

`[profiles.default]` (and its explicit alias `development`) is
development-safe and carries no production values — a developer's
`~/.config/secretspec/config.toml` defaults to the `development` profile, so a
bare `secretspec` invocation cannot resolve a production secret. Everything
real lives in `[profiles.production]`, declared standalone (`inherit = false`)
and selected explicitly with `-P production` by every host and container stack.

### Scopes (least privilege)

Each consumer resolves only its own scope of the `production` profile. A
Tailscale auth key is issued per node, so the host scope is per node
(`host-<host>`):

| Scope | Secrets | Consumer |
|-------|---------|----------|
| `host-lumquat` | `LUMQUAT_TAILSCALE_AUTH_KEY`, `FLAKEHUB_TOKEN`, `CACHIX_AUTH_TOKEN` | `host-secrets-populate.service` (root) — root-only files |
| `host-yuzu` | `YUZU_TAILSCALE_AUTH_KEY`, `FLAKEHUB_TOKEN`, `CACHIX_AUTH_TOKEN` | `host-secrets-populate.service` (root) — root-only files |
| `install-lumquat` | `LUMQUAT_LUKS_PASSPHRASE` | the operator, via `scripts/install-host.sh` (nixos-anywhere `--disk-encryption-keys`); no service resolves it, so it never reaches a running host |
| `dev` | `LINEAR_API_KEY`, `VK_PI`, `VK_HERMES`, `VK_GATE`, `BIFROST_ADMIN_PASSWORD` | `host-secrets-populate.service` (root) — files readable by the operator user; see [ADR 0001](./docs/adr/0001-operator-tool-secrets-via-run-secrets.md) |
| `developer` | `GIT_SIGNING_SSH_KEY` | `host-secrets-populate.service` (root), every host — `/run/secrets/git-signing-key` (0400, operator). Loaded into an agent by `git-ssh-signing-key.service` on a desktop, or by the dev shell on a headless host. Macs do not use this scope; see [macOS](#macos) |
| `openwebui` | `OPENWEBUI_TS_AUTHKEY`, `VK_OPENWEBUI`, `WEBUI_SECRET_KEY` | `openwebui-secrets.service` (feeds the `openwebui` quadlet pod) |
| `bifrost` | `BIFROST_TS_AUTHKEY`, `DEEPSEEK_API_KEY`, `ANTHROPIC_API_KEY`, `GEMINI_API_KEY`, `SUBQ_API_KEY`, `BIFROST_ADMIN_PASSWORD`, `VK_*` | `bifrost-secrets.service` (feeds the `bifrost` quadlet pod) |
| `unifi-snmp` | `UNIFI_SNMP_USER`, `UNIFI_SNMP_PASSWORD` | SNMP collector on the observability host (resolved by hand for now) |
| `alerting` | `PUSHOVER_APP_TOKEN`, `PUSHOVER_USER_KEY`, `HEALTHCHECKS_PING_URL` | Alertmanager on the observability host (BOX-329); accounts and values are set up by hand — see [`docs/runbooks/alerting-accounts.md`](./docs/runbooks/alerting-accounts.md) |

### Provider routing

No per-secret providers — chosen at invocation via `SECRETSPEC_PROVIDER`:

- **systemd services**: `SECRETSPEC_PROVIDER=bws-service`. The BWS access token is
  delivered as a systemd credential named `access_token` (via `LoadCredential`)
  from `/var/lib/secrets/bws-access-token`, read through the
  `systemd-credential://` bootstrap provider. See `[providers]` in
  `secretspec.toml`.
- **operator / dev shell**: `SECRETSPEC_PROVIDER=bws` + `BWS_ACCESS_TOKEN` in the
  environment.

## The BWS bootstrap token (the only local secret)

The BWS access token (a machine-account token for the **chezmoi** machine account
in the Homelab project) is the one secret that cannot itself come from BWS. It is
provisioned **once, out-of-band**, as a root-only file:

```
/var/lib/secrets/bws-access-token   (mode 0600, root:root)
```

It is **not** in git, not in the Nix store, and not in `/etc` at a glance-able
top level. Every secret-consuming systemd service loads it via
`LoadCredential=access_token:/var/lib/secrets/bws-access-token`.

### Bootstrap on a new machine

```bash
# from a dev machine (prompts for the token, never echoes it):
just bootstrap-bws lumquat

# or directly:
ssh root@lumquat 'install -d -m 0700 /var/lib/secrets && \
  install -m 0600 -o root -g root /dev/stdin /var/lib/secrets/bws-access-token' \
  < <(printf '%s' '0.abc123...')
```

The token is created in the BW web console: **Secrets Manager → Homelab →
Machine Accounts → chezmoi → Access Tokens**.

Until this file exists, `host-secrets-populate` (and the other secret-consuming
services) will fail loudly at boot — that is the intended fail-safe.

## How secrets flow (per service)

### Host secrets (tailscale, flakehub) — file-backed consumers

`tailscale` (`authKeyFile`) and `determinate-nixd` (`--token-file`) both require a
file interface, so these are written to disk (tmpfs):

`host-secrets-populate.service` (root, `modules/features/secrets.nix`) runs
`secretspec run -P production -S host-<host> -- scripts/populate-host-secrets.sh
host <HOST>_TAILSCALE_AUTH_KEY`, which writes:

- `/run/secrets/tailscale-auth-key` (0600 root) → `services.tailscale.authKeyFile`
- `/run/secrets/flakehub-token` (0600 root) → `flakehub-nixd-auth.service --token-file`

### Dev secrets (linear, pi) — operator-tool consumers

The same unit then runs a **second** `secretspec run -P production -S dev --
scripts/populate-host-secrets.sh dev <operator-user>` (separate invocation, so
neither subprocess sees the other scope), which writes:

- `/run/secrets/linear-api-key` (0400, owned by `my.baseUsername`) → read by the
  `linear` CLI's Nix wrapper (`lib/overlays/linear-cli.nix`) when
  `LINEAR_API_KEY` is not already in the environment.
- `/run/secrets/vk-pi` (0400, owned by `my.baseUsername`) → read by the `pi`
  gateway attribution wrapper (`~/.config/shell/attribution.sh`) when launching
  `pi` on a NixOS host without a user-level `BWS_ACCESS_TOKEN`.
- `/run/secrets/vk-gate` (0400, owned by `my.baseUsername`) → read by
  `scripts/bifrost-reliability-gate.py` (`just reliability-gate`) when
  `VK_GATE` is not already in the environment.
- `/run/secrets/bifrost-admin-password` (0400, owned by `my.baseUsername`) → read
  by the same gate script to authenticate to `/api/logs` as the dashboard admin
  when `BIFROST_ADMIN_PASSWORD` is not already in the environment. The operator
  user already controls the bifrost containers, so this grants nothing new.

`dev` secrets are optional: an absent value skips the file with a notice and
does not fail the unit. Why operator tools get their secrets this way rather
than through a user-level BWS token or a keyring:
[ADR 0001](./docs/adr/0001-operator-tool-secrets-via-run-secrets.md).

### Developer secrets (git signing key)

A third invocation — `secretspec run -P production -S developer --
scripts/populate-host-secrets.sh developer <operator-user>` — runs on every
NixOS host and writes:

- `/run/secrets/git-signing-key` (0400, owned by `my.baseUsername`) → loaded
  into the session ssh-agent by `git-ssh-signing-key.service`
  (`modules/features/git-signing.nix`) on a desktop.

The signing key gets its own scope rather than riding in `dev` because it is a
personal secret — a signing key should not be in the bag of tool credentials
every host gets — but the file is populated on every host, so a headless box
that has to fix something from a dev shell can commit: the shell hook in
`modules/infra/devshell.nix` `ssh-add`s the same file into the shell's agent
(a desktop has no such hook; its unit already loaded it at login). The BWS item
is `github-ssh-private-key` — **not** `ashebanow-ssh-private-key`, which is a
different key (`…aAs1` vs the `…4WNXv` named in `user.signingkey`).

### Git commit signing at login

`commit.gpgsign = true` with `gpg.format = ssh` (dotfiles) needs the signing key
in an agent. Each platform loads it at login by its own mechanism, and neither
covers the other: check both before removing or changing one.

No fingerprint is involved on either platform. A reader may be sufficient, but
is never required (BOX-384).

#### Linux desktops

Two paths, in order:

1. **Keyring (steady state).** Run the *"Store git signing key in the keyring"*
   launcher once (applications menu); it copies the key from
   `/run/secrets/git-signing-key` into the GNOME keyring. gcr-ssh-agent then
   loads it at every login unlock, with no BWS round-trip.
2. **Fallback.** `git-ssh-signing-key.service` (`systemd.user`, `oneshot`, at
   `default.target`) reads the file and `ssh-add`s it into whatever agent
   `SSH_AUTH_SOCK` names; it exits 0 with a notice when the agent already holds
   the key, the file is absent, or there is no agent. A refused add (read-only
   keyring agent) points at path 1.

If signing breaks anyway, check `ssh-add -l`; if it prints "The agent has no
identities", path 1 was never done, and `just secrets-refresh` followed by a
fresh login reloads the fallback.

#### macOS

macOS runs its own ssh-agent, which is empty after every reboot. There is no
`/run/secrets` and no gcr on a Mac, so the dotfiles fill the agent instead:

- The LaunchAgent `com.cattivi.dotfiles.load-ssh-keys` runs
  `~/.local/bin/load-ssh-keys` at login and every five minutes. It loads any
  missing key from BWS and does nothing when all are present, so a login without
  network or an agent restart repairs itself.
- It reads the BWS token from the login keychain (item `bws_access_token`), the
  same one the shell uses, and pipes each key from `bws` to `ssh-add`. No private
  key is written to disk or to the keychain.
- It loads three keys: `github-ssh-private-key` (commit signing and GitHub),
  `ashebanow-ssh-private-key` and `cattivi-unifi-ssh-private-key`.
- `.zshenv` points a shell with no working socket, such as a Rex terminal, at
  that agent.

If signing breaks, look at `ssh-add -l` and `~/Library/Logs/load-ssh-keys.log`.

Until 2026-11-20 a shell function in the dotfiles did this job. It was removed
(BOX-301) on the assumption that every desktop had a gcr agent. miraclemax
kept working on keys already in memory and lost signing at its next reboot, five
weeks later. A change here is only proven after a reboot.

### Home Manager activation (chezmoi) — systemd-credential consumer

`home-manager-podman.service` runs the `chezmoiApply` activation on every
`nh os switch`; the `gh` token template needs the BWS token, so the unit gets
`LoadCredential=access_token:${my.bwsAccessTokenFile}` and the activation script
reads `${CREDENTIALS_DIRECTORY}/access_token` into `BWS_ACCESS_TOKEN`.

The token is not the whole story: the template resolves the value by shelling
out to the `bws` CLI (chezmoi's `output "bws" "secret" get …`), and the
activation's `PATH` is nix-store coreutils/findutils/… only — neither the system
profile nor `/run/wrappers/bin` is on it. `my.bwsBinDir` (set by the NixOS layer
to the `bws` store path, default `/run/current-system/sw/bin`) is prepended to
the activation `PATH` so the template can actually call it (BOX-174).

This deliberately goes through `LoadCredential` rather than reading the
root-only file directly: the activation's `PATH` is nix-store paths only, so
`sudo` (which NixOS installs in `/run/wrappers/bin`) is not found, and the
earlier `sudo -n cat … 2>/dev/null || true` silently produced an empty token
for every activation (BOX-174).

Failure is loud in both directions the activation can distinguish: an absent
credential (or no `${CREDENTIALS_DIRECTORY}` at all, as under standalone
`home-manager switch` or a VM test) keeps the intended token-less apply, while a
credential that exists but cannot be read or is empty aborts the activation
instead of degrading to an empty `BWS_ACCESS_TOKEN`.

### Container secrets (bifrost, openwebui) — podman secrets on tmpfs

Both stacks are quadlet pods, run by the `podman` user's systemd user
manager, which has no `LoadCredential` access to the root-only BWS token. So a
system unit per stack, `<stack>-secrets.service` (`User=podman`; the system
manager reads the token as root and hands it over as a credential), runs
`secretspec run -P production -S <scope> --` a script that creates one podman
secret per variable, named `<stack>-<VAR>`, with `podman secret create --driver
shell`, the value on stdin. The shell driver stores each value as a 0600 file
under `/run/<stack>-secrets/data` (a 0700 tmpfs RuntimeDirectory owned by
`podman`), so nothing is at rest and a reboot clears it. Containers declare
`Secret=<stack>-<VAR>,type=env,target=<NAME>`; the sidecar gets only its auth
key. A readiness marker (`/run/<stack>-secrets/ready`) is written last and the
containers wait for it. No `.env` file, and no value in the Nix store, a unit
file or a process argument.

Every variable a stack consumes must be `required = true`: podman refuses an
empty secret, so an unset one fails `<stack>-secrets.service` by name rather
than reaching a container. Dropping bifrost's provider keys means removing the
provider from `config.json` and the scope together.

Where a value is visible: not in `podman inspect` or podman's `db.sql` (both
show only the secret name); not at rest. **Residual:** while a container runs,
podman's OCI runtime spec
(`~/.local/share/containers/storage/overlay-containers/<id>/userdata/config.json`)
holds its environment, secrets included, readable by `podman` and root. Quadlet
runs containers with `--rm`, so it disappears when the container stops. The
full table is in the ADR.

Re-running `<stack>-secrets.service` (a manual restart, or a deploy that changes
`secretspec.toml` or the unit) restarts the stack's pod so the containers pick up
the new values (the driver is read at container start); at boot it restarts
nothing. See
[ADR 0007](./docs/adr/0007-tailscale-sidecar-stacks-on-quadlet.md).

## Dev shell

The devshell lives in `modules/infra/devshell.nix` (the flake's
`devShells.default`); the legacy root `shell.nix` was removed. It does **not**
fetch secrets from BWS — API keys are expected in the environment already:

- **darwin (bergamot, miraclemax)**: `~/.zshenv` (chezmoi) reads the BWS token
  from the macOS keychain and refreshes `~/.cache/env/bws_env.sh` (8h cache),
  exporting `DEEPSEEK_API_KEY`, `ANTHROPIC_API_KEY`, `EXA_API_KEY`,
  `GEMINI_API_KEY`, `MINIMAX_API_KEY`, `ZED_GITHUB_PERSONAL_ACCESS_TOKEN`,
  `FLAKEHUB_TOKEN` (item `NIX_FLAKEHUB_CACHE_TOKEN`), and more. `nix develop`
  inherits these from the parent shell.
- **NixOS (lumquat)**: secrets reach systemd services via `secretspec` +
  `LoadCredential` (above). The devshell still never talks to BWS; the
  secrets interactive tools need there (`LINEAR_API_KEY` for `linear`, `VK_PI`
  for `pi`) are read from `/run/secrets/{linear-api-key,vk-pi}` by each tool's
  wrapper (`dev` scope, above), so `nix develop` needs nothing in its parent
  environment.

## Adding or rotating a secret

1. **Create/update the value in BWS** (Homelab project). Naming convention: env
   var lowercased, service prefix, underscores → dashes
   (e.g. `bifrost-tailscale-auth-key`). Values for accounts that only a human
   can create (Pushover, healthchecks.io) come from a runbook in
   [`docs/runbooks/`](./docs/runbooks/) — start with
   [`alerting-accounts.md`](./docs/runbooks/alerting-accounts.md).
2. **Declare it** in `secretspec.toml` under `[profiles.production]` (all real
   secrets live there; `default`/`development` are development-safe), and add it
   to the relevant `[scopes.<name>].secrets` list. A genuinely per-node secret
   gets a `<HOST>_...` name and its own `[scopes.host-<host>]` — the Tailscale
   auth key is the existing example.
3. **Consume it** in the module via `secretspec run` (container service) or the
   host populate script (file-backed consumer).
4. **Verify**: `just secrets-check` (requires `BWS_ACCESS_TOKEN`).
5. **Rotate the bootstrap token**: re-run `just bootstrap-bws <host>` and
   `systemctl restart host-secrets-populate` (then restart the consuming
   services).

## BWS item inventory (Homelab project)

| BWS item key | Used by |
|--------------|---------|
| `lumquat-tailscale-auth-key` | host `tailscale` on lumquat (`host-lumquat` scope) |
| `yuzu-tailscale-auth-key` | host `tailscale` on yuzu (`host-yuzu` scope) |
| `lumquat-luks-passphrase` | lumquat's LUKS passphrase, install-time only (`install-lumquat` scope) |
| `NIX_FLAKEHUB_CACHE_TOKEN` | `determinate-nixd` cache auth |
| `webui-secret-key` | openwebui session-signing key (`WEBUI_SECRET_KEY`) |
| `deepseek-api-key` | bifrost |
| `anthropic-api-key-pi` | bifrost |
| `minimax-api-key` | bifrost |
| `gemini-api-key` | bifrost |
| `subq-api-key` | bifrost (`SUBQ_API_KEY`; also the Decisions API when called directly) |
| `OpenWebUI TS Auth Key` | openwebui tailscale sidecar |
| `bifrost-tailscale-auth-key` | bifrost tailscale sidecar (the `ai` node) |
| `bifrost-admin-password` | bifrost dashboard / `/api` admin password (username `admin`, literal in `bifrost-config.json`); also the reliability gate (`dev` scope) |
| `linear-mcp-api-key` | `linear` CLI on lumquat (`dev` scope → `/run/secrets/linear-api-key`); also the Darwin `secrets.sh` cache (dotfiles). Name predates the MCP → CLI move. |
| `github-ssh-private-key` | git commit signing (`developer` scope → `/run/secrets/git-signing-key`). This is the `…4WNXv` key; `ashebanow-ssh-private-key` is a different one. Also GitHub access on the Macs. |
| `ashebanow-ssh-private-key`, `cattivi-unifi-ssh-private-key` | general SSH and UniFi keys, loaded into the agent on the Macs only (dotfiles, `load-ssh-keys`) |
| `unifi-snmp-user`, `unifi-snmp-password` | SNMPv3 credentials for UniFi devices (`unifi-snmp` scope) |
| `pushover-app-token` | Pushover application token for alert delivery (`alerting` scope) |
| `pushover-user-key` | Pushover user key of the phone receiving alerts (`alerting` scope) |
| `healthchecks-ping-url` | healthchecks.io watchdog ping URL (`alerting` scope) — a capability URL, so a secret |

> The `OpenWebUI TS Auth Key` / `anthropic-api-key-pi` names predate this
> migration; they are referenced as-is to avoid re-pointing the dev-shell and
> dotfiles UUIDs. `webui-secret-key` holds the value the old `LiteLLM Master
> Key` item held — copied to a litellm-free name for BOX-138. `FLAKEHUB_TOKEN`
> was re-pointed from the legacy `flakehub_bergamot_token` item to
> `NIX_FLAKEHUB_CACHE_TOKEN` (the token formerly lived in the operator's
> personal Bitwarden vault).
>
> **Orphaned by BOX-138** — safe to delete in the BWS console once this branch
> is deployed: `LiteLLM Master Key`, `litellm-tailscale-auth-key`,
> `litellm-db-password`.

### Manual steps that git cannot record

Two pieces of the tailnet setup live only in the Tailscale admin console, so
nothing in this repo will recreate them:

- **Key expiry is disabled per node** for the server-side nodes (`lumquat`, and
  the sidecar nodes `openwebui`, `ai`). The tailnet's
  `maxKeyDuration` is 180 days; without this, a sidecar silently drops off the
  tailnet twice a year and the service becomes unreachable with no local error.
  Check it whenever a new sidecar node joins.
- **`BIFROST_TS_AUTHKEY` is a reusable auth key**, so the bifrost sidecar
  re-authenticates cleanly whenever its container is recreated. If it is ever
  rotated to a single-use key, recreating the container will fail to join.
- **Retire the `litellm` tailnet node** (BOX-138): after the LiteLLM stack is
  gone from lumquat, delete the `litellm` node in the Tailscale admin console.
  Nothing recreates it.
