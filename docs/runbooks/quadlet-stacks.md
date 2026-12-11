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
| QuadletStackUplinkLost | warning | `quadlet_stack_uplink` from inside the pod netns | 2 minutes |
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
3. Status 0: **check the pod's netns before touching the sidecar.** If
   `QuadletStackUplinkLost` is also firing, or `ip addr` inside the pod shows
   only `lo` and `tailscale0`, skip to that section — the namespace has no
   uplink, and restarting the sidecar cannot fix it. Otherwise the sidecar is
   off the tailnet: `podman logs <stack>-ts`,
   `podman exec <stack>-ts tailscale status`.
4. Status 502: serve is up, the app is not reachable from it.
   `podman exec <stack>-ts tailscale serve status` should proxy to
   `localhost:<port>`; `podman exec <stack>-ts wget -qO- localhost:<port>/health`
   tells whether the app answers inside the pod's netns. If the app is not in
   the pod's netns (`podman inspect <stack>-app --format '{{.NetworkSettings}}'`),
   restart the pod: `systemctl --user restart <stack>-pod`.
5. Probe history: `quadlet_stack_probe_http_status{stack="<stack>"}` and
   `quadlet_stack_probe_duration_seconds` in Grafana Explore.

## QuadletStackUplinkLost

The pod's network namespace has lost its route off the machine: it contains
no interface other than `lo` and `tailscale0`. Nothing inside the pod can
reach the network, so its tailscaled pauses itself (`all links down`) and the
stack's URL stops answering — the probe reports status 0, and
`QuadletStackUnreachable` pages alongside this alert.

This is the 2026-12-11 memory outage (BOX-439). The host's `eno1` flapped, the
pod's copied interface was torn down, and because the *infra* container kept
running, podman never re-created it. It was invisible to every other alert:
`memory-pod`, `memory-ts` and `memory-app` were all `active (running)` for the
entire outage.

**Restarting `<stack>-ts` does not fix this.** The namespace belongs to the
pod, not to any container in it, so a sidecar restart inherits the same empty
netns — and makes things worse by leaving tailscaled in `NoState`, unable to
resolve DNS. Only a pod restart recreates the namespace:

```sh
systemctl --user -M podman@ restart <stack>-pod
```

That drops `<stack>-app` for a few seconds. A `pasta` pod (memory, openwebui)
regains its host-interface copy; a `bridge` pod (bifrost) regains its veth.

1. Confirm the emptiness: `podman exec <stack>-ts ip -o addr` shows only `lo`
   and `tailscale0`. (The sidecar shares the pod's netns, and it is the only
   container in these stacks that carries `ip`.)
2. Restart the pod as above, then re-check that `ip -o addr` lists the uplink
   again, and that `tailscale netcheck` reports `UDP: true` and a nearest DERP.
3. Run the stack's own health check to prove the app end to end:
   `systemctl start <stack>-health-check` where one exists, otherwise just
   `curl -s -o /dev/null -w '%{http_code}\n' https://<ts-host>.flu…/health`.

If this repeats, note the host's link history (`journalctl -k | grep -i eno1`)
next to the time it fired — the check reports *when* the netns emptied, which
is what ties it to a flap.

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
