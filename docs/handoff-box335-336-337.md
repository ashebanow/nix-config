# Handoff: BOX-335, BOX-336, BOX-337 — three backlog tickets with WIP scaffolding

Written 2026-11-27 at the end of the session that landed BOX-311. Read this
before touching anything.

## Where things stand

**`feat/box-311-integration` is merged to `main` as `15e21fb` (PR #53).** The
observability stack is live on real hardware: calamansi is the observability
host, lumquat is an agent, both verified. Nothing about that work needs
revisiting.

**`main/` is now checked out to `main`** and current. This was not true for most
of the previous session — the directory named `main/` spent weeks on a feature
branch, which caused real confusion. Check `git branch --show-current` before
assuming.

### What was cleaned up

Deleted after verifying content was fully in `main`: `feat/box-311-integration`,
`feat/box-311-observability`, `feat/box-324-calamansi-install`,
`feat/box-338-box338-overview`, `feat/box-340-rex-linux-only`, plus the
`wt-box324`/`wt-box338`/`wt-box340` worktrees.

**Three worktrees remain, deliberately.** Each holds one `wip: salvage …`
commit that never landed:

| Worktree | Branch | Ticket | Size |
| --- | --- | --- | --- |
| `wt-box335` | `feat/box-335-box335-syslog` | BOX-335 | 584 lines / 4 files |
| `wt-box336` | `feat/box-336-box336-metrics-backup` | BOX-336 | 797 lines / 4 files |
| `wt-box337` | `feat/box-337-box337-log-archive` | BOX-337 | 76 lines / 1 file |

All three **evaluate cleanly** (`nix eval .#nixosConfigurations.calamansi.config.system.stateVersion`
returns `26.05`). That means structurally sound, not correct.

## What the scaffold actually is

Every WIP commit carries a message saying what produced it:

> *"An orchestration error left four implementer subprocesses running
> unsupervised; this is what the BOX-335 one had produced when it was stopped.
> Unverified and unreviewed: no contract-test extension, and nothing was ever
> evaluated or built."*

So: written by a subagent against a version of the repo that has since changed
materially. Since then `main` gained the `host` label, the `instance`
relabelling and `relabel_configs`, and the six In Review tickets were verified on
hardware. **Some of this scaffold may now be wrong rather than merely
incomplete.** A clean rebase will compile and tell you nothing about that.

Quality varies sharply:

- **BOX-335** — a real module: self-registering (`my.modules.nixos.observability-syslog`),
  capability-gated on `my.observabilitySyslog`, with the vlagent-vs-VictoriaLogs
  receiver decision written out. Worth reading and keeping.
- **BOX-336** — a real module with options (`observabilityBackupDay/Hour/Minute/StaleAfter`),
  a timer with `OnCalendar`, and `observability-backup.nix` at 416 lines.
- **BOX-337** — **one pattern file and nothing else.** By its own admission "a
  pattern file and no reader, no export job, no test." Treat as a reference for
  which patterns were considered, not as a starting point.

## The parallel-work constraint

**Do not run BOX-335 and BOX-336 as parallel *writers* in one checkout.** Both
add options to `lib/my-options-module.nix` at the **same line** — the hunks are
`@@ -472,6 +472,117 @@` and `@@ -472,6 +472,167 @@`, i.e. the same insertion point. That
is a guaranteed conflict. Options:

1. **One worktree per ticket, rebased onto current `main`** — the conflict then
   resolves at merge time, which is normal and fine. This is the recommended
   shape.
2. **Land them serially** — 335 then 336, rebasing the second on the first.
3. **Parallel readers, serial writers** — have subagents *review and plan* in
   parallel, then apply the edits one at a time.

BOX-337 touches only its own pattern file, so it is genuinely independent and
can run alongside either.

## Recommended shape

Use `subagent` with `access: "inspect"` for parallel **review** — each returns
a written assessment of whether its scaffold is worth keeping and what the
ticket still needs. Then apply the edits serially with `access: "write"` in
per-ticket worktrees.

Reason: the expensive part is deciding what to keep, and that is read-only. The
editing is small by comparison and conflicts under parallelism.

```sh
# per ticket, from main/
git worktree add ../wt-box335 -b feat/box-335-box335-syslog origin/main
cd ../wt-box335
git cherry-pick 8a6417f   # the WIP commit; resolve conflicts
```

## How to know you are done

Each ticket's own acceptance criteria, which are **host-verified** checkboxes —
the same shape that made BOX-326/327/329/330/331/334 un-closeable until
calamansi existed. Do not mark one Done from a passing build.

**BOX-335** — `linear issue view BOX-335`
- [ ] UDP 514 is closed to every other source
- [ ] On host: gateway and storage2 events searchable by device
- [ ] On host: a WAN failover event (real or replayed) raises the alert

**BOX-336** — `linear issue view BOX-336`
- [ ] On host: share mounts on access and unmounts when idle
- [ ] On host: a backup completes and a restore into a scratch VictoriaMetrics returns the data
- [ ] On host: a skipped backup raises the stale alert

**BOX-337** — `linear issue view BOX-337`
- [ ] Redaction is tested: a planted secret-shaped string does not appear in the exported file
- [ ] On host: a day-file is written for yesterday, and re-running is idempotent
- [ ] On host: a missed day raises the stale alert
- [ ] Runbook in `docs/` and followed once successfully

Every one needs the contract test extended —
`lib/tests/observability-contract.nix` currently has **zero** assertions
mentioning backup, archive or syslog. That is the gap the WIP commits left.

## Traps that cost real time last session

These are not hypothetical; each cost at least one debugging round.

1. **The Macs cannot build Linux** (BOX-343, deliberate). `nix build` of a NixOS
   host fails with `Required system: 'x86_64-linux'`. Evaluate on the Mac,
   build and run on a Linux host:
   ```sh
   ssh podman@calamansi 'cd ~/nix-config && nix eval --impure --json --file lib/tests/observability-contract.nix'
   ```
2. **The contract test `throw`s on failure**, so a non-zero exit *is* the gate.
   It cannot run on the Mac at all — it tries to build `alertmanager.yml`. Run it
   on calamansi or lumquat.
3. **`ssh host true` is not a credential probe.** An existing ControlMaster makes
   it succeed without authenticating. Pin `ControlMaster=no` with a socket path
   that does not exist.
4. **`nix eval --raw` fails on booleans** with "cannot coerce a Boolean to a
   string: true" — which is reporting the *correct value*. Use `--json`.
5. **`instance` is not the machine.** It names the monitored subject (`calamansi`,
   `lumquat`, `10.40.0.59` for storage2). The collector is `host`. Both are set
   deliberately — see `lib/observability.nix`'s `rewriteInstanceTo`.
6. **`DynamicUser` breaks `secretspec`** — it resolves its own uid, needs
   `libnss_systemd.so.2`, fails, and misreports it as "No secretspec.toml found".
   Any new unit that runs `secretspec` needs a static system user. See
   `modules/features/observability-host.nix` and `storage2.nix`.
7. **systemd does not run shell syntax in `ExecStart`/`ExecStartPre`.** A string
   starting with `umask`, or containing `&& exec`, fails in confusing ways
   (`203/EXEC`, or exit 0 then a restart loop). Use `writeShellScript`.
8. **The Macs' `just` is fine but the box's is not** — a bare NixOS install has no
   `just`, no `~/.justfile`, no checkout. Installs now go through
   nixos-anywhere: docs/runbooks/install-or-reinstall-a-server.md.

## Repo conventions worth knowing

- Dendritic: a feature module self-registers via `my.modules.nixos.<name>` and
  guards its config with `lib.mkIf config.my.<flag>`. Capability flags live in
  `lib/my-options-module.nix`.
- New observability sources go through `my.observability.scrapeTargets`,
  `.rules`, `.dashboards` — the machinery picks them up. Do not wire a unit by
  hand.
- Secrets: declare in `secretspec.toml`, add to the host's scope, resolve at boot
  via `host-secrets-populate`. Never in the store.
- Commits: Conventional Commits. `fix:`/`feat:` cut releases in some repos —
  this one uses release-please, so prefer `refactor:`/`test:`/`docs:` when the
  change is not user-visible.

## Hosts and access

| Host | Role | Access |
| --- | --- | --- |
| lumquat | AI serving + observability agent | `ssh podman@lumquat`, tailnet |
| calamansi | observability host | `ssh podman@calamansi` (100.65.42.34), or `calamansi.fluffy-walleye.ts.net` for Grafana |
| calamansi-rex | Rex tsnet node | `calamansi-rex.fluffy-walleye.ts.net` |

Both hosts have `~/nix-config` on `main`. Deploy with
`sudo nixos-rebuild switch --flake .#<host>` from there.

BWS (`BWS_ACCESS_TOKEN` is in the environment of an interactive shell) holds the
secrets. `calamansi-podman-user-password` and the tailscale keys are there if
needed; note the `*-rex-*` keys are **reusable**, not one-time (docs/rex.md was
corrected on this point).

## Ticket states as of this writing

Done: BOX-315, 319, 320, 322, 328, 338, 339, 326, 327, 329, 330, 331, 334, 343.
Won't Fix: BOX-341, BOX-342.

Backlog with WIP scaffolding: **BOX-335, BOX-336, BOX-337** (this handoff).

Other open work, no scaffolding: BOX-324 (install/deploy — done in practice,
boxes unticked), BOX-325 (cockpit rename), both Backlog; BOX-340 (Rex
Linux-only), Todo.

BOX-311 itself stays **Backlog** as the epic until its children close.

Re-check with `linear issue view BOX-<n>` rather than trusting this list; it was
accurate when written and Linear is the source of truth.
