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
