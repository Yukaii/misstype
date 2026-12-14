# Toneless top-K candidate ordering · 2026-12-14

Part 11 targets final **top-K candidate ordering** (`K <= 10`) on top of Part 9/10's
`h1h2-fast` search (`tools/probes/toneless-search/toneless-search.patch`), starting
from production `e463141` (v0.7.2) with `Resources/word_model.bin` (`56,345,056` B,
SHA-256 `c7b67ed4...`) frozen.

## Pre-registration (fixed before any v6 metric)

### Hypothesis

On eligible pure toneless runs (same eligibility as Part 9: `word_model` active,
`pure_run`, `recover`, non-Latin boundaries `before != .latin` and `after != .latin`,
`syllables.len >= 4`, every syllable untoned), a better final ordering of the top-K
candidates (`K <= 10`) applied on top of the `h1h2-fast` search — specifically,
decomposing static lexicon `entry.score` into context-free unigram frequency
(`best_uni`) vs polyphone reading prior (`reading_prior = entry.score - best_uni`),
down-weighting only `best_uni` while preserving `reading_prior`, and pairing with
calibrated word-trigram and batched MSNM weights — raises `bare/clean @1` versus
**production `e463141`** without hurting toned or partial-tone input, sessions,
`typing_eval`, or latency/memory budgets. Zero new model training and zero changes
under `Resources/`.

### Sealed v6 confirmation split (`N = 2,048`, rule A: text-disjoint, domains may repeat)

Under strict cross-split domain disjointness against `v1`–`v5` (`3,389` domains,
already covering `~99.5%` of Tier-0 documents per HPLT `zho_Hant` shard), all three
candidate shards (`01680 + 01685 + 01690`) yielded far fewer than `2,048` documents.
Accordingly, v6 was built by `tools/probes/toneless-order/build_v6_split.py` under
**rule A (text-disjoint, domains may repeat)** from the union of unused HPLT 2.0
`zho_Hant` shards `01680 + 01685` (pinned revision
`d1324a5283f762ee62c2a5c81de08fc6450ea540`, registered in
`third_party/HPLT/sources.json` as `v6 evaluation only, never training`; shard
`01690` was not needed and remains unused):

- **Pure Tier-0 native Taiwan document filter** (`classify_taiwan_doc == 0`):
  `40,294` Tier-0 docs (`01680`: `19,890`; `01685`: `20,404`), `12` exact duplicate
  docs skipped, `40,235` eligible after sentence filters (`6 <= len <= 12`,
  `readings_for`, `variants_with_insert`).
- **Websites may repeat across splits (`v6` shares `423` of its `613` domains with
  `v1`/`v3-dev`/`v4-dev`/`v5`), capped at `8` sentences per domain** across both
  shards (`actual max = 8`, `613` unique domains).
- **Strict text exclusion (zero shared documents or 6-char text/inventory windows)**:
  exact document SHA exclusion, exact sentence and six-character sliding-window +
  unranked `--inventory` merger-candidate exclusion (`4,428,059` prior excluded
  windows covering `typing_corpus.tsv` [`556`], `cursor_replay.py` [`80`], Common
  Voice `validated_sentences.tsv` [`20,786`], `exclude.txt` [`3,494`],
  `tw_news`/`tw_chat`, `tools/eval/external_v1.json`, `400` common lexicon words,
  `276,979` distillation mined train/val strings, exact `v1` [`3,664`], rebuilt
  `v3-dev` [`1,024`], rebuilt `v4-dev` [`1,024`], and exact `v5` [`2,048`]), plus
  self-deduplication across all chosen v6 documents.
  *Note on `v2`:* `.cache/ranking-v2/confirmation.jsonl` and source shard `01655`
  were deleted with an earlier worktree and are unrecoverable locally offline; `v2`
  was also excluded from Part 11 dev exploration.
- Seed `801223`, identical 18 conditions (`36,864` decodes) and `4,096` mixed-enabled
  sessions (`bare/clean` + `bare/neighbor`) as Part 10's `v5`. Zero v6 rankings have
  been computed.

| Artifact | Details | SHA-256 |
|---|---|---|
| Source shard `01680` | `zho_Hant/train-01680-of-01722.parquet`, `346,885,268` B | `f114377200ddd661a6cc2272f0418153368d843cdddb427bf4714d53f3ec9c48` |
| Source shard `01685` | `zho_Hant/train-01685-of-01722.parquet`, `341,700,487` B | `da1ff462fe1e8bfeeedcdf38601d1b9eeecb894d6f8bfc2d68d3d145ce93d10a` |
| **Sealed v6 confirmation** | **`2,048` docs, `613` domains (cap `8`, max `8`), seed `801223`, rule A** | **`d5531e423099a054d83e7399d339b7d2c55e40a105513410edc165b82c0f6ef8`** |
| Shipped model (frozen) | `Resources/word_model.bin`, `56,345,056` B, weight `0.5` | `c7b67ed4ccd36f369f9cc0d8af764dfdfd9a98d294c6fff398e1d202a1d355c7` |

### Dev selection rule

Explore at most **5** real Zig configurations on combined spent dev (`v1-val` 640 +
`v3-dev` 1,024 + `v4-dev` 1,024 + `v5` 2,048 = `4,736` docs across all 18 conditions
+ `9,472` sessions), recording every explored configuration including failures.
Disqualify any configuration failing dev safety gates vs `e463141`:
- any net `@1` loss on any of the 12 `toned/*` or `partial/*` rows,
- dev session `unreachable` increase `> +10` or any false English switch increase,
- `typing_eval` (ReleaseFast, model on) any persona group with a significant `@1`
  regression (`p < 0.05`) or `mixed` regression,
- interleaved fresh-process A/B (`>= 5` reps, `run_ab_bench.py`) median `p95 > +10%`
  in `mixed_off` or `mixed_on`, or peak memory `> +5 MB`,
- off-switch parity failure (`MISSTYPE_TONELESS_SEARCH=0` vs `e463141`, and
  `MISSTYPE_TONELESS_ORDER=0` vs `h1h2-fast`) on dev decodes and sessions.

Among qualifying configs, lock the one with the highest combined dev `bare/clean @1`
net gain vs `e463141` (breaking ties by higher `bare/clean @1` win/loss ratio, then
lower dev session `unreachable`, then simpler parameter set). Commit the locked
config into `core-zig/` before creating `.cache/ranking-v6/v6.started` and running
`v6` **exactly once**.

### Pre-registered pass thresholds on sealed v6 (`N = 2,048`, vs production `e463141`; all must hold)

1. **Primary (`bare/clean @1`)**: net gain **`>= +31` rows (`>= 1.5%` of `2,048`)**
   AND exact two-sided McNemar **`p < 0.01`**.
2. **Toned and partial safety (12 rows)**: net `@1 >= 0` in every `toned/*` and
   `partial/*` row.
3. **v6 sessions (`4,096` mixed-enabled `bare/clean` + `bare/neighbor`)**:
   `unreachable` increase **`<= +10`**; false English switches **not increased (`<= +0`)**.
4. **`typing_eval` (`--baseline tools/baseline/typing_eval.json`, ReleaseFast, model on
   as in Part 10)**: no persona group with a significant `@1` regression (`p < 0.05`);
   `mixed` unchanged or better.
5. **Interleaved fresh-process A/B (`>= 5` reps, `run_ab_bench.py`)**: median `p95`
   **`<= +10%`** in both `mixed_off` and `mixed_on` vs `e463141`; peak memory
   **`<= +5 MB`**.

### Stop rule

Failing **any** of thresholds 1–5 → **REJECT**; no second attempt on `v6`.
- **REJECTED**: revert `core-zig/` to byte-identical `e463141`; save the locked patch
  to `tools/probes/toneless-order/`.
- **ACCEPTED**: keep in `core-zig/` default-on with `MISSTYPE_TONELESS_ORDER=0` (and
  `MISSTYPE_TONELESS_SEARCH=0`) as off switches; prove off-switch byte parity; run
  `zig build test`, `compare.sh`, `parity.sh`, `replay.sh`; regenerate goldens only
  if default-on output changes them, listing every change and why.
- Either way: update `docs/status.md` and `docs/lab-notebook.md`, and commit all
  scripts to `tools/probes/toneless-order/`.

---

## Dev splits used (spent data only, `N = 4,736`)

All earlier splits are spent for confirmation and serve strictly as development data:

| Split | Docs | Source / notes | SHA-256 |
|---|---:|---|---|
| `v1-val` | 640 | Exact spent v1 validation split (seed `501214`) | `8b7edb863b907546b3fad00959ff7698aa0945c4481bb683cce12eecc01f805f` (exact match) |
| `v2` | — | **Skipped:** `.cache/ranking-v2/confirmation.jsonl` and source shard `01655` are absent locally after prior worktree cleanup (offline-only). | — |
| `v3-dev` | 1,024 | Rebuilt offline from verified shard `01651` (`a71aaf...`, seed `501216`, `749` domains, max `43`/domain) via `tools/probes/toneless-order/rebuild_dev_splits.py`, disjoint from `v1` and `v5`. | `c9339f7ab2afb1d0bb10eea3b857457e11e5ef5e1b36eb0566c93142d02fcbd0` (differs from historical `a10262e5...` because `v2` is absent) |
| `v4-dev` | 1,024 | Rebuilt offline from verified shard `01660` (`d077ca...`, seed `501217`, `283` domains, max `34`/domain) via `rebuild_dev_splits.py`, disjoint from `v1`, `v3-dev`, and `v5`. | `e39336979ed96f918b8ce680f6d3c709ffecbd82be462df645f32a7634c8d40b` (differs from historical `07cdb398...` because `v2` is absent) |
| `v5` | 2,048 | Exact spent Part 10 confirmation split (seed `701219`) | `c50d530ec649431b7f9a05f558a53fc5ddd7690bbce4d86f2e604b0f929c83c7` (exact match) |
| **Combined dev** | **4,736** | Disjoint across all four splits | — |

---

## Step 0: Top-K ordering diagnosis on dev (`h1h2-fast` vs `e463141`)

An instrumented build of `h1h2-fast` (`tools/probes/toneless-order/diag-order.patch`,
verified `100%` rank-identical and top-1-identical to `.cache/ts-dev` across all
`4,736` `bare/clean` dev decodes) recorded every score component for the top-16
candidates via `tools/probes/toneless-order/diagnose_order.py`. Static lexicon
`entry.score` was additionally decomposed per word against the bundled lexicon
(`157,348` unique words; only `5,163` are polyphonic with score spread `> 1e-4`:
`4,837` single-char + `326` multi-char) into:
- `best_uni_sum = sum(max_r entry.score(w, r))` — pure context-free static unigram frequency, and
- `reading_prior_sum = sum(entry.score(w, r_used) - max_r entry.score(w, r)) <= 0` — polyphone reading-prior penalty (`0` for all `152,185` monophonic words and primary readings).

### Dev `bare/clean` baseline vs `h1h2-fast` overview (`N = 4,736`)

| Split | N | Base `e463141` (`@1/@4/@16`) | `h1h2-fast` (`@1/@4/@10/@16`) | `Δ@1` (`W/L`, `p`) | `Δ@4` | `Δ@16` (`W/L`) |
|---|---:|---:|---:|---:|---:|---:|
| `v1-val` | 640 | 478 / 525 / 546 | 491 / 538 / 558 / 569 | `+13` (`16/3`, `0.00443`) | `+13` | `+23` (`25/2`) |
| `v3-dev` | 1,024 | 711 / 829 / 882 | 735 / 860 / 900 / 911 | `+24` (`30/6`, `6.96e-5`) | `+31` | `+29` (`32/3`) |
| `v4-dev` | 1,024 | 740 / 832 / 881 | 753 / 852 / 892 / 914 | `+13` (`24/11`, `0.041`) | `+20` | `+33` (`35/2`) |
| `v5` | 2,048 | 1,375 / 1,571 / 1,695 | 1,397 / 1,625 / 1,739 / 1,768 | `+22` (`51/29`, `0.0183`) | `+54` | `+73` (`82/9`) |
| **ALL dev** | **4,736** | **3,304 / 3,757 / 4,004** | **3,376 / 3,875 / 4,089 / 4,162** | **`+72` (`121/49`, `3.25e-8`)** | **`+118`** | **`+158` (`174/16`)** |

Under `h1h2-fast`, `499` references sit at ranks `@2..@4` (Group A), `214` at `@5..@10`
(Group D), and `49` base `@1` hits are demoted (Group B: `32` at rank 2, `13` at rank 3,
`1` at rank 6, `1` at rank 7, `2` absent — **`45 / 49 = 91.8%` sit at ranks 2–3**).

### Component score deltas `Δ = ref - wrong_top1`

| Component | Group A: ref in `@2..@4` (`N = 499`) mean / med (`ref > t1`) | Group B: `h1h2-fast` losses (`N = 47` present) mean / med (`ref > t1`) | Group C: `h1h2-fast` wins vs `@2` (`N = 121`) mean / med (`ref > @2`) |
|---|---:|---:|---:|
| Static `entry.score` (known) | **`-1.608` / `-1.286` (`27.5%`)** | `-0.697` / `+0.649` (`61.7%`) | `-5.375` / `-5.150` (`9.9%`) |
| ↳ `best_uni_sum` (unigram freq) | **`-1.555` / `-1.249` (`25.3%`)** | `-0.810` / `+0.557` (`57.4%`) | `-4.887` / `-4.359` (`8.3%`) |
| ↳ `reading_prior_sum` (polyphone) | `-0.054` / `0.000` (`35.1%`) | `+0.113` / `0.000` (`42.6%`) | `-0.488` / `0.000` (`25.6%`) |
| `edge_penalty` (lower better) | `-0.171` / `0.000` | `-0.809` / `0.000` | `-1.736` / `0.000` |
| `n_words` (top1 fewer / same / more) | `+0.190` (`106` / `378` / `15`) | `+0.128` (`11` / `31` / `5`) | `+0.711` (`65` / `54` / `2`) |
| `repairs` (rows with `top1.repairs > 0`) | `-0.056` (`28` rows) | `-0.170` (`8` rows) | `-0.430` (`52` rows) |
| Word bigram `s_lat` | `-1.112` / `-0.924` (`29.3%`) | `-0.548` / `+0.495` (`55.3%`) | `-1.999` / `-1.259` (`30.6%`) |
| Word trigram `s_tri` | `-0.996` / `-0.778` (`31.7%`) | `-0.371` / **`+0.525` (`61.7%`)** | `+0.131` / `-0.633` (`43.8%`) |
| Word trigram EOS | `-0.007` / `0.000` (`18.6%`) | `-0.003` / `0.000` (`14.9%`) | `+0.012` / `0.000` (`18.2%`) |
| Trigram rerank score (`tri_score`) | `-1.213` / `-1.072` (`23.0%`) | **`+0.244` / `+0.885` (`74.5%`)** | `-0.522` / `-0.894` (`33.1%`) |
| H2 `prune_score` | `-0.814` / `-0.717` (`30.9%`) | **`+0.655` / `+0.653` (`72.3%`)** | `+2.628` / `+0.825` (`57.9%`) |
| MSNM `nn_body` | `-1.170` / `-0.848` (`32.9%`) | **`-3.348` / `-2.486` (`10.6%`)** | `+1.688` / `+1.302` (`66.9%`) |
| MSNM `nn_right` (`<eos>`) | `+0.040` / `-0.001` (`49.9%`) | `-0.068` / `-0.043` (`40.4%`) | `+0.454` / `+0.084` (`61.2%`) |

### Three root causes isolated by the diagnosis

1. **Over-weighted MSNM causes `89.4%` of `h1h2-fast`'s losses (Group B):**
   `h1h2-fast` raised `w_nn` from `0.40 -> 0.55` and `w_neos` from `0.15 -> 0.20` to
   overcome static `entry.score`. In Group B (`47` present losses), the reference
   already beat the wrong top-1 on `tri_score` in `35 / 47` (`74.5%`, median `+0.885`
   nats) and on `H2 prune_score` in `34 / 47` (`72.3%`), yet MSNM `nn_body` preferred
   the wrong candidate in **`42 / 47` (`89.4%`, mean `-3.348` nats)** — including `8`
   rows where a `repairs > 0` candidate beat a clean 0-repair reference, and `13` clean
   dev rows total where a `recovered` candidate promoted over a clean `@1` reference.
2. **Static unigram double-counting (`best_uni_sum`), not polyphone reading priors, drives Group A:**
   In Group A (`499` misses at `@2..@4`), `0.50 * entry.score` drags the reference by
   `-1.608` nats on average (`median -1.286`, `ref > top1` only `27.5%`), and **`96.7%`**
   of that drag (`-1.555 / -1.608`) is pure static unigram frequency `best_uni_sum`
   (already double-counted against `0.58 * s_tri`, biasing toward fewer-word
   segmentations `106` vs `15` — a `7:1` skew). `reading_prior_sum` accounts for only
   `-0.054` nats (`median 0.000`) and actually favors the reference in Group B (`+0.113`).
3. **Why naive MSNM-windowing fails and polyphone-preserving unigram down-weighting works:**
   Offline counterfactual sweeps on the `4,736` logged dev top-10 candidate lists
   (`tools/probes/toneless-order/analyze_counterfactuals.py`, `explore_weights.py`)
   show:
   - Letting MSNM decide unilaterally within a nat window of `tri_score` (`0.5–4.0`
     nats) regresses (`-12` to `-180` vs `e463141`); within a window of `prune_score`
     peaks at only `+21`.
   - Globally down-weighting `entry.score` (`0.50 -> 0.15`) at unchanged production LM
     weights (`w_tri = 0.58, w_eos = 0.35, w_nn = 0.40, w_neos = 0.15`) lifts dev
     `bare/clean @1` from `+72` (`h1h2-fast`) to `+104` (`185W/81L`), confirming Part 8's
     warning that shrinking `reading_prior` incurs avoidable polyphone losses.
   - **Decomposing `entry.score = best_uni + reading_prior`**, down-weighting ONLY
     `best_uni` (`0.50 -> 0.10–0.15`) while preserving/strengthening `reading_prior`
     (`0.50–0.75`) and restoring calibrated `w_nn` (`0.35–0.40`, `w_neos = 0.15`), cuts
     those losses sharply (`185W/81L -> 177W/59L` at `u=0.15, rp=0.75, wt=0.58, wn=0.40`,
     `+118 = +2.49%`, `p = 6.97e-15`; and `+122 = +2.58%`, `179W/57L`, `p = 7.33e-16`
     at `u=0.15, rp=0.75, wt=0.55, wn=0.35, wr=0.15`), with consistent gains across all
     four disjoint splits (`v1-val +19`, `v3-dev +29`, `v4-dev +25`, `v5 +49`) and
     4-fold leave-one-split-out CV `+101 / 4,736` (`+2.13%`, `173W/72L`, `p = 9.11e-11`).
   - Because only `5,163` of `157,348` lexicon words are polyphonic, storing a sorted
     `(hash: u64, best_score: f32)` polyphone table costs `~62 KB` RAM, `+0` bytes in
     `Resources/`, and `< 2 us` per eligible toneless decode (computed only over the
     final top-K candidates in `rerankTrigrams`).

---

## Dev exploration (≤ 5 configs)

*(Pending — will be populated in the next step on dev splits `v1-val`, `v3-dev`, `v4-dev`, `v5`, without locking until the v6 rule is received.)*
