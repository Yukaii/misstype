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

## Dev exploration and config lock (spent dev `v1-val` + `v3-dev` + `v4-dev` + `v5`, `N = 4,736`; `v6` still sealed)

Exactly 5 real Zig configurations were evaluated on the combined spent dev data
(`v1-val` 640 + `v3-dev` 1,024 + `v4-dev` 1,024 + `v5` 2,048 = `4,736` documents,
`85,248` decodes across all 18 conditions, `9,472` mixed-enabled sessions). Zero
metrics have been computed on sealed `v6`.

### All 5 explored dev configurations (`N = 4,736`, baseline `bare/clean = 3,304 / 3,757 / 4,004`)

| # | Config | Description | `bare/clean Δ@1` (`v1`/`v3`/`v4`/`v5`, `W/L`, `p`) | `bare/clean Δ@4 / Δ@16` | `bare` slips Δ@1 (`nb`/`tr`/`del`/`ins`) | `toned`/`partial` (12 rows) | Dev sessions (`9,472`) Δ (`unr`/`picks`/`fix`/`sw`) | A/B p95 off / on | Peak med off / on | Dev gate |
|---|---|---|---|---|---|---|---|---|---|---|
| 0a | Off-switch (`SEARCH=0`) | `MISSTYPE_TONELESS_SEARCH=0` (disables search + ordering) | `+0` (`+0`/`+0`/`+0`/`+0`, `0/0`) | `+0` / `+0` | `0/0/0/0` | `0W/0L` | `0/0/0/+0` (byte-identical to `e463141`) | — | — | Parity OK |
| 0b | Off-switch (`ORDER=0`) | `MISSTYPE_TONELESS_ORDER=0` (reverts to Part 9 `h1h2-fast`) | byte-identical to `h1h2-fast` (`v1-val +13`, `16/3`) | `+13` / `+23` (`v1`) | `+8/+8/+5/+9` (`v1`) | `0W/0L` | `-8/-41/-735/+0` (`v1`, byte-identical to `ts-dev`) | — | — | Parity OK |
| 1 | `cfg1-global-entry` | Global `entry.score` down-weight `u=rp=0.15`, `tri=0.58, nn=0.40, neos=0.15`, `REC=1` (uniform lift) | `+130` (`+16`/`+35`/`+22`/`+57`, `202W/72L`, `1.90e-15`) | `+209` / `+159` | **`-109`**/`+9`/`-4`/`-252` | `0W/0L` | **`+184`**/`-312`/`-2,797`/`+0` | — | — | Disq. (`unr +184`, slips) |
| 2 | `cfg2-poly-prod` | Polyphone split `u=0.15, rp=0.75`, `tri=0.58, nn=0.40, neos=0.15`, `REC=1` (uniform lift) | `+142` (`+19`/`+35`/`+29`/`+59`, `190W/48L`, `3.56e-21`) | `+198` / `+159` | **`-81`**/`+28`/`+1`/`-195` | `0W/0L` | **`+137`**/`-323`/`-3,575`/`+0` | — | — | Disq. (`unr +137`, slips) |
| 3 | **`cfg3-clean-poly-prod` (LOCKED)** | **Clean-anchored dual-lift (`REC=0`), polyphone split `u=0.15, rp=0.75`, prod `tri=0.58, nn=0.40, neos=0.15`** | **`+137` (`+19`/`+32`/`+29`/`+57`, `185W/48L`, `3.69e-20`)** | **`+178` / `+158`** | **`+24`/`+88`/`+23`/`+40`** | **`0W/0L`** | **`+7` / `-391` / `-5,293` / `+0`** | **`+7.36%` / `+4.66%` (5r)** | **`-0.36` / `+1.28 MB`** | **PASS & LOCK** |
| 4 | `cfg4-clean-poly-cal` | Clean-anchored dual-lift (`REC=0`), `u=0.15, rp=0.75`, `tri=0.55, nn=0.35, neos=0.15` | `+137` (`+21`/`+32`/`+28`/`+56`, `185W/48L`, `3.69e-20`) | `+176` / `+158` | **`-8`**/`+86`/`+22`/`+5` | `0W/0L` | **`+36`**/`-345`/`-4,895`/`+0` | — | — | Disq. (`unr +36`) |
| 5 | `cfg5-clean-poly-nn48` | Clean-anchored dual-lift (`REC=0`), `u=0.15, rp=0.75`, `tri=0.58, nn=0.48, neos=0.18` | `+117` (`+19`/`+29`/`+25`/`+44`, `181W/64L`, `4.05e-14`) | `+170` / `+158` | `+70`/`+97`/`+29`/`+114` | `0W/0L` | `-15` / `-400` / `-5,461` / `+0` | `+20.69%` / `+22.58%` (5r, load spike) | `-0.31` / `-0.18 MB` | Lower `@1` (`+117 < +137`) |

Key findings from the 5 dev configs:
- **Polyphone split vs global `entry.score` down-weight (`cfg2` vs `cfg1`):**
  Preserving `reading_prior` (`rp = 0.75`) while down-weighting only `best_uni`
  (`u = 0.15`) cut `bare/clean @1` losses by a third (`72L -> 48L`) and raised net
  `@1` from `+130` to `+142` (`190W/48L`), confirming Part 8's polyphone warning.
- **Why uniform lift broke slip promotion (`cfg1`, `cfg2`) and clean-anchored dual lift
  fixed it (`cfg3`):** On slip inputs (`bare/neighbor`, `bare/insert`), the clean top-1
  is forced into rare/extra words with much more negative `best_uni_sum` than the
  recovered candidate, so subtracting `0.35 * best_uni` uniformly artificially boosted
  the broken clean candidate by `3–5` nats against `finalizeRecovered`'s fixed
  `slip_promote_margin = 6.0`. Applying the `best_uni`/`reading_prior` adjustment
  strictly to clean candidates (`!c.recovered`) with a separate clean lift
  (`lift_clean = best_before_right - best_eligible`) while anchoring `promotable`
  recovery candidates to the unchanged production trigram gap (`lift_rec =
  best_before_right - best_orig_eligible`) completely restored all four bare slip
  rows (`+24/+88/+23/+40`) and dropped session unreachable from `+137` to `+7` while
  keeping `+137` (`+2.89%`, `3.85:1` W/L) on `bare/clean @1`.
- **Pre-v6 dev regression & A/B checks for locked `cfg3-clean-poly-prod`:**
  - `typing_eval` (`12,600` cases, 2 seeds, ReleaseFast): model-off `0W/0L` vs
    `tools/baseline/typing_eval.json`; model-on paired vs `e463141`: `zh`
    `7,645 -> 7,649` (`47W/43L`, `p = 0.752`, `zh/sloppy` `14W/4L` `p = 0.0309`,
    `zh/clean-toneless` `16W/18L` `p = 0.864`, `zh/toneless` `16W/18L` `p = 0.864`,
    `zh/measured` `1W/3L` `p = 0.625`, all other `zh` personas `0/0`, zero
    significant regressions `p < 0.05`); `mixed` `0W/0L` (`fix 0.438 -> 0.436`);
    model-on vs `tools/baseline/typing_eval.json`: `zh` `1346W/74L`, `mixed`
    `270W/33L`.
  - `typo_reach` (`2,800` cases, 7 classes): `0W/0L` across all 7 classes.
  - Interleaved fresh-process A/B (`5` reps, `bench_zh`, ReleaseFast arm64):
    `mixed_off` median p95 `1.2987 -> 1.3943 ms` (`+95.5 us`, `+7.36%`, paired med
    `+58.9 us`), peak med `28.459 -> 28.099 MB` (`-0.360 MB`, max `-2.228 MB`);
    `mixed_on` median p95 `1.8169 -> 1.9016 ms` (`+84.7 us`, `+4.66%`, paired med
    `+134.9 us`), peak med `36.160 -> 37.438 MB` (`+1.278 MB`, max `-0.770 MB`).
  - Off-switch byte parity verified on the real `core-zig/` build:
    `MISSTYPE_TONELESS_SEARCH=0` byte-identical to `e463141` across all `85,248` dev
    decodes and `9,472` dev sessions; `MISSTYPE_TONELESS_ORDER=0` byte-identical to
    `h1h2-fast` (`ts-dev`); `zig build test` passes.

Under the pre-registered dev selection rule, **`cfg3-clean-poly-prod` locks** into
`core-zig/` (default-on with `MISSTYPE_TONELESS_ORDER=0` and
`MISSTYPE_TONELESS_SEARCH=0` off switches) for the once-only sealed `v6` evaluation.

---

## Once-only sealed v6 confirmation and disposition

- **Disposition: REJECT and revert `core-zig/` to byte-identical `e463141`**
  (locked patch preserved at `tools/probes/toneless-order/toneless-order.patch`,
  SHA-256 `16e81f7c8a317cc73458dba7acf8b6702292bf8c142581b78d7090b65aa1992d`).
- **Audit trail:**
  - Diagnosis commit: `49e81ccae46d14daec0c4d568407f29e5d555d7c` (`2026-12-14 20:59:50 +0800`)
  - Pre-registration commit: `070009da47e663879cec83ecaf21cbc154555d28` (`2026-12-14 21:07:09 +0800`)
  - Dev-lock commit: `07131cb96e2ab5042cc44bdcf9a194305afef959` (`2026-12-14 22:01:28 +0800`)
  - Once-only lock file `.cache/ranking-v6/v6.started` mtime: `2026-12-14 22:01:36 +0800`
  - Post-rejection revert: `git diff e463141 -- core-zig/ Resources/` = `0` bytes.

### Pre-registered threshold scorecard (`locked-clean-poly-prod` vs production `e463141`)

| # | Threshold | Observed | Verdict |
|---|---|---|---|
| 1 | Primary `bare/clean @1`: net `>= +31` (`>= +1.5%`) and exact McNemar `p < 0.01` | **`+58` (`+2.83%`, `90W/32L`, `p = 1.449e-7`)** | **PASS** |
| 2 | All 12 `toned/*` and `partial/*` rows: net `@1 >= 0` each | **`0W/0L` across all 12 rows (`p = 1`)** | **PASS** |
| 3 | v6 sessions (`4,096`): `unreachable <= +10`, false English switches `<= +0` | `unreachable` `777 -> 781` (`+4`), `picks` `-179`, `fix` `-2,539`, `switches` `16 -> 16` (`+0`) | **PASS** |
| 4 | `typing_eval` (ReleaseFast, model on + baseline): no persona group with significant `@1` regression (`p < 0.05`); `mixed` unchanged or better | Model-off `0W/0L`; model-on paired `zh` `+4` (`47W/43L`, `p = 0.752`, zero regressions `p < 0.05`), `mixed` `0W/0L` (`fix 0.438 -> 0.436`); vs baseline `zh 1346W/74L`, `mixed 270W/33L` | **PASS** |
| 5 | Interleaved fresh-process A/B (`>= 5` reps, `run_ab_bench.py`): median `p95 <= +10%` in both `mixed_off` and `mixed_on`; peak memory `<= +5 MB` | 5-rep confirm: `mixed_off` `+8.55%` (PASS), **`mixed_on` `+12.42%` (`+222.5 us`, paired `+219.8 us`) (FAIL)**; 7-rep confirm check: `mixed_off` `-1.43%`, **`mixed_on` `+32.97%` (`+576.5 us`, paired `+267.7 us`) (FAIL)**; peak memory `+0.98 / +0.10 MB` (PASS) | **FAIL** |

Under the pre-registered stop rule, failing Threshold 5 (`mixed_on` p95 `> +10%`)
rejects shipping with no second attempt on `v6`, despite clearing every accuracy,
safety, session, and memory bar by a wide margin.

### Once-only sealed v6 confirmation detail (`2,048` docs, `613` domains, seed `801223`, rule A)

Strict `@1 / @4 / @16`; paired `W/L` and exact two-sided McNemar `p` on `@1`
and `@16`. Guarded by `.cache/ranking-v6/v6.started`.

| Mode | Edit | Base (`@1/@4/@16`) | `cfg3-clean-poly-prod` (`@1/@4/@16`) | Δ (`@1/@4/@16`) | W/L `@1` (`p`) | W/L `@16` (`p`) |
|---|---|---:|---:|---:|---:|---:|
| Toned | clean | 1703 / 1871 / 1960 | 1703 / 1871 / 1960 | +0 / +0 / +0 | 0/0 (1) | 0/0 (1) |
| Toned | neighbor | 1447 / 1688 / 1746 | 1447 / 1688 / 1746 | +0 / +0 / +0 | 0/0 (1) | 0/0 (1) |
| Toned | transpose | 1688 / 1863 / 1952 | 1688 / 1863 / 1952 | +0 / +0 / +0 | 0/0 (1) | 0/0 (1) |
| Toned | delete | 1154 / 1435 / 1509 | 1154 / 1435 / 1509 | +0 / +0 / +0 | 0/0 (1) | 0/0 (1) |
| Toned | insert | 1233 / 1675 / 1762 | 1233 / 1675 / 1762 | +0 / +0 / +0 | 0/0 (1) | 0/0 (1) |
| Toned | wrong | 1490 / 1776 / 1887 | 1490 / 1776 / 1887 | +0 / +0 / +0 | 0/0 (1) | 0/0 (1) |
| Partial | clean | 1471 / 1664 / 1779 | 1471 / 1664 / 1779 | +0 / +0 / +0 | 0/0 (1) | 0/0 (1) |
| Partial | neighbor | 558 / 1063 / 1133 | 558 / 1063 / 1133 | +0 / +0 / +0 | 0/0 (1) | 0/0 (1) |
| Partial | transpose | 493 / 917 / 988 | 493 / 917 / 988 | +0 / +0 / +0 | 0/0 (1) | 0/0 (1) |
| Partial | delete | 277 / 371 / 407 | 277 / 371 / 407 | +0 / +0 / +0 | 0/0 (1) | 0/0 (1) |
| Partial | insert | 274 / 1021 / 1129 | 274 / 1021 / 1129 | +0 / +0 / +0 | 0/0 (1) | 0/0 (1) |
| Partial | wrong | 1200 / 1475 / 1615 | 1200 / 1475 / 1615 | +0 / +0 / +0 | 0/0 (1) | 0/0 (1) |
| Bare | clean | 1391 / 1589 / 1702 | **1449 / 1675 / 1774** | **+58 / +86 / +72** | **90/32 (1.449e-07)** | **81/9 (1.279e-15)** |
| Bare | neighbor | 852 / 1120 / 1182 | **870 / 1144 / 1199** | **+18 / +24 / +17** | **31/13 (0.00956)** | **23/6 (0.002316)** |
| Bare | transpose | 1014 / 1188 / 1257 | **1061 / 1252 / 1292** | **+47 / +64 / +35** | **65/18 (2.105e-07)** | **44/9 (1.221e-06)** |
| Bare | delete | 159 / 232 / 252 | **176 / 245 / 263** | **+17 / +13 / +11** | **21/4 (0.0009105)** | **13/2 (0.007385)** |
| Bare | insert | 926 / 1199 / 1261 | **948 / 1241 / 1280** | **+22 / +42 / +19** | **40/18 (0.005355)** | **28/9 (0.002563)** |
| Bare | wrong | 1146 / 1427 / 1564 | 1146 / 1427 / 1564 | +0 / +0 / +0 | 0/0 (1) | 0/0 (1) |

v6 sessions (`4,096` mixed-enabled `bare/clean` + `bare/neighbor`): unreachable
`777 -> 781` (`+4`), picks `2,208 -> 2,029` (`-179`), fix keys
`32,813 -> 30,274` (`-2,539`), false English switches `16 -> 16` (`+0`).

### `typing_eval`, `typo_reach`, historical checks, and A/B cost

- **`typing_eval` (default / model-off vs `tools/baseline/typing_eval.json`,
  `12,600` cases, ReleaseFast)**: `0W/0L` across every persona and split.
- **`typing_eval` (model-on paired `cfg3-clean-poly-prod` vs `e463141`,
  `12,600` cases)**: `zh` `7,645 -> 7,649` (`+4`, `47W/43L`, `p = 0.752`,
  `picks/100 0.914 -> 0.912`, `fix 0.250 -> 0.280`, `unreachable 566 -> 567`):
  `zh/sloppy` `14W/4L (p = 0.0309)`, `zh/clean-toneless` `16W/18L (p = 0.864)`,
  `zh/toneless` `16W/18L (p = 0.864)`, `zh/measured` `1W/3L (p = 0.625)`, all
  other `zh` personas `0/0 (p = 1)`. Zero persona groups with significant `@1`
  regression (`p < 0.05`). `mixed` (`3,888` cases, all 9 personas × 3 methods):
  `0W/0L` (`2,307 -> 2,307`, `fix 0.438 -> 0.436`). Model-on vs
  `tools/baseline/typing_eval.json`: `zh 1346W/74L`, `mixed 270W/33L`.
- **`typo_reach` (`2,800` cases, 7 classes)**: `0W/0L` across all 7 classes.
- **Historical checks (report-only)**: `toned` / `typo_sub1` / `typo_mixed1` /
  `typo_tone1` `0W/0L`, `partial_25` `3W/3L`, `toneless` `1,987 -> 2,009`
  (`+22 @1`, `54W/32L`, `p = 0.0230`; `@4 +46`, `@16 +26`, `37W/11L`,
  `p = 0.000222`; `cv-legacy +23/+27`, `corpus:holdout +3/-1`, `corpus:dev -4/+0`),
  `bare_typo_sub1` `803 -> 799` (`14W/18L`), `bare_typo_mixed1` `773 -> 781`
  (`21W/13L`, `@16 +10`).

#### Interleaved fresh-process A/B (`42,620`-label `bench_zh`, ReleaseFast arm64)

All three runs measured the exact same locked binary vs `e463141`:

| Run | Mode | Median p95 (ms) | Delta (`us`, `%`) | Paired med (`us`) | Range (ms) | Median peak (MB) | Max peak (MB) |
|---|---|---:|---:|---:|---|---:|---:|
| Dev pre-lock (`5` reps) | `mixed_off` | `1.2987 -> 1.3943` | `+95.5` (`+7.36%`) | `+58.9` | base `[1.296, 2.040]`, cand `[1.356, 1.956]` | `28.459 -> 28.099` (`-0.360`) | `31.294 -> 29.066` (`-2.228`) |
| Dev pre-lock (`5` reps) | `mixed_on` | `1.8169 -> 1.9016` | `+84.7` (`+4.66%`) | `+134.9` | base `[1.624, 2.896]`, cand `[1.759, 3.322]` | `36.160 -> 37.438` (`+1.278`) | `39.928 -> 39.158` (`-0.770`) |
| **Confirm run 1 (`5` reps)** | `mixed_off` | `1.3775 -> 1.4953` | `+117.8` (`+8.55%`) | `+117.8` | base `[1.329, 1.394]`, cand `[1.424, 1.523]` | `26.985 -> 27.968` (`+0.983`) | `27.296 -> 28.132` (`+0.836`) |
| **Confirm run 1 (`5` reps)** | **`mixed_on`** | **`1.7908 -> 2.0133`** | **`+222.5` (`+12.42%`)** | **`+219.8`** | base `[1.755, 1.862]`, cand `[1.870, 2.148]` | `35.324 -> 35.423` (`+0.098`) | `36.553 -> 38.323` (`+1.769`) |
| Confirm check (`7` reps, noisy reps 1–4) | `mixed_off` | `1.7465 -> 1.7215` | `-24.9` (`-1.43%`) | `+12.8` | base `[1.307, 3.355]`, cand `[1.342, 3.818]` | `29.082 -> 29.459` (`+0.377`) | `34.866 -> 32.768` (`-2.097`) |
| Confirm check (`7` reps, noisy reps 1–4) | **`mixed_on`** | **`1.7485 -> 2.3250`** | **`+576.5` (`+32.97%`)** | **`+267.7`** | base `[1.610, 6.454]`, cand `[1.710, 5.379]` | `36.488 -> 36.848` (`+0.360`) | `39.306 -> 39.568` (`+0.262`) |

### Takeaway

1. **Top-K ordering — specifically decomposing static `entry.score` into
   `best_uni` + `reading_prior` — decisively solves the Part 10 `@16 -> @1`
   conversion bottleneck**: on sealed `v6` (`2,048` docs), `cfg3-clean-poly-prod`
   lifted `bare/clean @1` by **`+58` (`+2.83%`, `90W/32L`, `p = 1.449e-7`)** —
   nearly double the `+31` (`+1.5%`) primary bar and `2.6x` Part 10's `+22` —
   while also raising `@4 +86`, `@16 +72`, every bare slip row (`+18/+47/+17/+22`,
   all `p < 0.01`), `0W/0L` across all 12 toned/partial rows, and cutting v6
   session effort by `-179` picks and `-2,539` fix keys (`unreachable +4`,
   `switches +0`) with zero model changes.
2. **Exact root cause of the `mixed_on` p95 failure (`+12.42%` / `+222.5 us`)**:
   Part 10's `h1h2-fast` alone already spent `+110 us` (`+7.03%`) in `mixed_on`.
   Applying the `best_uni` down-weight (`0.50 -> 0.15`) inside `rerankTrigrams`
   *before* `rerankNeural` compressed the clean trigram score spread by `~32%`
   while leaving `toneless_neural_margin = 6.0` and
   `toneless_neural_right_margin = 2.0` unscaled, causing `rerankNeural` Pass 1
   and Pass 2 (`<eos>`) to score more candidates on the `mixed_on` p95 tail
   (`~+100 us` additional cost, pushing the total to `+222.5 us` / `+12.42%`,
   and `+15.8%`–`+23.3%` even on the quietest reps of the 7-rep check).
3. **Next lever for a future fresh split (not re-tested on v6)**: scaling
   `toneless_neural_margin` / `toneless_neural_right_margin` proportionally to
   the compressed spread (e.g. `4.0` / `1.4`) or applying the `best_uni` /
   `reading_prior` adjustment *after* `rerankNeural`'s margin gate should
   eliminate the extra MSNM calls and bring `mixed_on` p95 back under `+10%`
   while preserving the `+2.8%` `bare/clean @1` gain.

## Replay

Offline, deterministic, no runtime LLM.

```sh
zig_bin=$(script/zig/bootstrap.sh)
(cd core-zig && "$zig_bin" build dev -Doptimize=ReleaseFast)
cp core-zig/zig-out/bin/misstype-dev .cache/base-dev
patch -d core-zig -p1 < tools/probes/toneless-order/toneless-order.patch
(cd core-zig && "$zig_bin" build dev -Doptimize=ReleaseFast)
cp core-zig/zig-out/bin/misstype-dev .cache/locked-dev
p=tools/probes/toneless-order
python3 $p/eval_v6.py --bin .cache/locked-dev --base-bin .cache/base-dev --base-cache .cache/ranking-v6/v6_base.json --save .cache/ranking-v6/v6_locked.json --once-lock .cache/ranking-v6/v6.started --label locked-clean-poly-prod
python3 $p/run_regressions.py --bin .cache/locked-dev --base-bin .cache/base-dev --out-dir .cache/reg_v6 --label locked-clean-poly-prod
python3 $p/run_ab_bench.py --bin .cache/locked-dev --base-bin .cache/base-dev --label locked-clean-poly-prod --reps 5 --out .cache/ab_latency_v6.json
```
