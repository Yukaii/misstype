# Confirmatory replication of locked `h1h2-fast` on sealed v5 · 2026-12-14

Part 10 is a single-hypothesis confirmatory replication of Part 9's locked
`h1h2-fast` configuration ([`docs/toneless-search.md`](toneless-search.md)) on
a larger sealed split (`v5`, `N = 2,048`). Production `core-zig/` and
`Resources/word_model.bin` start byte-identical to `main` (`e463141`, v0.7.2).

## Motivation and locked hypothesis

In Part 9, locked `h1h2-fast` (`tools/probes/toneless-search/toneless-search.patch`)
gained `+16` `bare/clean @1` on sealed `v4` (`N = 1,024`, `26W/10L`,
`p = 0.01133`), narrowly missing the `>= +21` (`>= +2.0%`) and `p < 0.01` bar,
while lifting `bare/clean @16` by `+32` (`38W/6L`, `p = 9.43e-7`), `bare/clean
@4` by `+34`, all bare slip rows, and leaving all 12 `toned/*` and `partial/*`
rows at `0W/0L`. At `N = 1,024`, `v4` was underpowered for a `~1.5%` `@1` effect.

**Single fixed hypothesis:** applying `tools/probes/toneless-search/toneless-search.patch`
byte-for-byte (SHA-256
`064947286b68b78c6f3345be792a4176085cf99d27a7ba457d6759ac336a2fd3`) with zero
code, constant, or threshold changes improves `bare/clean @1` by at least
`+1.5%` (`>= +31` rows of `2,048`, exact two-sided McNemar `p < 0.01`) without
violating any safety or latency guard.

## Sealed v5 confirmation split (`N = 2,048`)

Built by `tools/probes/toneless-confirm/build_v5_split.py` (seed `701219`) from
the union of two unused HPLT 2.0 `zho_Hant` shards (`01670` + `01675`, pinned
revision `d1324a5283f762ee62c2a5c81de08fc6450ea540`, registered in
`third_party/HPLT/sources.json` as `v5 evaluation only, never training`; shard
`01670` alone yielded `1,784` unseen-domain Tier-0 docs / `1,579` after
self-dedup, so `01675` was added before pre-registration and before computing
any v5 metric):

- Pure Tier-0 native Taiwan document filter (`classify_taiwan_doc == 0`):
  `38,775` Tier-0 docs across `01670` (`19,625`) + `01675` (`19,150`).
- Strict domain disjointness against all `2,880` unique domains across `v1`
  (`train`, `validation`, `test`), `v2`, `v3`, and `v4` (`35,307` docs skipped;
  `3,461` eligible after sentence filters), with per-domain cap
  `2048 // 12 = 170` counted across both shards (actual max `134`).
- Exact and six-character sliding-window rejection against `4,003,536` prior
  excluded windows covering `typing_corpus.tsv` (`556`), `cursor_replay.py`
  (`80`), Common Voice `validated_sentences.tsv` (`20,786`), `exclude.txt`
  (`3,494`), `tw_news`/`tw_chat`, `tools/eval/external_v1.json`, `400` common
  lexicon words, `276,979` distillation mined train/val strings, and all `v1`
  (`3,664`), `v2` (`1,024`), `v3` (`1,024`), and `v4` (`1,024`) references plus
  their unranked merger candidate inventories (`--inventory`, both rerankers
  bypassed, zero ranking metrics computed), plus self-deduplication across
  chosen `v5` documents.
- Identical 18 conditions (`toned`/`partial`/`bare` x `clean`/`neighbor`/
  `transpose`/`delete`/`insert`/`wrong`, `36,864` decodes) and mixed-enabled
  session simulation (`bare/clean` + `bare/neighbor`, `4,096` sessions) as
  Part 9's `v4` run, scaled to `N = 2,048`.

| Artifact | Details | SHA-256 |
|---|---|---|
| Source shard `01670` | `zho_Hant/train-01670-of-01722.parquet`, `347,284,180` B | `1918e27b62e2f9bc8595fedd4c0d62c4ec51c1ce096f064564406a3327f816aa` |
| Source shard `01675` | `zho_Hant/train-01675-of-01722.parquet`, `346,157,807` B | `841266e4f81900a297f4703adc78afb0ac0cc5eb6014d3f1d79e594adc110e24` |
| **Sealed v5 confirmation** | **`2,048` docs, `509` domains (cap `170`, actual max `134`), seed `701219`** | **`c50d530ec649431b7f9a05f558a53fc5ddd7690bbce4d86f2e604b0f929c83c7`** |
| Locked Part 9 patch | `tools/probes/toneless-search/toneless-search.patch` (byte-for-byte) | `064947286b68b78c6f3345be792a4176085cf99d27a7ba457d6759ac336a2fd3` |
| Shipped model (frozen) | `Resources/word_model.bin`, `56,345,056` B, weight `0.5` | `c7b67ed4ccd36f369f9cc0d8af764dfdfd9a98d294c6fff398e1d202a1d355c7` |

## Pre-registered pass thresholds (all must hold)

All thresholds are fixed prior to creating `.cache/ranking-v5/v5.started` and
prior to computing any metric on `v5`:

1. **Primary (`bare/clean @1`)**: net gain **`>= +31` rows (`>= 1.5%` of
   `2,048`)** AND exact two-sided McNemar **`p < 0.01`**.
2. **Toned and partial safety (12 rows)**: no net `@1` loss (`net >= 0` in
   every `toned/*` and `partial/*` row).
3. **v5 sessions (`4,096` mixed-enabled `bare/clean` + `bare/neighbor`)**:
   `unreachable` increase **`<= +0.5%` of sessions (`<= +10`)**; false English
   switches **not increased (`<= +0`)**.
4. **`typing_eval` (`--baseline tools/baseline/typing_eval.json`, ReleaseFast)**:
   no persona group with a significant `@1` regression (`p < 0.05`); `mixed`
   unchanged or better.
5. **Latency and peak memory** (interleaved fresh-process A/B, `>= 5` reps on
   `bench_zh`, ReleaseFast arm64, `run_ab_bench.py`): median `p95` **`<= +10%`**
   in both `mixed_off` and `mixed_on`; peak memory **`<= +5 MB`**.

## Stop rule

Failing **any** of thresholds 1–5 → **REJECT**. No second attempt on `v5`, no
retuning, no code changes.

- If **REJECTED**: revert `core-zig/` so it is byte-identical to `e463141` and
  keep the patch preserved under `tools/probes/`.
- If **ACCEPTED**: keep `toneless-search.patch` applied to `core-zig/` with
  `MISSTYPE_TONELESS_SEARCH=0` as the off switch, prove off-switch byte parity,
  and run `zig build test`, `compare.sh`, `parity.sh`, and `replay.sh`
  (regenerating and reviewing goldens only if default-on output changes them).
- In both cases update `docs/status.md` and `docs/lab-notebook.md`.

---

## Once-only sealed v5 confirmation and disposition

**Disposition: REJECT and revert production code (`core-zig/` and
`Resources/word_model.bin` byte-identical to `main` `e463141`).** The
replayable patch remains preserved at
`tools/probes/toneless-search/toneless-search.patch` alongside all Part 10
split-building and evaluation scripts under `tools/probes/toneless-confirm/`.

- Pre-registration commit: `517fac6616456973dcc19d39b9945a10a42a6bc8`
  (`2026-12-14 18:31:05 +0800`)
- Once-lock file `.cache/ranking-v5/v5.started` mtime:
  `2026-12-14 18:32:21 +0800`

### Pass threshold summary (`v5`, `N = 2,048`, locked `h1h2-fast`)

| # | Gate | Pre-registered threshold | Observed (`h1h2-fast`) | Result |
|---|---|---|---|---|
| 1 | **Primary: `bare/clean @1`** | **`>= +31` (`>= 1.5%` of `2,048`) AND `p < 0.01`** | **`1,375 -> 1,397` (`+22`, `+1.07%`, `51W/29L`, `p = 0.01832`)** | **FAIL** |
| 2 | All 12 `toned/*` and `partial/*` rows | `net >= 0` `@1` each | **`0W/0L`** (`p = 1`) across all 12 rows | PASS |
| 3 | v5 sessions (`4,096` mixed-enabled) | `unreachable <= +10` (`<= +0.5%`), false English switches `<= +0` | `unreachable 746 -> 737` (**`-9`**), switches `25 -> 25` (**`+0`**); picks `2,309 -> 2,189` (`-120`), fix `33,474 -> 32,354` (`-1,120`) | PASS |
| 4 | `typing_eval` (`--baseline tools/baseline/typing_eval.json`, ReleaseFast) | No persona group with significant `@1` regression (`p < 0.05`); `mixed` unchanged or better | Model-off `0W/0L` vs baseline; model-on paired `zh` `7,645 -> 7,684` (`51W/12L`, `p = 7.46e-7`, all 9 `zh` personas `wins >= losses`, `unr 566 -> 562`), `mixed` `0W/0L` (`fix 0.438 -> 0.436`); model-on vs baseline `zh 1352W/45L`, `mixed 270W/33L` | PASS |
| 5 | Interleaved A/B latency & peak memory (`5` reps, `bench_zh`, ReleaseFast arm64) | `p95 <= +10%` in both `mixed_off` and `mixed_on`; peak memory `<= +5 MB` | `mixed_off` p95 `1.287 -> 1.389 ms` (`+7.94%`), peak `-0.97 MB` med (`-2.18 MB` max); `mixed_on` p95 `1.571 -> 1.681 ms` (`+7.03%`), peak `+0.97 MB` med (`+0.21 MB` max) | PASS |

Under the pre-registered stop rule, failing Threshold 1 (`bare/clean @1`
`+22` vs `>= +31`, `p = 0.01832` vs `p < 0.01`) rejects shipping despite
passing all four secondary/guard thresholds (2–5) and lifting `bare/clean @4`
by `+54` (`+2.64%`) and `bare/clean @16` by `+73` (`+3.56%`, `82W/9L`,
`p = 7.089e-16`).

### Once-only sealed v5 confirmation detail (`2,048` docs, `509` domains, seed `701219`)

Strict `@1 / @4 / @16`; paired `W/L` and exact two-sided McNemar `p` on `@1`
and `@16`. Guarded by `.cache/ranking-v5/v5.started`.

| Mode | Edit | Base (`@1/@4/@16`) | `h1h2-fast` (`@1/@4/@16`) | Δ (`@1/@4/@16`) | W/L `@1` (`p`) | W/L `@16` (`p`) |
|---|---|---:|---:|---:|---:|---:|
| Toned | clean | 1706 / 1870 / 1933 | 1706 / 1870 / 1933 | +0 / +0 / +0 | 0/0 (1) | 0/0 (1) |
| Toned | neighbor | 1448 / 1698 / 1750 | 1448 / 1698 / 1750 | +0 / +0 / +0 | 0/0 (1) | 0/0 (1) |
| Toned | transpose | 1686 / 1858 / 1925 | 1686 / 1858 / 1925 | +0 / +0 / +0 | 0/0 (1) | 0/0 (1) |
| Toned | delete | 1155 / 1430 / 1530 | 1155 / 1430 / 1530 | +0 / +0 / +0 | 0/0 (1) | 0/0 (1) |
| Toned | insert | 1211 / 1682 / 1745 | 1211 / 1682 / 1745 | +0 / +0 / +0 | 0/0 (1) | 0/0 (1) |
| Toned | wrong | 1500 / 1774 / 1861 | 1500 / 1774 / 1861 | +0 / +0 / +0 | 0/0 (1) | 0/0 (1) |
| Partial | clean | 1459 / 1659 / 1778 | 1459 / 1659 / 1778 | +0 / +0 / +0 | 0/0 (1) | 0/0 (1) |
| Partial | neighbor | 567 / 1071 / 1137 | 567 / 1071 / 1137 | +0 / +0 / +0 | 0/0 (1) | 0/0 (1) |
| Partial | transpose | 473 / 908 / 975 | 473 / 908 / 975 | +0 / +0 / +0 | 0/0 (1) | 0/0 (1) |
| Partial | delete | 240 / 329 / 380 | 240 / 329 / 380 | +0 / +0 / +0 | 0/0 (1) | 0/0 (1) |
| Partial | insert | 269 / 1024 / 1112 | 269 / 1024 / 1112 | +0 / +0 / +0 | 0/0 (1) | 0/0 (1) |
| Partial | wrong | 1222 / 1483 / 1630 | 1222 / 1483 / 1630 | +0 / +0 / +0 | 0/0 (1) | 0/0 (1) |
| Bare | clean | 1375 / 1571 / 1695 | **1397 / 1625 / 1768** | **+22 / +54 / +73** | **51/29 (0.01832)** | **82/9 (7.089e-16)** |
| Bare | neighbor | 874 / 1138 / 1203 | **903 / 1149 / 1211** | **+29 / +11 / +8** | **48/19 (0.0005216)** | 18/10 (0.1849) |
| Bare | transpose | 993 / 1184 / 1254 | **1006 / 1201 / 1277** | **+13 / +17 / +23** | 42/29 (0.1539) | **38/15 (0.00219)** |
| Bare | delete | 158 / 209 / 236 | **168 / 215 / 245** | **+10 / +6 / +9** | **14/4 (0.03088)** | **13/4 (0.04904)** |
| Bare | insert | 882 / 1204 / 1259 | **956 / 1201 / 1262** | **+74 / -3 / +3** | **88/14 (2.775e-14)** | 17/14 (0.7201) |
| Bare | wrong | 1166 / 1427 / 1575 | 1166 / 1427 / 1575 | +0 / +0 / +0 | 0/0 (1) | 0/0 (1) |

v5 sessions (`4,096` mixed-enabled `bare/clean` + `bare/neighbor`): unreachable
`746 -> 737` (`-9`), picks `2,309 -> 2,189` (`-120`), fix keys
`33,474 -> 32,354` (`-1,120`), false English switches `25 -> 25` (`+0`).

### `typing_eval`, `typo_reach`, historical checks, and A/B cost

- **`typing_eval` (default / model-off vs `tools/baseline/typing_eval.json`,
  `12,600` cases, ReleaseFast)**: `0W/0L` across every persona and split
  (`ALL | dev` `3,165` `74.8%`, `holdout` `3,212` `71.7%`, `mixed-dev` `1,161`
  `56.6%`, `mixed-holdout` `909` `49.5%`, `0` fewer / `0` more picks).
- **`typing_eval` (model-on paired `h1h2-fast` vs `base`, `12,600` cases)**:
  `zh` `7,645 -> 7,684` (`+39`, `51W/12L`, `p = 7.46e-07`, `picks/100`
  `0.914 -> 0.859`, `fix` `0.250 -> 0.237`, `unreachable` `566 -> 562` [`6`
  gained / `2` lost], total reached picks `515 -> 484`, `49` fewer / `12` more
  on both-reached). Every `zh` persona has `wins >= losses`:
  `zh/clean-toneless` `14/4 (p = 0.03088)`, `zh/sloppy` `18/2 (p = 0.0004025)`,
  `zh/toneless` `17/5 (p = 0.0169)`, `zh/measured` `1/0 (p = 1)`,
  `zh/partial-tones` `1/1 (p = 1)`, all other `zh` personas `0/0 (p = 1)`.
  `mixed` (`3,888` cases, all 9 personas × 3 methods): `0W/0L` (`2,307 ->
  2,307`, `picks/100 1.043 -> 1.043`, `fix 0.438 -> 0.436`, `unreachable
  1,334 -> 1,334`). Model-on vs `tools/baseline/typing_eval.json`: `zh`
  `1352W/45L`, `mixed` `270W/33L`, every persona group strictly improved.
- **`typo_reach` (`2,800` cases, 7 classes)**: `0W/0L` across all 7 classes.
- **Historical checks (report-only)**: `toned` / `typo_sub1` / `typo_mixed1` /
  `typo_tone1` `0W/0L`, `partial_25` `3W/2L`, `toneless` `1,987 -> 1,996`
  (`34W/25L @1`, `38W/10L @16`, `p = 6.17e-5`), `bare_typo_sub1` `803 -> 834`
  (`39W/8L`, `p = 5.54e-6`), `bare_typo_mixed1` `773 -> 784` (`18W/7L`,
  `p = 0.04329`).

#### Interleaved fresh-process A/B (`5` reps, `42,620`-label `bench_zh`, ReleaseFast arm64)

| Mode | Median p95 (ms) | Delta (`us`, `%`) | Paired med (`us`) | Range (ms) | Median peak (MB) | Max peak (MB) |
|---|---:|---:|---:|---|---:|---:|
| `mixed_off` | `1.287042 -> 1.389250` | `+102.208` (`+7.94%`) | `+102.208` | base `[1.276, 1.395]`, cand `[1.341, 1.577]` | `27.083 -> 26.117` (`-0.967`) | `28.918 -> 26.739` (`-2.179`) |
| `mixed_on` | `1.571000 -> 1.681375` | `+110.375` (`+7.03%`) | `+113.708` | base `[1.568, 1.896]`, cand `[1.677, 2.170]` | `34.161 -> 35.128` (`+0.967`) | `36.455 -> 36.668` (`+0.213`) |

### Takeaway

Doubling the sealed split size to `N = 2,048` across two fresh shards
(`01670` + `01675`) settles the power question from Part 9:
- **H2 LM-scored beam pruning is a consistent `@16` / `@4` recall lever**:
  `bare/clean @16` rose `+73` (`+3.56%`, `82W/9L`, `p = 7.09e-16`) and
  `bare/clean @4` rose `+54` (`+2.64%`), closely replicating `v4` (`+3.13%`
  `@16`, `+3.32%` `@4`) and dev (`+3.24%` `@16`, `+2.98%` `@4`), while keeping
  all 12 `toned/*` and `partial/*` rows at `0W/0L` and improving v5 sessions
  (`-9` unreachable, `-120` picks, `-1,120` fix keys, `+0` switches).
- **Conversion from `@16` to `@1` remains the bottleneck**: on `v5`, `+73 @16`
  and `+54 @4` converted into only `+22 @1` (`+1.07%`, `51W/29L`,
  `p = 0.01832`), falling short of `+1.5%` (`>= +31`, `p < 0.01`) because
  re-weighting frozen MSNM v1 over the wider window (`w_nn = 0.55`,
  `w_neos = 0.20`, `k = 10`) introduces `29` `@1` regressions. Converting this
  `~3.5%` `@16` rescue into a shippable `@1` gain will require retraining or
  distilling MSNM v1 directly on the H2-pruned candidate lists.

## Replay

Offline, deterministic, no runtime LLM.

```sh
zig_bin=$(script/zig/bootstrap.sh)
(cd core-zig && "$zig_bin" build dev -Doptimize=ReleaseFast)
cp core-zig/zig-out/bin/misstype-dev .cache/base-dev
patch -d core-zig -p1 < tools/probes/toneless-search/toneless-search.patch
(cd core-zig && "$zig_bin" build dev -Doptimize=ReleaseFast)
cp core-zig/zig-out/bin/misstype-dev .cache/ts-dev
p=tools/probes/toneless-confirm
python3 $p/eval_confirm.py v5 --bin .cache/ts-dev --base-bin .cache/base-dev --base-cache .cache/ranking-v5/v5_base.json --save .cache/ranking-v5/v5_h1h2_fast.json --once-lock .cache/ranking-v5/v5.started --label v5-h1h2-fast
python3 $p/run_regressions.py --label h1h2-fast
python3 $p/run_ab_bench.py --label h1h2-fast --reps 5 --out .cache/ab_latency_v5.json
```

