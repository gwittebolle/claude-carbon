# Methodology

## Overview

Emissions are estimated from token counts using per-token factors derived from published academic research. The approach is intentionally simple: one number per model family per token direction. No real-time data, no per-request tracing.

## Source

Jegham et al. (2025), "How Hungry is AI? Benchmarking the Energy, Water, and Carbon Footprint of LLM Inference" (v6, arXiv preprint, not peer-reviewed)
[arxiv.org/abs/2505.09598](https://arxiv.org/abs/2505.09598)

The paper estimates inference energy for a range of models from public API performance data (time to first token, tokens per second) via Monte Carlo simulation over inferred hardware configurations, then converts to CO2e using grid-average carbon intensity. It does not measure hardware power draw: its per-query energies are model outputs resting on assumed GPU nodes and fixed utilization rates, not telemetry. For Claude 3.7 Sonnet it reports three per-query energies (Table 4, PUE included): **0.950 Wh** (100 input / 300 output), **2.989 Wh** (1k / 1k) and **5.671 Wh** (10k input / 1.5k output).

### Deriving the Sonnet input/output factors

The three estimated points are fit with an ordinary least-squares regression through the origin in (energy per input token, energy per output token), matching the per-token model below (no per-query constant). That gives ~1.35e-4 Wh per input token and ~2.88e-3 Wh per output token. At CIF 0.287 gCO2e/Wh (= 0.287 kgCO2e/kWh) that is **~39 gCO2e/Mtok input** and **~826 gCO2e/Mtok output**, a marginal ratio of ~21:1. The fit matches the two high-token configurations (1k/1k, 10k/1.5k) to within 1%, the regime real Claude Code sessions live in.

These are the best available public data to date and will keep being refined as estimates improve. Earlier releases used 190/1140, calibrated against an earlier revision of the same preprint; the move to v6's three per-query energies refines that.

### Cross-checks

Two public estimates built by other routes, one from model parameter counts with a lifecycle model ([EcoLogits](https://ecologits.ai)), one from a per-query estimate scaled by API price ratios ([Couch, 2026](https://simonpcouch.com/blog/2026-01-20-cc-impact/)), put Sonnet's output energy within about 2x of the value used here, EcoLogits 0.12.0 reading Sonnet 5.5 at about half of it. They share some assumptions and disagree on input tokens, so they are a consistency check, not a confirmation.

## Formula

```
session_co2_grams = (
    (input_tokens + cache_write_tokens) * input_factor
  + cache_read_tokens * (input_factor * cache_read_factor)
  + output_tokens * output_factor
) / 1_000_000
```

Factors are in gCO2e per million tokens. `cache_write_tokens` (`cache_creation_input_tokens`) are a full prefill, so they count at the input factor. `cache_read_tokens` count at a reduced `cache_read_factor` (default 0.08) of the input factor (see Cache read energy below).

The cache-write TTL tier does not appear in this formula. Writing a 5-minute entry and writing a 1-hour entry run the same prefill; what differs is how long the entry is retained, which is storage rather than compute. The tier changes the price only (see Cost estimate below).

## Infrastructure parameters

| Parameter      | Value            | Description                                                                                                                                     |
| -------------- | ---------------- | ----------------------------------------------------------------------------------------------------------------------------------------------- |
| PUE            | 1.14             | AWS datacenter power usage effectiveness                                                                                                        |
| CIF            | 0.287 kgCO2e/kWh | AWS region grid CIF, location-based (Jegham et al.); US average is ~380 g/kWh                                                                   |
| WUE (on-site)  | 0.18 L/kWh       | Water for datacenter cooling, AWS 2023 value used by Jegham et al.; AWS reports 0.12 L/kWh for 2025 (reference only, the tool reports no water) |
| WUE (off-site) | 5.11 L/kWh       | Water for electricity generation (reference only, the tool reports no water)                                                                    |

The two WUE values are listed for anyone who wants to derive water use from the energy above. The tool reports carbon only, by choice (see Limitations).

## Per-model factors (gCO2e per million tokens)

| Model family | Input | Output | Source                         |
| ------------ | ----- | ------ | ------------------------------ |
| Fable        | 156   | 3304   | Extrapolated (2x Opus)         |
| Opus         | 78    | 1652   | Extrapolated (2x Sonnet)       |
| Sonnet       | 39    | 826    | 3-point fit (Jegham et al. v6) |
| Haiku        | 2     | 42     | EcoLogits 0.12.0, upper value  |

## Why input and output factors differ

Output tokens are far more energy-intensive per token than input tokens, but not because they need more math: FLOPs per token are similar in prefill and decode (~2x parameters either way for a dense model). The difference is hardware utilization. Prefill processes the whole prompt in parallel and saturates compute; each decode step re-reads the model weights and the KV cache to produce a single token, so decoding is memory-bandwidth-bound and burns far more energy per token. The exact multiple depends on batch size and serving stack.

The ratio used here is not assumed, it is recovered from the three Jegham Sonnet points (see Deriving the Sonnet input/output factors above): the fit yields a marginal output:input ratio of ~21:1 (826 vs 39 gCO2e/Mtok). Three points and two coefficients leave one degree of freedom, so 21:1 is a point estimate without error bars: the direction is robust, the exact multiple is not. A large input (long context) adds little energy relative to the same number of generated tokens, which a flat low ratio would miss.

## Why Fable, Opus and Haiku are extrapolated

The Jegham paper covers Sonnet-class models directly. Opus and Fable are estimated by scaling, Haiku from EcoLogits:

- Opus = 2x Sonnet. The current EcoLogits parameter assumptions for Opus 4.5+ (670B vs Sonnet 4.x 440B, active ~133B vs ~88B) and the Anthropic list-price ratio ($5/$25 vs $3/$15) both imply roughly 1.7-2x, not the 3x used in earlier releases. EcoLogits 0.12.0 reads Opus 5.5 at 3.1x Sonnet 5.5 per output token, but its Sonnet 5.5 is about half the Sonnet figure used here, so Opus here stays above the middle of its range; the list-price ratio is still 2x ($4/$20 vs $2/$10). Honest band: 2x-5x Sonnet (Opus is unmeasured; EcoLogits' absolute Opus number is unstable across model generations).
- Haiku = 2 / 42, about 0.05x Sonnet. Anthropic publishes no size, compute or energy figure for any Haiku. The output factor takes the upper value EcoLogits 0.12.0 (models data of 2026-11-19) gives for Claude Haiku 5.5: 129 Wh per million output tokens for the IT equipment, converted with the same parameters as the other families (PUE 1.14 x 0.287 kgCO2e/kWh = 0.32718): 129 x 0.32718 = 42.2, rounded to 42. The input factor keeps Sonnet's output:input ratio: 42 x 39 / 826 = 1.98, rounded to 2.
  - **Why it moved from 10 / 207.** That factor, 0.25x Sonnet, from 1.12.0 to 1.24.0, was set when EcoLogits only described Haiku 4.5, sold $1 / $5 per million tokens. Haiku 5.5, the model Claude Code's `haiku` alias resolves to, is sold $0.10 / $0.50. At 207 a dollar of Haiku 5.5 output carried 414 gCO2e, five times the 83 g of a dollar of Sonnet output ($10 per million). At 42 it carries 84 g.
  - **What EcoLogits assumes.** Its Haiku 5.5 entry keeps the Haiku 4.5 parameter counts (dense 10-35B, flagged "architecture not released") with a new speed. Per 1,000 output tokens, datacenter overhead included, it reads 0.06-0.15 Wh against 1.12-1.78 Wh for Sonnet 5.5, about 0.07x at the middle of both ranges. The factor here is 0.05x Sonnet because the Sonnet factor used here is about twice EcoLogits' Sonnet 5.5 (see Opus above).
  - **Upper reading, about 0.57x.** Measured output speed on Anthropic's API, Artificial Analysis (read 2026-10-14): Haiku 5.5 237.3 tokens/s, Sonnet 5.5 134.9 tokens/s. On the same hardware and batch, energy per token would scale with the inverse of speed; a smaller model usually runs on fewer chips, so this bounds the ratio from above rather than estimating it.
  - Not used: Jegham's Claude 3.5 Haiku estimate, which reads above Sonnet because the paper places undisclosed models in its large 8-GPU class and scales energy with latency.
  - This is still the widest band in the tool.
- Fable = 2x Opus (no published measurement for Fable 5 / Mythos 5; the list-price ratio, $10/$50 vs $5/$25 at Fable 5's launch and still $8/$40 vs $4/$20 for Fable 5.2 against Opus 5.5, is used as a compute proxy). EcoLogits 0.12.0 reads Fable 5.2 at 2.7x Opus 5.5, mostly from rounding its GPU count up to a power of two (64 against 32); in absolute terms that is about level with Fable here.

These are order-of-magnitude estimates. Actual values depend on Anthropic's specific hardware configuration and batching strategies, which are not publicly available. Only Sonnet is covered by the Jegham estimates; the others carry the uncertainty bands noted above.

## Excluded models (non-Anthropic)

Claude Code can be pointed at non-Anthropic models (e.g. local models behind `ANTHROPIC_BASE_URL`). Their impact profile is not an AWS datacenter's, so neither the emission factors nor the API pricing apply. Sessions whose dominant model string does not contain `claude` (including the `<synthetic>` marker) are stored with their raw token counts but `cost_usd = 0`, `co2_grams = 0` and `excluded = 1`, and are left out of all report aggregates. Additional models can be excluded by name via the `exclude_models` patterns in `data/factors.json`. Because raw tokens are preserved, excluded sessions can be re-priced later by `recompute.sh` if factors for local models are ever added. The same rule applies per model inside a session: a subagent running on a local model keeps its tokens in its `session_models` row at `co2_grams = 0` and `cost_usd = 0`, while the session's Claude models are counted normally.

## Token counting and deduplication

Token counts come from parsing the JSONL transcripts (`message.usage`). Assistant messages are deduplicated by `(message.id, requestId)`, keeping the last occurrence, before summing. This matters because resumed and compacted sessions replay earlier messages within the same file, and streaming writes the same message multiple times with a growing `output_tokens`. Without dedup the raw line sum over-counts by roughly 3x (on observed data, 55% of assistant lines are replays). This matches the deduplication ccusage performs.

That dedup works within one transcript. A session forked, or resumed into a new session id, is a new transcript that starts with a copy of the other's messages: the same `(message.id, requestId)` and timestamps, new `uuid`s, at its head. Each of the two sessions counted them. The tool records where each session's transcript starts (its first assistant message, and the first one after each compaction), finds a session whose first message is another's start, reads from both transcripts how many of its first messages repeat the other's, and stores that number (`replay_n`). Those messages are left out of the session recorded later, and only while the other session counts them: that is checked in the same write, so two sessions deciding at the same moment can never both leave them out. A fork of a fork is covered by the fork and the first session together. A row recorded before is rebuilt by the daily rescan while its transcripts are on disk, unless it holds more than they still give (something purged); a frozen row is never touched, and never relied on to count a copy. A copy whose other transcript was purged before it was looked at stays counted twice: nothing is left to compare it with. The share depends on how often sessions are forked: about a fifth of the CO2 on a database where 15% of the sessions were forks, 50 g out of 608 kg on one where that is rare. `CLAUDE_CARBON_NO_CROSS_SESSION_DEDUP=1` turns it off.

Each deduplicated message is counted under the model that produced it (`message.model`), and a session's main transcript and every subagent transcript (`<session>/subagents/*.jsonl`, and `<session>/subagents/workflows/wf_*/agent-*.jsonl` for the agents a workflow starts; the workflow's `journal.jsonl` carries no usage and is not read) are merged per model. A session where the main thread ran on Opus 5.5, a `/model` switch sent a few turns to Sonnet 4.6 and subagents ran on Haiku 4.5 is stored as three rows of the `session_models` table, each priced and converted at its own model; the `sessions` row keeps the totals and the main thread's dominant model, and its `co2_grams` and `cost_usd` are the sum over those rows. A message without a model string is counted under its file's dominant model.

A request in which the API ran the advisor (`/advisor`) involves two models. The Messages API reports the answering model's tokens in the top-level `usage` fields and the advisor's apart, in `usage.iterations[]`, as entries of type `advisor_message` that carry their own `model` ("Top-level `usage` fields reflect executor tokens only", [advisor tool](https://platform.claude.com/docs/en/agents-and-tools/tool-use/advisor-tool)). Each deduplicated message therefore also counts its advisor entries, under the advisor's model and at the message's hour: they get their own `session_models` row, are priced and converted like any other tokens of that model, and do not weigh in the session's dominant model. An advisor reads the conversation it is consulted on, so one call can hold more input than the answer around it: on a request Claude Code priced at $0.7024, the Opus 5.5 advisor made $0.3550 (85,897 input tokens, none of them cached) and the Sonnet 5.5 answer $0.3473. Entries of type `message` are the answering model's own passes and are already in the top-level fields; no other type is counted. Until 1.25.0 the advisor's tokens were not counted; a session recorded then is rebuilt by the daily rescan while its transcripts are on disk, a frozen row excepted. Until September 2026 the split was per file: each file was priced at its dominant model, which is the same thing unless a model switch happened inside one file.

The plugin's mod (`hooks/mod/`) applies the same formula, factors and model resolution to each model request as it happens, read from Claude Code's per-request `usage` instead of the transcript, and shows the CO2 of each answer. It stores nothing in `carbon.db`: the totals in reports still come from the Stop hook. Its calculation is replayed against both golden-vector files in CI. One difference: Claude Code gives a mod the answering model's tokens for each request and the name of an advisor call, not the advisor's tokens, so the figures it computes as requests happen (each answer's, and the session total it pins where no status line shows one) leave the advisor out. The status line, the reports and the pane's history read the Stop hook's rows, which have it.

## When a session's CO2 counts

Each message counts at the UTC hour of its timestamp: a subagent's by its own, one without a usable timestamp at the session's first hour, a message copied by a fork nowhere (see above). The Stop hook and the rescan store a session's tokens, CO2 and cost per hour and model (`session_hours`) in the transaction that writes its row, and mark the row (`sessions.timed`). Everything that sums CO2, cost or tokens over a period reads them in local time: the `/carbon-panel` pane, `/carbon-report` (today, the year), `/carbon-card` (its window, monthly bars, trend, projects and top model), the status line's monthly hint and the setup summary. A session that runs over midnight, or is resumed days later, puts its CO2 on the days it was emitted; it still counts once as a session, in the period it began. On the author's history, about 44% of the daily CO2 sat on another day than it was emitted, and 14.2 kg of October's 361 kg belonged to November.

A row stays at its start when it was recorded before, within one local day (it lands on the right day anyway), or when its transcripts are gone. The rescan dates a row recorded before that spans several local days while its transcripts are on disk, if they still give its stored tokens; its stored CO2 and cost are spread over the hours, which give only the shape (an older version may have priced it). An older Stop hook, still running in a session opened before an update, rewrites the row without its hours: the mark goes back to 0 and the row is read at its start until the rescan dates it again. Frozen rows are never dated. `recompute.sh` re-prices the hours with the rest.

Where the offset from UTC is not a whole hour (India, for example), up to 30 or 45 minutes of a session can land on the neighbouring day. The hours' CO2 is kept to the microgram, so their sum may differ from the session's by about 0.05 mg per model.

## Surviving the 30-day transcript purge

Claude Code purges JSONL transcripts after about 30 days, so the SQLite DB is the only durable record. Three design choices follow:

1. **Capture before purge.** The `Stop` hook (`persist-session.sh`) writes each session to the DB after every completed turn, while the JSONL still exists, and a `SessionEnd` hook (`persist-on-exit.sh`) writes it once more when it closes, so a last turn interrupted before `Stop` fired is still counted. A throttled `SessionStart` hook (`safety-rescan.sh`) re-runs `backfill.sh` once a day in the background to catch any session both hooks missed (crash, kill, hook disabled), and to refresh a row whose transcript was written more than a minute after the row was, as long as its transcript is still within the 30-day window. The only unavoidable gaps are history older than the install date and downtime longer than 30 days.

2. **Store raw tokens, derive on demand.** Each row stores the raw token breakdown: `input_tokens` (regular input + cache write), `cache_creation_tokens` (cache write), `cache_creation_1h_tokens` (the subset of that write made at the 1-hour TTL), `cache_read_tokens`, and `output_tokens`, plus `output_context_sum`, the sum over the session's assistant messages of `output_tokens x (input + cache_write + cache_read)`, the KV-cache size each generated token re-reads. No formula uses that last column yet (see Cache read energy below); it is captured so a context-dependent decode term can be applied to history later. Cost and CO2 are pure functions of these counts plus `data/factors.json` and `data/prices.json`, so they can be regenerated at any time with `recompute.sh` without re-reading the (purged) JSONL. When a CO2 factor is revised, run `recompute.sh` (CO2-only by default); when a price changes, run `recompute.sh --with-cost`. Rows are tagged `methodology_version`; only version >= 2 carries the full raw-token breakdown. Older rows (version 1, recorded before 2026-06-05) counted every replayed message again, about three times the tokens, and no cache reads: `recompute.sh` cannot fix them from their columns, so it leaves them, and the daily rescan rebuilds each one as a version 2 row from its transcript while that is still on disk. A row marked `frozen` is never rewritten, by the rescan, `recompute.sh` or the Stop hook.

3. **Store the split by model.** Since September 2026 each session also stores one `session_models` row per model, with the same token columns. For every session that has these rows, each token column, `co2_grams` and `cost_usd` of the session equal the sum over them, and `recompute.sh` re-derives each row at its own model and sets the session to the sum. What is exact and what is not, after a recompute:

| Rows | What recompute has | Result |
|---|---|---|
| Recorded with `session_models` rows (Stop hook or backfill since September 2026) | tokens per model, message by message | exact: the same figure the Stop hook stores |
| `methodology_version` >= 2 recorded before, transcript still on disk | `backfill.sh` adds the per-model rows while the transcript exists (30 days), as long as the transcript still yields the row's stored token totals; the row's CO2 and cost become the per-model sum | exact once backfilled |
| `methodology_version` >= 2 recorded before, transcript purged | the session's totals and its main thread's dominant model only | kept as stored by default: the values computed at insert, per file at each file's model, are the best available. `recompute.sh --include-unsplit` re-derives them anyway, the whole session at its dominant model, which is approximate on mixed-model sessions: measured over 226 such rows of heavy multi-agent use on 2026-08-24, cost +44% and CO2 +16% against the stored values. Use it only when a factor or a price actually changed and that drift is acceptable; the installers and `update.sh` never pass it |
| `methodology_version` 1 (legacy), transcript still on disk | the transcript | rebuilt as a version 2 row by the daily rescan: exact |
| `methodology_version` 1 (legacy), transcript purged | over-counted tokens (replayed messages counted again), no cache reads | kept as stored: nothing exact is left to rebuild it from |

The split that a purged transcript took with it cannot be rebuilt: for sessions older than the 30-day window at the time the per-model table shipped, only the CO2 and cost computed at insert (per file, at each file's dominant model) remain exact. A plain recompute leaves them as they are, so those rows do not follow a later factor or price change; only `--include-unsplit` moves them, at the cost of the dominant-model approximation above.

## Cache read energy

A `cache_read` token is a previously-processed context token whose key/value tensors are reused, so its prefill compute is skipped. It is not free in energy.

### What this term is, and what it is not

The formula applies `cache_read_tokens * input_factor * cache_read_factor`, i.e. a fraction of the energy of an uncached input token. It was introduced as a **prefill residual**: what is still paid at prefill when the prefix is already cached.

Earlier versions of this document justified the same term as the decode-phase KV re-read residual: during decode, every generated token re-reads the entire KV cache from HBM, including the cached tokens (GreenCache, SIGMETRICS: "caching does not reduce computation in the decode phase"). That is a different object, and it is **not linear in `cache_read_tokens`** - it scales with the product (context size x generated tokens). Today that cost sits absorbed inside a constant output factor, calibrated at context lengths the source does not publish. Stated plainly: **in long-context agentic use, this model underestimates that term.**

A measurement at the context lengths agents run at (December 2026, below) separates the two. From 16k to 240k cached tokens the prefill residual alone is 0-3% of a fresh read. What cached history adds to a call comes mostly from decode, and prefill and decode together come to 6-10% of a fresh read from 128k to 240k. At those lengths 0.08 is close to the measured cost of cached history as a whole, on one open model, and the prefill residual is the smaller part of it. The term stays linear in `cache_read_tokens` alone; the paper argues the cost should also scale with the reply length, which it has not measured yet.

### What is measured

A direct hit/miss measurement has existed since May 2026. Irminsul (arXiv:2605.05696, Table 1) instruments prefill energy per cache event with NVML hardware counters, at 4,096 prefix tokens:

| Attention | Model | Miss | Hit | Hit / miss |
| --- | --- | ---: | ---: | ---: |
| GQA | Qwen3-32B | 262.3 J | 37.5 J | 14% |
| MLA | DeepSeek-V2-Lite | 47.1 J | 17.2 J | 37% |
| MHA | DeepSeek-MoE-16B | 45.2 J | 15.3 J | 34% |
| Hybrid SSM | Mamba2, GDN, KDA | - | - | 0% saving |

Three reservations. The measurement is at **4,096** prefix tokens, while the median Claude Code step carries 126,180 (TraceLab, arXiv:2606.30560v2, Table 8): at that scale the fixed kernel-launch costs that dominate small cells amortise away and the real ratio falls, which the paper acknowledges for its own small cells. The two high rows are 16B models, exactly where those fixed costs weigh most. And Claude's attention architecture is not published, so which row applies is unknown.

The first measurement at agent lengths appeared in December 2026. Sreenivasa (arXiv:2612.20495) serves Qwen3-30B-A3B with vLLM on two H100, one request at a time, with calls shaped like agent steps (16k to 240k tokens of cached history, about 1.3k new tokens, a 256-token reply), and reads GPU energy with idle power subtracted. Its cache-read factor is what the cached history adds to a hit call, divided by the energy of reading that history fresh:

| Cached history | 16k | 32k | 64k | 128k | 192k | 240k |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| Whole call | 0.44 | 0.26 | 0.17 | 0.10 | 0.07 | 0.06 |
| Prefill alone | 0.00 | 0.03 | 0.03 | 0.02 | 0.02 | 0.01 |

Each 1,000 cached tokens add a nearly constant 5.9-6.5 J to a call, about 1.5 J at prefill and 4.5 J while the reply is written. The factor falls with length because the fresh read it is divided by grows faster than the history. An FP8 KV cache brings the 6 J to about 4.4 J, and four sessions sharing the GPUs, measured with that FP8 cache, save 46% per cached call at the shortest history and 20% at 240k. The paper reads its single-request figures as upper bounds. It covers one mixture-of-experts model with 3B active parameters, one GPU type and one serving system, so the third reservation above still holds.

### The value

The default `cache_read_factor` stays **0.08**, published range **0.05-0.20** (previously 0.05-0.15). We do not adopt 0.14: applying a 4K-context measurement to usage that runs at 126K would move a Claude Code-heavy total by 25-30% on a basis that cannot be defended. The upper bound does move, because two of the three measured architectures sit above the old ceiling - the stated uncertainty was understating the upside.

The December 2026 measurement puts 0.08 inside what it finds where Claude Code runs: 0.10 at 128k tokens of cached history, 0.07 at 192k, 0.06 at 240k. Under 64k a fixed 0.08 is below it (0.17 to 0.44), so a user whose sessions stay short is underestimated on this term, on that model.

The bracketing measurements still hold: prefill is ≤ 3.4% of total inference energy for generation workloads and a larger KV cache amplifies per-token decode energy by 1.3-51.8% (both Solovyeva & Castor, measured on 3B-7B models with short prompts), and per-token energy rises ~3x from 2K to 10K context (TokenPowerBench, H100, Llama3 70B).

The real fix is a different equation shape, with a residual prefill term and a decode term that depends on context length, not a different constant. The decode term is bilinear: each generated token re-reads the whole KV cache, so its energy grows with the context it is generated against, and batching does not amortise it (weights are shared across a batch, each request's cache is not). Measured on open models it is 2.26x per output token from 4k to 16k context on GQA (Ma et al., arXiv:2605.11999) and ~3x from 2k to 10k (TokenPowerBench), flat only on sliding-window and state-space architectures (Chkir et al., arXiv:2608.25096). The first measurement past 128k context appeared in October 2026, at batch 1 only (see What changed since, November 2026); the median Claude Code message here carries 160k. Since September 2026 every session stores `output_context_sum`, the sum of `output_tokens x context` over its messages, so that term can be applied to history once a slope is calibrated; on the author's own 30 days it moves the total by x1.3 to x5.6 depending on that slope (see Where the estimate stands below).

This factor is **not** Anthropic's 0.1x cache_read billing ratio. That is a price, not an energy measurement (OpenAI prices the same mechanism at 0.5x). Setting `cache_read_factor` to 0 is a defensible lower bound but treats a reused 100K-token system prompt as carbon-free, which understates a real memory-bandwidth cost. OpenAI's own accounting (Inference Water and Energy Use, December 2026) sits at that bound: it shares each hour's measured GPU energy between requests in proportion to "uncached context tokens plus generated tokens", so a cached token weighs nothing and an uncached input token as much as a generated one. That is an attribution rule, not a measurement per kind of token.

Sources: Irminsul (arXiv:2605.05696), GreenCache (arXiv:2505.23970, SIGMETRICS 2026), TokenPowerBench (arXiv:2512.03024), Solovyeva & Castor (arXiv:2602.05712), TraceLab (arXiv:2606.30560v2), Sreenivasa (arXiv:2612.20495), OpenAI, [Inference Water and Energy Use](https://cdn.openai.com/pdf/inference-energy-and-water-use.pdf) (December 2026).

## The pane's detail by kind of token

The `/carbon-panel` pane can split a period between uncached input, cache writes, cache reads and output (the "Détail" switch). It computes nothing new:

- **Tokens** are the counts the hooks store for each session (`sessions-history.tsv`, written next to `carbon.db`), plus the running session's, counted live from its requests.
- **CO2 per kind** is each session's stored CO2, split with the weights the formula above gives each kind: 1 for uncached input and cache writes, `cache_read_factor` (0.08) for cache reads, output/input of the session's family for output (21.2 for Sonnet, Opus and Fable, 20.7 for Haiku). The parts add up to what was stored. Every family weighs its kinds alike, so a session that mixed models splits the same way.
- **Sessions left out**: a session stored with older factors no longer matches its tokens under today's factors (May and June 2026 rows sit at 2.3 to 6.4 times them, and rows written before cache reads were recorded carry none). Today's weights would misplace its CO2, so a session whose stored CO2 is outside 0.4 to 2.5 times what its tokens give today is left out of the split, and the pane says over how many sessions it splits. A mixed-model session sits between about 0.5 and 2 and is kept.
- **Energy** is the energy the factors start from: they are energy per token, PUE included, converted to CO2 with the AWS us-east grid at 0.287 kgCO2e/kWh. Dividing a stored CO2 by that same intensity gives that energy back.

## Cost estimate

The `cost_usd` column is the theoretical API list value of the usage (what it would cost on pay-as-you-go), not the subscription price actually paid. It uses current Anthropic list pricing per million tokens (platform.claude.com/docs/en/about-claude/pricing, re-read 2026-12-22), per model where a model's price differs from its family's, per family otherwise:

| Model | Input | Output | Cache write 5 min | Cache write 1 h | Cache read |
|---|---|---|---|---|---|
| Opus 5.6, 5.5 (Opus family, `claude-opus-5-6`, `claude-opus-5-5`) | $4 | $20 | $5 | $8 | $0.20 (0.05x) |
| Opus 5, 4.8, 4.7, 4.6, 4.5 | $5 | $25 | $6.25 | $10 | $0.50 |
| Fable 5.2, Mythos 5.2 (`claude-fable-5-2`, `claude-mythos-5-2`) | $8 | $40 | $10 | $16 | $0.20 (0.025x) |
| Fable 5.1, Mythos 5.1 (`claude-fable-5-1`, `claude-mythos-5-1`) | $10 | $50 | $12.50 | $20 | $0.25 (0.025x) |
| Fable 5, Mythos 5 (Fable family) | $10 | $50 | $12.50 | $20 | $1 |
| Sonnet 5.6, 5.5 (`claude-sonnet-5-6`, `claude-sonnet-5-5`) | $2 | $10 | $2.50 | $4 | $0.10 (0.05x) |
| Sonnet 5 (Sonnet family) | $2 | $10 | $2.50 | $4 | $0.20 |
| Sonnet 4.6, 4.5, 4, 3.7, 3.5 | $3 | $15 | $3.75 | $6 | $0.30 |
| Haiku 5.5 (Haiku family), prompts up to 100k tokens | $0.10 | $0.50 | $0.125 | $0.20 | $0.01 |
| Haiku 4.5 (`claude-haiku-4-5`) | $1 | $5 | $1.25 | $2 | $0.10 |

The per-model prices live in `model_overrides` in `data/prices.json`. A key matches a model id exactly or followed only by a dated snapshot suffix (`-YYYYMMDD`), so `claude-opus-5-5` covers `claude-opus-5-5-20260922` but never a hypothetical `claude-opus-5-50`; the longest matching key wins. Before September 2026 prices were per family only: a Sonnet 4.6 session was under-billed by a third, Fable 5.1 cache reads were over-billed 4x, and Opus 5.5 (released 2026-09-22) was billed at the Opus 5 price. Claude Opus 5.6 (launched 2026-12-21, the model Claude Code's `opus` alias resolves to) sells at the price of Opus 5.5 (launched 2026-09-22), which is the Opus family price. The family can only use the global 0.1x cache-read multiplier, so the 0.05x read of each lives in its own override, Opus 5 and 4.5 to 4.8 keep 5/25 through theirs, and an Opus id without an override (the retired 4.1, 4 and 3, or an unknown id) is billed 4/20 with reads at $0.40. Claude Haiku 5.5 (launched 2026-10-07, the model Claude Code's `haiku` alias resolves to) is the Haiku family price, so a Haiku 4.5 id needs its own override. It is priced by prompt length: a request whose prompt is over 100,000 tokens, cache reads and writes included, pays 5x ($0.50 / $2.50). That tier is not modelled yet, so a long-prompt Haiku 5.5 request is under-billed up to 5x. Haiku 3.5 and Haiku 3 are retired and have no override: an old row of theirs falls to the Haiku 5.5 price after `recompute.sh --with-cost`. Claude Sonnet 5.5 lists the same prices as Sonnet 5 except cache reads, cut to $0.10 on 2026-10-07; Claude Sonnet 5.6 (launched 2026-12-21, the model Claude Code's `sonnet` alias resolves to) sells at the price of Sonnet 5.5. Until 2026-12-22 the two 5.6 models were billed at the family price, 2x on cache reads. Claude Fable 5.2 (launched 2026-11-09, the model Claude Code's `fable` alias resolves to) and Mythos 5.2 cost less than the Fable family, $8 / $40 with reads at 0.025x, through their own overrides; until 2026-11-10 they were billed at the family price, 25% over on input and output and 5x on cache reads. Prices here are current only, so `recompute.sh --with-cost` re-prices a Sonnet 5.5 row from 2026-09-28 to 2026-10-06 at the $0.10 read it did not pay then. Emission factors stay per family: a model's energy is not measured, and a lower price is not evidence of lower energy, so Opus 5.6 and 5.5 use the Opus factors. Cache writes are billed per TTL tier, 1.25x input for the 5-minute tier and 2x for the 1-hour tier, and the tier is not assumed: each session's split is read from `usage.cache_creation.ephemeral_1h_input_tokens` and stored alongside the total, so a session mixing both tiers is priced correctly.

Claude Code writes at the 1-hour tier. Measured on 2026-08-24 over 24,978 assistant requests of local transcripts: 174,465,500 tokens in `ephemeral_1h`, 0 in `ephemeral_5m`. Before this correction the tool applied the 5-minute multiplier to every cache write, understating that line item by a factor 1.6, which on the same sample is +12.5% on total cost ($5,216 -> $5,870 at Opus list price). Rows captured before the split existed carry `cache_creation_1h_tokens = 0` and stay priced at the 5-minute tier; `backfill.sh` repairs the column from any transcript still inside the 30-day window, and `recompute.sh --with-cost` then re-derives their cost. On deduplicated data this reconciles to within a few percent of ccusage.

Costs are in US dollars, the currency of Anthropic's list prices. The tool does not convert them: a converted amount would rest on an exchange rate that has to be kept current.

## Limitations

- Order of magnitude only. Do not use these numbers for regulatory reporting or lifecycle assessments. Reports show a single point estimate by design; combining the documented bands (Opus 2x-5x, cache read 0-0.20, the low-end CIF, usage-only scope), the plausible range around any displayed total was read as roughly 0.7x to 3x for the parameters the formula contains. Since December 2026 the low end is about 0.35x on Opus: an estimate of Claude Code made by another route comes out 2.8x lower (see What changed since, December 2026). The location-based inference energy is now read as more likely below the displayed figure than above it. The excluded items (embodied hardware, model development and training) add to it and are not in the figure.
- The primary source is an arXiv preprint, and its method has been publicly criticized: a [November 2025 analysis](https://mementohumani.com/an-analysis-of-how-hungry-is-ai-benchmarking-energy-water-and-carbon-footprint-of-llm-inference/) argues the paper conflates API speed with hardware efficiency, ignores queueing, and that its absolute values are best used as a relative benchmark between models. The cross-checks above (EcoLogits, Couch) mitigate this but do not remove it.
- Inference only. Training costs and hardware manufacturing are not included. For scale, one reading of Anthropic's audited 2025 accounts gives about 1.6 units of computing spent on developing models for each unit spent on serving them ([Beyond Inference](https://reports.sustainableaigroup.com/beyond-inference/), December 2026); it is drawn from dollars, not from energy.
- Tokens Anthropic's servers process, and nothing else. The developer's own machine, the tools an agent runs on it (builds, tests, searches) and the network in between are not counted.
- A token is not a fixed amount of text. Claude 4.7 and later use a tokenizer that produces about 30% more tokens for the same text than earlier models ([Anthropic's pricing page](https://platform.claude.com/docs/en/about-claude/pricing)). Each of those tokens is computed, so a session's total stands; what does not compare across that change is a figure per token, per pull request or per month. The Sonnet factors come from Claude 3.7 Sonnet, on the earlier tokenizer.
- Carbon only. CO2e is the one environmental impact the tool reports, by choice; water and the others are outside it. The WUE values in Infrastructure parameters are there for reference.
- Cache read energy is a derived estimate, not a measurement of Claude (see Cache read energy below; one measurement on an open model brackets the default at long context since December 2026). Cache reads are 90%+ of tokens in Claude Code, and across its hard bound (0-0.20) the chosen factor (default 0.08) swings the headline number from 0.57x to 1.64x in the September 2026 run below, the widest single-parameter lever in the tool. At the default, over the author's 30 days to 21 December 2026, cache reads make about half of the CO2, output tokens about 40% and cache writes the rest.
- Status line lags by one turn. It reads the session's own row from `carbon.db`, written by the `Stop` hook at the end of every turn, so it shows the same cumulative figure as the reports rather than an independent estimate. Until that row exists (first turn of a session, or no DB) it falls back to a `context_window.total_input_tokens` estimate, which is a snapshot of the current context: no subagents, and it drops back after every compaction. On a long agentic session that fallback understates the total by orders of magnitude, which is why it is only a fallback. Neither value is used in reports.
- Grid-average, not real-time. The CIF is the static AWS region grid intensity (location-based, 0.287); the US national average is higher (~380 g/kWh). Actual emissions depend on Anthropic's datacenter location, energy mix, and time of day.
- Single-fleet assumption. Since 2026 Anthropic serves Claude from a mixed fleet: AWS (Trainium and GPUs; Jegham et al. assume GPU nodes on AWS), Google Cloud TPUs (1+ GW coming online during 2026), and, since May 2026, the whole of the Colossus 1 site in Memphis (~247 MW of permitted gas turbines plus 150-300 MW of TVA grid; a 1.2 GW permanent gas plant is under construction and the mobile turbines are due out by July 2027), largely gas-powered (~350-450 gCO2e/kWh vs the 287 used here). A single CIF and a single per-model energy cannot capture per-request routing across hardware and grids. The weighted effect of Memphis alone is roughly +5-10% on the CIF, within this tool's order-of-magnitude uncertainty; the TPU share pulls the other way. Watch item: revisit the CIF if the fleet mix shifts further toward gas-powered capacity.

## Where the estimate stands (September 2026)

A review of what was published between April and September 2026 (measurement papers, provider disclosures, the Watershed corporate framework, the HotCarbon 2026 workshop) read against this tool's parameters, plus a sensitivity run of every parameter over 30 days of the author's own transcripts: 1,001 files, 43,461 deduplicated assistant messages, a mix of 2.1% fresh input, 97.5% cache reads and 0.4% output, a median context of 160k tokens per message and 238k weighted by output tokens. Nothing below changes a factor. It records what would, by how much, and why not yet.

| Parameter | Value | What the 2026 literature says | Swing on the 30-day total | Decision |
| --- | --- | --- | --- | --- |
| Cache read factor | 0.08 (range 0.05-0.20) | Hausfather, Couch and Watershed's worked examples use 0.10; Watershed recommends disaggregating prefill by cache hits but gives no value. On production agent traces 94.8-96.1% of prompt tokens hit the prefix cache, and recomputing a KV byte costs at least 400x moving it (Mao & Zhou, HotCarbon 2026). On SWE-bench trajectories at batch 1, cached and uncached input both fit under 34 mJ/token against 660-3,512 mJ/token for output (Cho et al., arXiv:2605.27787, EMNLP 2026). Still no hit-versus-miss measurement at 100k+ context (one since, see What changed since, December 2026). | x0.57 at 0, x1.64 at 0.20 | Kept |
| Output factor, Sonnet | 826 gCO2e/Mtok (~2,880 Wh/Mtok, PUE included) | Production-conditions figures land 2-3x lower: 0.31 Wh median per ~300-token frontier query, about 1 Wh per thousand output tokens (Oviedo et al., Joule, April 2026, peer-reviewed); Watershed's hyperscaler default 0.96 Wh per thousand; ~1.8 J per output token measured for a 70B dense model on H100 (Pasandi & Nadeem, HotCarbon 2026; Watt Counts, arXiv:2604.09048). Oviedo attributes a 4-20x overstatement to estimates made outside production conditions, the family Jegham belongs to. | x0.73 if divided by 2.5 | Kept, read as the high end of the range |
| Input factor, Sonnet | 39 gCO2e/Mtok (~136 Wh/Mtok) | Watershed's hyperscaler default is 0.32 Wh per thousand, 2.6x higher. But at batch 1 an input token costs ~3.7 mJ against ~3,170 mJ for an output token, a 750-850x gap, and prefill energy per token stays flat up to 32k context on vLLM (Ruf & Detyniecki, HotCarbon 2026). The 21:1 ratio is a batched-serving assumption bracketed by 3:1 (Watershed) and 850:1 (single request). | x1.88 if multiplied by 2.6 | Kept |
| Opus and Fable multipliers | 2x and 4x Sonnet | No measurement of any Opus 4.x, Fable 5 or Mythos 5 in the window. EcoLogits 0.10.2 added Opus 4.7 and 4.8 by copying its Opus 4.5 assumptions. 54% of Claude Code sessions run on Opus (Anthropic Economic Index, June 2026). | x1.48 at 3x, x2.43 at 5x | Kept |
| Grid intensity and PUE | 0.287 kgCO2e/kWh, PUE 1.14 | eGRID 2024 puts the US average at 341 (used by Watershed and Hausfather). Anthropic took the whole of the Colossus 1 site in May 2026, served by gas turbines; Cleanview ranks Anthropic's datacenter carbon intensity second only to xAI's. PUE 1.14 is Amazon's published 2025 fleet figure (July 2026). | x1.19 at 341, x1.32 at 380 | Kept; storing energy and CIF separately is still the planned fix |
| Context length at decode | Not in the formula | Decode energy per generated token rises 2.26x from 4k to 16k context on a GQA model (Ma et al., arXiv:2605.11999), and ~3x from 2k to 10k (TokenPowerBench). Average request energy per output token, amortised prefill included, goes from 548 to 2,358 mJ as the output grows from 128 to 8,192 tokens on a fixed 512-token prompt (Llama-3.1-8B, H200, batch 16; Vellaisamy et al., IISWC 2026, arXiv:2608.28044, Table V), a 4.3x ratio computed here, not stated in the paper; only sliding-window and state-space architectures stay flat (Chkir et al., arXiv:2608.25096). Nothing was measured past 16k tokens as of September (see What changed since, November 2026), and Claude's attention architecture is unpublished. | x1.26 to x5.64, for a term of the form output x (1 + context / C0) with C0 from 400k down to 13k tokens, C0 being the context at which KV-cache reads equal weight reads | Not modelled; `output_context_sum` stored per session since September 2026 so a calibrated term can be applied to history |
| Thinking tokens | Counted at the output factor | Energy per generated token is the same inside and outside the reasoning trace to within 3.4%; the trace is 87% of output tokens and 78% of operational carbon on agent tasks (Pasandi & Nadeem, HotCarbon 2026). | None | Confirmed |
| Embodied hardware and training | Excluded | Embodied hardware is 8% of Google's location-based Ironwood intensity, 23% market-based (Google Cloud, April 2026). Watershed's defaults add 0.017 kgCO2e/Mtok embodied and 0.1 kgCO2e/Mtok amortised training. ETSI ES 204 135 and the GSF's SCI for AI both put inference in the use phase with training reported separately. | Roughly +10% for embodied in location-based terms; training is a separate line | Excluded, and said so |

**Net direction.** In September 2026 one lever pulled the displayed figure down (the output factor) and four pulled it up (context length, the Opus multiplier, the grid intensity, the excluded embodied share), and this section concluded that the total was more likely low than high, mostly on the context term. **That conclusion no longer holds.** GitHub's December estimate is calibrated on recorded agent sessions at the context lengths they run at, so it holds that term, and it comes out 2.8x below this tool on Opus (see What changed since, December 2026). EcoLogits 0.12.0, which has no context term, also reads Opus and Sonnet below the factors here. The energy is now read as more likely too high than too low.

**Why no factor moves.** Rebalancing input and output toward Watershed's defaults changes the 30-day total by -27% or +88% depending on which side moves, and by +89% with both, because cache reads follow the input factor. That is smaller than the unmodelled context term and its direction is not known. Moving one constant while the larger term stays absent would be cosmetic. What changed instead: every session now stores the sum of output tokens x context over its messages (`output_context_sum`), so a context-dependent decode term can be applied retroactively once one is calibrated. Transcripts are purged after 30 days; the column is what survives.

**Convergence on real logs.** Zeke Hausfather (The Climate Brink, August 2026) applied three per-token methods to eight weeks of his own Claude Code logs, 3.2 billion tokens, and found that all three land between roughly 70 and 330 kWh over the period, which he reads as uncertain by a factor of ~2 in either direction, with a median session around 600 Wh. Two of the three, Watershed's activity tier and Couch's price-scaled figures, are discussed above. The third is a homonymous project (metztim/claude-carbon, price-inferred coefficients), not this tool. His 96% cache-read share and his 10% cache assumption match this tool's data and default.

### What changed since (November 2026)

Papers from October and November 2026 read against the context term above. No factor moves.

- **The context term now has a published form.** The SIMPLE law (Cavagna et al., arXiv:2611.03330, 13 dense models of 1-9B on H100, R² 0.969) writes request energy with an explicit `input x output` cross term: each generated token re-reads the KV cache of everything before it. Its fit spans 64 to 4,096 tokens; the 68k case below is an extrapolation of that law.
- **The prompt cache does not remove it.** On the median request of a production coding agent (68k tokens in, 247 out, Llama-3.1-8B), prefix caching cuts prefill by 93%, while the KV re-read term, 573.8 J, is untouched and makes 86% of what remains (SIMPLE, Table 8). This is the decode term this tool does not model, not the prefill residual `cache_read_factor` stands for.
- **Its slope has a physical constant.** Reading one gigabyte from GPU memory costs about 0.2 J at board level, for weights and KV cache alike, on Hopper and Blackwell (Niu et al., arXiv:2610.28576; Luo et al., arXiv:2611.13802). The decode slope is that constant times the KV bytes per context token, which for Claude is unpublished.
- **First measurement past 128k.** Krupp et al. (arXiv:2610.39621) fit compute time with an `input x output` term on a 119B MoE model from 10k to 210k tokens of input, and find that time predicts measured energy to within 2.5%. In their fit the context term equals the base cost per output token near 180-190k tokens of context (computed here from their Table 1). That is at batch 1; batched serving shares weight reads across requests but not KV reads, so the crossover sits lower in production.
- **Price-weighted attribution is off per request.** Splitting a batch's energy by `input + 5 x output`, the weighting of list prices, misattributes 13-72% per request (Luo et al.). The Fable multiplier here is price-derived, and the Opus one partly, which carries the same caveat.

Not found: any energy measurement past 16k context at realistic batch sizes, any for compressed-KV attention (MLA, FP8 caches), and any public emissions filing by Anthropic under California's SB 253 as of 2026-11-16.

### What changed since (December 2026)

Read between 16 November and 22 December 2026. No factor moves.

- **Cached history is measured at agent lengths.** On one open model served one request at a time, a hit costs 0.10 of a fresh read at 128k tokens of cached history and 0.06 at 240k, about three quarters of it while the reply is written (Sreenivasa, arXiv:2612.20495; table in Cache read energy). The default 0.08 sits inside that range. Three sentences above read as of their date: the September table's "no hit-versus-miss measurement at 100k+", and in the November block the `cache_read_factor` described as a prefill residual and FP8 caches listed as unmeasured.
- **A provider publishes how it shares energy between requests.** OpenAI gives a cached token no weight and an uncached input token the weight of a generated one (see Cache read energy). Its median query is 0.33 Wh and its mean 2.9 Wh, ChatGPT and Codex together, July 2026, API traffic excluded; it gives no figure per token or per model.
- **Token traces of agent work.** Ten weeks of one engineer's Claude Code use, close to a billion tokens: 94.8% are cache reads, about 260 cached tokens are read for each generated one, and the parent session's log reports only a subagent's final call, a tenfold undercount of delegated tokens (Vartziotis et al., arXiv:2611.20873, modelled energy, no measurement). This tool reads each subagent's own transcript (see Token counting and deduplication).

- **An estimate of Claude Code itself, 2.8x below this tool.** GitHub (15 December, [How GitHub Copilot Fusion can save energy on coding agent tasks](https://blog.github.com/ai-and-ml/github-copilot/how-github-copilot-fusion-can-save-energy-on-coding-agent-tasks/)) puts Claude Code with Opus 5.5 at 800 Wh per attempt on Terminal-Bench 4.1, data centre overhead included. On the token counts it gives (269,135 output, 744,202 fresh input, 23,332,368 cached input), the Opus factors here give 2,259 Wh. It is an estimate, not a measurement: it matches Opus 5.5 to an open-weight model, Kimi K3.1 Pro, and names that match as an assumption, and it comes from a vendor comparing its own product. Its relative weights are close to the ones here: a fresh input token at 3.1% of an output token (4.7% here), a cached one at 6.1% of a fresh one (8% here). So the disagreement is about the level, not the shape of the formula.
- **GPU energy on replayed Claude Code sessions, at production load.** SemiAnalysis's [InferenceX](https://inferencex.semianalysis.com) publishes, since September, the GPU energy of open-weight models serving recorded Claude Code sessions, with prompts past 100k tokens and many sessions at once. This is the measurement the review clause below was waiting for. It covers open models on NVIDIA hardware, GPU power alone, on fully loaded servers, and the result depends heavily on the GPU generation. It has not been turned into a factor here; that is for the review.

Not found: any statement by Anthropic on energy, emissions or hardware, any public SB 253 filing as of 2026-12-15, any energy figure for the Trainium and TPU part of its fleet, and any hit-versus-miss measurement of cached history at production batch sizes beyond the four-session test above.

**Why no factor moves yet.** On Opus and Sonnet the new figures agree on the direction and not on the size: this tool is above them by 1.3x (EcoLogits 0.12.0) to 2.8x (GitHub) on Opus, and by about 2x on Sonnet (EcoLogits). On Fable, EcoLogits is about level with the factor here. None measures Claude, and which hardware serves it is not published. A change of factor also re-prices every stored session, so it is made once, at a review, with its derivation.

**Next review:** March 2027, or earlier if Anthropic publishes per-model energy, if a source independent of the ones above places Opus more than 2x below the factor here, or if the fleet mix shifts further toward gas-powered capacity. The clause that stood here until December 2026, a measurement past 100k context at realistic batch sizes, has been met. The review takes it in and keeps its date: turning those measurements into a factor needs a derivation checked by someone else first. AFNOR SPEC 2314 asks for an annual review of factors; this section is the dated record.

## Equivalences used in reports

`/carbon-report` prints two lines: the car row of the detected set, applied to the all-time total, and the share of a 2 t per-person annual budget, applied to the current calendar year (see [Annual budget line](#annual-budget-line)). The cards print the same car row. The other rows of each set below (Gemini prompt, TGV, steak, smartphone charge) stay in `data/factors.json` with their derivations, but no report prints them any more: a number of prompts or of steaks gave no usable sense of scale.

Equivalences are locale-dependent. A car, a kWh and a kilo of beef each differ by a factor of 2 or more between countries, so a single set is wrong for most readers: ADEME and SNCF factors describe a French fleet and a nuclear-heavy grid (and a TGV means nothing outside France), while EPA factors describe the heaviest car fleet in the OECD. Three sets ship.

### Default (world average)

| Activity                        | Emission factor   | Source                              |
| ------------------------------- | ----------------- | ----------------------------------- |
| Car (world average, real-world) | 200 gCO2/km       | Derived, see below                  |
| Median Gemini prompt            | 0.03 gCO2e        | Google, Aug 2025 (arXiv:2508.15734) |
| Smartphone charge               | 8.7 gCO2e         | Derived, see below                  |
| Beef steak (150 g)              | 14900 gCO2e/steak | Derived, see below                  |

The car figure is derived because no institution publishes a real-world global fleet average. The only global number is GFEI/IEA's **167 gCO2/km rated** for new light-duty vehicles (2019), a type-approval value, and rated values understate on-road emissions. The gap used here is ~20%, the EU-average gap in the JRC's OBFCM on-board fuel-consumption data for 2021 (~22%) as reported by [ICCT](https://theicct.org/wp-content/uploads/2024/01/ID-76-%E2%80%93-EU-WLTP_final.pdf); note that the same paper's own spritmonitor-based estimate is lower (14% for 2022 Germany) while the US gap is larger, so ~20% is a middle, not a measurement. 167 x 1.2 = 200, which lands between the two published real-world anchors, EU ~171-180 and US ~215-244, the expected place for a world average. The gap is EU-measured but applied to a global rated figure: one more reason not to read the third digit as meaningful.

The smartphone charge is EPA's published per-charge energy (0.019 kWh) at the world grid intensity: 0.019 kWh x 458 gCO2e/kWh = 8.7 g. The intensity is Ember's [Global Electricity Review 2026](https://ember-energy.org/latest-insights/global-electricity-review-2026/electricity-demand-and-supply-trends/) figure for 2025 (generation-side, so grid transmission losses are not counted). EPA's own 12.4 g US figure runs the unrounded charge energy at 637 g/kWh, which is EPA's national **marginal** (non-baseload) rate for delivered electricity, not the US average delivered intensity (~393 g/kWh on the same EPA page). The US-vs-world gap on this row is therefore mostly marginal-vs-average rate, on top of the grid-mix difference.

The steak is the global mean for beef from dedicated beef herds, [99.48 kgCO2e/kg of product](https://ourworldindata.org/grapher/ghg-per-kg-poore) (Poore & Nemecek, Science 2018, 38,700 farms in 119 countries), times the same 150 g portion the French row uses. It is 3.5x the ADEME figure mainly because the global mean carries land-use change, above all Amazon pasture conversion, which French and US production do not.

### US locale

| Activity                        | Emission factor  | Source                                                     |
| ------------------------------- | ---------------- | ---------------------------------------------------------- |
| Car (US average, tailpipe CO2e) | 393 gCO2e/mile   | EPA GHG Equivalencies (3.93e-4 tCO2e/mile, 2022 fleet)     |
| Median Gemini prompt            | 0.03 gCO2e       | Google, Aug 2025 (arXiv:2508.15734)                        |
| Smartphone charge               | 12.4 gCO2        | EPA GHG Equivalencies (1.24e-5 tCO2/charge, US marginal grid rate, 2022) |
| Beef steak (150 g)              | 6400 gCO2e/steak | Putman et al. 2023, 42.7 kgCO2e/kg x the portion           |

Both EPA factors come from the [Greenhouse Gas Equivalencies Calculator references](https://www.epa.gov/energy/greenhouse-gas-equivalencies-calculator-calculations-and-references). The car row stays in miles, the unit EPA publishes and the unit a US reader measures a drive in; converted it is 244 gCO2e/km. The charge row uses EPA's non-baseload marginal electricity rate (see the world-set note above), the rate EPA itself uses for this equivalency. The steak is [Putman et al. 2023](https://www.sciencedirect.com/science/article/pii/S0959652623009241) (Journal of Cleaner Production), a cradle-to-grave assessment of US beef whose functional unit is consumed boneless beef, so it counts processing, distribution, retail and consumption on top of production.

### French locale

| Activity                 | Emission factor  | Source                                                                   |
| ------------------------ | ---------------- | ------------------------------------------------------------------------ |
| Car (thermal, lifecycle) | 142 gCO2e/km     | ADEME Impact CO2, 2025 car footprint model                               |
| Median Gemini prompt     | 0.03 gCO2e       | Google, Aug 2025 (arXiv:2508.15734)                                      |
| TGV (full scope)         | 3.5 gCO2e/km     | SNCF open data 2024, per passenger-km                                    |
| Beef steak (150 g)       | 4200 gCO2e/steak | [ADEME Impact CO2](https://impactco2.fr/outils/alimentation/boeuf), 2025 |

The steak factor is the Impact CO2 beef average (28.0 kgCO2e/kg, Agribalyse 3.2, page updated 15/01/2025) times a 150 g portion.

### Annual budget line

The second line compares this calendar year's total with 2 tCO2e, for example `Since January 1: 1,214 kgCO₂, 61% of a 2 t per-person annual budget`.

The 2 t figure is the order of magnitude commonly given for a person's whole carbon footprint in 2050 on a path compatible with the Paris Agreement. Carbone 4, [*Faire sa part ? Pouvoir et responsabilité des individus, des entreprises et de l'État face à l'urgence climatique*](https://www.carbone4.com/files/73_publication_faire_sa_part.pdf) (C. Dugast, A. Soyeux, June 2019): "un Français moyen baisse son empreinte des quasi 11 tCO2e/an actuelles… à environ 2 tCO2e par personne et par an, d'ici 2050", from 10.8 t in 2017. ADEME's footprint calculator Nos Gestes Climat uses the same target, [Objectif 2 tonnes](https://nosgestesclimat.fr/blog/environnement/reduire-empreinte-carbone-objectif-deux-tonnes) (published 2025-09-12, updated 2026-03-05): "en 2050, nos émissions devront tourner autour de 2 tonnes de CO₂e par personne et par an", a world average drawn from the IPCC 1.5 °C scenarios.

What the line means and does not mean:

- It is a target for everything a person emits in a year (housing, transport, food, goods, the public services they use), not a quota for AI or for work tools. The same Nos Gestes Climat article puts the public-services share alone at about 1.5 t per French person today, so the room left for anything else in a 2 t footprint is small.
- It is used as a scale: it turns a kilogram figure into a share a reader can place. The target is for 2050, the comparison runs on this year's emissions.
- The comparison runs on the current calendar year only (the CO2 emitted in it, local time, see [When a session's CO2 counts](#when-a-sessions-co2-counts); excluded sessions left out), never on the all-time total: an annual budget against a multi-year total would mix two time spans. On January 1 the share starts again from zero.
- The figure is this tool's usage-only compute estimate (see the scope sections above), which leaves out embodied hardware and training, so the share leaves them out as well.

The value lives in the skill (`skills/carbon-report/SKILL.md`), not in `data/factors.json`: it is not an emission factor and no other script reads it.

### Locale detection

Read in order: `CLAUDE_CARBON_LOCALE`, `LC_ALL`, `LC_MESSAGES`, `LANG`, then macOS `AppleLocale` (hooks and GUI-launched shells often carry no `LANG`). `C` and `POSIX` values are skipped: they are sentinels scripts export to stabilize parsing, not user locales. `fr` and any `fr_FR`/`fr-FR` variant (`fr.UTF-8`, `fr_FR.UTF-8`, ...) select the French set. An undetected locale gets the world set and English text (earlier releases gave it the French set); set `CLAUDE_CARBON_LOCALE=fr` to keep the French set, and French text on the card and in the pane (`/carbon-report` is in English everywhere). Anything containing `_US` or `-US` selects the US set; everything else, including non-France francophone locales (`fr_BE`, `fr_CA`, `fr_CH`), gets the world average. `CLAUDE_CARBON_LOCALE` forces a set (a set name or a locale string). The factors live in `data/factors.json` under `equivalences`; the selection logic is `scripts/equiv-lib.sh`, shared by `/carbon-report` and the card generator.

The PNG cards: the FR card always carries the ADEME factor in km, the EN card follows the detected locale down to the unit (miles on a US locale). The EN card and `/carbon-report` therefore always use the same factor set, but their totals can still differ: the `/carbon-report` car row runs on the all-time total while a card covers its report window. Each card names its car factor under the figure, and the `Totals since` line prints it after the distance: the PNG travels alone, so the same "car equivalent" would otherwise mean three different things depending on the set.

Scope varies across the sets and across rows. The EPA car factor is tailpipe combustion (CO2, CH4, N2O), the world one tailpipe CO2, the ADEME one lifecycle including vehicle manufacture. The three steak factors come from three different LCA traditions and span 4200 to 14900 gCO2e, driven by land-use change and by where the system boundary stops. So the numbers in one row are not comparable across sets, and none is scope-matched against this tool's usage-only compute figure. The equivalences are illustrative.

Refreshed 2026-07-31: earlier releases used 120 g/km (car, close to the EU new-vehicle homologation average, misattributed to ADEME), 0.2 g per Google search (a 2009 blog figure misattributed to the 2023 environmental report), 19 g per email with attachment (ADEME 2011, withdrawn; the current ADEME reference email is ~2.5 g) and 2.4 g/km (TGV, untraceable).
