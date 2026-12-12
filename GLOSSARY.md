# nix-config

The NixOS and nix-darwin configuration for ashebanow's servers and desktops, and the services they run.

## CI

**Control plane**:
The service that receives CI triggers, queues jobs and hands them to runners. For our CI this is Forgejo on calamansi, not GitHub.
_Avoid_: CI server, orchestrator

**Local runner**:
A runner slot on our own hardware (calamansi, later lumquat), under hard resource limits. Jobs always go to a local runner first.
_Avoid_: self-hosted runner (that means GitHub's runner product), home runner

**Overflow**:
Sending a job to rented capacity *because every local runner is busy*. It is about load, not outages.
_Avoid_: failover, fallback, burst

**Big-iron job**:
A job that explicitly asks for more than a local runner slot provides (8, 16 or 32 vCPU), so it always runs on rented capacity.
_Avoid_: large runner job, heavy job

**Runner slot**:
The unit of local CI capacity: one concurrent job with a fixed CPU, memory and scratch-disk budget.
_Avoid_: executor, worker

**CI user**:
The dedicated, unprivileged account that every local job runs as. A job can do anything the CI user can and nothing more; it shares nothing with the operator account that runs the host's services.
_Avoid_: runner user, podman user (that is the operator account)

**Job image**:
The container image a CI job runs in, built from nix-config with only what that kind of job needs.
_Avoid_: NixOS container (that means a systemd-nspawn container), runner image

**GitHub bridge**:
The service that keeps Forgejo in step with GitHub: it syncs the mirrors, starts PR runs and reports results back to GitHub as commit statuses. Nothing on GitHub calls into it; it only reaches out.
_Avoid_: poller (that is how it works, not what it is), webhook relay, sync service

**PR run**:
A CI run started for one head commit of a same-repo pull request, testing what the PR would produce if merged. A new head commit means a new PR run.
_Avoid_: PR build, pull_request run (Forgejo never sees GitHub's PR events)

**On-demand run**:
A CI run a person starts by hand for a branch's current commit on GitHub, rather than one started by a push, a schedule or the GitHub bridge. On a branch with an open PR, it is a PR run.
_Avoid_: manual build, re-run (that means repeating a specific run)

**Nix cache**:
Our own store of Nix build outputs that jobs fetch from before building, so a result one run built is not built again. Only trusted runs on our own hardware may add to it; every other run only reads.
_Avoid_: binary cache (that also means cache.nixos.org), Cachix (that is the public cache, a separate thing, which only GitHub-hosted jobs push to), substituter (that is the client setting)

**Build cache**:
Reusable layers from earlier container image builds, kept so a later build of the same image can skip the steps that did not change. Only trusted runs on our own hardware may add to it; every other run only reads.
_Avoid_: layer cache (ambiguous between one runner slot's local layers and the shared copy), registry cache

**Job secret**:
A credential a CI job reads at run time, declared per repo and delivered by Forgejo. It only ever reaches local runners, and only default-branch runs use it.
_Avoid_: CI secret, runner credential (that is a runner's own registration)

**Snapshot run**:
A CI run of a commit made from a developer's local work (uncommitted changes and unpushed commits), run in the project's scratch repo and never reported to GitHub.
_Avoid_: pre-commit run (that means a git hook), local run (confusable with Local runner), WIP build

**Scratch repo**:
A project's private Forgejo repo that holds only the throwaway branches snapshot runs are started from. It is not a mirror, and the GitHub bridge never sees it.
_Avoid_: fork, sandbox repo

**Hosted job**:
A job that runs on GitHub's own runners by design (macOS, fork PRs, Dependabot), so the control plane never sees it. Every job runs in exactly one place: a job is either a hosted job or a Forgejo job, never both.
_Avoid_: GitHub job, cloud job (rented capacity means Overflow)

**Canary run**:
A scheduled CI run that tests a repo against freshly updated inputs without committing them, to find upstream breakage before an update lands. It is never a required check and never adds to the Nix cache.
_Avoid_: nightly build, scheduled run (that also covers runs against the pinned inputs)

## Hosts

**Public cache**:
cattivi-public, a Cachix cache holding the packages this repo compiles from source through its own overlays (immurok, linear-cli, ncro: the list in `modules/infra/cache-packages.nix`), so no host compiles them. CI builds and pushes them on every push to main (`.github/workflows/cache.yml`); `just cache-push` is the manual fallback. Every host substitutes from it. Unrelated to CI's Nix cache.
_Avoid_: Nix cache (that is CI's own store), binary cache, Cachix (the product, not this cache)