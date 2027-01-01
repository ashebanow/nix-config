# Forgejo dispatch and mirror-sync APIs for the PR poller

> Status: current. Background for `docs/adr/0009-forgejo-is-the-ci-control-plane.md`; the BOX-409 map is still open.

Resolves BOX-431 (map BOX-409)

Researched 2026-12-10. "Source" = Forgejo source on `forgejo` branch (Codeberg raw), which today is v17.x; where behaviour was checked on other branches it says so. Items marked **[inferred from source]** are not stated in any doc page.

## Versions

- nixpkgs `c555305170f8bdcc9d420912c04cdf3d6d61d08c`: `forgejo` = **17.0.2** (`pkgs/by-name/fo/forgejo/package.nix`), `forgejo-lts` = **15.0.12** (`pkgs/by-name/fo/forgejo/lts.nix`).
  - https://raw.githubusercontent.com/NixOS/nixpkgs/c555305170f8bdcc9d420912c04cdf3d6d61d08c/pkgs/by-name/fo/forgejo/package.nix
  - https://raw.githubusercontent.com/NixOS/nixpkgs/c555305170f8bdcc9d420912c04cdf3d6d61d08c/pkgs/by-name/fo/forgejo/lts.nix
- Latest stable releases (today): **v17.0.3** and **v15.0.13** (both published 2026-12-10; v16.0.7 is the last 16.x). So the pin is one patch behind on each track. https://codeberg.org/api/v1/repos/forgejo/forgejo/releases
- Everything below is present on both v15 and v17 unless noted.

## 1. workflow_dispatch via API

- Docs: `workflow_dispatch` can be triggered "by either using the Forgejo UI, or the API"; inputs "get rendered in the Forgejo UI or read from the body of the API request"; endpoint `POST /repos/{owner}/{repo}/actions/workflows/{workflowname}/dispatches`; input types `choice`, `boolean`, `number`, `string`; `required`/`default`/`description`. https://forgejo.org/docs/latest/user/actions/reference/
- Swagger (v17.0.0-166): `POST /repos/{owner}/{repo}/actions/workflows/{workflowfilename}/dispatches`, body `{ref (required), inputs: map<string,string>, return_run_info: bool}`; 204 on success, 201 + `{id, jobs, run_number}` if `return_run_info`; 400/404. https://codeberg.org/swagger.v1.json
- Version introduced: route exists on the v9.0 branch (no `return_run_info`), `return_run_info` appears by v11.0. So well before v15/v17. Exact first release not determined. Routes: https://codeberg.org/forgejo/forgejo/raw/branch/v9.0/forgejo/routers/api/v1/api.go , .../v10.0/forgejo/..., .../v11.0/forgejo/..., .../v15.0/forgejo/... **[inferred from source]**
- Auth: route is `reqToken(), reqRepoWriter(unit.TypeActions), mustNotBeArchived()`. Caller needs a token and write access to the repo's Actions unit. https://codeberg.org/forgejo/forgejo/raw/branch/forgejo/routers/api/v1/api.go (line ~981). Scope: the `/repos/*` group is gated by the `repository` category, so a token with `write:repository` is needed; the token-scope doc says `write:repository` covers "`/repos/*` API routes" but does not name dispatch explicitly. https://forgejo.org/docs/v15.0/user/authentication/token-scope/ **[scope mapping inferred from source]**
- Inputs: `Dispatch` iterates only inputs **declared** in the workflow's `on.workflow_dispatch.inputs`; undeclared keys in the request are silently ignored; required inputs missing -> 400; limit `Actions.LimitDispatchInputs`. So `pr_number` and `merge_sha` must be declared as inputs. https://codeberg.org/forgejo/forgejo/raw/branch/forgejo/services/actions/workflows.go **[inferred from source]**
- Which ref's workflow file: `ref` is mandatory; `GetWorkflowFromCommit(gitRepo, ref, name)` reads the workflow file from the commit `ref` resolves to in the Forgejo repo (branch/tag name or full ref), and the run is recorded with that ref and commit SHA. It is not forced to the default branch. https://codeberg.org/forgejo/forgejo/raw/branch/forgejo/routers/api/v1/repo/action.go (line ~824-852) **[inferred from source]**
- Pull-mirror repos: no mirror check anywhere in the handler or `Dispatch`; the only gates are write access to the Actions unit and non-archived. Workflow files come from the mirrored git content. Dispatch therefore works on a mirror as long as Actions is enabled on it (see 5) and the doer has write on it. Not stated in docs. **[inferred from source]**
- Consequence: the workflow YAML must exist on the mirrored branch (i.e. be committed in the GitHub repo). Mirrors are read-only so it cannot be injected on the Forgejo side.

## 2. POST /repos/{owner}/{repo}/mirror-sync

- Swagger: "Sync a mirrored repository"; 200 empty, 403, 404, 413 (quota). https://codeberg.org/swagger.v1.json
- Auth: `reqToken(), reqRepoWriter(unit.TypeCode), mustNotBeArchived()` plus quota enforcement; handler also checks `CanWrite(TypeCode)`, `setting.Mirror.Enabled` (400 if disabled) and that the repo has a pull-mirror row (400 "Repository is not a mirror"). Token scope `write:repository` (inferred as in item 1). https://codeberg.org/forgejo/forgejo/raw/branch/forgejo/routers/api/v1/repo/mirror.go
- Behaviour: it only calls `mirror_service.AddPullMirrorToQueue(repo.ID)` and returns 200 immediately. The sync is **asynchronous**; the poller cannot know when it finished except by polling the branch SHA via `GET /repos/{o}/{r}/branches/{b}` (or commits). **[inferred from source]**
- `on: push`: after a pull-mirror fetch, `mirror_pull.go` calls `notify_service.SyncPushCommits / SyncCreateRef / SyncDeleteRef` for each updated ref (refs/pull/* are discarded), and the actions notifier's `SyncPushCommits` creates a `push` event (`NewNotifyInput(... HookEventPush)...Notify`). No mirror exclusion found in `notifier_helper.go`. So yes: `on: push` workflows fire for branches updated by a sync, run as the mirror owner. https://codeberg.org/forgejo/forgejo/raw/branch/forgejo/services/mirror/mirror_pull.go , https://codeberg.org/forgejo/forgejo/raw/branch/forgejo/services/actions/notifier.go **[inferred from source; no doc]**
- Min interval: `[mirror] MIN_INTERVAL` default 10m, `DEFAULT_INTERVAL` default 8h (floor of 1m enforced in code). It governs the scheduled interval set via the UI/`PATCH /repos` `mirror_interval`: `interval != 0 && interval < MinInterval` is rejected. The `mirror-sync` handler does not check it, so manual sync every minute is not rate-limited by this setting (UI "Synchronize Now" is the documented equivalent). https://forgejo.org/docs/latest/admin/config-cheat-sheet/ , https://codeberg.org/forgejo/forgejo/raw/branch/forgejo/modules/setting/mirror.go , https://codeberg.org/forgejo/forgejo/raw/branch/forgejo/routers/api/v1/repo/repo.go (updateMirror) **[no-rate-limit part inferred]**
- Mirror fetch has a git timeout (`[git.timeout] MIRROR`, default 300s per docs summary). https://forgejo.org/docs/latest/admin/config-cheat-sheet/

## 3. Pull mirrors of private GitHub repos: credentials

- Docs: pull mirror only for repos that do not yet exist on the instance (cannot convert later); "If the repository needs authentication, fill in your authentication information"; no token guidance for pull mirrors in the docs. https://forgejo.org/docs/v15.0/user/repo-mirror/
- API creation: `POST /repos/migrate` with `mirror: true`, `clone_addr`, `auth_username`, `auth_password`, `auth_token`, `mirror_interval`, `repo_owner`/`uid`, `private`. https://codeberg.org/swagger.v1.json (MigrateRepoOptions)
- Storage: the credentialed remote address is stored **encrypted in the DB** (`Mirror.EncryptedRemoteAddress`, key `keying.PullMirror`), and the settings handler also writes the **unencrypted** address into the repo's git config for `git fetch` (comment in code). Open issue to move creds into the git store: https://codeberg.org/forgejo/forgejo/issues/14903 . Sources: https://codeberg.org/forgejo/forgejo/raw/branch/forgejo/models/repo/mirror.go , https://codeberg.org/forgejo/forgejo/raw/branch/forgejo/routers/web/repo/setting/setting.go (case "mirror")
- Update credentials via API: **no.** `EditRepoOption` (PATCH /repos/{o}/{r}) has `mirror_interval` and `enable_prune` for mirrors and nothing for address/credentials (full field list checked in swagger). The only code path that changes a pull mirror's address/password is the web settings form (`case "mirror"` in `routers/web/repo/setting/setting.go`), which is a session+CSRF form, not an API-token route (token auth on web routes not supported, **[inferred]**). Not documented anywhere.
- GitHub App installation token as the credential: it is a valid git HTTPS credential (`https://x-access-token:TOKEN@github.com/owner/repo.git`, needs "Contents" permission, expires after 1 hour). https://docs.github.com/en/apps/creating-github-apps/authenticating-with-a-github-app/authenticating-as-a-github-app-installation . Forgejo would accept it at creation time but there is no supported way to rotate it hourly, so scheduled fetches fail after an hour. Not suitable for the mirror credential.
- Options for the mirror credential: (a) long-lived fine-grained PAT, one per GitHub owner (fine-grained PATs are single-owner: one for `ashebanow`, one for `boxboworg`), Contents:read only; (b) classic PAT with `repo` (broader, spans owners); (c) delete + recreate the mirror hourly via `/repos/migrate` (destroys Actions history, runs, secrets: not recommended); (d) poller rewrites the remote URL in the mirror's bare repo git config on disk **[hack, unsupported, inferred]**, and the DB copy would drift. Recommendation: (a).
- Related: the job-side token (item 4) is separate and can be rotated, because Forgejo has `PUT /repos/{owner}/{repo}/actions/secrets/{secretname}`. https://codeberg.org/swagger.v1.json

## 4. Can a dispatched job fetch `refs/pull/N/merge` from GitHub?

- Forgejo's own pull-mirror discards `refs/pull/*` (`result.refName.IsPull()` -> skipped), so the merge ref is never in the mirror; the job must fetch it from GitHub directly. https://codeberg.org/forgejo/forgejo/raw/branch/forgejo/services/mirror/mirror_pull.go (line ~587)
- Nothing in Forgejo restricts `run:` steps from running `git fetch`/`git clone` against github.com; the runner executes steps in a container/host with whatever network it has. The Forgejo security docs discuss only container network modes/firewalling, nothing blocking egress. https://forgejo.org/docs/latest/admin/actions/security/
- `uses: actions/checkout@vN` resolves via `DEFAULT_ACTIONS_URL` (default `https://data.forgejo.org`, admin may change). https://forgejo.org/docs/latest/user/actions/reference/ . Checkout of the Forgejo repo itself uses the job token; to get GitHub's merge ref, use a plain `git init && git fetch https://x-access-token:$GH_TOKEN@github.com/OWNER/REPO.git refs/pull/$N/merge && git checkout FETCH_HEAD` (verify `FETCH_HEAD` SHA equals the input `merge_sha`), or `actions/checkout` with `repository:`/`token:` pointing at a github.com URL is not supported the same way, so prefer the raw git commands. Plain git behaviour is standard; no Forgejo doc covers this specific recipe. **[inferred; untested]**
- Token for the job: store the installation token as a repo/org Actions secret refreshed by the poller via `PUT .../actions/secrets/{name}` each ~45 min, or pass it as a dispatch input (inputs are recorded in the run's event payload and shown in the UI, so avoid). The runner machine must have egress to github.com.
- GitHub side: `refs/pull/N/merge` only exists/updates when the PR is mergeable; the poller must handle the missing/stale ref case. (GitHub-documented behaviour, not re-verified here.)
- In a dispatch run `github.sha`/`github.ref` refer to the Forgejo repo's `ref` commit, not the PR. The docs do not define them for `workflow_dispatch`. https://forgejo.org/docs/latest/user/actions/reference/ . Use the inputs for PR number and SHA.

## 5. Are Actions enabled on mirror repos?

- No restriction found in source: `EditRepoOption.has_actions` and the web settings form `EnableActions` toggle the Actions unit with no `IsMirror` check; `CanCreateBranch/CanEnablePulls/CanEnableEditor` are the places that exclude mirrors and Actions is not among them; notifier has no mirror exclusion. https://codeberg.org/forgejo/forgejo/raw/branch/forgejo/routers/api/v1/repo/repo.go (line ~1100), https://codeberg.org/forgejo/forgejo/raw/branch/forgejo/models/repo/repo.go , https://codeberg.org/forgejo/forgejo/raw/branch/forgejo/routers/web/repo/setting/setting.go (line ~246) **[inferred from source]**
- Docs: the repo-mirror page says nothing about Actions on pull mirrors. https://forgejo.org/docs/v15.0/user/repo-mirror/
- Search of Forgejo issues for "pull mirror actions" found no open issue documenting a restriction (only unrelated hits). https://codeberg.org/forgejo/forgejo/issues
- Caveats: instance must have `[actions] ENABLED` (default on in current versions) and the unit enabled on the mirror (new mirrors may not have it on by default; set `has_actions: true` via `PATCH /repos/{o}/{r}`). A runner must be registered. **Not verified on a live instance**: do one smoke test on calamansi before building on this.

## 6. Fallback (only if dispatch on mirrors misbehaves)

Not needed per the source reading, but cheap to design:
- Per project, a normal (non-mirror) repo `ci-<name>` in Forgejo holding a copy of the workflow. The poller, per PR, clones GitHub `refs/pull/N/merge` (token as above) and `git push --force` to `ci-<name>` branch `pr/N`, then either lets `on: push: branches: ['pr/*']` run it, or dispatches with `ref: pr/N`.
- The workflow lives in the pushed commit, so no workflow file is needed on GitHub's default branch; this also removes the need for the pull mirror (and its PAT) entirely, since the poller fetches from GitHub with a rotating App token. Cost: poller holds a local clone per repo and needs push rights to Forgejo (write token), and branch cleanup (delete `pr/N` on close).
- Note this variant makes the Forgejo mirror unnecessary; it could be the primary design if the mirror PAT problem (item 3) is unwelcome.

## Answer

| # | Item | Supported? |
|---|---|---|
| 1 | API workflow_dispatch with inputs on mirror repo, workflow read from the given `ref` | Yes (v15.0.12 and v17.0.2, both pins; present since at least v9). Declare inputs in YAML; needs write token on the repo. |
| 2 | `mirror-sync` API, fires `on: push` | Yes, but async; push events fire for updated branches; no per-call min-interval enforcement (inferred). |
| 3 | Private mirror with hourly App token | No. Credentials are stored encrypted in DB (and in git config) and cannot be updated via API; use a long-lived fine-grained PAT per owner (or fallback design). |
| 4 | Job fetches `refs/pull/N/merge` | Yes via plain `git fetch` with the App token (mirror itself drops `refs/pull/*`); deliver the token via a repo secret updated by the poller. |
| 5 | Actions on pull mirrors | Yes by source reading; no documented restriction; needs smoke test and `has_actions: true`. |
| 6 | Fallback | Designed above; viable and removes the mirror credential problem. |

Recommendation: stay on the pinned `forgejo` 17.0.2 (no upgrade needed; 17.0.3 is a patch). Use pull mirrors with a fine-grained read-only PAT per owner for branch sync plus `on: push`, and keep the hourly App token only for the poller's GitHub API calls, the job's `git fetch`, and commit statuses. Smoke-test dispatch on a mirror first; if the PAT-per-owner or mirror behaviour is unacceptable, switch to the companion-repo `pr/N` design, which needs no mirror credentials.
