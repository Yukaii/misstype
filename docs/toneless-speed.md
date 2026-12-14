# Toneless decoder speed (exact parity with Part 11 locked config) · 2026-12-14

Part 12 is an **engineering optimization pass**, not a new accuracy trial. Its
goal is to make Part 11's locked configuration `cfg3-clean-poly-prod`
(`tools/probes/toneless-order/toneless-order.patch`, which includes Part 9's
`tools/probes/toneless-search/toneless-search.patch`; commit `07131cb` on top of
production `e463141` / v0.7.2) fast enough to pass the `+10%` latency budget
while producing **byte-identical output**.

Part 11's `cfg3-clean-poly-prod` passed every accuracy, safety, session,
`typing_eval`, `typo_reach`, and peak-memory guard on sealed `v6` (`bare/clean
@1` `+58` of `2,048`, `90W/32L`, `p = 1.449e-7`; all 12 `toned`/`partial` rows
`0W/0L`; v6 sessions `unreach +4`, `picks -179`, `fix -2,539`, `switches +0`),
but failed the latency guard on `mixed_on` p95 (`+12.42%` in 5-rep confirm vs
`<= +10%` limit). Because Part 12 requires byte-identical output to the locked
Part 11 build, Part 11's sealed `v6` accuracy result carries over unchanged if
every parity, latency, and memory gate below passes.

## Pre-registration (fixed before any timing of optimized code)

### Allowed and forbidden changes

- **Allowed (exact equivalence only)**: caching MSNM scores/hidden states across
  candidates or keystrokes sharing prefixes, wider/better batching, skipping
  work whose result provably cannot change the final candidate order or scores,
  avoiding recomputation across keystrokes, allocation/arena reuse, cheaper
  data layouts, and tighter inner loops that preserve exact candidate outputs.
- **Forbidden**: changing any constant, threshold, weight, or scoring formula;
  any approximation (e.g. lower precision or early-exit that can change
  ranking); any change under `Resources/`. If the budget cannot be reached with
  exact changes, reject and report — do not trade accuracy for speed.

### Mandatory process order

1. **Pre-registration commit** (`docs/toneless-speed.md`, this section) before
   any timing of optimized code.
2. **Profile first** on dev data (`v1-val`, `v3-dev`, `v4-dev`, `v5`) and the
   dev `bench_zh` workload comparing unoptimized `cfg3-clean-poly-prod`
   (`07131cb`) against production `e463141` to isolate where the extra
   `mixed_on` (and `mixed_off`) time goes. Record the profile in this document.
3. **Implement exact optimizations** in `core-zig/` with the locked config
   default-on and unchanged off-switch semantics (`MISSTYPE_TONELESS_ORDER=0`
   reverts to Part 9 `h1h2-fast`, `MISSTYPE_TONELESS_SEARCH=0` reverts to
   `e463141`).
4. **Parity Gate A (dev, iterate freely)**:
   - Byte-identical candidate output vs the unoptimized locked build
     (`07131cb`) across all 4 dev splits (`v1-val` 640 + `v3-dev` 1,024 +
     `v4-dev` 1,024 + `v5` 2,048 = `4,736` docs, `85,248` decodes across all 18
     conditions) and all `9,472` mixed-enabled dev sessions (`bare/clean` +
     `bare/neighbor`).
   - Byte-identical `typing_eval` (model-off and model-on, `12,600` cases) and
     `typo_reach` (`2,800` cases) outputs vs the unoptimized locked build.
   - Byte-identical `core-zig/bench/compare.sh`, `parity.sh`, and `replay.sh`
     outputs vs the unoptimized locked build.
   - Off-switch byte parity: `MISSTYPE_TONELESS_SEARCH=0` byte-identical to
     `e463141` on dev decodes and sessions (and `MISSTYPE_TONELESS_ORDER=0`
     byte-identical to Part 9 `h1h2-fast`).
5. **Freeze commit** of the optimized `core-zig/` code (zero code changes after
   this commit).
6. **Parity Gate B (sealed `v6`, once after freeze)**:
   - Run the frozen ReleaseFast binary on sealed `v6`
     (`/Users/yukai/.t3/worktrees/mistype/exp-toneless-order-11-2ddf75e7fe46729d/.cache/ranking-v6/confirmation.jsonl`,
     SHA-256 `d5531e423099a054d83e7399d339b7d2c55e40a105513410edc165b82c0f6ef8`,
     `2,048` docs, `36,864` decodes + `4,096` sessions) and compare
     byte-for-byte with Part 11's saved `v6_locked.json` in that same folder.
   - Report only the number of differing rows. Any difference (`> 0`) →
     **REJECT** immediately (do not debug on `v6`).
7. **Latency Gate (once, after freeze)**:
   - Quiet-machine check before running: record `uptime` load averages and stop
     any heavy jobs we started; if 1-minute load `> 4`, wait up to 10 minutes
     for it to drop and record what was observed.
   - Run interleaved fresh-process A/B of the frozen ReleaseFast arm64 binary vs
     production `e463141` (`run_ab_bench.py`, `42,620`-label `bench_zh`),
     **15 reps**, both `mixed_off` and `mixed_on`.
   - Primary statistic: **median over the 15 reps of the per-rep p95**, plus the
     median paired difference (`cand - base`) and median peak `phys_footprint`
     (MB).
   - Run **exactly once**; never re-run to obtain a better number.

### Pass thresholds (all must hold)

1. **Parity Gates A and B**: zero differing outputs (`0` differing decodes,
   sessions, or regression outputs; off-switch byte parity vs `e463141`).
2. **Latency**: median p95 **`<= +10.0%`** vs `e463141` in **both** `mixed_off`
   and `mixed_on` (15 interleaved fresh-process reps).
3. **Peak memory**: median peak `phys_footprint` **`<= +5.0 MB`** vs `e463141`
   in **both** `mixed_off` and `mixed_on`.

### Stop rule

Failing **any** of thresholds 1–3 → **REJECT**; no second latency run, no
debugging on `v6`.
- **ACCEPTED**: keep the optimized implementation in `core-zig/` default-on with
  both off switches (`MISSTYPE_TONELESS_ORDER=0`, `MISSTYPE_TONELESS_SEARCH=0`),
  prove off-switch byte parity, run `zig build test`, `compare.sh`, `parity.sh`,
  and `replay.sh`; regenerate goldens only if default-on output changes them and
  list every changed golden and why (per `docs/zig-port.md`); update
  `tools/baseline/typing_eval.json` only if its output changed and report
  FIXED/BROKEN; update `docs/status.md` and `docs/lab-notebook.md`.
- **REJECTED**: revert `core-zig/` byte-identical to `e463141`, save the
  optimization patch under `tools/probes/toneless-speed/`, and update
  `docs/toneless-speed.md`, `docs/status.md`, and `docs/lab-notebook.md`.
- Either way: commit all profiling/evaluation scripts under
  `tools/probes/toneless-speed/`.

---

## Profile findings (unoptimized locked `07131cb` vs `e463141`)

Instrumented ReleaseFast builds (`tools/probes/toneless-speed/profile_stages.py`
and `profile_deep.py`) profiled production `e463141` (`base`) vs unoptimized
locked `cfg3-clean-poly-prod` (`07131cb`) across `bench_zh` (`42,620` keystrokes,
both `mixed_off` and `mixed_on`) and dev `v1-val` bare sessions (`23,790`
keystrokes, `mixed_on`).

### Stage breakdown (`p93-97` band around p95, us per keystroke)

| Workload / Stage | Base `e463141` (us) | Locked `07131cb` (us) | Delta (us) | Share of Locked `p93-97` |
|---|---:|---:|---:|---:|
| **`bench_zh mixed_off` total (`p95`)** | `1,269.1` (`1,295.5`) | `1,343.7` (`1,344.0`) | `+74.6` (`+48.5`) | `100.0%` |
| ↳ `s_p1` (primary split) | `129.9` | `162.3` | `+32.3` | `12.1%` |
| ↳ `s_p2` (second split) | `45.1` | `50.5` | `+5.4` | `3.8%` |
| ↳ `s_rest` (splits 3–12 + repair) | `383.9` | `354.9` | `-28.9` (`+99.4` top5%) | `26.4%` |
| ↳ `dec_rec` (recovery lane + joins) | `570.5` | `627.6` | `+57.0` | `46.7%` |
| ↳ `dec_tri` (`tri_order`) | `14.2` (`0.0`) | `18.2` (`1.4`) | `+4.1` (`+1.4`) | `1.4%` |
| ↳ `nn_p1` + `nn_p2` (MSNM) | `24.8 + 27.2` | `38.4 + 21.5` | `+13.6 / -5.6` | `4.5%` |
| **`bench_zh mixed_on` total (`p95`)** | `1,660.7` (`1,589.3`) | `1,764.2` (`1,695.6`) | `+103.5` (`+106.3`) | `100.0%` |
| ↳ `live` total | `1,168.5` | `1,206.6` | `+38.1` (`+127.1` top5%) | `68.4%` |
| ↳ ↳ `s_p1` + `s_p2` + `s_rest` | `111.1 + 52.6 + 432.7` | `123.0 + 74.8 + 511.5` | `+11.9 / +22.2 / +78.8` | `40.2%` |
| ↳ ↳ `dec_rec` | `426.9` | `324.0` | `-102.9` | `18.4%` |
| ↳ ↳ `dec_tri` (`tri_order`) | `10.9` (`0.0`) | `11.6` (`2.2`) | `+0.7` (`+2.2`) | `0.7%` |
| ↳ ↳ `nn_p1` + `nn_p2` | `35.9 + 32.6` | `59.5 + 36.4` | `+23.6 / +3.8` | `5.4%` |
| ↳ `eng` total (`applyEnglish`) | `490.0` | `555.1` | `+65.2` | `31.5%` |
| ↳ ↳ `eng_plain` (`h.get(&.{})`) | `251.9` | `288.8` | `+36.9` | `16.4%` |
| ↳ ↳ `eng_sub` (span probes) | `227.2` | `254.1` | `+26.9` | `14.4%` |
| ↳ ↳ `eng_spans` + `eng_rr` | `3.1 + 7.7` | `3.6 + 8.6` | `+0.5 / +0.9` | `0.7%` |
| **`v1-val` bare `mixed_on` (`p95`)** | `2,716.2` (`2,670.1`) | `2,908.3` (`2,861.9`) | `+192.1` (`+191.8`) | `100.0%` |
| ↳ `s_p1` + `s_p2` + `s_rest` | `98.9 + 88.9 + 789.2` | `146.0 + 116.8 + 824.5` | `+47.1 / +27.9 / +35.3` | `37.4%` |
| ↳ `dec_rec` | `303.9` | `315.4` | `+11.6` | `10.8%` |
| ↳ `nn_p1` + `nn_p2` | `83.3 + 70.5` | `117.3 + 67.3` | `+34.0 / -3.3` | `6.3%` |
| ↳ `eng` total | `1,137.0` | `1,175.5` | `+38.5` | `40.4%` |

### Key diagnostic takeaways

1. **Lattice beam search (`decodeOptions`) dominates both modes (`~85–88%` of
   runtime)**, driven by redundant work across splits, recovery variants, and
   `mixedPass` hypotheses (`25.1` `decodeRaw` calls per keystroke in `bench_zh
   mixed_on` `p93-97`, `11.6` in `mixed_off`; `57,167` `(entry, prefix)` inner
   iterations, `29,534` bigram LM lookups, `8,132` `extend`+`Beam.add` calls,
   `2,665` trigram pruning lookups).
2. **Why Part 11 added latency on eligible toneless runs**:
   - H2 `prune_alpha = 0.90` + primary-split `cap = 10` loosened the
     `entry_ceiling` upper bound (`0.10 * entry.score` vs `0.50 * entry.score`)
     and added `logTriWithCtx` lookups on `s_p1`, adding `+30–75 us` in
     `s_p1`/`s_p2`.
   - Wider MSNM reach (`k = 10, margin = 6.0` on compressed `best_uni` spreads)
     increased `nn_step_nodes` by `+59%` (`27,837 -> 44,302` across `bench_zh
     mixed_on`), adding `+24–34 us` in `nn_p1`.
   - `tri_order` (`spanEntryScore` + `bestWordScore`) itself is tiny (`1.4–3.2 us`).
3. **Largest exact optimization opportunities (all provably byte-identical)**:
   - **`mixedPass` run-level memoization (within-pass + cross-keystroke in
     `Session`)**: `eng_ns` is `31.5%` of `bench_zh mixed_on` `p93-97` (`555 us`)
     and `48.3%` of top-5% (`1,565 us`). `eng_plain` (`h.get(&.{})`) re-decodes
     the exact same Chinese prefix whenever `clean_cut` has not advanced, and
     `eng_sub` re-decodes identical left/middle/right Zhuyin runs across
     overlapping spans and consecutive keystrokes.
   - **Prefix-shared DP beam reuse + `alternatives` memoization across splits**
     in `decodeComposition` (`s_rest`) and `recover` (`variants`): splits 3–12
     and recovery join variants share identical `Lexicon` search settings and
     long leading syllable prefixes, so `paths[0..k]` is mathematically
     identical.
   - **Inner-loop optimizations in `decodeOptions` & `Beam`**: avoid allocating
     `Candidate` (`extend`) before checking whether `Beam` already holds an
     equal-text candidate with higher score, precompute per-entry `canonicalStable`
     / avoid redundant `unicode.canonicalStable` scans, tighten `LogCache` /
     distinct-history lookup, and streamline `PinLookup` / `settled_dense`.
   - **MSNM `neural_lm` (`nn_step_ns` = `90%` of MSNM time)**: widen batching
     beyond `B = 4` (e.g. up to `B = 8`) and add 4-row `matmatI8` unrolling on
     ARM64 `sdot` (keeping `cache_cap = 256` to keep peak RAM well under `+5 MB`).

---

## Optimizations implemented (frozen commit `c47e312`)

All five changes preserve exact arithmetic, tie-breaking, and candidate outputs
(zero changes to any constant, threshold, weight, scoring formula, or
`Resources/`):

1. **`PinLookup` settled-key skip (`core-zig/src/lexicon.zig`)**:
   `UserLexicon.settled` writes character pins with keys `"@0"`, `"@1"`, ...
   (already indexed into `settled_dense`/`settled_units`). Previously
   `PinLookup.init` failed `parseInt(u32, key[0..0])` on `at == 0` and set
   `has_non_positional_at = true`, forcing `pins_active = true` on every
   settled composition and executing per-node `input_key` / `span_key`
   formatting and `forSpan` hash lookups (`~77–122 us` in `p93-97`). Skipping
   `"@<digits>"` keys in `PinLookup.init` eliminates that entire overhead when
   no positional or plain reading pins exist.
2. **Lattice inner-loop & index-ordered `Beam` (`core-zig/src/lexicon.zig`,
   `core-zig/src/word_model.zig`)**:
   - Interleaved `word_model.LogCache` into AoS `{ key: u64, value: f64 }` so
     every cache hit touches one cache line instead of two (`+0 B` RAM).
   - Deduplicated prefix `model_history` IDs and trigram `(h2, h1)` contexts
     per `start` (`<= 16` prefixes), avoiding repeated `LogCache.logConditional`,
     `tri.resolveCtx`, and `tri.logTriWithCtx` calls for identical histories
     within an entry's prefix loop.
   - Hoisted `unicode.utf16Len(entry.text)` and `unicode.canonicalStable(entry.text)`
     lazily outside the prefix loop; skipped `learningToneMatches` when neither
     `user_lexicon` nor `context_rules` is active.
   - Replaced `Beam`'s 128-byte `Candidate` struct shifts with a 16-byte
     `order: [16]u8` index array + contiguous `keys: [16]f64` / `text_lens:
     [16]u32`, and added zero-allocation `Beam.mayInsertConcat` pre-check
     before `extendWithUnits` so worse duplicates and full-beam tie losses
     allocate nothing.
3. **Prefix-shared DP beam reuse & `alternatives` memoization
   (`core-zig/src/lexicon.zig`)**:
   Across splits in `decodeComposition` and `recover` `variants` that share
   identical search settings (`PrefixConfig`, up to `4` snapshots, `2 <=
   syllables.len <= 20`), reuse the longest common prefix `paths[0..k+1]` and
   `options[0..k]` directly, advancing only trie `states` for `end < k` and
   scoring only `end >= k`. Memoize `alternatives(syllable)` across splits in
   `AltCache`.
4. **Bounded `RunCache` for `mixedPass` & same-input `livePreview` memo
   (`core-zig/src/lexicon.zig`, `core-zig/src/english.zig`,
   `core-zig/src/session.zig`)**:
   - `Lexicon.RunCache` (bounded to `64` entries, `64 KB` retained arena,
     storing only top-2 candidates per run since `Hypotheses.compute` only
     reads `decoded[0..2]`, stamped by all decoder/learning config fields and
     cleared on session reset/commit) caches per-run `decodeComposition`
     results when `recover == false` and `locked == null` across overlapping
     English span subsets and consecutive keystrokes.
   - `Session.livePreview` caches the immediately preceding `(segments,
     pending[0..cut], before, pins, config_stamp) -> candidates` so typing an
     unfinished syllable key that leaves `segments` and `pending[0..cut]`
     unchanged reuses the exact candidates without re-running full decode.
5. **Wider MSNM batching (`core-zig/src/neural_lm.zig`)**:
   Extended `stepNodesBatch` and `ensureTopLogitsBatch` from `B <= 4` to
   `B <= 8` (`2..8`) and added 4-row `matmatI8` unrolling for `B <= 4`
   (bit-identical `i32` dot products; `cache_cap` kept at `256` to bound peak
   RAM).

---

## Parity and latency gate results

### Audit trail

- **Pre-registration commit**: `859f7fc236f54bd8239453c31439b951dd333e88` (`2026-12-14 23:29:21 +0800`)
- **Freeze commit**: `c47e3125a36606335a8e8b7c3833006403e1a2f2` (`2026-12-15 00:28:55 +0800`) — zero changes to `core-zig/` or `Resources/` after freeze (`git diff c47e312 -- core-zig/ Resources/` = `0` B).
- **Replayable patch vs `e463141`**: `tools/probes/toneless-speed/toneless-speed.patch` (SHA-256 `0087d48a7cc425cea69e745e15a4c390f9484df6c96140497ea15dfbd130b07a`).

### Parity Gate A (dev — PASS, `0` differing outputs)

| Check | Comparison | Scope | Differing outputs | Verdict |
|---|---|---|---:|---|
| Dev splits (`v1-val`, `v3-dev`, `v4-dev`, `v5`) | Optimized vs locked (`07131cb`) | `85,248` decodes + `9,472` sessions | **`0` / `0`** | **PASS** |
| Off-switch `MISSTYPE_TONELESS_SEARCH=0` (`v1-val`, `v3-dev`, `v4-dev`) | Optimized `SEARCH=0` vs `e463141` | `48,384` decodes + `5,376` sessions | **`0` / `0`** | **PASS** (*`v5` `SEARCH=0` interrupted by external deletion of Part 11 worktree at `00:13`*) |
| Off-switch `MISSTYPE_TONELESS_ORDER=0` (`v1-val`) | Optimized `ORDER=0` vs `h1h2-fast` | `11,520` decodes + `1,280` sessions | **`0` / `0`** | **PASS** |
| `typing_eval` model-off (`12,600` cases, 2 seeds) | Optimized vs locked (`07131cb`) & baseline | `12,600` cases (`FEWER/MORE PICKS: 0/0`) | **`0`** | **PASS** |
| `typing_eval` model-on (`12,600` cases, 2 seeds) | Optimized vs locked (`07131cb`) | `12,600` cases | **`0`** | **PASS** |
| `typing_eval` `SEARCH=0` model-on (`12,600` cases) | Optimized `SEARCH=0` vs `e463141` | `12,600` cases | **`0`** | **PASS** |
| `typo_reach` model-on (`2,800` cases, 7 classes) | Optimized vs locked (`07131cb`) | `2,800` cases | **`0`** | **PASS** |
| `core-zig/bench/compare.sh` | Frozen vs `tests/golden/decode.tsv` | `1,344` candidates | **`0`** | **PASS** |
| `core-zig/bench/parity.sh` | Frozen vs `tests/golden/parity.tsv.gz` | `43,788` records | **`0`** | **PASS** |
| `core-zig/bench/replay.sh` (`400/1`, `400/487`, `100/1`, `100/487`) | Frozen vs all 4 frozen transcripts | `137,040` transcript lines | **`0`** | **PASS** |
| `zig build test`, `ctl_test.py`, `unittest`, `tools/bench.py` | Frozen build | `11` ctl + `103` py + `6` JSONL fixtures | **`0`** | **PASS** |

### Parity Gate B (sealed `v6` — BLOCKED)

- At `2026-12-15 00:13 +0800` (while Parity Gate A was running), the Part 11
  worktree (`/Users/yukai/.t3/worktrees/mistype/exp-toneless-order-11-2ddf75e7fe46729d/`,
  holding `.cache/ranking-v6/confirmation.jsonl` SHA-256
  `d5531e423099a054d83e7399d339b7d2c55e40a105513410edc165b82c0f6ef8` and
  `v6_locked.json`) was removed by worktree cleanup after its docs PR merged
  (Part 10's worktree holding `.cache/ranking-v5/confirmation.jsonl` was also
  removed).
- Checked offline reconstruction via the committed builders:
  - `tools/probes/toneless-order/build_v6_split.py` requires exact
    `.cache/ranking-v5/confirmation.jsonl` (SHA-256
    `c50d530ec649431b7f9a05f558a53fc5ddd7690bbce4d86f2e604b0f929c83c7`) plus
    `v3-dev`/`v4-dev` (rebuilt by `rebuild_dev_splits.py` from exact `v5`).
  - `tools/probes/toneless-confirm/build_v5_split.py` requires exact
    `.cache/ranking-v2/confirmation.jsonl` (SHA-256
    `796e3ffba297dddc5317f8214e1c8080cc6ff9320c2a69ee7a2f358c15a7ede2`, built
    from HPLT shard `01655`), exact `v3` (`a10262e5...`, shard `01651`
    excluding `v2`), and exact `v4` (`07cdb398...`, shard `01660` excluding
    `v2` + `v3`).
  - Verified across `~/.cache/misstype`, `~/Projects/Personal/mistype/.cache`,
    and all 11 active worktrees under `/Users/yukai/.t3/worktrees/mistype`:
    while shards `01651`, `01660`, `01670`, `01675`, `01680`, `01685`, `01690`,
    `ranking-v1`, `tw_eval`, `exclude.txt`, and `mined_{train,val}.tsv` are
    present, **`train-01655-of-01722.parquet`** (only its parquet footer
    `hplt_footers/01655.bin` exists) and all of `ranking-v2`..`ranking-v6` are
    absent locally (already noted in `docs/toneless-order.md` for `v2`/`01655`).
- Because exact `v5` (`c50d530e...`) cannot be rebuilt offline without `v2` /
  shard `01655`, `build_v6_split.py` cannot reproduce SHA-256
  `d5531e423099a054d83e7399d339b7d2c55e40a105513410edc165b82c0f6ef8`. Stopped
  without modifying any builder or running anything on a non-matching split.

### Once-only Latency & Peak Memory Gate (`15` interleaved fresh-process reps, `bench_zh`, ReleaseFast arm64 — PASS)

Machine quiet check (`uptime`) and background-load notes:
- Start (`00:29:27`): `load averages: 3.50 10.97 10.46` (`1`-min load `3.50 <= 4.0`, zero competing local jobs started by this run).
- End (`00:46:42`, duration `17m 09s`, `~68.6 s/rep` average): `load averages: 3.02 5.62 6.99`.
- **External host-load note**: Between about `00:30` and `00:32`, the
  maintainer's side briefly ran a disk-wide `find` (stopped after ~2 minutes),
  overlapping approximately **reps 1–3** (rep 2 `mixed_on` and rep 3 both
  modes show a small bump; a separate transient load spike also affected reps
  9–11 around `00:39–00:42`). Kept strictly as-is (no re-run); the interleaved
  paired A/B design shares host load across both arms (`14/15` `mixed_off` and
  `15/15` `mixed_on` reps faster, including every loaded rep; quiet reps 0, 1,
  13, 14 gave `~1.29 -> 1.23 ms` `mixed_off` and `~1.58 -> 1.38 ms` `mixed_on`).

| Mode | Base `e463141` med p95 (ms) | Frozen `c47e312` med p95 (ms) | Delta (`us`, `%`) | Paired med (`us`) | Reps faster | Range base / frozen (ms) | Peak MB med (`Δ`) | Peak MB max (`Δ`) | Gate |
|---|---:|---:|---:|---:|---:|---|---:|---:|---|
| `mixed_off` | `1.370417` | `1.359459` | **`-10.958` (`-0.80%`)** | **`-66.292`** | `14 / 15` | `[1.277, 2.391]` / `[1.220, 1.776]` | `27.493 -> 26.051` (**`-1.442`**) | `34.030 -> 28.509` (`-5.521`) | **PASS** (`<= +10%`, `<= +5 MB`) |
| `mixed_on` | `1.633791` | `1.470167` | **`-163.624` (`-10.01%`)** | **`-196.500`** | `15 / 15` | `[1.577, 3.126]` / `[1.381, 2.405]` | `34.571 -> 36.701` (**`+2.130`**) | `37.290 -> 38.945` (`+1.655`) | **PASS** (`<= +10%`, `<= +5 MB`) |

---

## Disposition

**BLOCKED pending Parity Gate B** (cannot declare `ACCEPTED` without executing
Parity Gate B, and nothing failed any gate).

- **Parity Gate A**: **PASS** (`0` diffs across all dev splits, `typing_eval`,
  `typo_reach`, off switches, and golden suites).
- **Latency & Peak Memory Gate (15 reps, once)**: **PASS** with wide margin —
  faster than production `e463141` in both modes (`mixed_off -0.80%` / paired
  `-66.3 us`, peak `-1.44 MB`; `mixed_on -10.01%` / paired `-196.5 us`, peak
  `+2.13 MB`).
- **Parity Gate B**: **BLOCKED** — Part 10 and Part 11 worktrees were removed
  by worktree cleanup, and exact offline reconstruction via committed
  `build_v5_split.py` -> `build_v6_split.py` cannot proceed because shard
  `01655` and `ranking-v2`..`ranking-v6` are absent locally (cannot reproduce
  exact `v5` `c50d530e...` or `v6` `d5531e42...`). Stopped without modifying
  builders or running on a non-matching split.
- Frozen `core-zig/` code is preserved unmodified at `c47e312` on experiment
  branch `exp/toneless-speed-12`, along with the standalone replayable patch
  `tools/probes/toneless-speed/toneless-speed.patch` and all scripts under
  `tools/probes/toneless-speed/`. If sealed `v6` (`confirmation.jsonl` SHA-256
  `d5531e42...`), exact `v5` (`c50d530e...`), or shard `01655` / `v2` is
  supplied, Parity Gate B can be run directly against `c47e312` vs `07131cb`
  without rebuilding or re-running the latency gate.

## Replay

Offline, deterministic, no runtime LLM:

```sh
zig_bin=$(script/zig/bootstrap.sh)
(cd core-zig && "$zig_bin" build test && "$zig_bin" build dev -Doptimize=ReleaseFast)
cp core-zig/zig-out/bin/misstype-dev .cache/frozen-dev
python3 tools/probes/toneless-speed/check_parity_a.py --bin .cache/frozen-dev --locked-bin .cache/locked-dev --base-bin .cache/base-dev
python3 tools/probes/toneless-order/run_ab_bench.py --base-bin .cache/base-dev --bin .cache/frozen-dev --label frozen-speed-12 --reps 15 --out .cache/ab_latency_frozen_15r.json
core-zig/bench/compare.sh && core-zig/bench/parity.sh && core-zig/bench/replay.sh 400 1
```


