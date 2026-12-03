# Tailscale-sidecar stacks: container and reachability alerts (BOX-365)

memory, bifrost and openwebui each run as a quadlet pod on lumquat
(docs/adr/0007): `<stack>-infra` (podman's, holds the netns), `<stack>-ts`
(tailscaled + `tailscale serve`) and `<stack>-app`. Their units are in the
`podman` user's systemd manager, which node_exporter cannot see, so
`SystemdUnitFailed` never fires for them. These four alerts replace it.

All four are generated per stack by `lib/tailscale-sidecar-stack.nix` and carry
a `stack` label. The rules are gathered by calamansi at build time, so a change
means deploying lumquat *and* calamansi (lumquat first, or the probe series do
not exist yet and `QuadletStackProbeStale` fires).

| Alert | Severity | Source | Fires after |
| --- | --- | --- | --- |
| QuadletStackUnreachable | critical | probe of `https://<ts-host>.fluffy-walleye.ts.net/health` | 2 failed minutes |
| QuadletStackProbeStale | warning | probe's last-run timestamp | no result for 5 min, held 10 min |
| QuadletStackContainerNotRunning | warning | `podman_container_state != 2` | 5 min |
| QuadletStackContainerMissing | warning | `absent(podman_container_state{name=…})` | 5 min |

Stack URLs and what a healthy answer is: memory → `memory.…/health`, 401 (the
MCP server's "missing bearer token"); bifrost → `ai.…/health`, 200; openwebui →
`openwebui.…/health`, 200. Each is a status only the app produces: serve answers
502 when its backend is unreachable.

Unit commands below run on lumquat as `podman` (or with `-M podman@` as root):

```sh
systemctl --user status <stack>-pod <stack>-ts <stack>-app
journalctl --user -u <stack>-ts -u <stack>-app --since -1h
podman ps -a --pod --filter pod=<stack>
```

## QuadletStackUnreachable

The stack's tailnet URL did not answer its expected status for two consecutive
probes. This is the 2026-11-30 failure class: everything can look up and the
URL still returns 502. The alert text includes the last HTTP status (0 = no
response at all, 502 = serve could not reach the app).

1. Is it the *probing* host? The probe runs on lumquat through lumquat's own
   tailscaled. If every stack fires at once, check `tailscale status` on
   lumquat before the stacks.
2. Reproduce: `curl -sv https://<ts-host>.fluffy-walleye.ts.net/health`.
3. Status 0: the sidecar is off the tailnet. `podman logs <stack>-ts`,
   `podman exec <stack>-ts tailscale status`.
4. Status 502: serve is up, the app is not reachable from it.
   `podman exec <stack>-ts tailscale serve status` should proxy to
   `localhost:<port>`; `podman exec <stack>-ts wget -qO- localhost:<port>/health`
   tells whether the app answers inside the pod's netns. If the app is not in
   the pod's netns (`podman inspect <stack>-app --format '{{.NetworkSettings}}'`),
   restart the pod: `systemctl --user restart <stack>-pod`.
5. Probe history: `quadlet_stack_probe_http_status{stack="<stack>"}` and
   `quadlet_stack_probe_duration_seconds` in Grafana Explore.

## QuadletStackProbeStale

The probe has not published a result for over 5 minutes (or never has), so
`QuadletStackUnreachable` cannot fire for that stack.

```sh
systemctl status textfile-check-quadlet-stack-probe-<stack>.timer
systemctl status textfile-check-quadlet-stack-probe-<stack>.service
journalctl -u textfile-check-quadlet-stack-probe-<stack> --since -1h
cat /var/lib/node_exporter/textfile/quadlet-stack-probe-<stack>.prom
```

A probe that *fails* still writes its file; a stale one means the timer stopped,
the unit cannot write the textfile directory, or node_exporter is not reading
it (then `HostDown`/`HostNotReporting` usually fire too). Right after a deploy
that adds a stack, it fires if calamansi was deployed before lumquat.

## QuadletStackContainerNotRunning

A container exists but is not running (exited, stopped, stuck in created) for
5 minutes. The units are `Restart=always` with no start limit, so this usually
means a start keeps failing: missing secrets (`<stack>-secrets.service`, a
*system* unit), a missing network (bifrost waits for `llm-internal`), or the
app crashing (check `ContainerCrashLooping` too). For `<stack>-infra`, the
whole pod is down: `systemctl --user status <stack>-pod`.

## QuadletStackContainerMissing

The podman exporter reports no such container for 5 minutes: the units never
started, or something removed the container. It is silenced while the podman
exporter itself is down (`up{job="podman"} == 0`). Start with
`systemctl --user status <stack>-pod <stack>-ts <stack>-app` and
`systemctl status <stack>-secrets` (the containers wait for its readiness
marker, and `<stack>-secrets` starts them once it exists).
