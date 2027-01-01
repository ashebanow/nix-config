# CI headroom on calamansi and lumquat

> Status: current. Background for `docs/adr/0009-forgejo-is-the-ci-control-plane.md`; the BOX-409 map is still open.

Resolves BOX-423 (map BOX-409). Measured on 2026-12-10 from calamansi's VictoriaMetrics (`node` and `podman` jobs). The 30-day window the ticket asked for doesn't exist yet: the metrics start on **2026-11-27**, when observability came up. That gives **13 days**. Both hosts rebooted on 2026-12-08 during the disko adoption (BOX-413/414).

## Hardware

| | calamansi | lumquat |
|---|---|---|
| CPU | Intel i9-13900H: 6P + 8E cores, 20 threads | AMD Ryzen AI Max+ 395: 16 Zen 5 cores, 32 threads |
| Memory | 62 GiB (67 GB) + 9 GB swap | 128 GB unified with the GPU (124 GiB usable), **no swap** |
| GPU | — | Radeon 8060S iGPU. The GTT pool is capped at 106 GB (`ttm.pages_limit`); never used by CI |
| Disk | 2 TB NVMe root (1.88 TB free) + 500 GB NVMe `/srv/media` (empty, reserved for A/V processing) | 2 TB NVMe root, LUKS (1.66 TB free) |
| KVM | `kvm-intel` | `kvm-amd` |

## Usage over 13 days

5-minute samples. "Busy" excludes idle and iowait.

| Metric | calamansi p50 / p95 / p99 / max | lumquat p50 / p95 / p99 / max |
|---|---|---|
| CPU busy (threads) | 0.11 / 0.13 / 0.44 / **16.4** | 0.08 / 0.74 / 0.75 / 3.6 |
| iowait (threads) | 0.61 / 1.20 / 1.32 / 1.51 | 0.01 / 0.04 / 0.04 / 0.04 |
| Memory used (GB) | 2.9 / 3.1 / 3.3 / **11.5** | 68.9 / 72.5 / 72.5 / 72.9 |
| Swap used | 0 | — |
| load1 | 0.14 / 10.9 / 18.9 / 61.8 | 1.06 / 1.41 / 2.41 / 7.3 |
| Disk read (MB/s) | 0 / 0 / 0.04 / 5.7 | 0 / 0 / 0.04 / 115 (model load) |
| Disk write (MB/s) | 0.25 / 0.56 / 0.85 / 127 | 0.24 / 2.25 / 2.88 / 63 |
| Disk busy (io_time) | 12% / 19% / 20% / 21% | 1% / 4% / 4% / 5% |
| PSI cpu / io / mem | 0 / 10–20% / 0 | 0 / 0 / 0 |

Disk-space change over the window: calamansi used about 6 GB more (metrics, logs, store). lumquat freed 134 GB, from models being removed.

## What the spikes were

**calamansi.** Every large number falls on 2026-12-07, a maintenance day: the December flake update, container bumps, the new media disk and deploys.

- CPU reached 16.4 threads in one 5-minute sample, and 6.7 threads as a 15-minute average (20:30 UTC).
- Writes reached 70–127 MB/s.
- Memory peaked at 11.5 GB.
- From about 00:30 to 23:00 UTC, `node_procs_blocked` sat at 9–33 processes stuck in uninterruptible (D) state. That alone explains the load average of up to 61 with almost no CPU use. It cleared at the 2026-12-08 reboot and has been 0 since.

Outside that day, calamansi uses at most 0.8 threads (15-minute average) and 6.6 GB.

**No observability catch-up spike is identifiable in the window.** No vmagent backlog replay or log-archive catch-up stood out. The 12-07 numbers are an upper bound on maintenance, not a measured catch-up. One more oddity: calamansi has a steady ~0.6–1.3 threads of iowait and 10–20% I/O pressure while the disk is only 12–20% busy. That's small, but unexplained; most likely it's fsync-heavy small writes from VictoriaMetrics, VictoriaLogs and the archive.

**lumquat.** The current model, `qwen-35b-a3b`, holds **62 GB of GTT**. The page cache adds about 38 GB, mostly the model file, and it can be evicted.

- The containers (bifrost, openwebui, memory, the qwen container) use 4.5–9 GB together.
- CPU never went above 3.6 threads; inference runs on the GPU.
- The one model reload (2026-12-02 02:15 to 02:30 UTC) emptied GTT and refilled it to 62 GB within one 15-minute step. Disk reads during it averaged 38 MB/s, with 5-minute peaks of 115 MB/s.
- The reload freed and then refilled memory; there was no point where the old and new models were both loaded.

## CI budgets under hard limits

A "slot" is one job sized like a GitHub-hosted runner: **4 threads, 10 GB RAM and 50 GB scratch**. That's enough for a hyprblue buildah image build, the heaviest job in the workload research (`docs/research/ci-workload.md`).

### calamansi: 3 slots

- **CPU:** a hard cap of 12 of 20 threads (`CPUQuota=1200%`) with a low `CPUWeight` (e.g. 20 against 100). Observability then gets CPU first even inside the cap, and keeps 8 threads that CI can't touch. Its worst case observed was a 16-thread spike, but at a 0.8-thread sustained level.
- **Memory:** `MemoryMax=32G`, with `MemoryHigh` a little below it. That leaves about 30 GB for observability, almost 3× its 11.5 GB peak, plus the 9 GB swap as a buffer.
- **Disk:** caches and scratch on the root NVMe, capped at **400 GB**, a fifth of the 1.88 TB free. `/srv/media` stays out, since it's for A/V. CI's I/O goes through the same disk as VictoriaMetrics and VictoriaLogs, so it gets a low `IOWeight`. The existing 10–20% I/O pressure is the thing to watch.
- **Jobs at once:** 3.
- **During a catch-up spike:** the weights let observability take CPU and I/O back. CI jobs slow down but don't fail, and nothing is killed, because memory isn't the contended resource there.

### lumquat: 1 slot under the model ceiling, more if CI yields to model loads

What limits CI here is the memory pool the GPU shares, not CPU.

- **Ceiling-safe budget:** reserve the full 106 GB GTT pool for models. That's the documented budget: a Q8 256K-context Qwen at about 89 GB, plus KV-cache headroom. What's left is about 18–22 GB. The OS and containers already take up to 9 GB, so a static, always-safe CI limit is **1 slot: 8 threads and `MemoryMax=10G`**, with about 100 GB of disk for caches.
- **Today's reality:** the loaded model uses 62 GB, so about 60 GB is available. Borrowing it is safe only if CI **yields before a model load**, by draining or pausing the CI slice before a bigger model is swapped in. lumquat has no swap, so a load that doesn't fit means the OOM killer runs. If CI borrows at all, it needs `OOMScoreAdjust=1000` so CI dies first, never `llama-server`.
- **CPU:** plenty is idle, but unmeasured. On a unified-memory APU, CPU-heavy builds compete with token generation for the same ~256 GB/s of memory bandwidth. **How much CI slows llama.cpp hasn't been measured.** It needs a throughput test (llama `tokens/s` with and without a parallel build) before lumquat gets more than one slot.
- **During a model load:** 15 minutes of full GTT churn and up to 115 MB/s of reads. With the 1-slot limit nothing collides. With borrowed slots, CI has to be paused for the load.

## Total

| | Jobs at once | CPU | RAM | Cache/scratch disk |
|---|---|---|---|---|
| calamansi | 3 | 12 threads (low weight) | 32 GB | 400 GB |
| lumquat, ceiling-safe | 1 | 8 threads | 10 GB | 100 GB |
| **Both** | **4** | | | |

The workload peaked at 6 jobs at once, almost always fewer. A hyprblue daily run is three jobs, which calamansi takes alone. Volume is about 1,000–1,400 minutes a month, growing 20% a year, against roughly 170,000 slot-minutes a month across both hosts. Capacity isn't the constraint; queueing at peaks, the limits and lumquat's bandwidth question are.

## Gaps for later tickets

- A real observability catch-up spike hasn't been seen. It could be provoked (pause vmagent's remote-write for an hour, then release it) or simply watched for.
- 13 days of history, not 30.
- The llama.cpp throughput test under a parallel CI build, on lumquat.

## Operator corrections (2026-12-10)

**Catch-up spikes.** Calamansi's catch-up spikes were real, but they came from recovery work: after a bug, the stack was rebooted and scripts reprocessed a backlog of data. That is operational repair, not the observability platform's steady-state behavior, so there's nothing to provoke or measure as a platform property. The calamansi budget doesn't change, because the low CPU and I/O weights already make CI give way to any such repair run. The "provoke a catch-up spike" gap above is dropped.

**lumquat's model reservation can come down.** The 106 GB GTT pool is far more than models use in practice (62 GB today). The operator is willing to cut the reservation to 96 GB or 88 GB, which is a `ttm.pages_limit` and `amdgpu.vis_vramlimit` change (see `docs/lumquat-hardware.md`). That's about 124 GiB usable, minus the model reservation, minus about 12 GB for the OS and containers:

| Model reservation | Left for CI | lumquat slots | Fits the planned Q8 256K Qwen (~89 GB)? |
|---|---|---|---|
| 106 GB (today) | ~6–10 GB | 1 (tight) | yes, with ~17 GB of KV headroom |
| 96 GB | ~16 GB | 1 full, or 2 at 8 GB | yes, with ~7 GB of KV headroom |
| 88 GB | ~24 GB | 2 full | **no**: a context or quant trade-off would be needed |

With either cut, CI gets a static limit that is safe without a drain-before-model-load hook, as long as models stay within the new reservation. The memory-bandwidth question (how much CI slows llama.cpp) is still open and still gates anything beyond one slot.
