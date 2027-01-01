# Self-hosted CI engines and the Forgejo growth path

> Status: current. Background for `docs/adr/0009-forgejo-is-the-ci-control-plane.md`; the BOX-409 map is still open.

Research date: 2026-12-10 (every "checked" date below is this day unless noted). Ticket: BOX-424,
child of the wayfinder map BOX-409. Context: NixOS hosts calamansi and lumquat (nixpkgs
`nixos-unstable`), hard CI resource limits, GitHub as source of truth for now, Forgejo-as-primary
with a GitHub push mirror must stay possible, macOS later and hosted-only, `just ci` on demand.

Versions seen: Forgejo server 17.0.3 (2026-12-10), forgejo-runner 13.3.0 (2026-12-01), Gitea runner
(`gitea/runner`, formerly `act_runner`) 6.2.0 (2026-12-05), GitHub `actions/runner` 2.339.0
(2026-12-10; nixpkgs has 2.338.2), Woodpecker 3.21.0 (2026-11-25), nektos/act 0.2.99 (2026-11-28).
nixpkgs unstable ships forgejo 17.0.2, forgejo-runner 13.3.0, gitea-actions-runner 6.2.0,
woodpecker-server 3.21.0, github-runner 2.338.2 (nixos MCP, checked 2026-12-10).

## Headline verdict

* **No engine posts status checks back to GitHub on its own except two.** The GitHub self-hosted
  runner (native) and Woodpecker (GitHub forge driver calls the commit status API) do. Forgejo/Gitea
  Actions only report inside their own forge; a GitHub-mirrored setup needs a bridge step that
  calls the GitHub commit-status API.
* **The Forgejo growth path is real for workflows but lossy for contributors.** Workflow files
  can stay in `.github/workflows` (Forgejo reads it as a fallback), but Forgejo-actions is "not
  designed to be compatible" with GitHub Actions, and a push mirror carries only refs: GitHub PRs
  from outside contributors never exist on Forgejo.
* **Container isolation is the default everywhere, VM isolation is nowhere built in.** Podman works
  on the Forgejo path through its docker-compatible socket (a NixOS runtime flag exists). No engine
  here gives KVM to jobs out of the box.
* **Surprise:** the Gitea `act_runner` was renamed `gitea/runner` (binary `gitea-runner`), and the
  Forgejo runner has its own `forgejo-runner exec` for local runs. The NixOS `forgejo-runner`
  module is separate from the old `gitea-actions-runner` module.

## Candidates

1. Forgejo Actions (`forgejo-runner`)
2. Gitea Actions (`gitea/runner`, formerly `act_runner`)
3. GitHub self-hosted runner, ephemeral (`services.github-runners`)
4. Woodpecker CI
5. Others: `nektos/act` (local only); Nix-native CI (Hydra, buildbot-nix, Hercules CI) not
   evaluated, they do not run GitHub Actions YAML.

Each section answers the ticket's eight numbered points.

---

## 1. Forgejo Actions (`forgejo-runner` 13.3.0)

### 1.1 Workflow compatibility
* Forgejo states it "is **not designed to be compatible**" with GitHub Actions; the stated aim is
  familiarity, and "most workflows" need only minor edits. Source: Forgejo docs, GitHub Actions
  comparison page <https://forgejo.org/docs/latest/user/actions/github-actions/> (checked 2026-12-10).
* Known differences listed there: default runner image is Debian bookworm with only Node.js (not the
  big Ubuntu image); some `github` context keys are missing; `permissions` and `continue-on-error`
  on a job are ignored; OIDC uses `enable-openid-connect` instead of `permissions: id-token`. The
  page says its list may be incomplete.
* Workflow directory: Forgejo scans `.forgejo/workflows`, then `.gitea/workflows`, then
  `.github/workflows` and uses **the first directory that exists**
  (`modules/actions/workflows.go`, `ListWorkflows`, Forgejo source, checked 2026-12-10). So a repo
  can keep `.github/workflows` for GitHub and add `.forgejo/workflows` for Forgejo without the two
  colliding; if `.forgejo/workflows` exists, `.github/workflows` is ignored by Forgejo.
* Marketplace actions: a relative `uses: actions/checkout@v7` resolves against
  `DEFAULT_ACTIONS_URL`, default `https://data.forgejo.org`, a curated mirror of actions "known to
  work with Forgejo Actions" under free licenses. Anything else needs a fully qualified URL
  (`uses: https://github.com/org/action@sha`) or an admin who sets `DEFAULT_ACTIONS_URL` elsewhere.
  Source: <https://forgejo.org/docs/latest/user/actions/reference/> and
  <https://forgejo.org/docs/latest/admin/actions/> (checked 2026-12-10). Existing workflows with
  bare `uses: foo/bar@v1` for non-mirrored actions therefore break unless rewritten.
* `services:` (with `image`, `env`, `options` incl. `--health-cmd`, `entrypoint`, `volumes`),
  `container:`, `strategy.matrix`, `concurrency`, reusable workflows (`workflow_call`, same-forge
  only; a workflow file hosted on another Forgejo or GitHub instance is not supported), and
  `workflow_dispatch` are all in the reference (checked 2026-12-10).
* Workflow-schema validation became strict in runner 8.0.0 (a typo like `ruins-on` now fails the
  run). Runner release notes <https://code.forgejo.org/forgejo/runner/src/branch/main/RELEASE-NOTES.md>.
* `container.options` from a workflow is limited to an allow list: `--volume` (restricted),
  `--tmpfs`, `--hostname`, `--memory` (runner >= 11.2.0). Docs reference page.
* Artifacts: stock `actions/upload-artifact`/`download-artifact` v4+ is built for GitHub's backend;
  Forgejo ships its own forks (`code.forgejo.org/forgejo/upload-artifact`, tags v3-node20, v4, v5)
  and the stock v4 action was reported failing with "GHES not supported" (secondary: runner issue
  #144 and a downstream project downgrading to v3, not re-verified on 17.x). Treat artifacts as
  "works with the Forgejo forks, not unchanged".
* Caching: `actions/cache` works against the runner's built-in cache server. The admin docs say
  the cache "is stored by the runner itself and never sent to Forgejo". Caches have been repository
  scoped since runner 6.3.0. The reference warns that cache poisoning from PR code is possible.

### 1.2 Status checks on GitHub PRs
* Not native. Forgejo's push mirror transfers refs (`git push --mirror` unless branch filters are
  set), nothing else, and does not report CI back
  (<https://forgejo.org/docs/latest/user/repo-mirror/>, checked 2026-12-10). Forgejo Actions only
  runs for events on the Forgejo instance; it never sees a GitHub PR.
* Bridges: (a) a workflow step that POSTs
  `/repos/{owner}/{repo}/statuses/{sha}` on GitHub (`state`, `context`, `target_url`; 1000 statuses
  per sha+context; GitHub docs <https://docs.github.com/en/rest/commits/statuses>); this only
  covers pushes mirrored to GitHub, and a PR from a fork never reaches Forgejo; (b) keep GitHub
  as trigger and run a thin GitHub workflow that dispatches to Forgejo and waits (not researched,
  would need design).
* Pull mirrors (GitHub to Forgejo) exist but can only be created for repositories that do not yet
  exist on the instance and sync periodically, with no PR import. Same doc.

### 1.3 Growth path
* Best of the candidates for "move to Forgejo as primary, GitHub as push mirror" because the
  engine is the forge. Workflows already live in `.github/workflows` fallback; no rewrite is needed
  for the files that already run, but the compatibility gaps in 1.1 apply.
* Push mirror to GitHub needs a fine-grained PAT with Contents (and Workflows if the repo has
  `.github/workflows`), and **force-pushes** (docs). SSH auth cannot mirror LFS objects.
* Loss: PRs and issues on GitHub are not mirrored. Outside contributors would have to use Forgejo
  (or federation, not researched).

### 1.4 Job isolation
* Backends by label: `docker` (also Podman via its docker API socket; the admin docs say "Docker,
  Podman, or LXC"), `lxc`, `host`. Source: security doc
  <https://forgejo.org/docs/latest/admin/actions/security/>, checked 2026-12-10.
* Defaults chosen "to minimize security risks": `container.privileged: false`, docker socket not
  mounted into jobs (default since runner 5.0.0), `valid_volumes: []`. Resource limits: only
  through `container.options` (`--memory`, `--cpus`) combined with `runner.capacity`; "no
  mechanisms available to limit disk or network I/O", and no limit on service container count.
  LXC has no resource limits at all. `host` runs as the runner's user with no isolation.
* **Ephemeral runners:** supported by Forgejo (`--ephemeral` at registration; the runner must use
  `forgejo-runner one-job`, since 6.1.0). The NixOS module says ephemeral mode "is not yet
  supported by this module".
* Fork PRs: a first-time contributor's PR needs review and approval; after that workflows run
  automatically, including workflow changes from the fork. `on: pull_request` workflows have no
  repository secrets. `pull_request_target` runs the base branch and has secrets. The doc points
  out that anyone who can push any branch can run any workflow. Admin knobs: disable registration,
  `MAX_CREATION_LIMIT`, disable forks. Registration can be scoped at instance, org, user or repo.
* Docker-in-job: three documented options (DinD, `automount` socket which "provides no security
  isolation", LXC) plus "runner in a VM". Rootless Podman and the Podman socket are not discussed
  in the Forgejo docs (<https://forgejo.org/docs/latest/admin/actions/docker-access/>).

### 1.5 NixOS
* Package `forgejo-runner` 13.3.0 (unstable). A dedicated module `services.forgejo-runner` exists
  in unstable (nixos MCP, 2026-12-10): `instances.<name>` with `runtimes.{docker,podman,host}`,
  `hostPackages`, `settings` (freeform YAML), `secrets` (systemd `LoadCredential`), UUID+token
  `server.connections`. Limits: lxc labels unsupported, ephemeral mode unsupported, only the new
  UUID+token auth. The Forgejo packaging doc still names `services.gitea-actions-runner` with
  `package = pkgs.forgejo-runner` (older path; a search result said the old module is unsupported
  from NixOS 26.11, not verified against nixpkgs source).
* Server: `services.forgejo` module and package 17.0.2 (nixos MCP). Not researched in depth.
* Maturity: official-ish and recent, but the module is new; the `gitea-actions-runner` route has
  longer history.

### 1.6 Caching
* Language/action caches: runner's own cache server (above), per runner host, no sharing between
  runners; `runner` can also run `forgejo-runner cache-server` (subcommand present in source).
* Nix store: nothing built in. Jobs in containers need the host store mounted or their own
  substituters; a `host` label on NixOS with `hostPackages = [ nix ]` shares the host store but
  with no isolation. Practical approach is a binary cache (not Forgejo specific).
* Container layers: Docker/Podman image cache on the host. `tool_cache` per job (unique since 5.0.1).

### 1.7 macOS
* Runner supported/tested on Linux amd64 and arm64 only; Windows tracked as open issues (runner
  README, checked 2026-12-10). No macOS runner from Forgejo.
* Pattern that works with the directory rule in 1.1: keep `.github/workflows` for GitHub-hosted
  macOS and `.forgejo/workflows` for Linux. The push mirror (with Workflows permission) lets
  GitHub run its own macOS workflows from the mirrored tree. Needs verification; not tested.

### 1.8 On-demand run for `just ci`
* Local, without a push: `forgejo-runner exec` (subcommand in source; README: "can also run
  workflows locally"). Runs on the machine invoking it, not on the shared runner.
* Remote: `workflow_dispatch` through the UI or `POST /repos/{owner}/{repo}/actions/workflows/
  {workflowname}/dispatches` (Forgejo reference). Needs a token and the branch to exist on Forgejo;
  on the GitHub-primary phase the branch would first have to be pushed to Forgejo (mirror).
* `forgejo-runner validate` exists to check workflow syntax.

---

## 2. Gitea Actions (`gitea/runner` 6.2.0, formerly `act_runner`)

### 2.1 Workflow compatibility
* Closest to GitHub syntax of the forge engines. Source: Gitea docs comparison
  <https://docs.gitea.com/usage/actions/comparison> (checked 2026-12-10): additional `uses:`
  absolute URLs; unsupported `jobs.<id>.environment` (ignored), problem matchers, error
  annotations; token permission model differs (no `statuses`, `checks`, `deployments`, `id-token`,
  `pages`, `security-events`); `GITEA_TOKEN` cannot push to its own package registry. Actions
  without a host download from github.com by default (or from the instance when
  `DEFAULT_ACTIONS_URL = self`), a big practical difference from Forgejo's default.
* Runner README (<https://gitea.com/gitea/runner>, checked 2026-12-10): services get a
  healthcheck wait; host-mode jobs start no services; `actions/cache` via per-runner cache server
  speaking cache service v2, patched so stock `upload-artifact`/`download-artifact` v4 work.
  `runner.action_replacements` rewrites `uses` (for example to a mirror). `builtin:checkout` was
  removed in 6.0.0 in favour of `actions/checkout`. Requires Gitea >= 1.26.2.
* Matrix, containers, reusable workflows: part of the act-based engine; not enumerated separately
  in the sources read.

### 2.2 Status checks on GitHub PRs
* Same story as Forgejo: no native GitHub reporting; Gitea push mirrors move refs only. Not
  researched further beyond the comparison page; assume the same bridge.

### 2.3 Growth path
* Gitea as primary with a GitHub push mirror is possible (Gitea has push mirrors; not re-read in
  this pass). Gitea is the engine that matches GitHub workflow files best, but the project is a
  commercial-company-led fork lineage and the operator specifically listed Forgejo.

### 2.4 Isolation
* Labels: `docker://image`, `kubernetes://image` (new), `host`. Podman supported "with
  `podman.socket` enabled"; images "target Docker, not Podman". `latest-dind-rootless` image needs
  `--privileged` and rootless Docker. Operator `container.options` caps what workflows may ask for
  and survives with `privileged: false` (config example). `container.sweep` cleans up.
  Ephemeral runners are not mentioned in the runner README or config example (not verified).
* Fork PR defaults: token permissions are further restricted for fork PRs (comparison page).

### 2.5 NixOS
* `services.gitea-actions-runner` (instances, labels, `hostPackages`, `tokenFile`, `settings`,
  shared-cache `external_secret_file`), package `gitea-actions-runner` 6.2.0 (nixos MCP).
  Longest-lived of the NixOS runner modules.

### 2.6 Caching
* Best documented here: per-runner cache dir, a shared `gitea-runner cache-server`, or an
  S3-compatible bucket (MinIO, RustFS) for sharing between runners; retention 168h and 10GB per
  repo by default; `tool_cache_mode: shared` option; `container.volumes` to mount a host Nix store
  path (README config). Nix store handling is the same open question as Forgejo.

### 2.7 macOS
* Supported: runner README lists Linux, macOS, Windows, FreeBSD; a launchd example is in
  `examples/`. This is self-hosted macOS hardware, which the map puts out of scope. Hosted macOS
  from GitHub only via a separate GitHub workflow.

### 2.8 On demand
* `workflow_dispatch` via UI/API on Gitea (not read this pass); `gitea-runner` has no equivalent
  of `forgejo-runner exec` that I verified (the Gitea README lists no local mode; `act` itself
  fills that role).

---

## 3. GitHub self-hosted runner, ephemeral (`services.github-runners`)

### 3.1 Workflow compatibility
* 100 percent: it is the GitHub engine. Docker container actions and service containers
  "require a Linux machine with Docker installed" (GitHub docs, self-hosted runner reference,
  <https://docs.github.com/en/actions/reference/runners/self-hosted-runners>, checked 2026-12-10).
  `actions/cache` and artifacts use GitHub's own services over the internet (not documented per
  point in the pages read, but they are the unchanged actions).

### 3.2 Status checks
* Native; the run is attached to the PR as a normal check. Required-check use is possible, but
  a queued job fails after 24 hours and a job not picked up in 60 seconds is re-queued (same doc).

### 3.3 Growth path
* Weakest. It is permanently tied to GitHub as the host. Moving to Forgejo means switching to the
  Forgejo engine; workflow files may be reused but the runner and its auth are different.

### 3.4 Isolation
* Docs: self-hosted runners "should almost never be used on public repositories" and are not
  guaranteed clean or ephemeral; JIT/ephemeral runners "perform at most one job before being
  automatically removed" (GitHub docs, secure use,
  <https://docs.github.com/en/actions/reference/security/secure-use>, checked 2026-12-10), but
  hardware reuse can still leak data.
* Fork PR approval for public repos: default requires approval for all first-time contributors;
  options include "all external contributors". The doc says to apply the self-hosted security
  guidance regardless of the approval setting; `pull_request_target` always runs. Secrets are not
  given to fork workflows.
* NixOS module runs as a dynamic user by default, wipes state per job when `ephemeral = true`.
  No container isolation of the runner process itself unless the user adds systemd sandboxing, a
  container, or a VM per runner.

### 3.5 NixOS
* `services.github-runners.<name>` is mature and current (nixos MCP, 2026-12-10): `ephemeral`,
  `count` and `orgs` fan-out, `githubApp` authentication (App ID, login, private key file), `user`
  and `group`, `extraPackages`, `extraEnvironment`, `extraLabels`, `noDefaultLabels`,
  `nodeRuntimes`. Package `github-runner` 2.338.2 lags upstream 2.339.0 by days. Runners
  self-update unless disabled; a runner more than 63 days behind stops getting jobs.

### 3.6 Caching
* GitHub-side `actions/cache`; the Nix store is the host store (no isolation). Docker layers from
  the host daemon.

### 3.7 macOS
* The runner itself supports macOS 11+ x64 and arm64 (preview), but the map wants hosted macOS: a
  `runs-on: macos-latest` job simply uses GitHub-hosted macOS next to the self-hosted Linux label.
  The cleanest macOS story of all candidates. Pricing of hosted macOS is BOX-425.

### 3.8 On demand
* `gh workflow run <file> --ref <branch> -f key=value` (GitHub CLI manual,
  <https://cli.github.com/manual/gh_workflow_run>), REST `POST .../actions/workflows/{id}/dispatches`
  with `ref` and up to 25 `inputs`. Requires `on: workflow_dispatch` in the workflow and the ref to
  exist on GitHub, so it is not "without a push" strictly (it can run any pushed branch).

### 3.9 Cost note
* GitHub announced a self-hosted platform charge ($0.002 per minute) for 2026-03-01 and then
  postponed it (secondary news; GitHub changelog 2025-12-16). GitHub's billing doc, checked
  2026-12-10, lists self-hosted runners as free usage that does not reduce included compute
  (<https://docs.github.com/en/billing/concepts/product-billing/github-actions>). Risk remains.

---

## 4. Woodpecker CI (3.21.0)

### 4.1 Workflow compatibility
* Its own YAML format (`.woodpecker/*.yaml`, steps with `image` and `commands`), **not** GitHub
  Actions. The workflow syntax page makes no GitHub Actions compatibility claim. No marketplace
  actions; `services`, matrix and `depends_on` exist natively; caching is left to volumes and
  plugins (no dedicated caching docs). Existing GitHub workflow YAML needs a full rewrite.
  Sources: <https://woodpecker-ci.org/docs/usage/workflow-syntax>, `/usage/services` (2026-12-10).

### 4.2 Status checks
* Native for GitHub: the GitHub forge driver has a `Status` function calling
  `Repositories.CreateStatus` (server source `server/forge/github/github.go`, checked
  2026-12-10). It uses an OAuth2 app, "the former [GitHub App] will not work correctly right now"
  (forge docs). Required-check use works as with any commit-status provider.

### 4.3 Growth path
* Good on the forge side: Woodpecker has a first-class Forgejo driver (`WOODPECKER_FORGEJO=true`;
  OAuth app; Forgejo API page size must be >= 50). It re-targets from GitHub to Forgejo without
  touching pipeline files, but the pipelines were never GitHub workflows, so "no rewrite" is moot.

### 4.4 Isolation
* Docker backend: each step is a container; no Podman support promised (set `DOCKER_HOST` to the
  Podman socket "may work"); resource limits via agent env (`LIMIT_MEM`, `LIMIT_CPU_QUOTA`,
  `LIMIT_CPU_SHARES`, `LIMIT_CPU_SET`). Local backend has no isolation and is documented for
  trusted code only. Kubernetes backend exists.
* Fork PRs: project setting "Require approval for", default approvals for forked repositories;
  "Trusted" (volumes, escalated capabilities) is admin-only.

### 4.5 NixOS
* `services.woodpecker-server` and `services.woodpecker-agents.agents.<name>` exist, configured
  through environment/`environmentFile` (nixos MCP). Package 3.21.0.

### 4.6 Caching / 4.7 macOS / 4.8 On demand
* Caching: volumes and plugins; nothing built in for Nix.
* macOS: local backend on a Mac, which is self-hosted hardware, out of scope; no hosted macOS.
* On demand: `woodpecker-cli pipeline create --branch <b> [--var k=v]` creates a manual-event
  pipeline for a branch the forge already knows; `woodpecker-cli exec` runs a workflow locally
  (CLI reference <https://woodpecker-ci.org/docs/cli/reference>, via search result; exact page 404
  on fetch). REST has an equivalent endpoint.

---

## 5. Others

* **nektos/act 0.2.99** (<https://github.com/nektos/act>): runs `.github/workflows` locally in
  Docker. It is the base of the Forgejo and Gitea runners and the right model for the "local,
  without a push" half of `just ci`; it is not a server, so no status checks.
* **GitHub Actions Runner Controller / runner scale sets**: Kubernetes autoscaling of ephemeral
  runners; the GitHub docs mention "runner scale sets created with Actions Runner Controller".
  Requires k8s; not a fit for two lightly loaded NixOS boxes. Not researched deeper.

---

## Comparison table

Legend: Y yes, P partial, N no, ? not verified from a primary source.

| Point | Forgejo Actions | Gitea Actions | GitHub ephemeral runner | Woodpecker |
|---|---|---|---|---|
| Unchanged GitHub workflow YAML | P: "not designed to be compatible"; `permissions`/`continue-on-error` ignored; default actions from `data.forgejo.org` | P: closer, fetches actions from github.com by default; no checks/statuses perms | Y | N (own format) |
| `services:` / containers / matrix | Y | Y (not in host mode) | Y (Linux + Docker) | own `services`, matrix |
| Cache / artifacts | runner cache server; artifacts via Forgejo forks of v4/v5 | cache v2 + stock v4 artifacts patched; S3 or shared server | GitHub's services unchanged | volumes/plugins |
| Status checks on GitHub PRs | N native; bridge via commit-status API; fork PRs not seen | N native; same bridge | Y native | Y (commit status, OAuth app) |
| Forgejo-primary growth path | Best: engine is the forge, `.github/workflows` read as fallback | Possible, same shape | N | Y for forge (driver), pipelines not GHA |
| Isolation default | docker/podman containers, unprivileged, no socket; ephemeral `one-job` | docker/podman/k8s containers; ephemeral ? | none by default; ephemeral/JIT only | docker per step; local backend none |
| Rootless podman | works via docker API socket (NixOS `runtimes.podman`); docs silent | `podman.socket`; images target Docker | n/a | not supported officially |
| Fork PR default | first PR needs approval; `pull_request` has no secrets | restricted token for forks | approval for first-time contributors; "almost never on public repos" | approval for forks (default) |
| NixOS | `services.forgejo-runner` (podman/docker/host; no ephemeral, no lxc) | `services.gitea-actions-runner` | `services.github-runners` (ephemeral, App auth) | `services.woodpecker-server/agents` |
| Nix store caching | none built in | none built in; can mount volumes | host store | none |
| macOS | runner Linux only; GitHub-hosted via separate `.github` workflow | self-hosted mac runner works; hosted via GitHub | hosted `macos-*` runs natively | local backend on a Mac |
| On-demand for `just ci` | `forgejo-runner exec` locally; `workflow_dispatch` API | dispatch API; local via `act` | `gh workflow run` (needs pushed ref) | `woodpecker-cli pipeline create` / `exec` |
| Resource limits | `--memory`/`--cpus` via runner config, capacity; no disk/net I/O | similar via `container.options` | systemd slice on the service | `LIMIT_*` env vars; systemd for the agent |
| KVM for BOX-405 | not documented; workflows cannot request `--device`; operator-side options unverified | operator `container.options` keep `--device` (config example) ? | host-mode runner on a KVM user (as in the earlier plan) | privileged/trusted plugin, ? |

## Open questions worth a follow-up

* Does `forgejo-runner` accept operator-set `--device /dev/kvm` in `container.options`, and does
  rootless Podman pass it through? (Forgejo docs silent; Gitea's config example says operator
  options keep working with `privileged: false`.)
* A concrete GitHub-status bridge design if Forgejo becomes primary (webhook receiver versus a
  step in each workflow), including `pull_request` events from GitHub forks, which a push mirror
  cannot supply.
* Whether `actions/upload-artifact@v4+` runs unchanged on Forgejo 17 / runner 13 (the evidence
  above is from issue threads, not current docs).
* Cache poisoning and the shared `actions/cache` server on a shared-store NixOS host.

## Sources (primary unless noted)

* Forgejo docs: user/actions/github-actions, user/actions/reference, admin/actions,
  admin/actions/security, admin/actions/docker-access, admin/actions/installation/packaging,
  user/repo-mirror (all <https://forgejo.org/docs/latest/...>)
* Forgejo source `modules/actions/workflows.go` (codeberg.org/forgejo/forgejo, branch `forgejo`);
  Forgejo runner repo, README, RELEASE-NOTES, `config.example.yaml`
  (<https://code.forgejo.org/forgejo/runner>)
* Gitea runner README, config example, releases (<https://gitea.com/gitea/runner>); Gitea docs
  comparison (<https://docs.gitea.com/usage/actions/comparison>)
* GitHub docs: self-hosted runners, secure use, managing Actions settings, REST workflow dispatch
  and commit statuses, billing for Actions; GitHub CLI manual `gh workflow run`
* Woodpecker docs (workflow syntax, services, project settings, docker/local backends, GitHub and
  Forgejo forges) and server source `server/forge/github/github.go`
* nixos MCP queries (nixpkgs unstable options and package versions), 2026-12-10
* Secondary (flagged inline): web search summaries on Forgejo artifact v4 history, the
  `gitea-actions-runner` to `forgejo-runner` module transition, and GitHub's postponed
  self-hosted charge.
