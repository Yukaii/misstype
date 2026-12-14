# Toneless search and rerank reach · 2026-12-14

Toneless Bopomofo is the primary target of this experiment (Part 9). Production
`core-zig/` and `Resources/word_model.bin` start from `main` (`e463141`, v0.7.2,
`56,345,056` B MSTL v2 + embedded MSNM v1).

## Background (from Part 8)

In Part 8 ([`toneless-gap.md`](toneless-gap.md), rejected on `v3`), paired
diagnosis of the 243 gap rows (toned right `@1`, bare clean wrong) on spent dev
data (`v1-val` + `v2`) established two distinct bottlenecks:

1. **Search pruning (`~40%` absent from `@16`)**: 69 of 98 absent gap rows had
   a clean path within current per-node entry caps but were pruned out of the
   16-slot word beam (plus 23 cut by entry caps and 6 dropped in cross-split
   merge). Static lexicon `entry.score` is added on top of the word model during
   search (`0.50 * entry.score + 0.50 * log P_bi`), favoring short high-unigram
   wrong-tone candidates and evicting contextually supported clean paths.
2. **Rerank reach (`~31%` of present misses unscored by MSNM)**: of the 139
   present gap rows in `@16`, 43 were never evaluated by MSNM (`neural_max_cands
   = 5`, `neural_margin = 3.2` nats, or `elig_count < 2`), even though MSNM
   preferred the reference over bare top-1 in 20 of those unscored cases.

Part 8's global toneless weight shift (`tlm-cap12`: `w = w_tri = 0.75`,
primary-split `cap = 12`, unchanged MSNM window) lifted `v3` `bare/clean @16`
by `+26` (`28W/2L`, `p = 8.68e-7`), but weakened `entry.score` in final ranking
(causing 12 polyphonic/homophone `@1` losses on `v3`) and left rescued
candidates at ranks 6–16 unscored by MSNM, yielding only `+14` `bare/clean @1`
(`26W/12L`, `p = 0.03355`) and missing the `>= +2.0%` (`p < 0.01`) threshold.

## Hypotheses

This trial pre-declares at most two hypotheses (tested individually and
combined) on eligible pure toneless runs (`word_model` active, `pure_run`,
`recover`, non-Latin boundaries `before != .latin` and `after != .latin`,
`syllables.len >= 4`, every syllable untoned), without re-running Part 8's
`tlm-cap12` weight-rebalance config:

- **H1 (rerank reach)**: for eligible toneless runs, let MSNM score more
  candidates (top-10 and a wider nat window) using a bit-identical batched
  prefix-trie evaluator (`scoreBatch` in `neural_lm.zig`: level-by-level BFS
  batching up to 4 sibling trie nodes per int8 weight read, with exact
  uncached-node cache-capacity checking to prevent mid-rerank KV evictions) so
  ranking errors at ranks 6–16 can be fixed within the latency budget.
- **H2 (LM-scored pruning)**: during beam search (`decodeOptions` and `Merger`)
  on eligible toneless runs, decouple the beam-pruning key (`prune_score`) from
  the final candidate `score` (`0.50 * entry.score + 0.50 * log P_bi` ->
  `rerankTrigrams` at `0.58`), pruning paths by the MSTL v2 word-model
  (trigram/bigram) path score instead of static lexicon frequency so clean
  paths survive to `@16` without weakening `entry.score` reading priors in
  final scoring. Fast pre-resolved trigram context lookup (`resolveCtx` /
  `logTriWithCtx` in `trigram_lm.zig`) keeps beam search within the latency
  budget without widening the 16-slot beam.

## Data and sealed v4 confirmation split

All earlier splits (`v1-val`, `v2`, `v3`; `2,688` documents total) are spent
for confirmation and serve strictly as development data (at most 5 configs
explored on dev, all recorded).

A new sealed **v4 confirmation split** was built by
`tools/probes/toneless-search/build_v4_split.py` (seed `501217`) from unused
HPLT 2.0 `zho_Hant` shard `01660` (pinned revision
`d1324a5283f762ee62c2a5c81de08fc6450ea540`, registered in
`third_party/HPLT/sources.json` as `v4 evaluation only, never training`):

- Pure Tier-0 native Taiwan document filter (`classify_taiwan_doc == 0`).
- Strict domain disjointness against all `2,387` unique domains across `v1`
  (`train`, `validation`, `test`), `v2`, and `v3`, with per-domain cap
  `1024 // 12 = 85` (actual max `15`).
- Exact and six-character sliding-window rejection against `3,570,976` excluded
  windows covering `typing_corpus.tsv` (`556`), `cursor_replay.py` (`80`),
  Common Voice `validated_sentences.tsv` (`20,786`), `exclude.txt` (`3,494`),
  `tw_news`/`tw_chat`, `tools/eval/external_v1.json`, `400` common lexicon
  words, `276,979` distillation mined train/val strings, and all `3,664` v1 +
  `1,024` v2 + `1,024` v3 references plus their unranked merger candidate
  inventories (`--inventory`, both rerankers bypassed, zero ranking metrics
  computed), plus self-deduplication across chosen v4 documents.
- Identical physical edits (`clean`, `neighbor`, `transpose`, `delete`,
  `insert`, `wrong`) across `toned`, `partial` (~25% tones), and `bare` (0
  tones; `bare/wrong` adds one wrong tone).

| Artifact | Details | SHA-256 |
|---|---|---|
| Source shard `01660` | `zho_Hant/train-01660-of-01722.parquet`, `307,123,945` B | `d077ca2f3e6025d85e7c2a9edb9db59c0b7f9d293bc93b394aff1ba5474401fd` |
| **Sealed v4 confirmation** | **`1,024` docs, `493` domains (max `15`/domain), seed `501217`** | **`07cdb398be48c9a1288ec47ff9dd731747eb85cc497483d5d1fac85fc7856233`** |
| Dev split `v1-val` (spent) | `640` docs, `287` domains, seed `501214` | `8b7edb863b907546b3fad00959ff7698aa0945c4481bb683cce12eecc01f805f` |
| Dev split `v2` (spent) | `1,024` docs, `347` domains, seed `501215` | `796e3ffba297dddc5317f8214e1c8080cc6ff9320c2a69ee7a2f358c15a7ede2` |
| Dev split `v3` (spent) | `1,024` docs, `753` domains, seed `501216` | `a10262e5731cca085d1e100c368c43ddb5403d0e24a0766970458b9ced346cb8` |
| Shipped model (frozen) | `Resources/word_model.bin`, `56,345,056` B, weight `0.5` | `c7b67ed4ccd36f369f9cc0d8af764dfdfd9a98d294c6fff398e1d202a1d355c7` |

## Pre-declared candidate configurations (at most 2)

Both candidate configurations scope exclusively to eligible pure toneless runs
(`word_model` active, `pure_run`, `recover`, `before != .latin`,
`after != .latin`, `syllables.len >= 4`, zero explicit tones), keep the
standard `word_model_weight = 0.50` / `rerank_trigram_weight = 0.58` final
word-LM scale, add `+0` model bytes, and expose an off switch
(`MISSTYPE_TONELESS_SEARCH=0`) proven byte-identical to baseline on all spent
dev data (`v1-val`, `v2`, `v3`):

1. **`h1-reach` (H1 alone — wider batched MSNM rerank reach)**:
   - Batched prefix-trie MSNM (`scoreBatch`) with `toneless_neural_max_cands =
     10`, `toneless_neural_margin = 6.0`, `toneless_neural_right_margin = 2.5`
     on eligible toneless runs. Beam search unchanged.
2. **`h1h2-fast` (Combined H2 LM-scored pruning + H1 batched MSNM rerank reach)**:
   - **H2**: dual-score LM-scored beam pruning (`toneless_prune_lm = 0.90`,
     `sameText` deduplication breaking `prune_score` ties by `score`) on the
     top-2 splits (`merger.budget >= 11`), using pre-resolved MSTL v2 trigrams
     (`resolveCtx` / `logTriWithCtx`) and `toneless_prune_cap = 10` on the
     primary split (`merger.budget == 12`) and cached MSTL v2 bigrams on the
     second split (`merger.budget == 11`); splits 3–12 and `recover` stay at
     baseline speed and scoring. Final candidate `score` keeps the baseline
     `w = 0.50` / `w_tri = 0.58` scale.
   - **H1**: batched prefix-trie MSNM (`scoreBatch`) with
     `toneless_neural_max_cands = 10`, `toneless_neural_margin = 6.0`,
     `toneless_neural_right_margin = 2.0`, and toneless MSNM rerank weights
     `toneless_neural_weight = 0.55`, `toneless_neural_eos_weight = 0.20` on
     eligible toneless runs.

## Dev selection rule

Explore at most 5 configurations on spent dev (`v1-val` + `v2` + `v3`,
`N = 2,688` docs across all 18 conditions + `5,376` sessions) and record every
explored configuration. For the pre-declared candidates (`h1-reach`,
`h1h2-fast`), also run `typing_eval` (`12,600` cases, 2 seeds, model on),
`typo_reach` (`2,800` cases), interleaved fresh-process A/B latency and peak
memory (`>= 5` reps on the `42,620`-label `bench_zh` workload, ReleaseFast
arm64, mixed off and mixed on), and off-switch parity
(`MISSTYPE_TONELESS_SEARCH=0`).

Disqualify any configuration that fails any dev safety gate:
- `bare/clean @16` net loss (`< 0`),
- any net `@1` loss on `bare/neighbor`, `bare/transpose`, `bare/delete`, or
  `bare/insert`,
- any net `@1` loss or `> 0.3%` individual `@1` losses on any `toned/*` or
  `partial/*` row,
- `typing_eval`: any persona with more exact losses than wins, any increase in
  false English switches (`> 0`), or any increase in overall `unreachable`,
- `typo_reach`: any newly unreachable loss (`> 0`),
- interleaved A/B median `p95` latency increase `> +10.0%` (mixed off or mixed
  on) or peak `phys_footprint` increase `> +2.0 MB`,
- `MISSTYPE_TONELESS_SEARCH=0` not byte-identical to baseline on dev.

Among qualifying pre-declared configurations, lock the one with the highest
combined dev (`v1-val` + `v2` + `v3`) `bare/clean @1` net gain, breaking ties
by higher `bare/clean @16` net gain, then lower dev session `unreachable`, then
`h1-reach`. Commit the dev lock separately before evaluating sealed `v4`
**exactly once**, guarded by `.cache/ranking-v4/v4.started`.

## Pass thresholds on sealed v4 confirmation (`N = 1,024`)

All thresholds are fixed before any ranking metric is computed on `v4`:

- **`bare/clean @1`**: net gain **`>= +21` rows (`>= 2.0%` of `1,024`)** AND
  exact two-sided McNemar **`p < 0.01`**.
- **`bare/clean @16`**: net change **`>= 0` rows** (no net loss).
- **`bare` slip rows (`bare/neighbor`, `bare/transpose`, `bare/delete`,
  `bare/insert`)**: net `@1` change **`>= 0` rows** in every row (no net `@1`
  loss).
- **`toned/*` (6 rows) and `partial/*` (6 rows)**: net `@1` change
  **`>= 0` rows** AND at most **`3` individual rows lost (`<= 0.3%` of
  `1,024`)** per row.
- **`typing_eval` (`12,600` cases, 2 seeds, model on)**: no persona with more
  exact losses than wins (`wins >= losses` per persona across all `zh/*` and
  `mixed/*` personas), false English switches **`+0`** (on v4 sessions and
  `typing_eval` `mixed`), and overall `unreachable` count **not increased**.
- **`typo_reach` (`2,800` cases, 7 classes)**: **`0`** newly unreachable losses
  across all classes.
- **Model file**: **`<= +1,048,576` bytes** (`+0` B; `56,345,056` B unchanged).
- **Latency and peak memory** (interleaved fresh-process A/B, `>= 5` reps on
  `bench_zh`, ReleaseFast arm64, mixed off and mixed on): median `p95` latency
  **`<= +10.0%`** and peak `phys_footprint` **`<= +2.0 MB`**.
- **Off-switch parity**: `MISSTYPE_TONELESS_SEARCH=0` byte-identical to
  baseline on dev (`v1-val` + `v2` + `v3`).

## Stop rules

If the locked configuration fails any primary threshold on `v4`, reject the
change, save a replayable patch and all scripts under
`tools/probes/toneless-search/`, and revert production `core-zig/` and
`Resources/` to baseline. Do not retune or re-open `v4`.
