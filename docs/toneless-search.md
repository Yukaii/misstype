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

---

## Dev exploration and config lock (spent dev `v1-val` + `v2` + `v3`, `N = 2,688`; `v4` still sealed)

Exactly 5 configurations were explored on the combined spent dev data (`v1-val`
640 + `v2` 1,024 + `v3` 1,024 = `2,688` documents, `48,384` decodes, `5,376`
sessions). Zero metrics have been computed on sealed `v4`.

### All 5 explored dev configurations (`N = 2,688`, baseline `bare/clean = 1,905 / 2,158 / 2,290`)

| # | Config | Description | `bare/clean Δ@1` (`v1`/`v2`/`v3`, `W/L`, `p`) | `bare/clean Δ@4 / Δ@16` | `bare` slips Δ@1 (`nb`/`tr`/`del`/`ins`) | `toned`/`partial` (12 rows) | Dev sessions Δ (`unr`/`picks`/`fix`/`sw`) | A/B p95 off / on | Peak med off / on | Dev gate |
|---|---|---|---|---|---|---|---|---|---|---|
| 0 | Off-switch (`=0`) | `MISSTYPE_TONELESS_SEARCH=0` (with batched MSNM `scoreBatch`) | `+0` (`+0`/`+0`/`+0`, `0/0`) | `+0` / `+0` | `0/0/0/0` | `0W/0L` | `0/0/0/+0` (byte-identical) | `+1.37%` / `+1.11%` (3r) | `-2.16` / `-0.03 MB` | Parity OK |
| 1 | `cfg1-h1-reach` | Pure H1: batched MSNM `k=10, m=6.0, rm=2.5` (no H2 pruning) | `+7` (`+1`/`+3`/`+3`, `7W/0L`, `0.0156`) | `+30` / `+0` | **`-2`**/`+5`/`+0`/`+2` | `0W/0L` | `+0/-19/-867/+0` | `+2.39%` / `+5.26%` (3r) | `-2.18` / `-0.26 MB` | Disq. (`nb -2`, `te unr +1`) |
| 2 | `cfg2-h2-bi-prune` | Pure H2 (bigram, pre-fix): `prune_lm=1.0`, baseline final score/MSNM | `-1` (`+0`/`-3`/`+2`, `23W/24L`, `1`) | `+19` / `+56` (`71/15`) | `+3`/`+0`/`+4`/`+11` | `0W/0L` | `-5/-25/-1,449/+0` | — | — | Disq. (bug) |
| 3 | `cfg3-h2-tri-prune` | Pure H2 (trigram, pre-fix): `prune_lm=1.0, tri=1` all splits | `+8` (`+0`/`+1`/`+7`, `33W/25L`, `0.358`) | `+19` / `+73` (`83/10`) | `+2`/`+6`/`+2`/`+13` | `0W/0L` | `-3/-45/-1,126/+0` | `+7.33%` / **`+15.03%`** (3r) | `-1.95` / `-0.30 MB` | Disq. (p95, bug) |
| 4 | `cfg4-h1h2-pure` | Fixed `sameText` tie-break + H2 (`prune_lm=0.90`, primary tri) + H1 (`k=10, m=6.0, rm=2.5`, `w_nn=0.40`) | `+35` (`+7`/`+11`/`+17`, `37W/2L`, `2.84e-9`) | `+70` / `+71` (`77/6`) | `+3`/`+25`/`+4`/`+9` | `0W/0L` | `-1/-105/-2,442/+0` | `+5.91%` / **`+13.44%`** (3r) | `-1.20` / `+1.51 MB` | Disq. (`mixed_on` p95) |
| 5 | **`h1h2-fast` (locked)** | **Top-2 split H2 (`prune_lm=0.90`, primary tri + `cap=10`) + H1 (`k=10, m=6.0, rm=2.0, w_nn=0.55, w_neos=0.20`)** | **`+50` (`+13`/`+13`/`+24`, `71W/21L`, `1.62e-7`)** | **`+80` / `+87` (`96/9`, `1.63e-19`)** | **`+39`/`+37`/`+14`/`+66`** | **`0W/0L`** | **`-13/-186/-4,165/+0`** | **`+3.72%` / `+7.00%` (5r)** | **`-1.80` / `+0.34 MB`** | **PASS & LOCK** |

Key diagnostic findings during dev exploration:
- **Configs 2–3 isolated a `sameText` tie-breaking bug** in `Beam.add` and
  `Merger.insert`: when `prune_score` tied across two readings of the same
  polyphonic character (e.g., `上` `ㄕㄤˇ` vs `ㄕㄤˋ`), deduplicating on
  `exist_key >= cand_key` discarded the higher-`entry.score` reading. Breaking
  `prune_score` ties by `score` eliminated 23 bogus `@1` losses (`37W/2L` in
  Config 4).
- **Scoping H2 pruning to the top-2 splits (`merger.budget >= 11`)** plus exact
  uncached-node KV cache checks in `scoreBatch` cut `mixed_on` p95 from
  `+13.44%` (Config 4) down to **`+7.00%`** (`+3.72%` mixed-off, 5 interleaved
  reps) while preserving the full `@16` recall gain (`+87` with primary-split
  `cap = 10`).
- **H1 + H2 synergy**: `cfg1-h1-reach` alone gained only `+7` (`7W/0L`) on
  baseline `@16` (and failed dev gates on `bare/neighbor -2` and `typing_eval`
  `unreachable +1`). Pairing H2's `+87 @16` rescue with H1's wider batched MSNM
  reach (`k=10, m=6.0, rm=2.0, w_nn=0.55, w_neos=0.20`) lifted `bare/clean @1`
  to **`+50`** (`71W/21L`, `p = 1.62e-7`) and all four bare slip rows
  (`+39/+37/+14/+66`, all `p <= 0.0013`) while preserving `0W/0L` across all
  12 `toned/*` and `partial/*` rows and `0W/0L` across `mixed` and `typo_reach`.

### Dev regression & A/B checks for locked `h1h2-fast` (pre-v4)

- **`typing_eval` (`12,600` cases, 2 seeds, model on)**: `zh` exact
  `7,645 -> 7,684` (`+39`, `51W/12L`, `p = 7.46e-7`), `picks/100` `0.914 ->
  0.859`, `fix_keys` `0.250 -> 0.237`, `unreachable` `566 -> 562` (`-4`; `6`
  gained / `2` lost), total reached `zh` picks `515 -> 484` (`49` fewer / `12`
  more on both-reached); every persona has `wins >= losses` (`zh/clean-toneless`
  `14/4`, `zh/toneless` `17/5`, `zh/sloppy` `18/2`, `zh/measured` `1/0`,
  `zh/partial-tones` `1/1`, all other `zh` and all 9 `mixed` personas `0/0`).
- **`typo_reach` (`2,800` cases, 7 classes)**: `0W/0L` across all 7 classes.
- **Interleaved fresh-process A/B (`5` reps, ReleaseFast arm64, `42,620`-label
  `bench_zh`)**:
  - `mixed_off`: median p95 `1.282250 -> 1.330000 ms` (`+47.75 us`, `+3.72%`,
    paired med `+44.92 us`), peak med `26.788 -> 24.986 MB` (`-1.802 MB`, max
    `28.492 -> 29.524 MB`, `+1.032 MB`).
  - `mixed_on`: median p95 `1.568292 -> 1.678125 ms` (`+109.83 us`, `+7.00%`,
    paired med `+111.54 us`), peak med `34.276 -> 34.620 MB` (`+0.344 MB`, max
    `35.996 -> 35.390 MB`, `-0.606 MB`).
- **Off-switch parity (`MISSTYPE_TONELESS_SEARCH=0`)**: byte-identical to
  baseline across all `48,384` dev decodes (`v1-val`, `v2`, `v3`) and `5,376`
  dev sessions.
- **Model file**: `56,345,056` B (`+0` B).

Under the pre-registered dev selection rule, **`h1h2-fast` locks** as the sole
configuration evaluated once on sealed `v4`.

---

## Once-only sealed v4 confirmation and disposition

**Disposition: REJECT and revert production code (`core-zig/` and
`Resources/word_model.bin` unchanged from `main` `e463141`).** The replayable
patch is preserved at `tools/probes/toneless-search/toneless-search.patch`
alongside all split-building and evaluation scripts under
`tools/probes/toneless-search/`.

- Pre-registration commit: `148354d45e030885ac61b7b32a2605d2493a9ddd`
- Pre-v4 dev-lock commit: `ab0e3bd9dfbe6c784fb7d753b651846d8f5e3d0d`

### Primary gate summary (`v4`, `N = 1,024`, locked `h1h2-fast`)

| Gate | Pre-registered threshold | Observed (`h1h2-fast`) | Result |
|---|---|---|---|
| **`bare/clean @1`** | **`>= +21` (`>= +2.0%`) and `p < 0.01`** | **`+16` (`+1.56%`, `26W/10L`, `p = 0.01133`)** | **FAIL** |
| `bare/clean @16` | `>= 0` (no net loss) | **`+32`** (`38W/6L`, `p = 9.43e-7`) | PASS |
| `bare/neighbor @1` | `>= 0` (no net loss) | **`+12`** (`24W/12L`, `p = 0.06525`) | PASS |
| `bare/transpose @1` | `>= 0` (no net loss) | **`+7`** (`20W/13L`, `p = 0.2962`) | PASS |
| `bare/delete @1` | `>= 0` (no net loss) | **`+4`** (`6W/2L`, `p = 0.2891`) | PASS |
| `bare/insert @1` | `>= 0` (no net loss) | **`+29`** (`38W/9L`, `p = 2.49e-5`) | PASS |
| `toned/*` and `partial/*` (12 rows) | `>= 0` net and `<= 3` (`0.3%`) lost/row | **`0W/0L`** across all 12 rows | PASS |
| `typing_eval` per-persona exact | `wins >= losses` per persona | `zh` `51W/12L` (`p = 7.46e-7`), `mixed` `0W/0L`, all 18 personas `>= 0` | PASS |
| False English switches | `+0` | v4 sessions `13 -> 13` (`+0`); `mixed` `0W/0L` | PASS |
| Overall `unreachable` | not increased | `typing_eval` `566 -> 562` (`-4`); v4 sessions `388 -> 391` (`+3`) | Mixed (fail on v4 sessions) |
| `typo_reach` (`2,800` cases) | `0` losses | **`0W/0L`** across all 7 classes | PASS |
| Model bytes | `<= +1,048,576` B | `56,345,056` B (`+0` B) | PASS |
| Interleaved A/B p95 (`5` reps) | `<= +10.0%` | `+3.72%` (`+47.8 us`) off / `+7.00%` (`+109.8 us`) on | PASS |
| Interleaved A/B peak memory (`5` reps) | `<= +2.0 MB` | `-1.80 MB` med (`+1.03 MB` max) off / `+0.34 MB` med (`-0.61 MB` max) on | PASS |
| Off-switch parity (`MISSTYPE_TONELESS_SEARCH=0`) | byte-identical on dev | `48,384` dev decodes + `5,376` dev sessions byte-identical | PASS |

Under the pre-registered stop rule, failing the primary `bare/clean @1` bar
(`+16` vs `>= +21`, `p = 0.01133` vs `p < 0.01`; plus `v4` session
`unreachable` `+3`) rejects shipping despite strong `@4` (`+34`), `@16`
(`+32`, `p = 9.43e-7`), bare-slip, and `typing_eval` gains.

### Once-only sealed v4 confirmation detail (`1,024` docs, `493` domains, seed `501217`)

Strict `@1 / @4 / @16`; paired `W/L` and exact two-sided McNemar `p` on `@1`
and `@16`. Guarded by `.cache/ranking-v4/v4.started`.

| Mode | Edit | Base (`@1/@4/@16`) | `h1h2-fast` (`@1/@4/@16`) | W/L `@1` (`p`) | W/L `@16` (`p`) |
|---|---|---:|---:|---:|---:|
| Toned | clean | 848 / 949 / 989 | 848 / 949 / 989 | 0/0 (1) | 0/0 (1) |
| Toned | neighbor | 717 / 859 / 898 | 717 / 859 / 898 | 0/0 (1) | 0/0 (1) |
| Toned | transpose | 839 / 939 / 981 | 839 / 939 / 981 | 0/0 (1) | 0/0 (1) |
| Toned | delete | 559 / 704 / 755 | 559 / 704 / 755 | 0/0 (1) | 0/0 (1) |
| Toned | insert | 596 / 817 / 862 | 596 / 817 / 862 | 0/0 (1) | 0/0 (1) |
| Toned | wrong | 756 / 900 / 949 | 756 / 900 / 949 | 0/0 (1) | 0/0 (1) |
| Partial | clean | 731 / 833 / 897 | 731 / 833 / 897 | 0/0 (1) | 0/0 (1) |
| Partial | neighbor | 263 / 524 / 560 | 263 / 524 / 560 | 0/0 (1) | 0/0 (1) |
| Partial | transpose | 241 / 470 / 502 | 241 / 470 / 502 | 0/0 (1) | 0/0 (1) |
| Partial | delete | 117 / 150 / 170 | 117 / 150 / 170 | 0/0 (1) | 0/0 (1) |
| Partial | insert | 117 / 478 / 517 | 117 / 478 / 517 | 0/0 (1) | 0/0 (1) |
| Partial | wrong | 606 / 738 / 813 | 606 / 738 / 813 | 0/0 (1) | 0/0 (1) |
| Bare | clean | 688 / 793 / 866 | **704 / 827 / 898** | **26/10 (0.01133)** | **38/6 (9.43e-07)** |
| Bare | neighbor | 442 / 581 / 617 | **454 / 581 / 617** | **24/12 (0.06525)** | 10/10 (1) |
| Bare | transpose | 519 / 611 / 663 | **526 / 628 / 679** | 20/13 (0.2962) | **24/8 (0.007)** |
| Bare | delete | 71 / 103 / 113 | **75 / 104 / 114** | 6/2 (0.2891) | 1/0 (1) |
| Bare | insert | 429 / 577 / 609 | **458 / 578 / 608** | **38/9 (2.49e-05)** | 6/7 (1) |
| Bare | wrong | 600 / 725 / 796 | 600 / 725 / 796 | 0/0 (1) | 0/0 (1) |

v4 sessions (`2,048` mixed-enabled bare clean + neighbor): unreachable
`388 -> 391` (`+3`), picks `1,137 -> 1,064` (`-73`), fix keys
`16,843 -> 15,738` (`-1,105`), false English switches `13 -> 13` (`+0`).

### `typing_eval`, `typo_reach`, historical checks, and A/B cost

#### `typing_eval` (`12,600` cases, 2 seeds, compact model on)

| Group | N | Base (`exact, picks/100, fix, unr`) | `h1h2-fast` (`exact, picks/100, fix, unr`) | W/L (`p`) |
|---|---:|---|---|---:|
| `mixed` (all 9 personas / 3 methods) | 3,888 | 2307, 1.043, 0.438, 1334 | 2307, 1.043, 0.436, 1334 | 0/0 (1) |
| `zh` | 8,712 | 7645, 0.914, 0.250, 566 | **7684, 0.859, 0.237, 562** | **51/12 (7.46e-07)** |
| `zh/average` | 968 | 869, 0.998, 0.430, 43 | 869, 0.998, 0.430, 43 | 0/0 (1) |
| `zh/careful` | 968 | 919, 0.602, 0.160, 13 | 919, 0.602, 0.160, 13 | 0/0 (1) |
| `zh/clean` | 968 | 938, 0.444, 0.122, 0 | 938, 0.444, 0.122, 0 | 0/0 (1) |
| `zh/clean-partial-tones` | 968 | 924, 0.624, 0.160, 2 | 924, 0.624, 0.160, 2 | 0/0 (1) |
| `zh/clean-toneless` | 968 | 892, 1.044, 0.256, 6 | **902, 0.952, 0.226, 4** | **14/4 (0.03088)** |
| `zh/measured` | 968 | 913, 0.660, 0.172, 11 | 914, 0.675, 0.184, 10 | 1/0 (1) |
| `zh/partial-tones` | 968 | 811, 1.060, 0.295, 94 | 811, 1.060, 0.295, 94 | 1/1 (1) |
| `zh/sloppy` | 968 | 572, 2.028, 0.446, 309 | **588, 1.638, 0.354, 310** | **18/2 (0.0004025)** |
| `zh/toneless` | 968 | 807, 1.206, 0.286, 88 | **819, 1.055, 0.255, 86** | **17/5 (0.0169)** |

Total reached `zh` picks fell `515 -> 484` (`49` fewer / `12` more on
both-reached; `6` newly reachable / `2` lost), `mixed` stayed `252 -> 252`.
`zh` dev exact `88.5 -> 88.8%`, holdout `87.1 -> 87.6%`, `mixed-dev`
`61.7 -> 61.7%`, `mixed-holdout` `56.7 -> 56.7%`.

#### `typo_reach` (`2,800` cases) and historical checks

- `typo_reach`: `0W/0L` across all 7 classes (`0 / 0 / 0 / 56 / 32 / 112 / 68`
  unreachable).
- Historical checks (report-only): `toned` `0W/0L`, `typo_sub1` / `typo_mixed1`
  / `typo_tone1` `0W/0L`, `partial_25` `3W/2L`, `toneless` `1,987 -> 1,996`
  (`34W/25L @1`, `38W/10L @16`, `p = 6.17e-5`, `cv-legacy` `@1 +7 / @16 +29`,
  `corpus:holdout @1 +2 / @16 -1`, `corpus:dev 0/0`), `bare_typo_sub1`
  `803 -> 834` (`39W/8L`, `p = 5.54e-6`), `bare_typo_mixed1` `773 -> 784`
  (`18W/7L`, `p = 0.0433`, `@16 +9`).

#### Latency and peak memory (`5` interleaved fresh-process reps, ReleaseFast arm64)

| Config | Mode | Median p95 (ms) | Delta (`us`, `%`) | Paired med (`us`) | Median peak (MB) | Max peak (MB) |
|---|---|---:|---:|---:|---:|---:|
| `h1h2-fast` | mixed off | `1.282250 -> 1.330000` | `+47.75` (`+3.72%`) | `+44.92` | `26.788 -> 24.986` (`-1.802`) | `28.492 -> 29.524` (`+1.032`) |
| `h1h2-fast` | mixed on | `1.568292 -> 1.678125` | `+109.83` (`+7.00%`) | `+111.54` | `34.276 -> 34.620` (`+0.344`) | `35.996 -> 35.390` (`-0.606`) |

### Takeaway for follow-up work

1. **H2 (LM-scored beam pruning with pre-resolved trigrams) is a real, robust
   recall lever**: across all four disjoint splits (`v1-val`, `v2`, `v3`, `v4`),
   decoupled LM-scored pruning reliably lifts `bare/clean @16` by `+2.6%` to
   `+3.2%` (`+87` on dev, `p = 1.63e-19`; `+32` on sealed `v4`, `p = 9.43e-7`)
   and `bare/clean @4` by `+3.0%` to `+3.3%` (`+80` on dev; `+34` on `v4`) with
   `0W/0L` on toned/partial/mixed and within the `+10%` p95 budget (`+3.7%` /
   `+7.0%`).
2. **Search + wider MSNM reach alone still converts only half of `@16` / `@4`
   rescue into `@1`**: on `v4`, `+32 @16` and `+34 @4` converted into `+16 @1`
   (`26W/10L`, `p = 0.01133`), consistently short of `+2.0%` (`>= +21`,
   `p < 0.01`). Reaching `>= +2.0%` `@1` on unseen toneless text without
   losing polyphonic reading priors likely requires **distilling/retraining
   MSNM v1 directly on the H2-pruned top-10 candidate distribution** (matching
   the wider window and newly-rescued paths) rather than search-time heuristics
   over the frozen reranker alone.

## Replay

Offline, deterministic, no runtime LLM. Apply
`tools/probes/toneless-search/toneless-search.patch` to a copy of `core-zig/`,
build `misstype-dev` with `-Doptimize=ReleaseFast`, and run the scripts under
`tools/probes/toneless-search/` with
`MISSTYPE_WORD_LM=$PWD/Resources/word_model.bin`, `MISSTYPE_WORD_LM_WEIGHT=0.5`,
and `dist/MisstypeIME.app/Contents/Resources`.

```sh
zig_bin=$(script/zig/bootstrap.sh)
(cd core-zig && "$zig_bin" build dev -Doptimize=ReleaseFast)
cp core-zig/zig-out/bin/misstype-dev .cache/base-dev
mkdir -p .cache/ts-src/core-zig
cp -R core-zig/build.zig core-zig/build.zig.zon core-zig/src .cache/ts-src/core-zig/
ln -s "$PWD/third_party" .cache/ts-src/third_party
patch -d .cache/ts-src/core-zig -p1 < tools/probes/toneless-search/toneless-search.patch
(cd .cache/ts-src/core-zig && "$zig_bin" build dev -Doptimize=ReleaseFast)
cp .cache/ts-src/core-zig/zig-out/bin/misstype-dev .cache/ts-dev
p=tools/probes/toneless-search
python3 $p/eval_search.py v1-val --bin .cache/ts-dev --base-cache .cache/v1_val_base.json --env MISSTYPE_TONELESS_SEARCH=0 --check-parity
python3 $p/eval_search.py v2 --bin .cache/ts-dev --base-cache .cache/v2_base.json --env MISSTYPE_TONELESS_SEARCH=0 --check-parity
python3 $p/eval_search.py v3 --bin .cache/ts-dev --base-cache .cache/v3_base.json --env MISSTYPE_TONELESS_SEARCH=0 --check-parity
python3 $p/eval_search.py v4 --bin .cache/ts-dev --base-cache .cache/ranking-v4/v4_base.json --label v4-h1h2-fast
python3 $p/run_regressions.py --label h1h2-fast
python3 $p/run_ab_bench.py --label h1h2-fast --reps 5
```


