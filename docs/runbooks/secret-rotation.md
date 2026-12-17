# Runbook: rotating a secret in Bitwarden Secrets Manager

Changing a value in BWS changes nothing on a host by itself. Every consumer reads
a **copy** made when something last fetched from BWS, and a `nixos-rebuild
switch` does not refetch unless the config changed. So a rotation is two steps:
update BWS, then refresh the copy on each host that uses the secret.

The trap this runbook exists for: on 2026-12-02 the FlakeHub token expired, was
replaced in BWS, and `determinate-nixd login` with the new value worked. But
`switch` on lumquat still exited 4 with `warning: the following units failed:
flakehub-nixd-auth.service` (`The provided token has expired`). The unit does
not use the interactive login. It logs in again from `/run/secrets/flakehub-token`
every time it starts, and that file still held the old token.

## Where each secret's copy lives

| Secret | Copy | Refreshed by | Refreshed automatically |
| --- | --- | --- | --- |
| `FLAKEHUB_TOKEN` | `/run/secrets/flakehub-token` | `host-secrets-populate.service` | at boot, or a switch that changes `secretspec.toml` |
| `<HOST>_TAILSCALE_AUTH_KEY` | `/run/secrets/tailscale-auth-key` | same | same |
| `REX_<HOST>_TS_AUTHKEY` | `/run/secrets/rex-tailscale-auth-key` | same | same |
| `dev` scope (`LINEAR_API_KEY`, `VK_PI`, `VK_GATE`, `BIFROST_ADMIN_PASSWORD`, `CACHIX_AUTH_TOKEN`) | `/run/secrets/<name>` | same | same |
| a stack's container secrets (memory, bifrost, openwebui) | podman secrets on tmpfs | `<stack>-secrets.service` | at boot, or a switch that changes the stack's scope or unit (docs/adr/0007) |

`host-secrets-populate.service` is a oneshot with `RemainAfterExit`: once it has
run it stays "active", so a switch leaves it alone. Its only restart trigger is
`secretspec.toml` itself (`modules/features/secrets.nix`).

`FLAKEHUB_TOKEN` and `CACHIX_AUTH_TOKEN` are in every host scope
(`secretspec.toml`), so rotating one means refreshing **every host**: lumquat,
calamansi and yuzu.

## Rotate a host or dev secret

On each host that has the secret:

```sh
sudo systemctl restart host-secrets-populate.service
journalctl -u host-secrets-populate.service -n 20 --no-pager -o cat
```

**Check:** the journal shows `wrote /run/secrets/<name>` for the file, with
the time you ran it.

Then restart whatever reads the file. Most consumers read it only at start:

| File | Restart |
| --- | --- |
| `flakehub-token` | `sudo systemctl restart flakehub-nixd-auth.service` |
| `tailscale-auth-key`, `rex-tailscale-auth-key` | nothing: an auth key is only used to enrol a node, so a new one matters at the next enrolment |
| `dev` files | nothing: the wrappers (`linear`, `pi`, `just reliability-gate`) read them on every run |

For FlakeHub:

```sh
sudo systemctl restart flakehub-nixd-auth.service
journalctl -u flakehub-nixd-auth.service -n 5 --no-pager -o cat
```

**Check:** `Logged in: true` and `Finished Authenticate determinate-nixd to
FlakeHub`. The next `switch` then finishes with no failed units.

Do not use `determinate-nixd login` as the fix. It only changes the interactive
login, and the unit replaces it with the stale file on its next start, including
its hourly retry.

## Rotate a container stack secret

```sh
sudo systemctl restart <stack>-secrets.service   # memory, bifrost or openwebui
```

This re-creates the stack's podman secrets and bounces the pod, so the
containers start with the new value (docs/adr/0007, "Restart on change"). The
stack is briefly down: `QuadletStackUnreachable` does not fire for a bounce
shorter than about 2 minutes (docs/runbooks/quadlet-stacks.md).

**Check:** `systemctl --user -M podman@ status <stack>-app` is active with a
fresh start time, and `quadlet_stack_probe_success{stack="<stack>"}` is 1
within a couple of minutes.

## Rotating the BWS access token itself

The machine token every unit uses to reach BWS is not itself in BWS: it is
`/var/lib/secrets/bws-access-token`, delivered by `LoadCredential`, so the steps
above cannot rotate it. Install the new token as in `SECRET_SYNC.md` ("Bootstrap
on a new machine"), then restart `host-secrets-populate` and the
`<stack>-secrets` units as above.
