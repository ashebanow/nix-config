# Grafana dashboard audit — findings

Audit of the Grafana instance on calamansi, 2026-11-30, following
`docs/handoff-grafana-audit.md`. Read-only: no Grafana state was changed.

Filed 2026-11-30 as sub-issues of BOX-311 (BOX-345 … BOX-353), each labelled
`Ready For Agent`. The issue ID is in each finding's heading.

## Method

- Access: the `Tailscale-User-Login: ashebanow@gmail.com` header sent from
  calamansi's loopback to `127.0.0.1:3000`. This is the same identity, and the
  same role, that Tailscale Serve presents for the user.
- Inventory: all 9 dashboards from `/api/search?type=dash-db`. Besides the 5
  repo-provisioned ones and Node Exporter Full, Grafana also holds the three
  vendored VictoriaMetrics dashboards (`wNf0q_kZk` single-node, `G7Z9GzMGz`
  vmagent, `LzldHAVnz` vmalert).
- Sweep: every visible target on every panel (922 queries) went through
  `POST /api/ds/query` as the user, with template variables expanded to their
  real values (Node Exporter Full once per host). All 922 returned HTTP 200.
  Each result was classified as error, no data, zero, sentinel or identical,
  then checked by hand against VictoriaMetrics
  (`/api/v1/series`, `/api/v1/query`) on calamansi.
- No visual browser check: the sweep and the direct endpoint probes below were
  conclusive.

Status key: **Confirmed** means reproduced with the evidence shown.
**Suspected** means inferred, and the inference is stated.

---

## F1 (BOX-345) — The operator's Grafana account is a Viewer, and no admin exists

- **Status:** Confirmed
- **Category:** Bug
- **Affects:** anything that needs more than Viewer. The visible case is
  Overview → *Firing now* (see F2, BOX-346). It also blocks any admin action in the UI.
- **Evidence:**
  - `GET /api/user/orgs` → `[{"orgId":1,"name":"Main Org.","role":"Viewer"}]`
  - `GET /api/user` → `"isGrafanaAdmin":false`, `"authLabels":["Auth Proxy"]`,
    created `2026-11-27T12:37:59-08:00`
  - `GET /api/org/users` → `Access denied … Permissions needed: org.users:read`
  - `GET /api/datasources/proxy/uid/alertmanager/api/v2/alerts` → `403 plugin proxy route access denied`
- **Root cause:** `settings."auth.proxy"` sets `auto_sign_up = true`
  (`modules/features/observability-host.nix:587-598`). Nothing sets
  `users.auto_assign_org_role`, so Grafana gives every new auto-signed-up user
  its default role, Viewer. The comments at `:583-585` and `:592-594`, and the
  one at `:631-633`, say "the first identity through Serve becomes Grafana's
  admin". Nothing implements that. And because
  `security.disable_initial_admin_creation = true` (`:634`), there is no
  built-in admin either, so nobody can promote the user from the UI.
  Being the Tailscale owner/admin plays no part: Serve passes only the login,
  not a role.
- **Suggested fix:**
  1. In `observability-host.nix`, set `settings.users.auto_assign_org_role = "Admin"`.
     This is safe because Serve is the only way in, and Serve only admits the
     tailnet. Also set `settings.users.allow_sign_up = false` so the rule stays
     scoped to auto-proxy sign-ups. Fix the three comments to say how the role
     is actually granted.
  2. That setting only applies to *new* users. The existing
     `ashebanow@gmail.com` row stays a Viewer and needs a one-shot migration.
     **Decision (user, 2026-11-30): update `org_user.role` to `Admin` in
     `grafana.db`.** Do not delete the user row. Add a contract test that the
     setting is present.

## F2 (BOX-346) — *Firing now* is a unified-alerting panel on a host with unified alerting off

- **Status:** Confirmed (the endpoints fail). Suspected (it would still fail as Admin).
- **Category:** Bug
- **Affects:** Overview → *Firing now* (panel 1, `type: alertlist`)
- **Evidence:**
  - `GET /api/prometheus/grafana/api/v1/rules` → `404 Not found`
  - `GET /api/alertmanager/grafana/api/v2/alerts` → `404 Not found`
  - `GET /api/alertmanager/alertmanager/api/v2/alerts` → `404 Not found`
  - The Alertmanager datasource proxy returns `403` (F1, BOX-345), and
    `/api/datasources/uid/alertmanager/health` → `500 plugin.unavailable`.
  - Meanwhile Alertmanager itself (`:9093/api/v2/alerts`) has an active
    `Watchdog` alert, and VictoriaMetrics has
    `ALERTS{alertname="Watchdog",alertstate="firing"} = 1`. So there are
    alerts to show; the panel just can't reach them.
- **Root cause:** the `alertlist` panel reads Grafana's unified-alerting APIs,
  which `settings.unified_alerting.enabled = false`
  (`observability-host.nix:656-666`) removes. The comment there says the panel
  "reads vmalert's state through Grafana's Alertmanager datasource". But the
  alert list doesn't read an external Alertmanager as its source. Fixing F1
  alone would most likely turn "Permission required" into an empty or
  errored list (suspected, not tested: testing would mean changing the role).
- **Suggested fix:** replace panel 1 in
  `modules/features/overview.dashboard.json` (`:36`) with a VictoriaMetrics
  table or stat over `ALERTS{alertstate=~"firing|pending"}` (vmalert already
  writes it). That keeps the panel on the metrics datasource, independent of
  role and of Grafana's alerting stack, and consistent with vmalert being the
  only engine (BOX-329). Then correct the `observability-host.nix:656-666`
  comment.

## F3 (BOX-347) — Overview *Hosts* panels filter on a `$host` variable that doesn't exist

- **Status:** Confirmed
- **Category:** Bug
- **Affects:** Overview → *Reporting* (11), *Load (15m)* (12), *Disk free* (13)
- **Evidence:** the Overview's only template variable is `ds_prometheus`. Each
  of these expressions contains `instance=~"$host"`, which Grafana sends to
  VictoriaMetrics unexpanded, as a regex that matches nothing:
  - *Reporting* A and B → both return the `or vector(-1)` fallback (`-1`)
  - *Load (15m)* → no data
  - *Disk free* → no data
  The real values exist: `up{job="node"}` = 1 for both `calamansi` and `lumquat`.
- **Root cause:** `modules/features/overview.dashboard.json:125,133,180,226`
  reference `$host`, and `templating` (`:15`) never defines it.
- **Suggested fix:** either add a `host` query variable
  (`label_values(up{job="node"}, instance)`, multi, include All with
  `allValue: ".*"`), or drop the filter, since the Overview is meant to cover
  every host. Then make *Reporting* show reporting/expected
  (`sum(up{job="node"})` / `count(up{job="node"})`) rather than an average
  with a `-1` sentinel. Add a contract test that every `$var` used in an
  `expr` is defined in `templating`.

## F4 (BOX-348) — Podman panels group by a `name` label the exporter doesn't put on them

- **Status:** Confirmed
- **Category:** Bug
- **Affects:**
  - Containers: *Restarts in the last hour* (3), *Containers* table (10, all
    targets), *Container CPU* (20), *Container network throughput* (30),
    *Container restarts* (31), and the `$container` variable.
  - LLM: *Container memory for the model containers* (14), and its
    `$container` variable.
  - Overview: *Restarts (15m)* (23).
- **Evidence:**
  - `podman_container_state` series carry `id`, `pod_id`, `pod_name`,
    `instance`, `job` and `host`, and no `name`.
  - `count by (__name__)({__name__=~"podman_.*",name!=""})` returns only
    `podman_container_info` (7), plus network, pod and volume info. `name` lives
    only on the `_info` series.
  - The effect: `sum by (instance, name)(…)` collapses all 7 containers into
    one series per host. *Container CPU* returns `n=1` and *Container network
    throughput* `n=1`. The *Containers* table has 7 rows that can't be joined on
    `name`. `$container` resolves to nothing, so LLM panel 14's
    `name=~""` matches **all 7** containers instead of the model containers.
    Restart counts are a per-host max, not a sum across containers.
- **Root cause:** prometheus-podman-exporter puts `name` on
  `podman_container_info` only. The dashboards assume it is on every series.
- **Suggested fix:** in `modules/features/containers.dashboard.json` (`:51`,
  `:92`, `:112`, `:138-139`, `:152`, `:196-199`),
  `modules/features/llm.dashboard.json` (`:158`, `:221-224`) and Overview
  panel 23, join the name in:
  `… * on(instance, id) group_left(name) podman_container_info{job="podman"}`.
  The variables should query `label_values(podman_container_info{job="podman"}, name)`.
  A recording rule that adds `name` would be an alternative. Also check
  whether the exporter has a flag that puts `name` on every series, which
  would fix all of these at the source (the agent passes exporter flags at
  `observability-agent.nix:~104`).

## F5 (BOX-349) — VictoriaMetrics and vmagent are never scraped, so their dashboards are empty

- **Status:** Confirmed
- **Category:** Bug
- **Affects:**
  - *VictoriaMetrics - single-node* (`wNf0q_kZk`): 107/107 queries no data.
  - *VictoriaMetrics - vmagent* (`G7Z9GzMGz`): 108/110 queries no data.
  - Overview → *Metrics store* (62): no data.
- **Evidence:**
  - `label/job/values` lists: alertmanager, llama-qwen-35b-a3b, node, podman,
    storage2, storage2-exporter, victorialogs, vlagent, vmalert,
    vmalert-logs. There is no `victoriametrics` and no `vmagent`.
  - `vm_app_version` exists only for victorialogs, vlagent, vmalert and
    vmalert-logs. Both dashboards' `job` variables
    (`version=~"victoria-metrics-.*"` / `"^vmagent.*"`) resolve to nothing.
  - vmagent is active on calamansi and serves `/metrics` on `127.0.0.1:8429`
    (`vm_app_version{version="1.154.1"}`). Nobody scrapes it.
- **Root cause:** VictoriaMetrics is set to `prometheusConfig = { }`
  ("VictoriaMetrics is not also a scraper", `observability-host.nix:474-478`).
  The agent's scrape list (`observability-agent.nix:118-140`) and
  `alertingScrapeJobs` (`observability-host.nix:350-370`) have no job for
  either component. The comment at `observability-agent.nix:433-435` says the
  host's VictoriaMetrics scrapes vmagent's port. That is not true.
- **Suggested fix:** add a `vmagent` job to the agent's scrape list
  (`127.0.0.1:8429`, every agent host) and a `victoriametrics` job to
  `alertingScrapeJobs` (`127.0.0.1:8428`, observability host only). Use the
  same `rewriteInstanceTo` pattern as the others, and fix the comment. The
  Overview *Metrics store* panel and both vendored dashboards then light up
  unchanged.

## F6 (BOX-350) — Overview "Monitoring itself" links point at UIDs that don't exist

- **Status:** Confirmed
- **Category:** Bug
- **Affects:** Overview → *Monitoring itself* text panel (60)
- **Evidence:** the links are `/d/victoriametrics`, `/d/vmagent` and
  `/d/vmalert`. The provisioned UIDs are `wNf0q_kZk`, `G7Z9GzMGz` and
  `LzldHAVnz` (`/api/search`).
- **Root cause:** `modules/features/overview.dashboard.json:874` hardcodes
  guessed UIDs. The vendored dashboards keep their upstream UIDs.
- **Suggested fix:** point the links at the real UIDs, or rewrite the vendored
  JSON's `uid` when fetching it (`observability-host.nix:~146`) so the
  readable names become true. Extend the contract test that already checks
  dashboard links to cover these.

## F7 (BOX-351) — Overview *GPU temperature* reads the hottest sensor on any host

- **Status:** Confirmed
- **Category:** Bug
- **Affects:** Overview → *GPU temperature* (33)
- **Evidence:** the panel shows 58.85 °C. That value is
  `node_hwmon_temp_celsius{instance="calamansi", chip="nvme_nvme1", sensor="temp2"}`:
  a calamansi NVMe drive. calamansi has no GPU. lumquat's GPU is
  `chip_name="amdgpu"` (`node_hwmon_chip_names`).
- **Root cause:** `overview.dashboard.json:531` filters on
  `sensor=~"temp[0-9]+|…"`. Every hwmon sensor is named `tempN`, so the
  filter matches every chip on every host.
- **Suggested fix:**
  `max(node_hwmon_temp_celsius{job="node"} * on(instance, chip) group_left(chip_name) node_hwmon_chip_names{chip_name="amdgpu"})`.

## F8 (BOX-352) — LLM *KV cache* panels query a metric llama.cpp doesn't emit; `or vector(0)` hides it

- **Status:** Confirmed
- **Category:** Bug
- **Affects:** LLM → *KV cache in use* (6, reads `0`), *KV cache usage* (12, no data)
- **Evidence:** `llamacpp:kv_cache_usage_ratio` is not in
  `/api/v1/label/__name__/values`. The 15 `llamacpp:*` series that do exist
  include `n_tokens_max` and `n_busy_slots_per_decode`, but no KV ratio.
  The stat's `or vector(0)` turns "metric missing" into a plausible-looking 0%.
- **Root cause:** `modules/features/llm.dashboard.json:85-91,126-132` use the
  predicted metric set from `docs/lumquat-hardware.md`. This llama.cpp build
  doesn't emit that metric.
- **Suggested fix:** decide whether to drop the panels or derive an
  equivalent from the emitted metrics. Either way, remove `or vector(0)` from
  stats whose metric may be absent (panels 2-6 and Overview 32), so a missing
  metric reads "No data" rather than 0. The dashboard's own description
  promises exactly that.

## F9 (BOX-353) — Node Exporter Full: TCP and interrupt panels empty (collectors off)

- **Status:** Confirmed
- **Category:** Improvement (low)
- **Affects:** Node Exporter Full, both hosts: *TCP Stat Persistent*,
  *TCP Stat Transient*, *TCP Socket Queue*, *IRQ Detail*.
- **Evidence:** `node_tcp_connection_states` and `node_interrupts_total`
  don't exist. Both come from node_exporter collectors that are off by
  default (`tcpstat`, `interrupts`).
- **Suggested fix:** enable both in the node exporter's
  `enabledCollectors` (`observability-agent.nix`), or accept the gap.
  `interrupts` is high-cardinality; `tcpstat` is cheap.

---

## Checked and not broken

These were flagged by the sweep and turned out to be correct:

- **LLM throughput/queue stats read 0:** the model is idle.
  `increase(llamacpp:tokens_predicted_total[24h]) = 0`.
- **bifrost Growth = 0 and *Age of newest row* ≈ 52 h:** consistent with no
  traffic. `bifrost_logs_db_size_bytes` hasn't changed in 24 h. (Minor: the
  metric `bifrost_logs_db_oldest_row_age_seconds` measures the *newest* row,
  per `bifrost.rules.yaml:12-13`. The name is misleading but the panels use it
  correctly.)
- **vmalert dashboard no-data panels:** they all end in `> 0` or `< 1` and
  only return series when there are errors, missed evaluations or reloads.
  Zeros are healthy. Its datasource variable's saved value
  (`PAF93674D0B4E9963`) is stale but falls back to the default datasource.
- **Node Exporter Full zeros and hardware gaps:** error counters at 0. lumquat
  has no swap, no fan hwmon, no EDAC and no throttle counters; neither host has
  PSU sysfs entries.
- **storage2 (UNAS Pro):** all 13 queries return sane values.
- **Datasources:** VictoriaMetrics and VictoriaLogs health is OK. Alertmanager
  health returns `plugin.unavailable`. That is expected for a frontend-only
  datasource and matters only through F2 (BOX-346).
