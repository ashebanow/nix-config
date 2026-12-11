# Forgejo is the CI control plane, not GitHub

Status: accepted (2026-12-10, BOX-426; map BOX-409)

CI for the repos we own or maintain moves off GitHub-hosted runners onto local runners on calamansi, with lumquat to follow. The obvious way to do that is GitHub's self-hosted runner (`services.github-runners`), which reads the existing workflows and reports to PRs natively. We chose **Forgejo Actions on calamansi as the control plane** instead.

GitHub stays the source of truth for code. Forgejo mirrors the repos, runs the jobs on local runners, and posts commit statuses back to GitHub.

## Why

A GitHub self-hosted runner still takes every job from GitHub's Actions service: GitHub decides what runs, when, and on which runner, and a GitHub Actions outage stalls it too. Forgejo puts queueing, scheduling and the runner pool in our hands. It is also the first step on the path to Forgejo as the primary host, which the effort has to keep open.

## Considered options

- **GitHub self-hosted runner.** The simplest route, but it leaves control with GitHub.
- **SaaS runners only** (Blacksmith, Ubicloud and similar). They cost about $0 at our volume, but every one is GitHub-App-only, so control stays with GitHub as well.
- **Woodpecker.** It reports to GitHub natively, but needs every workflow rewritten.

## Consequences

- **Workflow compatibility:** Forgejo Actions is not designed to be GitHub-Actions-compatible, so workflows need checking and sometimes adapting.
- **PR events:** GitHub PRs create no PR events in Forgejo. CI runs on branch pushes, and statuses attach to the commit.
- **Reporting back:** results reach GitHub only through our own commit-status step. Required checks depend on it.
- **Rented capacity:** overflow and big-iron jobs need either autoscaled Forgejo runners on rented VMs or a dispatch back to GitHub, because SaaS runner vendors don't speak Forgejo.
- **Stays on GitHub-hosted runners:** fork PRs and macOS.
