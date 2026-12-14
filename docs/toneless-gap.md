# Closing the toneless Bopomofo gap · 2026-12-14

Toneless Bopomofo is the primary target of this experiment (Part 8). Starting
from `main` (`e463141`, v0.7.2, which includes Part 7's minimal toneless slip
recovery and the compact 56,345,056-byte MSTL v2 + MSNM v1 word model), clean
toneless first-choice accuracy still trails clean toned accuracy by roughly
14–15 percentage points on unseen Taiwan web text.

## Step 0: Diagnosis (dev data only)

The v1 validation (`640` docs, seed `501214`, `8b7edb86...`) and v2 (`1,024`
docs, seed `501215`, `796e3ffb...`) splits are spent for confirmation and are
used here solely as development data (`N = 1,664` paired documents). An
instrumented build of `misstype-dev` (`tools/probes/toneless-gap/diag-probe.patch`,
verified `100%` rank-identical to baseline across all `3,328` toned/bare clean
decodes) logged per-stage ranks, zero-repair trie coverage, MSTL v2 context hit
rates, neural gating, and per-candidate score components
(`tools/probes/toneless-gap/diagnose.py`, `diagnose_deep.py`,
`diagnose_ablation.py`, `diagnose_grid.py`, `diagnose_context_and_edits.py`).

### Paired toned vs bare overview (`N = 1,664`)

| Split | N | Toned `@1 / @16` | Bare `@1 / @4 / @16` | Both `@1` | **Gap** (toned `@1`, bare miss) | Bare-only `@1` | Both miss |
|---|---:|---:|---:|---:|---:|---:|---:|
| `v1-val` | 640 | 557 / 617 (87.0% / 96.4%) | 478 / 525 / 546 (74.7% / 82.0% / 85.3%) | 477 | **80** | 1 | 82 |
| `v2` | 1,024 | 872 / 978 (85.2% / 95.5%) | 714 / 806 / 865 (69.7% / 78.7% / 84.5%) | 709 | **163** | 5 | 147 |
| **Combined dev** | **1,664** | **1,429 / 1,595 (85.9% / 95.9%)** | **1,192 / 1,331 / 1,411 (71.6% / 80.0% / 84.8%)** | **1,186** | **243** | **6** | **229** |

### Breakdown of the 243 gap rows (toned `@1` right, bare `@1` wrong)

1. **Reference rank in bare output**:

| Bare rank bucket | `v1-val` (80) | `v2` (163) | Combined (243) | Share |
|---|---:|---:|---:|---:|
| Rank 2 | 15 | 26 | 41 | 16.9% |
| Rank 3–4 | 9 | 33 | 42 | 17.3% |
| Rank 5 | 4 | 5 | 9 | 3.7% |
| Rank 6–8 | 7 | 13 | 20 | 8.2% |
| Rank 9–16 | 6 | 21 | 27 | 11.1% |
| Rank 17–19 (recovery tail) | 1 | 5 | 6 | 2.5% |
| Absent (`0`) | 38 | 60 | 98 | 40.3% |

Over half of the gap (`139 / 243 = 57.2%`) is already in strict `@16` (plus `6`
in the recovery tail), while `98 / 243 = 40.3%` are absent from the candidate
list.

2. **Error taxonomy** (mutually exclusive, comparing bare top-1 against toned
   top-1/reference alignment):

| Error class | Total (`243`) | Share | In `@16` (`139`) | Absent / `17+` (`104`) |
|---|---:|---:|---:|---:|
| Multi-char word-boundary segmentation (`segmentation_multi_char`) | 74 | 30.5% | 29 | 45 |
| Standalone single-char homophone (`single_char_standalone`) | 42 | 17.3% | 30 | 12 |
| 1-char diff with changed word boundary (`segmentation_1char_diff`) | 37 | 15.2% | 22 | 15 |
| Single multi-char word homophone (`word_homophone_single_word`) | 25 | 10.3% | 22 | 3 |
| Multi-word homophone, same spans (`multi_word_homophone`) | 23 | 9.5% | 9 | 14 |
| Syllable-split length mismatch (`syllable_split_len_diff`) | 21 | 8.6% | 9 | 12 |
| Single-char homophone inside multi-char word (`single_char_in_word`) | 21 | 8.6% | 18 | 3 |

Of the `21` syllable-split length mismatches, `20` produced a shorter bare
top-1 than the reference (fewer syllables pay fewer `0.5`-nat toneless option
costs and fewer word log-prob terms) and only `1` was longer.

3. **Which stage decided it**:
   - **Absent (`98` rows)** zero-repair coverage:
     - `6` reached a split's final beam but were dropped during cross-split
       merge (`coverage = 4`).
     - `69` had a clean path within current per-node entry caps but were pruned
       out of the 16-slot word beam (`coverage = 3`).
     - `23` had a clean path only when per-node entry caps were ignored
       (`coverage = 2`; e.g., `decode_clean_toneless_cap = 6` vs toned
       `decode_clean_single_cap = 12`).
     - `0` had no clean path (`coverage = 1`).
   - **Present in `@16` (`139` rows)** stage trajectory:
     - `124` were never rank 1 at any stage (lattice missed, trigram missed,
       neural missed).
     - `7` were rank 1 after lattice search and demoted by trigram rerank.
     - `8` were rank 1 after trigram rerank and demoted by neural rerank.
   - **MSNM neural gate status on the `139` present gap rows**:
     - `51` scored in Pass 1 + Pass 2 (body + EOS).
     - `45` scored in Pass 1 only (body only; outside `1.5`-nat EOS margin).
     - **`43` (`30.9%`) were never evaluated by MSNM at all**: `21` excluded
       solely by `neural_max_cands = 5` (within `3.2` nats!), `11` excluded by
       both rank `> 5` and gap `> 3.2` nats, `6` excluded solely by
       `neural_margin = 3.2` (within top 5), and `5` skipped because
       `elig_count < 2` (top-1 > `3.2` nats ahead of rank 2).
     - Among the `139` present gap rows, MSNM (`nn_body + nn_eos`) preferred the
       reference over bare top-1 in `51 / 139` (`36.7%`) cases — including `20`
       cases where the reference was never scored by the production gate.

4. **Word-model context coverage (does missing LM context explain the gap?)**:

Exact MSTL v2 lookup trace over word alignments (`Resources/word_model.bin`,
zero `<unk>` words on any row):

| Subset | Words | OOV (`<unk>`) | Exact trigram | Exact bigram | Unigram backoff |
|---|---:|---:|---:|---:|---:|
| Both-OK reference (`N = 1,186`) | 5,452 | 0 (0.0%) | 23.2% | 63.7% | 13.1% |
| Gap-all reference (`N = 243`) | 1,310 | 0 (0.0%) | 16.3% | 62.2% | 21.5% |
| Gap-present reference (`N = 139`) | 703 | 0 (0.0%) | 12.4% | 66.3% | 21.3% |
| Gap-present bare top-1 (`N = 139`) | 664 | 0 (0.0%) | 13.4% | 62.3% | 24.2% |
| Gap-absent reference (`N = 98`) | 578 | 0 (0.0%) | 21.8% | 57.8% | 20.4% |

Missing word-model context is **not** the primary bottleneck: `78.7%` of words
in present gap references and `79.6%` in absent gap references hit exact
bigrams or trigrams (`0.0%` OOV). In fact, present gap references have a
**higher** exact contextual hit rate (`78.7%` vs `75.7%`) and lower unigram
backoff (`21.3%` vs `24.2%`) than the winning wrong bare top-1, while bare
top-1 averages fewer words (`664` vs `703`) and a `+0.825`-nat higher static
lexicon score (`median +0.902` nats).

### Root cause and dev counterfactual sweeps (`N = 1,664`)

In `decodeOptions`, each known word's language score is
`(1 - w) * entry.score + w * log P_bi(w | h)` with `w = 0.50`, followed in
`rerankTrigrams` by `w_tri = 0.58`. On toned input, explicit tones eliminate
most homophones so `0.50 * entry.score` mainly disambiguates within a small
same-tone bucket. On toneless input, all four tones compete in one pool, so
`0.50 * entry.score` (static unigram frequency from the base lexicon and
standalone `toneless.tsv`) **double-counts static unigram frequency against
contextual `word_model` probabilities**, letting frequent wrong-tone function
words and common words (`是/以/的/時/與/即可/認為`) outscore contextually
supported references and evict `69` valid references from the 16-slot beam.
Moreover, setting `w_tri = 0.58 != w = 0.50` adds `+0.08 * s_tri` without
subtracting `0.08 * entry.score`, slightly distorting per-word score totals
(`1.08` vs `1.00` log-prob terms per word).

Real `misstype-dev` sweeps on combined dev (`N = 1,664`, baseline
`bare/clean = 1,192 / 1,331 / 1,411`, `bare/neighbor @1 = 754`,
`toned/clean = 1,429 / 1,595`):

| Counterfactual (global env flags on dev) | `bare/clean @1/@4/@16` | `bare/clean Δ@1` (`W/L`, `v1`/`v2`) | `bare/clean Δ@16` | `bare/neighbor Δ@1` |
|---|---:|---:|---:|---:|
| Baseline (`w=0.50, tri=0.58, cap=6, k=5, m=3.2`) | 1,192 / 1,331 / 1,411 | `+0` | `+0` | `+0` |
| Neural off (`w_nn=0`) | 1,103 / — / 1,412 | `-89` | `+1` | — |
| `cap=12` alone | 1,201 / — / 1,426 | `+9` | `+15` | — |
| Neural window `k=10, m=6` alone | 1,196 / — / 1,411 | `+4` | `+0` | — |
| Neural window `k=16, m=12` alone | 1,198 / — / 1,421 | `+6` | `+10` | — |
| `w_tri=0.80, w_eos=0.50` alone (lattice `w=0.50`) | 1,201 / — / 1,412 | `+9` | `+1` | — |
| `w=tri=0.65, cap=6` | 1,219 / 1,354 / 1,433 | `+27` (`32W/5L`, `+12`/`+15`) | `+22` | `+23` |
| `w=tri=0.70, cap=6` | 1,228 / 1,358 / 1,440 | `+36` (`43W/7L`, `+14`/`+22`) | `+29` | `+40` |
| **`w=tri=0.75, cap=6`** | **1,232 / 1,367 / 1,447** | **`+40` (`50W/10L`, `+12`/`+28`)** | **`+36`** | **`+45`** |
| `w=tri=0.80, cap=6` | 1,229 / 1,372 / 1,455 | `+37` (`56W/19L`, `+11`/`+26`) | `+44` | `+50` |
| `w=tri=0.75, cap=10` | 1,243 / 1,382 / 1,464 | `+51` (`62W/11L`, `+15`/`+36`) | `+53` | `+46` |
| `w=tri=0.75, cap=12` | 1,244 / 1,386 / 1,469 | `+52` (`63W/11L`, `+16`/`+36`) | `+58` | `+46` |
| `w=tri=0.75, cap=12, k=8, m=5` | 1,246 / 1,396 / 1,468 | `+54` (`65W/11L`, `+16`/`+38`) | `+57` | `+47` |
| **`w=tri=0.75, cap=12, k=10, m=6`** | **1,248 / 1,398 / 1,468** | **`+56` (`67W/11L`, `+17`/`+39`)** | **`+57`** | **`+47`** |
| `w=tri=0.75, cap=16, k=10, m=6` | 1,245 / 1,398 / 1,469 | `+53` (`66W/13L`, `+15`/`+38`) | `+58` | `+47` |

Key findings from the sweep:
- **Balanced `w = w_tri = 0.75`** gives a `5.0:1` win/loss ratio (`50W/10L`)
  at `cap = 6`, outperforming `w = 0.75, w_tri = 0.83` (`52W/15L`), `w = 0.80`
  (where polyphonic rare readings like `和` under `ㄏㄨㄛˋ` begin losing), and
  higher `w_nn` (which hurts clean `@1`).
- **Super-additive synergy with `cap = 12`**: at `w = 0.50`, `cap = 12` gained
  only `+9 @1 / +15 @16`; at `w = 0.75`, `cap = 12` adds `+12 @1 / +22 @16`
  (`+52 @1 / +58 @16` total, `63W/11L`) because the bigram LM now promotes
  context-appropriate rank 7–12 single characters instead of letting static
  unigrams bury them.
- **Wider neural window `(k=10, m=6.0)`** adds another `+4 @1 / +12 @4` with
  zero additional losses (`67W/11L`, `+56 = +3.37%` combined dev, `+2.66%` on
  `v1-val`, `+3.81%` on `v2`), recovering `29` previously absent references.
- **Scoping to pure toneless runs (`tones == 0`, `syllables.len >= 2`,
  `opts.recover == true`)**:
  - Leaves all `toned/*` and `partial/*` rows **100% unchanged (`0W/0L`)**,
    preventing any toned or partial loss.
  - Leaves `english.zig` nested split probes (`opts.recover == false`) and
    `touch.zig` **100% unchanged**, preserving mixed-English split scoring
    (`+0` false English switches) and avoiding nested-probe latency overhead.
  - Leaves recovery lane and join variants capped at `decode_entries_per_node = 4`
    (already forced inside `recover`), while using the same `w_toneless = 0.75`
    score scale so recovery promotion stays calibrated.

---

## Step 1: Pre-registration

### Sealed v3 confirmation split

Built by `tools/probes/toneless-gap/build_v3_split.py` from unused HPLT 2.0
`zho_Hant` shard `01651` (pinned revision
`d1324a5283f762ee62c2a5c81de08fc6450ea540`, recorded in
`third_party/HPLT/sources.json` as `v3 evaluation only, never training`),
following `build_v2_split.py`'s exact protocol:

- Pure Tier-0 native Taiwan document filter (`classify_taiwan_doc == 0`).
- Strict domain disjointness against all `1,634` unique domains across v1
  (`train`, `validation`, `test`) and v2 (`confirmation`), with per-domain cap
  `1024 // 12 = 85` (actual max `46`).
- Six-character sliding-window rejection against `3,137,340` excluded windows
  covering `typing_corpus.tsv` (`556`), `cursor_replay.py` (`80`), Common Voice
  `validated_sentences.tsv` (`20,786`), `exclude.txt` (`3,494`), `tw_news` /
  `tw_chat`, `tools/eval/external_v1.json`, `400` common lexicon words,
  `276,979` distillation mined train/val strings, and all `3,664` v1 + `1,024`
  v2 references plus their unranked merger candidate inventories (`--inventory`,
  both rerankers bypassed, zero ranking metrics computed), plus
  self-deduplication across chosen v3 documents.
- Seed `501216`, identical physical edits (`clean`, `neighbor`, `transpose`,
  `delete`, `insert`, `wrong`) across `toned`, `partial` (~25% tones), and
  `bare` (0 tones; `bare/wrong` adds one wrong tone).

| Artifact | Details | SHA-256 |
|---|---|---|
| Source shard `01651` | `zho_Hant/train-01651-of-01722.parquet`, `300,652,812` B | `a71aaf70aaf5cd17754b93dd1ea03b26ab2160b02acf0bf9a78de1cfd1207285` |
| **Sealed v3 confirmation** | **`1,024` docs, `753` domains (max `46`/domain), seed `501216`** | **`a10262e5731cca085d1e100c368c43ddb5403d0e24a0766970458b9ced346cb8`** |
| Dev split `v1-val` (spent) | `640` docs, `287` domains, seed `501214` | `8b7edb863b907546b3fad00959ff7698aa0945c4481bb683cce12eecc01f805f` |
| Dev split `v2` (spent) | `1,024` docs, `347` domains, seed `501215` | `796e3ffba297dddc5317f8214e1c8080cc6ff9320c2a69ee7a2f358c15a7ede2` |
| Shipped model (frozen) | `Resources/word_model.bin`, `56,345,056` B, weight `0.5` | `c7b67ed4ccd36f369f9cc0d8af764dfdfd9a98d294c6fff398e1d202a1d355c7` |

### Pre-declared candidate configurations (at most 2)

Both configurations apply **only** when `word_model` is active
(`word_model_weight > 0`), `opts.recover` is true (excluding `english.zig`
nested split probes and `touch.zig`), and the run's primary split is **purely
toneless** with at least 2 syllables (`syllables.len >= 2` and every syllable
has `tone == null`). Both provide a dev off-switch (`MISSTYPE_TONELESS_LM=0`)
that must be proven byte-identical to baseline on dev (`v1-val` + `v2`). Both
add `+0` model bytes.

1. **`tlm-base` (Balanced toneless LM weight only)**:
   - Use `w_toneless = 0.75` for both lattice bigram interpolation
     (`(1 - 0.75) * entry.score + 0.75 * log P_bi`) and trigram rerank
     (`w_tri = 0.75`, preserving exact `1.00` per-word weight normalization),
     computed once per `decodeComposition` call so all splits and `recover`
     share one score scale.
   - Keep `decode_clean_toneless_cap = 6` and neural rerank window
     (`neural_max_cands = 5`, `neural_margin = 3.2`) unchanged.
2. **`tlm-wide` (Balanced toneless LM weight + main-pass toneless cap 12 + wider neural window)**:
   - Same `w_toneless = 0.75` (`w_tri = 0.75`) on pure toneless runs.
   - Raise main-pass clean toneless single-char cap from `6` to `12` (matching
     toned `decode_clean_single_cap = 12`; `recover` remains capped at `4`, and
     `english.zig` nested probes remain at `6`).
   - Widen the neural rerank window on pure toneless runs from
     `(max_cands = 5, margin = 3.2)` to `(max_cands = 10, margin = 6.0)`.

### Selection rule (dev only)

Evaluate `tlm-base` and `tlm-wide` on dev (`v1-val` + `v2`, `1,664` docs across
all 18 conditions + `3,328` sessions), `typing_eval` (`12,600` cases, model on),
`typo_reach` (`2,800` cases), and interleaved fresh-process A/B latency/memory
(`>= 5` reps on `bench_zh`, ReleaseFast arm64, mixed off and mixed on).

Disqualify any configuration that fails any dev safety gate:
- `bare/clean @16` net loss (`< 0`),
- any net `@1` loss on `bare/neighbor`, `bare/transpose`, `bare/delete`, or
  `bare/insert`,
- any net `@1` loss or `> 0.3%` individual `@1` losses on any `toned/*` or
  `partial/*` row,
- `typing_eval`: any persona with more exact losses than wins, any increase in
  false English switches (`> 0`), or any increase in overall `unreachable`,
- `typo_reach`: any newly unreachable loss (`> 0`),
- interleaved A/B `p95` latency increase `> +10.0%` (mixed off or mixed on) or
  peak `phys_footprint` increase `> +2.0 MB`,
- `MISSTYPE_TONELESS_LM=0` not byte-identical to baseline on dev.

Among qualifying configurations, lock the configuration with the highest
combined dev (`v1-val` + `v2`) `bare/clean @1` net gain, breaking ties by higher
`bare/clean @16` net gain, then lower dev session `unreachable`, then
`tlm-base`. Evaluate sealed `v3` **exactly once** with the locked
configuration, guarded by a once-lock file (`.cache/ranking-v3/v3.started`).

### Pass thresholds on sealed v3 confirmation (`N = 1,024`)

All thresholds below are fixed before any ranking metric is computed on `v3`:

- **`bare/clean @1`**: net gain **`>= +21` rows (`>= 2.0%` of `1,024`)** AND
  exact two-sided McNemar **`p < 0.01`**.
- **`bare/clean @16`**: net change **`>= 0` rows** (no net loss).
- **`bare` slip rows (`bare/neighbor`, `bare/transpose`, `bare/delete`,
  `bare/insert`)**: net `@1` change **`>= 0` rows** in every row (no net `@1`
  loss).
- **`toned/*` (6 rows) and `partial/*` (6 rows)**: net `@1` change
  **`>= 0` rows** AND at most **`3` individual rows lost (`<= 0.3%` of
  `1,024`)** in every row.
- **`typing_eval` (`12,600` cases, 2 seeds, model on)**: no persona with more
  exact losses than wins (`wins >= losses` per persona across all `zh/*` and
  `mixed/*` personas), false English switches **`+0`** (on v3 sessions and
  `typing_eval` `mixed`), and overall `unreachable` count **not increased**.
- **`typo_reach` (`2,800` cases, 7 classes)**: **`0`** newly unreachable losses
  across all classes.
- **Model file**: **`<= +1,048,576` bytes** (`+0` B; `56,345,056` B unchanged).
- **Latency and peak memory** (interleaved fresh-process A/B, `>= 5` reps on the
  fixed `42,620`-label `bench_zh` workload, ReleaseFast arm64, mixed off and
  mixed on): median `p95` latency **`<= +10.0%`** and peak `phys_footprint`
  **`<= +2.0 MB`**.
- **Off-switch parity**: `MISSTYPE_TONELESS_LM=0` byte-identical to baseline on
  dev (`v1-val` + `v2`).

### Stop rules

If the locked configuration fails any primary threshold on `v3`, reject the
change, preserve the patch and scripts under `tools/probes/toneless-gap/`, and
revert production code and model to baseline. Do not retune or re-open `v3`.

---

## Step 2: Dev evaluation, pre-v3 refinements, and config lock (v3 still sealed)

Initial dev testing of the `af3ba2e` prototype (`syllables.len >= 2`, no
`pure_run`/Latin boundary guard, `cap=12` across all 12 splits, `(10, 6.0)`
neural window) caught three dev-only safety/latency disqualifications before
any evaluation on `v3`:

1. **`mixed:shift-first` (`2W/23L`)**: all 23 losses were 2-syllable toneless
   tails immediately following an English word (`before == .latin`, e.g.,
   `review一下`, `Mac很卡`), where `<latin>` corpus bigrams are digit-skewed.
2. **`typo_reach` (`stray 2W/8L`, `neighbor 4W/6L`)**: all 14 losses were
   isolated 2-syllable words (`len == 2`), where there is no multi-word
   sentence context.
3. **`tlm-wide` `mixed_on` p95 (`+22.5%`)**: applying `cap = 12` to all 12
   segmentation splits and widening the neural window to `(10, 6.0)` exceeded
   the `<= +10%` latency budget on long toneless keystrokes (while `tlm-base`
   was `+0.68%` off / `+6.56%` on).

Before touching sealed `v3`, both candidate configs were refined with three
scoped guards (keeping the exact same `<= 2` config structure and `v3`
thresholds):
- Require `opts.pure_run`, non-Latin boundaries (`opts.before != .latin`,
  `opts.after != .latin`), and `syllables.len >= 4`.
- In the second config (**`tlm-cap12`**), scope `toneless_lm_cap = 12` strictly
  to the primary segmentation split (`merger.budget == 12`) and keep the
  default `(5, 3.2)` neural window so latency stays well under `+10%`.

### Refined dev comparison (`v1-val` 640 + `v2` 1,024 = 1,664 docs, `v3` untouched)

| Config | `bare/clean @1` (`v1` / `v2` / total) | `bare/clean @16` | `bare` slips Δ@1 (`nb`/`tr`/`del`/`ins`) | `toned`/`partial` (12 rows) | Dev sessions Δ (`unr`/`picks`/`fix`/`sw`) | `typing_eval` (`zh` / `mixed` W/L) | `typo_reach` | A/B p95 off / on | Peak med off / on |
|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|
| Off-switch (`=0`) | `+0` / `+0` / `+0` | `+0` | `0/0/0/0` | `0W/0L` | `0/0/0/+0` (byte-identical) | — | — | — | — |
| `tlm-base` | `+12` / `+28` / **`+40`** (`50W/10L`) | `+36` | `+45/+29/+17/+6` | `0W/0L` | `-40/-127/-827/+0` | `49/20` / `0/0` | `0W/0L` | `+2.92%` / `+5.77%` | `-0.02` / `-0.33 MB` |
| **`tlm-cap12` (locked)** | **`+16` / `+36` / `+52` (`63W/11L`)** | **`+58`** | **`+44/+36/+19/+7`** | **`0W/0L`** | **`-38/-146/-1411/+0`** | **`49/20` / `0/0`** | **`2W/0L`** | **`+3.38%` / `+6.93%`** | **`+0.00` / `-0.18 MB`** |

Both `tlm-base` and `tlm-cap12` qualify on every dev safety, `typing_eval`,
`typo_reach`, latency (`<= +10%`), and peak-memory (`<= +2 MB`) gate. Under the
pre-registered dev selection rule, **`tlm-cap12` locks** (`+52` vs `+40`
combined dev `bare/clean @1`, `+58` vs `+36` `@16`) for the single sealed `v3`
confirmation run.

---

## Step 3: Once-only sealed v3 confirmation and disposition

**Disposition: REJECT and revert production code (`core-zig/` and
`Resources/word_model.bin` unchanged).** The replayable patch is retained at
`tools/probes/toneless-gap/toneless-lm.patch` alongside all diagnostic and
evaluation scripts under `tools/probes/toneless-gap/`.

- Pre-registration commit: `af3ba2e4aea1c566663cf0e35ad6a857f57b0f5c`
- Pre-v3 dev-lock commit: `38d9ac8c8629eaea46d6cfb6dcd7c0e5c5c51690`

### Primary gate summary (`v3`, `N = 1,024`, locked `tlm-cap12`)

| Gate | Pre-registered threshold | Observed (`tlm-cap12`) | Result |
|---|---|---|---|
| **`bare/clean @1`** | **`>= +21` (`>= +2.0%`) and `p < 0.01`** | **`+14` (`+1.37%`, `26W/12L`, `p = 0.03355`)** | **FAIL** |
| `bare/clean @16` | `>= 0` (no net loss) | **`+26`** (`28W/2L`, `p = 8.68e-7`) | PASS |
| `bare/neighbor @1` | `>= 0` (no net loss) | **`+38`** (`50W/12L`, `p = 1.21e-6`) | PASS |
| `bare/transpose @1` | `>= 0` (no net loss) | **`+19`** (`37W/18L`, `p = 0.0145`) | PASS |
| `bare/delete @1` | `>= 0` (no net loss) | **`+8`** (`11W/3L`, `p = 0.0574`) | PASS |
| `bare/insert @1` | `>= 0` (no net loss) | **`+11`** (`31W/20L`, `p = 0.161`) | PASS |
| `toned/*` and `partial/*` (12 rows) | `>= 0` net and `<= 3` (`0.3%`) lost/row | **`0W/0L`** across all 12 rows | PASS |
| `typing_eval` per-persona exact | `wins >= losses` per persona | `zh` `49W/20L` (`p = 0.000636`), `mixed` `0W/0L`, all 18 personas `>= 0` | PASS |
| False English switches | `+0` | v3 sessions `12 -> 12` (`+0`); `mixed` `0W/0L` | PASS |
| Overall `unreachable` | not increased | `typing_eval` `566 -> 557` (`-9`); v3 sessions `379 -> 373` (`-6`) | PASS |
| `typo_reach` (`2,800` cases) | `0` losses | **`0` losses** (`2W/0L` on `stray`) | PASS |
| Model bytes | `<= +1,048,576` B | `56,345,056` B (`+0` B) | PASS |
| Interleaved A/B p95 (`5` reps) | `<= +10.0%` | `+3.38%` (`+43.4 us`) off / `+6.93%` (`+108.6 us`) on | PASS |
| Interleaved A/B peak memory (`5` reps) | `<= +2.0 MB` | `+0.00 MB` med (`-1.26 MB` max) off / `-0.18 MB` med (`-0.15 MB` max) on | PASS |
| Off-switch parity (`MISSTYPE_TONELESS_LM=0`) | byte-identical on dev | `29,952` dev decodes + `3,328` dev sessions byte-identical | PASS |

Under the pre-registered stop rule, failing the primary `bare/clean @1` bar
(`+14` vs `>= +21`, `p = 0.03355` vs `p < 0.01`) rejects shipping despite every
other gate passing cleanly.

### Once-only sealed v3 confirmation detail (`1,024` docs, `753` domains, seed `501216`)

Strict `@1 / @4 / @16`; paired `W/L` and exact two-sided McNemar `p` on `@1`
and `@16`. Guarded by `.cache/ranking-v3/v3.started`.

| Mode | Edit | Base (`@1/@4/@16`) | `tlm-cap12` (`@1/@4/@16`) | W/L `@1` (`p`) | W/L `@16` (`p`) |
|---|---|---:|---:|---:|---:|
| Toned | clean | 878 / 954 / 980 | 878 / 954 / 980 | 0/0 (1) | 0/0 (1) |
| Toned | neighbor | 744 / 858 / 884 | 744 / 858 / 884 | 0/0 (1) | 0/0 (1) |
| Toned | transpose | 872 / 951 / 973 | 872 / 951 / 973 | 0/0 (1) | 0/0 (1) |
| Toned | delete | 603 / 736 / 772 | 603 / 736 / 772 | 0/0 (1) | 0/0 (1) |
| Toned | insert | 638 / 852 / 876 | 638 / 852 / 876 | 0/0 (1) | 0/0 (1) |
| Toned | wrong | 774 / 911 / 942 | 774 / 911 / 942 | 0/0 (1) | 0/0 (1) |
| Partial | clean | 751 / 859 / 903 | 751 / 859 / 903 | 0/0 (1) | 0/0 (1) |
| Partial | neighbor | 256 / 520 / 559 | 256 / 520 / 559 | 0/0 (1) | 0/0 (1) |
| Partial | transpose | 243 / 464 / 490 | 243 / 464 / 490 | 0/0 (1) | 0/0 (1) |
| Partial | delete | 126 / 172 / 192 | 126 / 172 / 192 | 0/0 (1) | 0/0 (1) |
| Partial | insert | 137 / 511 / 548 | 137 / 511 / 548 | 0/0 (1) | 0/0 (1) |
| Partial | wrong | 628 / 777 / 839 | 628 / 777 / 839 | 0/0 (1) | 0/0 (1) |
| Bare | clean | 713 / 827 / 879 | **727 / 850 / 905** | **26/12 (0.03355)** | **28/2 (8.68e-07)** |
| Bare | neighbor | 425 / 575 / 606 | **463 / 622 / 654** | **50/12 (1.21e-06)** | **60/12 (8.06e-09)** |
| Bare | transpose | 509 / 607 / 647 | **528 / 631 / 676** | **37/18 (0.01445)** | **41/12 (8.17e-05)** |
| Bare | delete | 81 / 110 / 120 | **89 / 124 / 131** | **11/3 (0.05737)** | **13/2 (0.007385)** |
| Bare | insert | 457 / 612 / 634 | **468 / 628 / 657** | **31/20 (0.1608)** | **39/16 (0.002667)** |
| Bare | wrong | 596 / 749 / 814 | 596 / 749 / 814 | 0/0 (1) | 0/0 (1) |

v3 sessions (`2,048` mixed-enabled bare clean + neighbor): unreachable
`379 -> 373` (`-6`), picks `1,064 -> 963` (`-101`), fix keys
`16,474 -> 13,983` (`-2,491`), false English switches `12 -> 12` (`+0`).

### `typing_eval`, `typo_reach`, historical checks, and A/B cost

#### `typing_eval` (`12,600` cases, 2 seeds, compact model on)

| Group | N | Base (`exact, picks/100, fix, unr`) | `tlm-cap12` (`exact, picks/100, fix, unr`) | W/L (`p`) |
|---|---:|---|---|---:|
| `mixed` (all 9 personas / 3 methods) | 3,888 | 2307, 1.043, 0.438, 1334 | 2307, 1.043, 0.436, 1334 | 0/0 (1) |
| `zh` | 8,712 | 7645, 0.914, 0.250, 566 | **7674, 0.897, 0.284, 557** | **49/20 (0.0006362)** |
| `zh/average` | 968 | 869, 0.998, 0.430, 43 | 869, 0.998, 0.430, 43 | 0/0 (1) |
| `zh/careful` | 968 | 919, 0.602, 0.160, 13 | 919, 0.602, 0.160, 13 | 0/0 (1) |
| `zh/clean` | 968 | 938, 0.444, 0.122, 0 | 938, 0.444, 0.122, 0 | 0/0 (1) |
| `zh/clean-partial-tones` | 968 | 924, 0.624, 0.160, 2 | 924, 0.624, 0.160, 2 | 0/0 (1) |
| `zh/clean-toneless` | 968 | 892, 1.044, 0.256, 6 | **898, 1.042, 0.363, 4** | 12/6 (0.2379) |
| `zh/measured` | 968 | 913, 0.660, 0.172, 11 | **914, 0.690, 0.218, 10** | 1/0 (1) |
| `zh/partial-tones` | 968 | 811, 1.060, 0.295, 94 | 811, 1.060, 0.295, 94 | 0/0 (1) |
| `zh/sloppy` | 968 | 572, 2.028, 0.446, 309 | **585, 1.838, 0.520, 307** | **18/5 (0.01062)** |
| `zh/toneless` | 968 | 807, 1.206, 0.286, 88 | **816, 1.151, 0.374, 84** | 18/9 (0.1221) |

Total reached `zh` picks fell `515 -> 506` (`44` fewer / `22` more on
both-reached; `12` newly reachable / `3` lost), `mixed` stayed `252 -> 252`.
`zh` dev exact `88.5 -> 88.6%`, holdout `87.1 -> 87.6%`, `mixed-dev`
`61.7 -> 61.7%`, `mixed-holdout` `56.7 -> 56.7%`.

#### `typo_reach` (`2,800` cases) and historical checks

- `typo_reach`: `0` losses across all 7 classes; `stray` unreachable improved
  `56 -> 54` (`2W/0L`, `p = 0.5`), all other 6 classes `0W/0L`.
- Historical checks (report-only): `toned` `0W/0L`, `typo_sub1` / `typo_mixed1`
  / `typo_tone1` `0W/0L`, `partial_25` `4W/2L`, `toneless` `1,987 -> 1,996`
  (`40W/31L @1`, `34W/11L @16`, `p = 0.00082`, `cv-legacy` `@1 +7 / @16 +23`,
  `corpus:holdout +3`, `corpus:dev -1`), `bare_typo_sub1` `803 -> 822`
  (`43W/24L`, `@16 +29`), `bare_typo_mixed1` `773 -> 793` (`47W/27L`, `@16 +18`).

#### Latency and peak memory (`5` interleaved fresh-process reps, ReleaseFast arm64)

| Config | Mode | Median p95 (ms) | Delta (`us`, `%`) | Paired med (`us`) | Median peak (MB) | Max peak (MB) |
|---|---|---:|---:|---:|---:|---:|
| `tlm-base` | mixed off | `1.2827 -> 1.3202` | `+37.5` (`+2.92%`) | `+35.2` | `26.74 -> 26.72` (`-0.02`) | `28.07 -> 28.03` (`-0.03`) |
| `tlm-base` | mixed on | `1.5631 -> 1.6533` | `+90.2` (`+5.77%`) | `+89.6` | `34.08 -> 33.75` (`-0.33`) | `34.92 -> 34.82` (`-0.10`) |
| `tlm-cap12` | mixed off | `1.2848 -> 1.3282` | `+43.4` (`+3.38%`) | `+44.1` | `26.72 -> 26.72` (`+0.00`) | `28.87 -> 27.61` (`-1.26`) |
| `tlm-cap12` | mixed on | `1.5664 -> 1.6750` | `+108.6` (`+6.93%`) | `+114.1` | `34.08 -> 33.90` (`-0.18`) | `36.14 -> 36.00` (`-0.15`) |

### Takeaway for follow-up work

Toneless lattice/trigram LM rebalancing (`w = w_tri = 0.75`) plus primary-split
`cap = 12` consistently lifts toneless recall `@16` (`+24` on `v1-val`, `+34` on
`v2`, `+26` on sealed `v3`, all `p < 1e-5`) and bare-slip `@1` (`+38` neighbor,
`+19` transpose, `+8` delete, `+11` insert on `v3`) with `-101` session picks
and `-2,491` fix keys, at `+0` model bytes and `+3.4% / +6.9%` p95. Converting
more of that `+26 @16` gain into `@1` (`+14`, `26W/12L` on `v3`) without the
`12` polyphonic/reading-prior losses requires either a polyphony-aware reading
prior or reranker training matched to the `w = 0.75` candidate distribution.

## Replay

Offline, deterministic, no runtime LLM. Apply
`tools/probes/toneless-gap/toneless-lm.patch` to a copy of `core-zig/`, build
`misstype-dev` with `-Doptimize=ReleaseFast`, and run the scripts in
`tools/probes/toneless-gap/` with `MISSTYPE_WORD_LM=$PWD/Resources/word_model.bin`,
`MISSTYPE_WORD_LM_WEIGHT=0.5`, and `dist/MisstypeIME.app/Contents/Resources`.

```sh
zig_bin=$(script/zig/bootstrap.sh)
(cd core-zig && "$zig_bin" build dev -Doptimize=ReleaseFast)
cp core-zig/zig-out/bin/misstype-dev .cache/base-dev
mkdir -p .cache/tlm-src/core-zig
cp -R core-zig/build.zig core-zig/build.zig.zon core-zig/src .cache/tlm-src/core-zig/
ln -s "$PWD/third_party" .cache/tlm-src/third_party
patch -d .cache/tlm-src/core-zig -p1 < tools/probes/toneless-gap/toneless-lm.patch
(cd .cache/tlm-src/core-zig && "$zig_bin" build dev -Doptimize=ReleaseFast)
cp .cache/tlm-src/core-zig/zig-out/bin/misstype-dev .cache/tlm-dev
p=tools/probes/toneless-gap
python3 $p/eval_toneless.py v1-val --bin .cache/tlm-dev --base-cache .cache/v1_val_base.json --env MISSTYPE_TONELESS_LM=0 --check-parity
python3 $p/eval_toneless.py v2 --bin .cache/tlm-dev --base-cache .cache/v2_base.json --env MISSTYPE_TONELESS_LM=0 --check-parity
python3 $p/eval_toneless.py v3 --bin .cache/tlm-dev --base-cache .cache/ranking-v3/v3_base.json
python3 $p/run_regressions.py --label tlm-cap12
python3 $p/run_ab_bench.py --label tlm-cap12 --reps 5
```


