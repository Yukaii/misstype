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

*(Pending Step 2.)*
