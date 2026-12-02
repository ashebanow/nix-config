# Secrets Workflow (BWS + SecretSpec)

## Adding a Secret: Complete Flow

### Scenario: Add a Tailscale auth key for a new service

1. **Create the value in BWS** (user does outside of Nix):
   - BW web console → Secrets Manager → Homelab → create item
   - Name it with the convention: env var lowercased, service prefix, dashes
     (e.g. `my-service-tailscale-auth-key`)

2. **Declare it** in `secretspec.toml` under `[profiles.production]` (all real
   secrets live there; `default`/`development` are development-safe):

   ```toml
   [profiles.production]
   MY_SERVICE_TS_AUTHKEY = { description = "Tailscale auth key for my-service", required = true, ref = { item = "my-service-tailscale-auth-key" } }

   [scopes.my-service]
   secrets = ["MY_SERVICE_TS_AUTHKEY"]
   ```

3. **Consume it** in the module. For a container stack, call `mkStack`
   (`lib/tailscale-sidecar-stack.nix`) with `secretVars`, `tsAuthKeyVar` and
   `app.secrets`; its `<stack>-secrets.service` runs `secretspec run -P
   production -S my-service --` a script that creates podman secrets (shell
   driver on tmpfs) and the containers receive them as `Secret=...,type=env`.
   Never pass a secret as `Environment=` (it would appear in `podman inspect`).

4. **Verify**:

   ```bash
   # Agents must pass a reason (secretspec `require_reason` policy, BOX-184);
   # humans can omit it. Just binds the argument positionally.
   just secrets-check "BOX-<n>: verify <secret> resolves"
   ```

## Resolving a scope manually (operator)

```bash
SECRETSPEC_PROVIDER=bws secretspec run -f secretspec.toml -P production -S host-lumquat -- env
```

## Bootstrap

The BWS access token is provisioned once, out-of-band:

```bash
just bootstrap-bws lumquat   # writes /var/lib/secrets/bws-access-token (0600)
```
