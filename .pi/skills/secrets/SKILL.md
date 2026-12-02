---
name: secrets
description: |
  Add, remove, or modify secrets in the BWS + SecretSpec setup. Use when:
  (1) Adding a new secret for a service or tool, (2) Removing a deprecated
  secret, (3) Wiring a secret into a configuration, (4) Understanding how
  secrets flow into the system.
---

# Secrets Management

## Architecture Overview

Secrets live in **Bitwarden Secrets Manager (BWS)** — project **Homelab** — and
are declared in the repo-root [`secretspec.toml`](../../../secretspec.toml).
There is no encrypted file in git and no sops-nix. Nothing in the Nix store or
git holds a secret value.

1. **Values**: BWS items (e.g. `bifrost-tailscale-auth-key`).
2. **Declarations**: `secretspec.toml` — `[profiles.production]` declares every
   real secret (`description`, `ref = { item = "<bws item key>" }`);
   `[profiles.default]`/`development` are development-safe and carry only an
   inert marker; `[scopes.*]` partitions secrets for least-privilege consumers.
3. **Bootstrap**: a single out-of-band BWS access token at
   `/var/lib/secrets/bws-access-token` (root-only, 0600), delivered to services
   via `LoadCredential` + the `systemd-credential://` provider.
4. **Consumption**: services run `secretspec run -P production -S <scope> -- …`.
   Per-node secrets (a Tailscale auth key is issued per node) get a
   `<HOST>_...` name and their own `host-<host>` scope.

See `SECRET_SYNC.md` for the full architecture and BWS item inventory.

## Scopes

Each consumer resolves only its own scope:

| Scope | Consumer |
|-------|----------|
| `host-<host>` | `host-secrets-populate.service` (tailscale node key + flakehub) |
| `bifrost` | `bifrost-secrets.service` (feeds the `bifrost` quadlet pod) |
| `openwebui` | `openwebui-secrets.service` (feeds the `openwebui` quadlet pod) |
| `memory` | `memory-secrets.service` (feeds the `memory` quadlet pod), `memory-health-check.service` |
| `alerting` | Alertmanager on the observability host (BOX-329) — human-only setup, see [`docs/runbooks/alerting-accounts.md`](../../../docs/runbooks/alerting-accounts.md) |

## Step-by-Step: Adding a New Secret

### 1. Create the value in BWS

In the BW web console → **Secrets Manager → Homelab**, create an item. Naming
convention: env var lowercased, service prefix, underscores → dashes
(e.g. `my-service-api-key`).

### 2. Declare it in `secretspec.toml`

Add to `[profiles.production]` (all real secrets live there):

```toml
MY_SERVICE_API_KEY = { description = "My service API key", required = true, ref = { item = "my-service-api-key" } }
```

For a value that differs per node, give it a `<HOST>_...` name and add it to a
per-node scope. The Tailscale auth key is the existing example:

```toml
[profiles.production]
LUMQUAT_TAILSCALE_AUTH_KEY = { description = "Tailscale auth key for the lumquat node", required = true, ref = { item = "lumquat-tailscale-auth-key" } }

[scopes.host-lumquat]
secrets = ["LUMQUAT_TAILSCALE_AUTH_KEY", "FLAKEHUB_TOKEN", "CACHIX_AUTH_TOKEN"]
```

Add it to the relevant scope allowlist:

```toml
[scopes.my-service]
secrets = ["MY_SERVICE_API_KEY"]
```

### 3. Consume it

For a container stack, use `mkStack` (`lib/tailscale-sidecar-stack.nix`, ADR 0007):
list the scope's variables in `secretVars`, the sidecar's key in `tsAuthKeyVar`
and the app's in `app.secrets` (rename one inside the container with
`app.secretTargets`). `<stack>-secrets.service` creates a podman secret per
variable (shell driver, tmpfs) and the containers get `Secret=...,type=env`. Do
not hand-roll an `EnvironmentFile` or `Environment=NAME` for a secret: that puts
the value in `podman inspect`. Every variable a stack consumes must be
`required = true` in secretspec.toml: podman refuses empty secrets, and the
contract test enforces it.

For a file-backed root consumer (tailscale / determinate-nixd), add it to the
host's `host-<host>` scope and write it in `scripts/populate-host-secrets.sh`.

### 4. Verify

```bash
# Agents must pass a reason (secretspec `require_reason` policy, BOX-184);
# humans can omit it. Just binds the argument positionally. Checks the
# `production` profile, which holds every real secret including node keys.
just secrets-check "BOX-<n>: verify new declaration"
```

## Step-by-Step: Removing a Secret

1. Remove its declaration from `secretspec.toml` (`[profiles.default]`, any
   `[profiles.<host>]`, and any `[scopes.*]`).
2. Remove its consumption from the module / populate script.
3. Delete the value from BWS (only after the config no longer references it).
4. `just secrets-check "BOX-<n>: confirm removal"` to confirm nothing is
   missing (agents must pass a reason; humans can omit it).

## Bootstrap Token (out-of-band)

The BWS access token is the one secret that cannot come from BWS. Provision it
once per host:

```bash
just bootstrap-bws lumquat
```

It is written to `/var/lib/secrets/bws-access-token` (0600, root). Rotate it by
re-running the recipe, then `systemctl restart host-secrets-populate` (and the
consuming services).

## Important Notes

- Never output actual secret values.
- Never commit a secret value to git or the Nix store.
- `secretspec run` injects values into the child process env only; prefer it over
  `.env` files. Containers get them as podman secrets (shell driver, tmpfs), never
  as `Environment=`, which would show in `podman inspect`.
- Use `required = true` in the manifest; missing values fail loudly at resolve time.

## See Also

- [secrets-audit](/skill:secrets-audit) — Secrets auditing
- `SECRET_SYNC.md` — full architecture + BWS inventory
