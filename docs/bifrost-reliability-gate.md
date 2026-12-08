# Bifrost reliability gate

Documented, repeatable proof that the bifrost gateway survives the conditions
that made LiteLLM unusable. This is the go/no-go for pointing clients at it
(BOX-135). A smoke test passed on LiteLLM too — the failures were size- and
duration-dependent, so the gate reproduces those specifically.

## Running it

```
just reliability-gate                       # against https://ai.fluffy-walleye.ts.net
just reliability-gate https://other.host    # against another deployment
scripts/bifrost-reliability-gate.py --only long-sustained-stream,tool-roundtrip-deepseek
```

Exit code is 0 only if every selected check passes. Stdlib only, no deps.
Run it after a bifrost version bump, a config change, or whenever something
feels off.

## Checks

| name | what it reproduces | notes |
|---|---|---|
| `stream-body-over-12kb` | Streaming completion with an ~18 KB request body; the only instruction is at the tail. LiteLLM truncated the body at ~12 KB so the tail was lost. | Local model. ~10 s. |
| `prompt-100k-tokens` | A ~130 K-token prompt to the local model; asserts `prompt_tokens ≥ 90 K` so a truncated prompt is caught. | Local model. **~10–12 min** — prefill on this box is ~160 tok/s. The gateway's per-provider timeout is sized for prompts near qwen's full 256 K context, well beyond this. |
| `long-sustained-stream` | A multi-minute generation streamed to completion; asserts `[DONE]` with no silent gap > 30 s. LiteLLM hung mid-stream / tore the connection down. | Local model. ~5 min. |
| `tool-roundtrip-anthropic` | Forced `get_weather` tool call → tool result fed back → final answer that used it, through the native Anthropic provider. | Remote. ~3 s. |
| `tool-roundtrip-deepseek` | Same round trip through the DeepSeek provider. | Remote. ~2 s. |
| `tool-roundtrip-deepseek-thinking` | Same round trip with thinking explicitly on (`reasoning_effort: high`) and the assistant's reasoning replayed on the follow-up turn. Asserts reasoning actually came back. Uses a prompt that needs thought (resolve the city, then call the tool) and retries turn 1 up to 10 times, because DeepSeek's thinking is adaptive and skips trivial turns. | Remote. ~2 s, more on retries. |

## Run log

### 2026-12-07 — bifrost v2.8.0 — **7/7 PASS**

Full run on lumquat after the v2.3.0 → v2.8.0 upgrade (PR #75), qwen freshly restarted
by the same switch.

| check | result | detail |
|---|---|---|
| `attribution` | **PASS** | log row attributed to `gate` (`virtual_key_id=vk-gate`) |
| `stream-body-over-12kb` | **PASS** | 18 KB body, 115 chunks, 20.6 s |
| `prompt-100k-tokens` | **PASS** | 527 KB body, 120 022 prompt_tokens, `finish=length`, 816 s cold; 8 s re-run warm |
| `long-sustained-stream` | **PASS** | 3992 chunks, 15 735 chars, 335 s, max gap 0.5 s |
| `tool-roundtrip-anthropic` | **PASS** | tool_call → result → "18°C" |
| `tool-roundtrip-deepseek` | **PASS** | reasoning 48 chars, tool_call → result → "18°C" |
| `tool-roundtrip-deepseek-thinking` | **PASS** | reasoning 78 chars, tool_call → result |

**`prompt-100k-tokens` timing depends on llama-server's prompt cache, not the gateway.**
The check sends the same prompt every run, so a slot that still holds it reuses the KV
prefix. Cold, with qwen just restarted, it took 816 s, the true ~160 tok/s prefill. An
immediate re-run took 8 s. The 205 s in the 2026-10-17 entry was therefore a partial
cache hit, not a faster stack. Compare runs only from the same cache state.

### 2026-10-17 — bifrost v2.3.0 — **7/7 PASS**

Full run on lumquat after the upgrade, with dashboard auth on; the thinking check was
re-run alone after its fix (`0374837`) and passed.

| check | result | detail |
|---|---|---|
| `attribution` | **PASS** | log row attributed to `gate` (`virtual_key_id=vk-gate`), read via `/api/logs` as the dashboard admin |
| `stream-body-over-12kb` | **PASS** | 18 KB body, 239 chunks, 19.6 s |
| `prompt-100k-tokens` | **PASS** | 527 KB body, 120 022 prompt_tokens, `finish=length`, 205 s (was ~830 s) |
| `long-sustained-stream` | **PASS** | 3998 chunks, 16 064 chars, 333 s, max gap 0.5 s |
| `tool-roundtrip-anthropic` | **PASS** | tool_call → result → "18°C" |
| `tool-roundtrip-deepseek` | **PASS** | reasoning 72 chars, tool_call → result → "18°C" |
| `tool-roundtrip-deepseek-thinking` | **PASS** (after fix) | first run failed: DeepSeek's adaptive thinking skipped reasoning on the bare prompt (1/8 tries); now uses a reasoning prompt plus up to 10 attempts |

Three things broke on the way, none of them a serving regression:

- **`just reliability-gate` never supplied `VK_GATE`**, so every check 401'd on a
  placeholder key. The key now comes from `/run/secrets/vk-gate` (`dev` scope).
- **v2.3.0 locks `/api`** without dashboard auth, so `attribution` 403'd. Dashboard auth
  is now seeded from `config.json`, and the gate reads `/api/logs` over Basic auth.
- **DeepSeek serves `deepseek-v4-flash` as `deepseek-flash`** (v2.3.0 records this as
  `server_side_fallback_model`), and that model thinks adaptively. The thinking check
  asserted reasoning on a prompt that needed none.

The 4× faster prefill is not from the gateway; it reflects the local model stack.

### 2026-09-11 — bifrost v2.0.0 — **6/6 PASS**

| check | result | detail |
|---|---|---|
| `stream-body-over-12kb` | **PASS** | 18 KB body, 78 chunks, 17.8 s |
| `prompt-100k-tokens` | **PASS** | 527 KB body, 120 022 prompt_tokens ingested, `finish=length`, 835 s |
| `long-sustained-stream` | **PASS** | 3785 chunks, 15 066 chars, 319 s, max gap 0.5 s |
| `tool-roundtrip-anthropic` | **PASS** | tool_call → result → "18°C" |
| `tool-roundtrip-deepseek` | **PASS** | reasoning 44 chars, tool_call → result → "18°C" |
| `tool-roundtrip-deepseek-thinking` | **PASS** | reasoning 72 chars, tool_call → result → "18°C" |

Two repairs were needed first — and the reason to distrust the previous entry:

- **Both remote checks were failing, not passing.** They named models `bifrost-config.json`
  no longer declares (`deepseek/deepseek-chat`, `anthropic/claude-haiku-4-5`), so they
  returned `no keys found that support model`. The script and the config drifted apart when
  the providers were rewritten for BOX-134, and nothing tied them together. The gate was
  reporting **3/5 in practice**, not the 5/5 on record. Model ids are now module constants
  with a comment naming the gateway config as the authority.
- **The DeepSeek round trip never enabled thinking.** It ran on a non-thinking legacy model,
  so the gate would have stayed green through a reasoning-content regression — the failure
  the agent clients depend on most. The new check turns thinking on and asserts the
  reasoning survives the round trip, rather than trusting that thinking was on.

Still not covered: **MiniMax**, which is in active use. Streaming it through the gateway
stalls ~8 minutes while non-streaming takes 2.4 s (BOX-160). The gate covers the providers
someone remembered to write a check for — which is the same gap in a different costume.

### 2026-09-08 — bifrost v2.0.0 — **5/5 PASS** (superseded, see above)

| check | result | detail |
|---|---|---|
| `stream-body-over-12kb` | **PASS** | 18 KB body, 185 chunks, 15 s |
| `prompt-100k-tokens` | **PASS** | 527 KB body, 120 022 prompt_tokens ingested, `finish=length`, 827 s |
| `long-sustained-stream` | **PASS** | 3501 chunks, 14.3 K chars, 289 s, max gap 0.4 s |
| `tool-roundtrip-anthropic` | **PASS** | tool_call → result → "The temperature in Paris is **18°C**…" |
| `tool-roundtrip-deepseek` | **PASS** | tool_call → result → "The temperature in Paris is **18°C**…" |

Two fixes were required to reach this pass, both surfaced by the gate itself:

- **BOX-140** (`1a19e9c`) — the local-model hop went over a Tailscale DERP
  relay (two nodes, one host, no hole-punch), which mangles request bodies
  over ~5 KB. `stream-body-over-12kb` failed with a 400 until bifrost was
  moved onto a host-local bridge (`qwen-35b-a3b:8080`).
- **Timeout** (`73f3966`) — `prompt-100k-tokens` hit the gateway's 600 s
  per-provider timeout (`error, latency: 600041 ms`); prefill on this box is
  ~160 tok/s so 100 K tokens needs ~600 s alone. Raised
  `network_config.default_request_timeout_in_seconds` to 2700 (headroom for a
  ~224 K-token prefill near qwen's 256 K context). llama-server itself runs
  `--timeout 0`.

First-pass history (superseded): `stream-body-over-12kb` and
`long-sustained-stream` were green before deploy; `prompt-100k-tokens` was
red on the 600 s timeout; the two tool round trips were green throughout.
