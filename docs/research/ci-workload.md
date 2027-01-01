# CI workload across ashebanow and boxboworg

> Status: current. Background for `docs/adr/0009-forgejo-is-the-ci-control-plane.md`; the BOX-409 map is still open.

Resolves BOX-422 (map BOX-409). Measured on 2026-12-10 with `gh api`. The window is the last 90 days, 2026-09-11 to 2026-12-10. Minutes are summed per job and rounded up to the minute, the way GitHub bills. The billing API (`/users/…/settings/billing/usage`, `/organizations/…/settings/billing/usage`) agrees with those sums month by month.

## Plans and visibility

- `ashebanow`: Free plan. 2,000 private minutes a month included; public repos are free.
- `boxboworg`: Team plan. 3,000 private minutes a month included.
- Every repo with Actions activity in the window is **public**, except `boxboworg/suwiki` and `boxboworg/pakage-platform`, which are private.
- No run in the window came from a fork PR. Every PR run was a same-repo branch, opened by `ashebanow` or by `dependabot[bot]`.
- Net Actions charge, January through December 2026, on both accounts: **$0**.

## Per repo

Of the 47 `ashebanow` repos and 15 `boxboworg` repos, six had runs in the window.

| Repo | Vis. | Runs | Minutes / month | OS / arch | Job p50 / p90 | Queue p50 / p90 / max | Peak jobs | Run failures |
|---|---|---|---|---|---|---|---|---|
| ashebanow/hyprblue | public | 123 | ~900–1,060 | Linux x64 (`ubuntu-24.04`) | 7.4 / 9.1 min | 3 / 4 / 129 s | 6 | 14 (11%) |
| boxboworg/suwiki | private | 178 | 29 / 209 / 4 / 2 (Sep–Dec) | Linux x64 | 0.8 / 1.7 min | 2 / 3 / 7 s | 4 | 8 (4.5%) |
| boxboworg/pakage-platform | private | 56 | ~55 Linux + ~5 macOS | Linux x64, macOS | 0.1 / 0.9 min | 2 / 3 / 38 s | 3 | 41 (73%) |
| ashebanow/nix-config | public | 43 | 41 (December only) | Linux x64 | 0.5 / 0.5 min | 3 / 3 / 8 s | 2 | 0 (1 startup failure) |
| ashebanow/secretspec (fork) | public | 3 | 180 once (October) | Linux, Windows, macOS | 17 / 34 min | 3 / 4 / 4 s | 10 | 0 |
| ashebanow/pi-gotgenes-subagent | public | 12 | ~6 | Linux x64 | 0.6 / 3.6 min | 3 / 4 / 4 s | 3 | 0 |
| **Total** | | 415 | **~1,000–1,400** | | | | **6** (10 with secretspec) | |

Billing-API monthly totals, both accounts, all repos:

| Month | Linux | macOS | Windows | Of which private |
|---|---|---|---|---|
| 2026-09 | 1,155 | 4 | 0 | 95 |
| 2026-10 | 1,271 | 35 | 80 | 267 |
| 2026-11 | 955 | 5 | 0 | 67 |
| 2026-12 (to the 10th) | 325 | 1 | 0 | 22 |

Older history: `ashebanow/dotfiles` used 500–1,100 Linux minutes a month from January to July 2026, and 3,010 in August. It has had no workflows since September.

A billing-API quirk: the org's usage rows put suwiki's minutes under `pakage-platform`. The per-job sums show which repo the minutes belong to.

## What the workflows use

- **hyprblue** (`build.yml`): runs daily at 10:05 UTC, plus on PRs and pushes to `main`. It builds a three-image matrix, about 23 job-minutes a run, with `buildah` via `redhat-actions/buildah-build`. It also uses `ublue-os/remove-unwanted-software` and `container-storage-action` to free runner disk, `hhd-dev/rechunk`, `push-to-registry` to GHCR, and `cosign` keyless signing, which needs `id-token: write`. The secrets are `SIGNING_SECRET` and `GITHUB_TOKEN`. `build-disk.yml` is manual (`workflow_dispatch`): it runs `bootc-image-builder` on x64 or **arm64** (`ubuntu-24.04-arm`), uploads artifacts and pushes to S3 with six `S3_*` secrets. It didn't run in the window. Its workload is privileged container builds that need a lot of disk, and it runs no services.
- **suwiki**: `ci.yml` (`setup-bun`, build plus test) and `check-main-signatures.yml`. Actions are SHA-pinned, `contents: read`, there are no secrets and no caches. It deliberately uses `pull_request`, not `pull_request_target`.
- **pakage-platform**: runs only on schedules: Sunday 02:00 and 03:00 UTC, monthly, quarterly. It uses `services:` (postgres), a job `container:`, a matrix, `rust-cache` and `sccache`, docker buildx build and push, `github-script` to open issues, and `create-pull-request`. Secrets: `SUBMODULE_PAT`, `SOPS_AGE_KEY`, `REPOLOGY_PROD_DATABASE_URL`. It runs one `macos-latest` job (Homebrew E2E).
- **nix-config**: a single `format.yml` job (`determinate-nix-action`, treefmt), with no Nix cache.
- **secretspec**: an upstream fork with a 20-workflow multi-language SDK and release matrix on Linux, Windows and macOS. Its runs are push-only and rare.
- **pi-gotgenes-subagent**: Node and pnpm CI, mostly Dependabot traffic.

## Failures and GitHub-side slowness

**The API shows no GitHub-side slowness or infra failure in the window.** The median queue time is 2–3 s, p90 is at most 4 s, and the only queue over 2 minutes was a single 129 s Dependabot job. No job lost its runner, and no job failed in a setup step that GitHub owns.

The failures are in the workflows themselves or in upstream services:

- **hyprblue**, 14 failed runs:
  - Mostly `build.sh` failing inside `buildah`, repeatedly on the `hyprbazzite-*` variants.
  - One COPR mirror timeout at `packages.redhat.com`.
  - A `cosign` install failure.
  - "image is not a manifest list" in the sign step, on 2026-12-10.
  - No reruns.
- **suwiki**, 8 failed runs:
  - Real `Test suite` failures.
  - One bun tarball-extraction error, a network flake.
  - 3 runs were rerun and all then passed: a **flake rate of ~1.7%** (3 of 178).
- **pakage-platform**, 41 of 56 runs failed, **deterministically broken** rather than flaky:
  - Every E2E run fails at `Checkout code`, because `SUBMODULE_PAT` can no longer see `pakage`, `pakage-library` or `pakage-shared` ("repository not found").
  - The weekly integration test fails in `_db-setup`.
  - One run failed at `Decrypt secrets`.
  - It burns about 60 minutes a month on failures and opens an issue every week.
- **nix-config**: one `startup_failure` (a workflow-file error) and one cancel.

## What this means for the platform decision

- Volume is small: about 1,000–1,400 minutes a month, and **75–85% of it is hyprblue's daily image build**. Private usage is 20–270 minutes a month, well under the Team plan's 3,000. Today's cost is $0, and would stay $0 on GitHub-hosted runners.
- Concurrency is low: at most 6 jobs at once for the repos that matter.
- The heavy job is hyprblue: privileged buildah, a lot of disk, and 7–9 minutes per image. Long job duration is where a faster or local runner would help, along with local layer caching.
- macOS use is about 5 minutes a month, all from pakage-platform. Windows appears only on the secretspec fork.
- arm64 exists only as an unused option on `build-disk.yml`.

## What the operator should fill in (the API can't show it)

- The concrete "slow and unreliable" experiences behind this effort: when, which repo, and what happened. The 90-day API data shows neither queueing nor infra failures. Were they outside the window, in a repo that's now quiet (dotfiles in August?), or wall-clock job length rather than reliability?
- Expected growth: will suwiki go back to its October level, and will the dotfiles CI return?
- Whether secretspec and pi-gotgenes-subagent are in scope at all, since they're forks or side projects.
