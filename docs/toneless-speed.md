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
     beyond `B = 4` (e.g. up to `B = 8` or `2x4`), optimize `matmatI8` /
     `matvecI8` (4-row unrolling on ARM64 `sdot`), and enlarge the persistent
     prefix-trie cache (`cache_cap = 256 -> 512`, `edge_slots = 1024 -> 2048`,
     costing only `~1.3 MB` RAM, well inside `+5 MB`) to cut cache-clear
     thrashing (`nn_clears`: `179` on `bench_zh`, `356` on `v1-val`).

