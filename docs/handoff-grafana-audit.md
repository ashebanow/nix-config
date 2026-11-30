# Handoff: audit the Grafana dashboards and file what's broken

Paste this into a new session as its first prompt, or tell it to read this file.

## The task

The Grafana instance on calamansi (https://calamansi.fluffy-walleye.ts.net) has
visibly broken panels. Find every one, work out *why* it is broken, group the
breakages by root cause, and — **after the user reviews the list** — file one
Linear issue per root cause.

Examples the user has seen:

- Overview → **Firing now** shows a "Permission required" error on alert rules.
- Overview → the **Hosts** panels show default-looking values (zeros, or the
  same value for every host).
- "and so on": assume there are more, on every dashboard.

## Do not

- Do not read the page source and call it done. Grafana is a single-page app:
  the HTML is an empty shell, and every panel fetches its data and renders its
  errors in the browser.
- Do not file anything in Linear before the user has approved the findings list.
- Do not change Grafana's state (no dashboard saves, no role changes, no
  datasource edits) during the audit. This pass is read-only. Fixes come later,
  as code in this repo.

## Method

1. **Access (ask the user first; it is still undecided).** Grafana uses
   `auth.proxy` with `header_name = "Tailscale-User-Login"` and `whitelist = ""`,
   listening on `127.0.0.1:3000`. Two options:
   - Send that header yourself from calamansi's loopback for this one pass.
     It works, but it is logging in *as the user*.
   - Create a read-only Grafana service-account token and keep it in BWS like
     the other secrets. Cleaner and reusable, but it is a change to make first.
2. **Inventory.** `GET /api/search?type=dash-db`, then
   `GET /api/dashboards/uid/<uid>` for each. Dashboards provisioned from this
   repo: `overview`, `llm-v1`, `containers-v1`, `bifrost-logs-db`,
   `storage2-nas` (sources: `modules/features/*.dashboard.json`), plus
   Node Exporter Full (`rYdddlPWk`, vendored and pinned). Record every panel's
   datasource, targets, unit and template variables.
3. **Datasources.** `GET /api/datasources`, then `/api/datasources/uid/<uid>/health`
   for each. Expected UIDs are in `lib/observability.nix` (`datasourceUids`):
   VictoriaMetrics, VictoriaLogs, Alertmanager.
4. **Run every panel's queries** through `POST /api/ds/query`, with each
   template variable expanded to its real values. Classify each panel:
   - **error**: the query or datasource returns an error, including a
     permission error.
   - **no data**: the query succeeds but returns no series. Usually a wrong
     metric name, `job`, or `instance` label. Compare against what
     VictoriaMetrics actually has: `curl localhost:8428/api/v1/label/__name__/values`
     and `/api/v1/series` on calamansi.
   - **suspicious**: constant 0, NaN, identical across hosts, or a magnitude
     that contradicts the panel's unit.
   - **broken ref**: a datasource UID that does not exist, or a variable that
     resolves to nothing.
5. **Optional visual check.** If a browser tool (Claude in Chrome or the
   built-in browser) is available and can reach the tailnet, load each
   dashboard to see the rendered errors. This is for confirmation only; the API
   sweep is the primary evidence.
6. **Group by root cause.** Several panels often share one cause, such as one
   bad label or one datasource. One finding per cause, listing every affected
   panel.
7. **Write the findings** to `docs/grafana-audit-findings.md`. For each finding
   give: title, confirmed or suspected, affected dashboards and panels, the
   evidence (the query, the exact error text or result), the root cause, and a
   suggested fix with the file and line in this repo. Then stop and ask the
   user to review it.
8. **File the approved findings** with the `linear` CLI: team Boxbow, project
   Nix-Config. Follow `docs/agents/issue-tracker.md` and
   `docs/agents/triage-labels.md` for the category labels (`Bug` /
   `Improvement`), and add `Ready For Agent` only if the user says so. Each
   issue body carries the evidence and the suggested fix from the findings file.

## Leads (unverified, check them before believing them)

- **"Permission required" on Firing now.** `auth.proxy` has `auto_sign_up = true`,
  and nothing sets `users.auto_assign_org_role`, so the user's Tailscale login
  may have been created as a **Viewer**. Check the user's org role via
  `/api/user` and `/api/org/users`. Separately,
  `settings.unified_alerting.enabled = false` (`modules/features/observability-host.nix`,
  around line 656) while the panel is an alert list. Read that comment block:
  the panel is meant to read from the Alertmanager datasource, so check what
  the panel JSON actually queries.
- **Hosts panels.** The textfile collector's series carry `job="node"` and the
  agent rewrites `instance`. A panel filtering on a label value that the
  rewrite changed would render empty or default-looking.

## Environment notes

- SSH is `ssh podman@calamansi` and `ssh podman@lumquat`, over the tailnet.
  In Claude Code these need `dangerouslyDisableSandbox: true`, because the
  sandbox blocks DNS and SSH. `jq` and `python3` are **not** installed on the
  servers: pipe JSON back and parse it locally.
- Useful loopback ports on calamansi: Grafana 3000, VictoriaMetrics 8428,
  VictoriaLogs 9428, vmalert 8880, vmalert-logs 8881, Alertmanager 9093.
- `nix eval` of anything that builds Linux derivations fails on the Mac.
  Evaluate on calamansi instead: use a throwaway `git worktree` of the branch,
  and remove it afterwards.
- Git rules are in `~/AGENTS.md` and this repo's `AGENTS.md`: feature branches
  are free, but ask before touching `main` or opening a PR.
