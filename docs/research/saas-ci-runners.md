# SaaS CI runners: pricing and capabilities (BOX-425)

> Status: current. Background for `docs/adr/0009-forgejo-is-the-ci-control-plane.md`; the BOX-409 map is still open.

Research for the wayfinder map BOX-409. All prices were read from the vendor's own pages on **2026-12-10** unless stated. Pricing pages are marketing pages that change; re-check before committing money. Where a page did not state something, this document says "not stated" rather than guessing.

## Summary

- **Blacksmith's free tier is real**: 3,000 minutes per month per organization, but the unit is *x64 2-vCPU minutes*. ARM minutes count 0.625x, a 4-vCPU job counts 2x, and a macOS 6-vCPU minute counts 20x (so about 150 macOS minutes). Source: Blacksmith docs overview.
- **No SaaS provider documents Forgejo or Gitea support.** Every one is a GitHub App plus a `runs-on:` label (RunsOn: GitHub runner scale sets). If Forgejo becomes primary, SaaS runners from this list do not follow.
- **Cheapest per minute at small scale**: Ubicloud (about $0.00125 per 2-vCPU minute, 1,250 free minutes), then RunsOn (self-paid AWS spot, but a roughly $7/month control plane), then Namespace, Blacksmith and WarpBuild ($0.003 to $0.004), then GitHub and Depot ($0.006).
- **GitHub's own free plan is already about 2,000 2-core minutes** ($12 of included compute) on private repos, so at 2,000 minutes a month GitHub is free too. Speed and reliability, not price, are the case against it.

## Per-provider findings

### GitHub-hosted runners (baseline, including larger runners)

- **Free tier:** Free plan $12/month included compute, Pro $18, Team $18 (about 2,000 / 3,000 / 3,000 Linux 2-core minutes by dividing by $0.006; the minute figures are my arithmetic, the dollar figures are GitHub's). Public repos on standard runners are free. Source: [GitHub billing docs](https://docs.github.com/en/billing/concepts/product-billing/github-actions).
- **Linux x64 price/min:** 2-core $0.006; larger 4 $0.012, 8 $0.022, 16 $0.042, 32 $0.082, 64 $0.162. **ARM:** 2-core $0.005; larger 4 $0.008, 8 $0.014, 16 $0.026. Source: [Actions runner pricing](https://docs.github.com/en/billing/reference/actions-runner-pricing).
- **macOS:** standard $0.062/min; larger 12-core x64 $0.077; 5-core M2 Pro arm64 $0.102 (same page).
- **Concurrency:** standard jobs Free 20, Pro 40, Team 60, Enterprise 500. macOS: 5 on Free/Pro/Team, 50 on Enterprise. Larger runners Team/Enterprise 1,000. Source: [Actions limits](https://docs.github.com/en/actions/reference/limits).
- **Caching:** 10 GB per repository on every plan, cannot be raised (same page).
- **Larger runners need a Team or Enterprise plan** to draw from included compute, and require a payment method (billing docs); the page does not say whether Free/Pro can use them at all.
- **Non-GitHub:** n/a.
- **Self-hosted pricing risk:** GitHub announced a $0.002/min "platform charge" on self-hosted runners from 2026-03-01, then postponed it within days after backlash; the hosted-runner price cut did take effect on 2026-01-01. I found no 2026 source saying the charge returned. Relevant if the self-hosted option stays on GitHub's control plane. Sources: [GitHub changelog 2025-12-16](https://github.blog/changelog/2025-12-16-coming-soon-simpler-pricing-and-a-better-experience-for-github-actions/), [The Register](https://www.theregister.com/2025/12/17/github_charge_dev_own_hardware/).

### Blacksmith

- **Free tier:** "3000 x64 2vCPU minutes for free per month per organization." ([docs](https://docs.blacksmith.sh/blacksmith-runners/overview)) Confirms the operator's belief, with the unit caveat above. Whether a personal account counts as its own "organization" is not stated.
- **Price/min:** Ubuntu x64 2-vCPU $0.004; Ubuntu ARM $0.0025; Windows $0.008; sizes 2 to 32 vCPU (and 6/12 for macOS) ([pricing](https://www.blacksmith.sh/pricing)). Larger sizes scale linearly.
- **macOS:** M4 $0.08/min (pricing page); docs: smallest is 6 vCPU. Consistent with the 20x multiplier.
- **Concurrency:** "None. Blacksmith doesn't limit how many jobs or vCPUs you run at once." (docs). The pricing page lists "enterprise-grade concurrency" under Enterprise only, which sits oddly with the docs.
- **Caching:** no size allowance or base price listed for the standard cache; claims "4x faster cache downloads." Docker layer caching and sticky disks +$0.50/GB/month.
- **KVM:** yes, on x64 Linux runners only (docs). Useful for the nix-config disko install tests (BOX-405).
- **Non-GitHub:** not stated anywhere; requires the Blacksmith GitHub App and org-level runner registration. Treat as GitHub-only.
- **Reliability/speed:** the pricing page's savings figures assume a 2x faster runtime (vendor claim). Enterprise tier advertises a 99.9% SLA. The vendor blog lists postmortems for a platform-wide outage on 2026-07-21 and a US-west cooling-loss outage on 2026-08-13 (titles only read; [blog](https://www.blacksmith.sh/blog)). No independent benchmark found.

### Namespace

- **Free tier:** Developer plan $0/month, pay-per-use, with a 30-day trial (no card). No standing monthly free allowance is shown ([pricing](https://namespace.so/pricing)).
- **Linux x86 price/min:** 2 vCPU/4 GB $0.002 prepaid / **$0.003 overage** (Developer pays the overage rate, my reading); 4 vCPU/8 GB $0.004 / $0.006; 8/16 $0.008 / $0.012. Prepaid rates need the Team plan ($100/month, 100,000 unit minutes).
- **ARM:** "Linux on Apple Silicon" is 7x the unit rate: 2 vCPU/4 GB $0.014 prepaid / $0.021 overage (early access). Separate AmpereOne arm64 runners exist per the docs but have no listed price.
- **macOS:** 4 vCPU/7 GB $0.04 prepaid / $0.06 overage; 6/14 $0.06 / $0.09; 8/14 $0.08 / $0.12.
- **Concurrency:** plan-bounded in vCPU: Developer 32 Linux / 12 macOS vCPU; Team 64 / 24; Business 160 / 48 (pricing page).
- **Caching:** cache volumes (Developer $0.0048/GB-day storage, $0.002/GB-hour snapshots; some free on Team/Business). Caches shared across branches; can restrict writes to certain branches ([docs](https://namespace.so/docs/solutions/github-actions)).
- **KVM:** the public API has a `nested_virtualization` instance flag ([changelog 018](https://namespace.so/blog/changelog-018)); whether the managed GitHub runner exposes it is not stated.
- **Non-GitHub:** the GitHub runner setup page is GitHub-only. Namespace also sells general-purpose instances via API, so a self-managed Forgejo runner on Namespace compute is conceivable (my inference, not documented).
- **Reliability/speed:** no figures found on the pages fetched.

### Depot

- **Free tier:** none; Developer plan $20/month includes 2,000 minutes, Startup $200/month includes 20,000; $0.006/min after; 7-day trial, no card ([pricing](https://depot.dev/pricing), [docs](https://depot.dev/docs/github-actions/overview)).
- **Price/min:** base 2-vCPU Linux $0.006; larger sizes use minute multipliers (per-size table on the runner-types page, not read). Intel or Arm, 2 to 64 vCPU; ARM price not separately stated. Billed per second, rounded to whole minutes monthly.
- **macOS:** included on all plans; price not stated on the pages read.
- **Concurrency:** "No concurrency limits, cache size limits, or network limits."
- **Caching:** claims 10x faster; 25 GB (Developer) / 250 GB (Startup) pool shared with registry, $0.20/GB/month beyond.
- **Restrictions:** Depot GitHub Actions runners **only support repositories owned by GitHub organizations**, so `ashebanow/*` personal repos are excluded (hyprblue would not work). Depot CI (a separate product with its own engine reading `.depot/workflows/`) supports personal accounts and has no macOS or Windows ([overview](https://depot.dev/docs/ci/overview)).
- **KVM:** not mentioned.
- **Non-GitHub:** no documentation of GitLab/Forgejo support found. Depot CI runs GitHub Actions YAML but is driven from GitHub.
- **Reliability/speed:** "up to 3x faster", fresh single-tenant EC2 per job; vendor claims, no uptime figure on the page.

### Ubicloud

- **Free tier:** $2.50/month credit per account = 1,250 minutes at the standard 2-vCPU rate; card required ([docs](https://www.ubicloud.com/docs/github-actions-integration/quickstart)).
- **Price/min (x64 standard):** 2 vCPU $0.00125, 4 $0.0025, 8 $0.005, 16 $0.01, 30 $0.01875. Premium (Ryzen, "gaming CPUs"): 2 vCPU $0.002, 4 $0.004, 8 $0.008. **ARM64:** 2 vCPU/6 GB $0.00125, 4 $0.0025, 8 $0.005 ([pricing docs](https://www.ubicloud.com/docs/about/pricing)). The marketing page shows slightly different 2-vCPU figures ($0.0012 standard) and an internal contradiction in its hardware section; I use the docs table.
- **macOS:** none.
- **Concurrency:** not stated (docs refer to support).
- **Caching:** 30 GB free per repository, 100 GB with premium.
- **KVM:** not stated.
- **Non-GitHub:** GitHub App only; but the project is open source (AGPL) and Ubicloud VMs can be self-managed, which is the only listed route away from GitHub.
- **Reliability/speed:** "2x faster", benchmark screenshots only (Google XLS, Folly, Astrobee, PeerDB), no numbers or uptime claim. Premium falls back to standard when busy.

### RunsOn (bring-your-own AWS)

- **Cost model:** you pay AWS at spot prices, no markup, plus a licence. Control plane "from about $7 a month" paid to AWS. Example: x64 4-vCPU `m8a.xlarge` $0.0016/min vs GitHub $0.012 ([pricing](https://runs-on.com/pricing/)). A 2-vCPU price is not tabled; I estimate about $0.0008/min by halving.
- **Licence:** free for non-commercial OSS, non-profits and personal non-commercial projects, with a public link-back. Commercial: Starter EUR 300/year (under 50k jobs/month), Growth EUR 900, Scale EUR 1,800. 15-day trial.
- **Free tier:** the licence is free for personal/non-commercial use, but the AWS bill and control plane are never zero.
- **ARM:** yes (arm64 listed; price not tabled). **macOS:** not offered.
- **Concurrency:** one ephemeral runner per job; limits are your AWS quotas.
- **Caching:** S3 bucket in the control plane; no further detail.
- **KVM:** supported on x64 Nitro instances that expose nested virtualization (e.g. `c8i`, `m8i`); not arm64; docs advise against it for ordinary jobs ([docs](https://runs-on.com/docs/runners/capabilities/nested-virtualization/)).
- **Non-GitHub:** not stated; built on GitHub runner scale sets.
- **Reliability:** spot interruptions are a factor; no figures read.

### WarpBuild

- **Free tier:** none stated on the pricing page ("sign up without a credit card ... add a payment method when you reach the free usage limit"; the size of that limit is not given). A third-party comparison mentions a 7-day trial or $10 credit; unverified ([pricing](https://www.warpbuild.com/pricing)).
- **Price/min:** x64 2 vCPU $0.004, 4 $0.008, 8 $0.016, 16 $0.032; "xfast" 4 vCPU $0.006. ARM64 2 vCPU $0.003, 4 $0.006, 8 $0.012.
- **macOS:** M4/M5 Pro 6 vCPU $0.08/min, 12 vCPU $0.16. ARM only, no Docker, no nested virtualization; large fleets need support contact ([docs](https://www.warpbuild.com/docs/ci/cloud-runners)).
- **Concurrency:** no limit on parallel jobs (Linux/Windows); contact support for big macOS bursts.
- **Caching:** $0.20/GB/month, $0.0001 per write/restore operation; "unlimited" cache on Linux per docs. Free in BYOC.
- **KVM:** `nested-virtualization.enabled=true` label on Linux x64 only (docs).
- **BYOC:** bring your own AWS/GCP/Azure at $0.002/min.
- **Non-GitHub:** only GitHub Actions/GHES/GHEC mentioned.
- **Reliability:** 99.9% SLA is Enterprise only; no independent figures.

## Non-GitHub summary (Forgejo/Gitea path)

None of the seven providers documents Forgejo, Gitea or GitLab support; searches for each vendor plus Forgejo found nothing. Forgejo's runner docs say a non-official runner can pick up jobs if it speaks the same protocol, so a self-managed Forgejo runner on any rented VM or on RunsOn/Namespace-style raw compute is possible, but no vendor sells it as a product. The only open-source escape hatch is Ubicloud (AGPL, self-hostable). Decision implication: SaaS runners are a GitHub-era choice; Forgejo-primary favours self-hosting.

## Reliability and speed: the evidence is thin

All speed numbers ("2x", "3x", "10x caching", "7x price-performance") are vendor self-reports; none were backed by a methodology I could read. No independent uptime data was gathered. Blacksmith's own blog lists two 2026 postmortems, which is a sign of transparency and also that the SaaS layer has outages of its own. Measure on the real repos before trusting any multiplier.

## Illustrative monthly cost

**Illustrative only.** Assumes Linux x64, 2-vCPU-equivalent minutes, one account, no discounts, private repos, billing in whole minutes, GitHub Free plan allowance of $12 (2,000 minutes). The real workload is measured in BOX-422. Prices checked 2026-12-10.

| Provider (2-vCPU x64 rate) | Free allowance used | 2,000 min | 5,000 min | 15,000 min |
|---|---|---|---|---|
| GitHub standard ($0.006) | $12 (2,000 min) | $0 | $18 | $78 |
| Blacksmith ($0.004) | 3,000 min | $0 | $8 | $48 |
| Namespace Developer ($0.003 overage) | none | $6 | $15 | $45 |
| Depot Developer ($20 incl. 2,000, then $0.006) | in plan | $20 | $38 | $98 |
| Ubicloud standard ($0.00125) | 1,250 min | $0.94 | $4.69 | $17.19 |
| Ubicloud premium ($0.002) | 1,250 min | $1.50 | $7.50 | $27.50 |
| WarpBuild ($0.004) | none stated | $8 | $20 | $60 |
| RunsOn, personal licence (AWS ~$0.0008/min estimate + ~$7 control plane) | none | ~$9 | ~$11 | ~$19 |
| RunsOn, commercial Starter (add EUR 300/yr, about $27/month) | none | ~$36 | ~$38 | ~$46 |

Notes:
- The $25/month spike budget is met up to 15,000 minutes only by Ubicloud standard and RunsOn personal (about $19, never free); Blacksmith and Namespace reach it near 11,000 to 12,000 minutes.
- "Free most months" is met at 2,000 minutes by GitHub and Blacksmith (and Ubicloud, nearly).
- Free allowances may be per organization or account, so the `ashebanow` user and the `boxboworg` org could each draw one (Blacksmith: "per organization"); that is untested.
- Hardware payback: the two home servers already exist and are lightly loaded, so there is no purchase to pay back. At every workload above, the SaaS cost is $0 to about $100/month, so a dedicated hardware purchase would need a clearly bigger or faster workload to meet the one-year test.
- These costs assume 2-vCPU runners match the home hardware's speed. A faster runner that halves job time halves the billed minutes, which is how vendors claim larger savings.

## Open questions for BOX-426

1. Are `ashebanow/*` personal repos acceptable? Depot's runners exclude them.
2. Is KVM for BOX-405 needed? Only Blacksmith (x64), WarpBuild (x64), RunsOn (selected Nitro types) document it; Namespace has the API flag only.
3. Is Forgejo-primary realistic within a year? If so SaaS options lose their main advantage.
