# Overflow autoscaler for Forgejo runners

> Status: current. Background for `docs/adr/0009-forgejo-is-the-ci-control-plane.md`; the BOX-409 map is still open.

Resolves BOX-435 (map BOX-409)

Researched 2026-12-10. Legend: **[S]** = stated by the cited primary source; **[E]** = my estimate; **[I]** = my inference; **[2nd]** = secondary source (search-engine summary or third-party), verify before spending money. Several pricing pages (Scaleway, parts of OVH) returned HTTP 403 to the fetch tool, so those numbers are weaker.

## Recommendation (short)

- **Autoscaler:** `benoitc/forgejo-autoscale-runner` for the pilot. It is the only maintained-looking tool with validated providers that creates one ephemeral VM per job and injects cloud-init. It is young: v0.2.0 on 2026-06-15, about 6 months stale today. Writing our own is a fallback (about 1-2 days, [E]).
- **Provider:** OVHcloud Public Cloud first. It is validated by the autoscaler's author. It bills per second (the cheapest model for short jobs). Outbound traffic is included. Hetzner is the second pilot and is not validated. Scaleway is the most expensive and bills whole hours.
- **Biggest open risk:** the "cloud runners share the local runners' label" design runs against Forgejo's own guidance (disjoint label sets for ephemeral and persistent runners). It must be tested first (pilot step 1).

## 1. forgejo-autoscale-runner

Source: https://codeberg.org/benoitc/forgejo-autoscale-runner (README, `configs/example.yaml`, `docs/configuration.md`, `docs/providers/hetzner.md`, releases page).

| Item | Finding |
|---|---|
| License | MIT, "Copyright (c) 2026 Benoit Chesneau" [S] |
| Language | Go (99.2%) [S] |
| Activity | 30 commits on `main`. Last commit `bb3e4e615a` (merge of PR #1) on 2026-06-15. Releases v0.1.0 and v0.2.0 both on 2026-06-15 [S]. I could not see later activity (the commits page was bot-blocked), so treat it as about 6 months quiet. This is a single-maintainer project [I]. |
| Polling | Each "tick", the controller reads instance-wide demand (`GET /api/v1/admin/actions/runners/jobs`, status `waiting`) and capacity (`GET /api/v1/admin/actions/runners`, idle/active). `reconcile_interval` is 15s in the example config [S]. |
| Scale up | Registers an ephemeral runner (`POST .../runners`), bakes the credential into cloud-init and creates a VM [S]. |
| Scale down | Deletes VMs idle past `max_idle_time`, finished ephemeral VMs, and VMs that never booted [S]. |
| Pool modes | `ephemeral` (one fresh VM per job, destroyed afterward; `capacity_per_instance=1`) or `warm` (keeps `min_idle` ready) [S]. |
| Scope and token | `forgejo.scope` is `admin` (site-admin PAT in `FORGEJO_TOKEN`, sees all jobs), `org:<name>` or `user`. `repo` scope is rejected [S]. |
| Where it runs | Docker (`deploy/docker-compose.yml`) or a systemd unit. It exposes `/healthz` and `/metrics` (Prometheus) on `metrics_addr` [S]. It only needs outbound API access to Forgejo and the cloud, so it can run on calamansi (the tailnet-only Forgejo host) [I]. |
| Job execution | Docker containers on the VMs, via `docker://` labels. `host` and `lxc://` backends also appear in the label syntax [S]. |
| Key config | `max_instances`, `max_idle_time`, `scale_throttle` (default 10 VMs per tick), `labels: ["name:docker://image"]`, per-provider `settings` (location in the provider, server type and image in the pool `instance`) [S]. |
| Cloud-init hooks | `cloud_init.install_docker` (bool; set false for pre-baked images), `ssh_authorized_keys`, and `extra`, "a string appended verbatim as a runcmd step". The runner binary is always installed with checksum verification [S]. |

**Providers and validation** [S, README and provider docs]:

| Provider | Status |
|---|---|
| Scaleway | "live-validated end to end against Forgejo 15 + forgejo-runner 12.11.1" |
| OVH (via OpenStack) | same live validation |
| Hetzner | Re-checked: implemented with hcloud-go v2, added in a commit on 2026-06-14, and the provider doc says "Implemented but not live-tested". Server types such as `cx22` or `cax11`; images such as `ubuntu-24.04` |

**Gaps and risks for our design:**

1. **Label handling is undocumented.** The README says demand is instance-wide and does not say how waiting jobs map to pools, or how persistent local runners with the same labels are treated [S: README silent]. It also does not mention `one-job --handle` [S: silent]. Forgejo's guidance is to use disjoint label sets for ephemeral and persistent runners, and the autoscaler must ignore the persistent label (https://aahlenst.dev/blog/autoscaling-forgejo-runner/, dated 2026-04-12 [S]). A shared-label design needs `--handle` (or equivalent) so a cloud runner only takes its intended job [I]. Test this before committing (pilot step 1).
2. **Spurious boots [I].** No grace period before booting is documented, so a job that would have been picked up by a local slot within seconds could still trigger a VM. Cost is small, but it works against a $0 goal.
3. **Tailnet-only Forgejo [I].** Cloud-init must bring up Tailscale before `forgejo-runner` starts, and the runner's Forgejo URL must be the tailnet name. `cloud_init.extra` is appended as a runcmd step, but the ordering relative to the runner start is not documented. We may have to patch the template or fork. The tool's cloud-init also runs the upstream Docker convenience script, which needs internet egress from the VM (fine, only Forgejo is tailnet-only).
4. **Forgejo-side caveats** (same blog post [S]): a `waiting` job may be blocked by a concurrency group; deleted runners remain in the DB; there is no runner-only token scope. Ephemeral runners can linger forever without a job (https://forgejo.org/docs/latest/admin/actions/security/ [S]). The autoscaler's reaping covers this.
5. **Image choices.** NixOS is not an official image on Hetzner (the Hetzner FAQ lists no NixOS image [S]). Snapshots can be used as source images, but "snapshots taken from systems installed via rescue system may not work with cloud-init" [S] (https://docs.hetzner.com/cloud/servers/faq/). For the pilot, use stock Ubuntu/Debian with cloud-init. Baking a custom image (Tailscale + Docker + runner pre-installed, `install_docker: false`) is an optimization to cut boot time [I].

## 2. Other options

- **fj-bellows** (https://github.com/kreatoo/fj-bellows, a fork of hstern/fj-bellows; https://hub.docker.com/r/henrystern/fj-bellows). MIT. Linode is the only implemented provider; AWS/GCP/Azure are only mentioned as possible. It has a nice design for hourly-billed clouds (holds a VM until `creation + N*hour - 5 min` so idle capacity you already paid for is reused) and injects a pre-pinned SSH host key via cloud-init. Requires Forgejo >= 15.0 and forgejo-runner > 12.5. Provider interface is in-tree, so adding Hetzner (hourly rounding) would be natural, but that is our own development. [S, README]
- **KEDA Forgejo scaler** (https://keda.sh/docs/2.18/scalers/forgejo/): needs Kubernetes, ruled out earlier.
- **Homelab example:** https://github.com/afreidah/munchbox/pull/272 replaces a permanent runner with on-demand dispatches (register, `forgejo-runner one-job --wait`, exit). A single-operator setup, useful as a reference, not a general tool [S via search summary].
- **Reference design:** the Forgejo author's blog (https://aahlenst.dev/blog/autoscaling-forgejo-runner/) and example repo https://codeberg.org/aahlenst/autoscaling-example. Forgejo docs: https://codeberg.org/forgejo/docs/pulls/1575 (one-job and ephemeral docs). Runner PR: https://code.forgejo.org/forgejo/runner/pulls/1122.
- No other Hetzner-capable Forgejo autoscaler turned up in search [S: searched GitHub/Codeberg results via web search; absence is not proof].

**Writing a minimal one ourselves [E: 1-2 days, 150-300 lines in Go or Python; about half a day for a shell prototype using the `hcloud`, `ovh`/`openstack` or `scw` CLI].** The loop per the Forgejo blog [S]:

1. Poll `GET /admin/actions/runners/jobs?labels=<runs_on labels>` for `waiting` jobs. The query labels must include all of the job's `runs_on` labels.
2. Count live cloud VMs and idle local runners. Decide how many to boot, with a short grace period so local slots get first pick.
3. `POST .../actions/runners {"ephemeral": true}` per VM, then create the VM with user-data that installs Tailscale, runs `tailscale up --auth-key ... --advertise-tags=tag:ci-cloud`, then `forgejo-runner one-job --handle <handle> --wait ...`.
4. Reap VMs for finished or lingering runners; tag VMs with a label for orphan sweeps.

The main extra value of owning it: label routing (overflow vs `big-N`), a boot grace period, and Tailscale ordering. The main cost: maintenance of the glue against a fast-moving Forgejo API.

## 3. Providers

### Billing and API summary

| | Hetzner Cloud | Scaleway | OVHcloud Public Cloud |
|---|---|---|---|
| Granularity | Hourly, always rounded up; a few minutes costs 1 h; bill capped at monthly price. Stopped servers still billed; delete to stop. [S] https://docs.hetzner.com/cloud/billing/faq/ | CPU instances billed per hour of uptime incl. startup (GPU per minute) [2nd, FAQ ~1 year old] https://www.scaleway.com/en/docs/instances/faq/ | Per second for hourly instances (Gen 3 B3/C3/R3 are hourly-only) [S] https://docs.us.ovhcloud.com/en/public-cloud/cross-functional/public-cloud-billing. A "1-minute minimum" appeared in a search summary but not on the fetched page [2nd] |
| Delete stops billing | Yes (stopped does not) [S] | Not verified | Yes (stopped does not) [S] |
| Egress | 20 TB included on EU CCX23 (up to 50 TB on CCX53); US/SG lower; overage billed in 100 MB blocks, about EUR 1/TB [2nd for the price] https://www.hetzner.com/cloud/general-purpose/ | Not verified (bandwidth caps per instance type only) [2nd] | Included except Singapore, Sydney, Mumbai (1 TB/project there) [S] https://us.ovhcloud.com/public-cloud/prices/ |
| Public IPv4 | Part of server | Flexible IP billed separately [E, not verified] | Not included by default: $0.00319/h [S] |
| Images | Stock Ubuntu/Debian etc. with cloud-init datasource; no NixOS image listed; snapshots can be source images [S] | Ubuntu/Debian with cloud-init [not verified] | Ubuntu/Debian via OpenStack [not verified] |
| Boot to SSH-ready | Not documented [S: FAQ silent]. [E] 30-60 s VM + 1-3 min cloud-init with Docker install | Not documented. [E] similar | Not documented. [E] similar or slower (OpenStack) |
| Account/API setup | Console project + API token (read/write). New accounts have default resource limits; raising them needs 1 month as customer plus first paid invoice; ports 25/465 blocked [S] https://docs.hetzner.com/cloud/servers/faq/ | Project + API key + organization [not verified] | Public Cloud project + OpenStack user (autoscaler uses OpenStack API); instance quotas for new projects may block the large flavors [I, unverified] |
| Autoscaler validation | Not live-tested [S] | Live-validated [S] | Live-validated [S] |

### Prices (excl. VAT)

Hetzner: https://www.hetzner.com/cloud/general-purpose/ and https://www.hetzner.com/cloud/regular-performance/ [S]. Every plan showed "currently unavailable" on the fetched pages, which may be a capacity or ordering state. Verify that you can actually create servers before relying on Hetzner.

| Need | Hetzner dedicated vCPU (CCX) | Hetzner shared (CPX), EU | Scaleway POP2 [2nd] | OVH Gen 3 [S] https://us.ovhcloud.com/public-cloud/prices/ |
|---|---|---|---|---|
| overflow, 4 vCPU/16 GB | CCX23: EUR 0.1178/h | CPX32 (4/8 GB): EUR 0.0489/h; no 4/16 shared type | POP2-4C-16G: EUR 0.147/h | b3-16 (4 vCore/16 GB): $0.1208/h |
| big-8 | CCX33 (8/32): EUR 0.1891/h | CPX42 (8/16): EUR 0.0953/h | POP2-8C-32G: EUR 0.29/h | c3-16 (8 vCore/16 GB): $0.2154/h |
| big-16 | CCX43 (16/64): EUR 0.3766/h | CPX62 (16/32): EUR 0.1779/h | POP2-16C-64G: EUR 0.59/h | c3-32 (16/32): $0.4307/h; b3-64 (16/64): $0.4829/h |
| big-32 | CCX53 (32/128): EUR 0.7267/h | none | POP2-32C-128G: EUR 1.18/h | c3-64 (32/64): $0.8616/h |

Scaleway figures come from a web-search summary of its FAQ and pricing pages (https://www.scaleway.com/en/docs/instances/faq/, https://www.scaleway.com/en/pricing/virtual-instances/); the pages themselves returned 403. Treat as approximate; the same summary noted other sources differing slightly.

Hetzner monthly caps (not relevant at our usage): CCX23 EUR 86.49 (NBG1) and CCX43 EUR 276.49 (NBG1).

## 4. Tailscale

- **Auth keys:** https://tailscale.com/kb/1085/auth-keys [S]. Options: one-off or reusable, ephemeral (inactive nodes removed automatically), pre-approved, tags. Expiry is 1-90 days, default 90. An expired key does not remove devices it already authorized. Tagged devices have node-key expiry disabled by default. An OAuth client with the API can mint keys programmatically.
- **Tags:** https://tailscale.com/kb/1068/tags [S]. Define in `tagOwners`; a key with tags makes the device take that tag identity. Without tags the device would become owned by the key creator, which we must avoid.
- **Practical consequence [I]:** the autoscaler has no per-VM key minting, so we would put one reusable + ephemeral + pre-approved key tagged `tag:ci-cloud` into `cloud_init.extra`, rotated at least every 90 days. That key is visible in provider user-data metadata; its blast radius is limited by the ACL below. Minting a fresh key per VM via the OAuth client would be better but requires custom glue (or our own autoscaler).
- **Free (Personal) plan limits:** https://tailscale.com/pricing [S]: 6 users, 3 ACL groups, 50 tagged resources included then $1/month each, and **1,000 ephemeral-resource minutes per month**; an ephemeral device present more than 4 hours counts as a tagged resource instead. At our volume (about 240 min/month with boot overhead [E]) we stay inside the pool. Confirm the exact plan terms for the account in use.
- **ACL example** (syntax adapted from the KB examples; hosts and ports are placeholders):

```json
{
  "tagOwners": {
    "tag:ci-cloud": ["autogroup:admin"],
    "tag:ci-forge": ["autogroup:admin"],
    "tag:ci-cache": ["autogroup:admin"]
  },
  "acls": [
    { "action": "accept", "src": ["tag:ci-cloud"],
      "dst": ["tag:ci-forge:443", "tag:ci-cache:443,5000,8080"] }
  ]
}
```

  Tag calamansi's Forgejo and caches with `tag:ci-forge` and `tag:ci-cache` (or use host aliases). There is no rule allowing traffic from `tag:ci-cloud` to anything else, and none from it to user devices, so the default-deny applies [I]. Tags cannot be "joined" in rules, so use composite tags if a host has several roles [S].

## 5. Cost estimate

Workload: 10 overflow jobs x 10 min on 4 vCPU/16 GB, plus 4 big-16 jobs x 20 min. Ephemeral, one VM per job (no reuse), so each job pays its own rounding. **[E]** boot/setup overhead of about 4 min per VM, billed on top of the job time. Prices from section 3; EUR and USD are not converted. All figures are excl. VAT.

| Provider (instances used) | Billing effect | Overflow (10 jobs) | Big-16 (4 jobs) | Total/month |
|---|---|---|---|---|
| **Hetzner** CCX23 + CCX43 | Hourly round-up: each job = 1 h | 10 x 0.1178 = EUR 1.18 | 4 x 0.3766 = EUR 1.51 | **EUR 2.69** |
| Hetzner, if it billed per minute (comparison) | 10 x 14 min; 4 x 24 min | EUR 0.27 | EUR 0.60 | EUR 0.87 |
| **Scaleway** POP2-4C-16G + POP2-16C-64G | Hourly | 10 x 0.147 = EUR 1.47 | 4 x 0.59 = EUR 2.36 | **EUR 3.83** |
| **OVH** b3-16 + c3-32 | Per second: 140 min and 96 min | 140/60 x 0.1208 = $0.28 | 96/60 x 0.4307 = $0.69 | **$0.97** (plus about $0.01 for IPv4 hours if needed) |
| OVH if 1-min minimum and zero overhead | 100 min and 80 min | $0.20 | $0.57 | $0.77 |

Effects to note:
- All three are far under the $25 spike budget. Even a 10x month is about EUR 27 on Hetzner, EUR 38 on Scaleway and about $10 on OVH [E].
- Hourly clouds punish short jobs: a 10-minute job on Hetzner/Scaleway costs the same as a 60-minute one. fj-bellows' hold-until-:55 approach reclaims that waste when jobs cluster; a one-VM-per-job design does not [I].
- Hetzner traffic: pulling from calamansi is inbound; outbound traffic (artifacts back to Forgejo) is far below the 20 TB included [I].
- Ephemeral Tailscale minutes (about 240/month) fit the free 1,000-minute pool [E].
- "Monthly spend ideally $0" cannot hold in months with any cloud job, but typical months with no overflow cost nothing on all three providers because instances are deleted after use. Watch for orphaned VMs; reaping failures are the real cost risk (a forgotten CCX43 is about EUR 276/month on Hetzner) [E from cap prices].

## Pilot plan

**Preconditions:** Forgejo 15+ and forgejo-runner 12.8+ [S, per blog and fj-bellows requirements]; admin PAT dedicated to the autoscaler, stored in the existing secrets workflow.

1. **Label-sharing test on calamansi, no cloud (half day).** With the 3 local slots occupied, register an ephemeral runner with a label that matches a waiting job and run `forgejo-runner one-job --handle <h> --wait` on calamansi. Confirm that (a) the ephemeral runner takes only its handle's job, (b) local runners and ephemeral runners sharing a label do not steal each other's jobs, (c) the `runners/jobs?labels=` query filters as expected. If sharing fails, fall back to labels `linux-cloud` and `big-N` that are disjoint from local labels, and have workflows that can overflow use a multi-label strategy or accept manual `runs-on` selection.
2. **OVH account and project (half day).** Create a Public Cloud project, an OpenStack user with a minimal role, and check instance quotas for b3-16 and c3-32. If quotas block, request an increase or use Hetzner instead.
3. **Tailscale prep (1 hour).** Add `tag:ci-cloud`, `tag:ci-forge`, `tag:ci-cache` and the ACL above. Create one reusable, ephemeral, pre-approved, tagged auth key with a 90-day expiry. Confirm from a throwaway VM that only the allowed hosts and ports are reachable.
4. **Run the autoscaler on calamansi (half day).** Deploy `forgejo-autoscale-runner` with an ephemeral pool, `max_instances: 2`, a short `max_idle_time`, scope `admin`, and the OVH provider; Tailscale install and `tailscale up` go in `cloud_init.extra`. Set the Forgejo URL to the tailnet name. First verify with `-dry-run`. If the Tailscale-before-runner ordering fails, patch the template in a fork.
5. **Overflow label, then big-iron label.** Pool A: the shared overflow label. Pool B: `big-8`/`big-16`/`big-32` as separate pools with the matching flavors (c3-16, c3-32, c3-64). Gate pool B behind `max_instances: 1`.
6. **Provider bake-off.** Repeat steps 2 and 4 on Hetzner (type CCX23/CCX43, `ubuntu-24.04`) to confirm the unvalidated provider works and to measure its boot time; keep it only if OVH quotas or onboarding is a problem.
7. **Hardening.** A budget alert in each provider console; a nightly job (or `just` recipe) that lists VMs by the autoscaler's label and tailnet nodes tagged `tag:ci-cloud` older than 2 hours; scrape the autoscaler's `/metrics`.

**Success criteria:**
- Overflow job starts on a cloud runner within 5 minutes of queuing when all local slots are busy (boot time is an estimate; record the real figure).
- With a free local slot, no VM is created in at least 10 consecutive jobs (no spurious boots).
- A `big-16` job runs only on a cloud runner and completes; the same label never runs on a local runner.
- Cloud VMs can reach only Forgejo and cache hosts (negative test from a VM: connections to other tailnet hosts fail).
- After every test, zero VMs and zero `tag:ci-cloud` nodes remain within 15 minutes.
- Measured monthly cost for the test month is at most the estimates above (about EUR/USD 1-4) and under $25 even with deliberate spikes.
- Decision point: if steps 1 or 4 fail in ways that need more than about 2 days of patching, switch to writing the minimal controller described in section 2.

## Source list

- https://codeberg.org/benoitc/forgejo-autoscale-runner (README, docs, releases)
- https://github.com/kreatoo/fj-bellows and https://hub.docker.com/r/henrystern/fj-bellows
- https://aahlenst.dev/blog/autoscaling-forgejo-runner/
- https://forgejo.org/docs/latest/admin/actions/security/ , https://forgejo.org/2026-04-release-v15-0/
- https://keda.sh/docs/2.18/scalers/forgejo/
- https://www.hetzner.com/cloud/general-purpose/ , https://www.hetzner.com/cloud/regular-performance/ , https://docs.hetzner.com/cloud/billing/faq/ , https://docs.hetzner.com/cloud/servers/faq/
- https://www.scaleway.com/en/docs/instances/faq/ , https://www.scaleway.com/en/pricing/virtual-instances/ (search summaries only)
- https://us.ovhcloud.com/public-cloud/prices/ , https://docs.us.ovhcloud.com/en/public-cloud/cross-functional/public-cloud-billing
- https://tailscale.com/kb/1085/auth-keys , https://tailscale.com/kb/1068/tags , https://tailscale.com/pricing
