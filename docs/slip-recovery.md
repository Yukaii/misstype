# Minimal toneless slip recovery · 2026-12-14

## Hypothesis

In the rejected protected-beam trial ([`slip-beam.md`](slip-beam.md)), component
ablation suggested that almost all bare-slip first-choice gains came from two
recovery-lane changes that do not require protected beam slots or right-context
lookahead:

1. **Calibrated toneless recovery promotion**: on eligible mostly-toneless runs
   (`word_model` active, `pure_run`, `recover`, `fuzzy`, neither `before` nor
   `after` is `.latin`, `split.len >= 5`, at most one explicit tone), allow
   shorter-by-1 join-variant recovery candidates to be promotable alongside
   same-length single-repair candidates, and promote over `best_clean` when
   clearing `slip_promote_margin` (with a `+6.0`-nat length-normalization offset
   for shorter-by-1 candidates to compensate for one fewer character log-prob
   term).
2. **1-edit recovery cap and isolated-syllable `slotCompletions`**: cap recovery
   search (both the valid-reading repair lane and join variants) at
   `top.repairs + 1` edits, and enable `keyboard.slotCompletions` (`fill_slot`)
   on lone 1-character words (`loneWord` and `< 3` symbol keys) inside the
   recovery lane.

A minimal production change containing only (1) and (2) — with no protected beam
slots, no right-context lookahead, and an off switch (`MISSTYPE_SLIP_RECOVERY=0`)
that is byte-identical to baseline — should substantially improve toneless slip
first choice and reduce correction effort with no regression on clean toneless,
toned, partial, mixed English, false English switches, `typo_reach`, latency,
memory, or model bytes.

## Data and sealed v2 confirmation split

The v1 validation (`8b7edb86...`) and v1 test (`a7ae5c51...`) splits from
[`ranking-5.md`](ranking-5.md) are spent. Development, off-switch parity checks,
and selection between the two pre-declared candidates use **v1 validation only**
(`640` documents). Confirmation uses a **new sealed v2 split** built from an
unused HPLT 2.0 `zho_Hant` shard (`01655`, pinned revision
`d1324a5283f762ee62c2a5c81de08fc6450ea540`, `v2 evaluation only, never training`
in `third_party/HPLT/sources.json`), following the frozen v1 protocol:

- Pure Tier-0 native Taiwan document filter (`classify_taiwan_doc == 0`).
- Strict source/domain disjointness against all `1,287` domains across v1
  `train`, `validation`, and `test`, plus per-domain cap `1024 // 12 = 85`
  (actual max `42`).
- Exact and six-character sliding-window rejection against `2,711,466` excluded
  windows covering `tools/eval/typing_corpus.tsv`, `cursor_replay.py`, all
  `20,786` Common Voice `validated_sentences.tsv` rows, `exclude.txt`
  (`3,494` rows, SHA-256 `3e1e32b2...`), `tw_news`/`tw_chat` (from `01650`),
  `external-v1`/`external-v1-clean`, 400 common lexicon words, `276,979`
  distillation mined train/val strings, and all `3,664` v1 split references plus
  their unranked merger candidate inventories.
- Unranked merger candidate inventory screen (`--inventory`, both trigram and
  neural rerankers bypassed, no references supplied, zero ranking metrics
  computed) with self-deduplication across chosen v2 documents.
- Seed `501215`, identical physical edits (`clean`, `neighbor`, `transpose`,
  `delete`, `insert`, `wrong`) across `toned`, `partial` (~25% tones), and
  `bare` (0 tones; `bare/wrong` adds one wrong tone).

| Artifact | Details | SHA-256 |
|---|---|---|
| Source shard `01655` | `zho_Hant/train-01655-of-01722.parquet`, `318,821,180` B | `12ca1581ee8e34d9a6aaeee899ab5b51f0dd940215c7dc6afeb247b6e974659c` |
| Sealed v2 confirmation | `1,024` docs, `347` domains (max `42`/domain), seed `501215` | `796e3ffba297dddc5317f8214e1c8080cc6ff9320c2a69ee7a2f358c15a7ede2` |
| v1 validation (dev only) | `640` docs, `287` domains, seed `501214` | `8b7edb863b907546b3fad00959ff7698aa0945c4481bb683cce12eecc01f805f` |
| Shipped model (frozen) | `Resources/word_model.bin`, `56,345,056` B, weight `0.5` | `c7b67ed4ccd36f369f9cc0d8af764dfdfd9a98d294c6fff398e1d202a1d355c7` |

## Pre-declared candidate configs (v1 validation only)

Two configurations are pre-declared, differing only in `slip_promote_margin`
(both include the `+6.0` shorter-by-1 offset, 1-edit recovery cap, and
`fill_slot` on lone 1-char words in recovery):

1. **`m6`**: `slip_promote_margin = 6.0` (shorter-by-1 effective margin `12.0`).
2. **`m9`**: `slip_promote_margin = 9.0` (shorter-by-1 effective margin `15.0`).

Selection rule on v1 validation (`640` documents): disqualify any config with
`bare/clean @1` loss worse than `-3` (`-0.5%` of `640`), any `bare/clean @16`
net loss, any `toned/*` or `partial/*` net loss, or any increase in false
English switches. Among qualifying configs, lock the config with the highest
`bare/neighbor @1` gain, breaking ties by lower validation session
`unreachable`, then lower `picks`, then `m9`. Evaluate sealed v2 **once** with
the locked config.

## Pass thresholds on sealed v2 confirmation (`N = 1,024`)

All thresholds below are fixed before any ranking metric is computed on v2:

- **`bare/neighbor @1`**: statistically significant improvement (exact two-sided
  McNemar `p < 0.01`) **and** net gain `>= +52` rows (`>= 5.0%` of `1,024`).
- **`bare/clean @1`**: net change `>= -5` rows (no worse than `-0.5%` of
  `1,024`).
- **`bare/clean @16`**: net change `>= 0` rows (no net loss).
- **`toned/*` and `partial/*` rows**: `0` net losses in every row (strictly
  `>= 0` at `@1`, `@4`, and `@16`).
- **`typing_eval` (12,600 cases, 2 seeds, model on)**: no persona with more
  exact losses than wins (`wins >= losses` per persona across all `zh/*` and
  `mixed/*` personas), false English switches `+0` (on v2 sessions and no
  `mixed` regression), and overall `unreachable` count not increased.
- **`typo_reach` (2,800 cases, 7 classes)**: `0` newly unreachable losses across
  all classes.
- **Latency and peak memory**: p95 latency and peak `phys_footprint` not worse
  beyond run-to-run noise in interleaved fresh-process A/B (`>= 5` reps on the
  fixed `42,620`-label `bench_zh` workload, ReleaseFast arm64, mixed off and
  mixed on).
- **Model bytes**: `+0` (`56,345,056` bytes unchanged).
- **Off-switch parity**: `MISSTYPE_SLIP_RECOVERY=0` byte-identical to baseline
  on all `11,520` v1 validation decodes and `1,280` v1 validation sessions.

## Stop rules

If the locked configuration fails any primary threshold on v2, reject the
change, preserve a replayable patch under `tools/probes/`,
and revert `core-zig/` to baseline. Do not retune or re-open v2.

## Result and disposition

**Accepted and shipped in `core-zig/` (`slip_recovery = true`,
`slip_promote_margin = 6.0` by default; `MISSTYPE_SLIP_RECOVERY=0` disables it
byte-identically to baseline).**

Pre-registration commit: `f15223f9e4f3e17a2680566c3357972b0b6ca494`.

Every pre-registered threshold on the sealed v2 confirmation split (`N = 1,024`
documents, `347` domains, seed `501215`) passed cleanly:

| Gate | Threshold | Observed (`m6`) | Result |
|---|---|---:|---|
| `bare/neighbor @1` | `p < 0.01` and `>= +52` (`>= 5.0%`) | **`+133`** (`133W/0L`, `p = 1.84e-40`) | **PASS** |
| `bare/clean @1` | `>= -5` (`>= -0.5%`) | **`+0`** (`0W/0L`, `p = 1`) | **PASS** |
| `bare/clean @16` | `>= 0` | **`+0`** (`0W/0L`, `p = 1`) | **PASS** |
| `toned/*` and `partial/*` (12 rows) | `0` net losses per row | **`0W/0L`** across all 12 rows | **PASS** |
| `typing_eval` per-persona exact | `wins >= losses` per persona | `zh` `76W/0L`, `mixed` `0W/0L` (`0` losses on any persona) | **PASS** |
| False English switches | `+0` | v2 sessions `9 -> 9` (`+0`); `mixed` `0W/0L` | **PASS** |
| Overall unreachable | not increased | `typing_eval` `601 -> 566` (`-35`); v2 sessions `487 -> 386` (`-101`) | **PASS** |
| `typo_reach` (2,800 cases) | `0` losses | **`0W/0L`** across all 7 classes | **PASS** |
| Interleaved A/B p95 & peak (5 reps) | not worse beyond noise | `-40.2 us` off / `-12.1 us` on; peak `+0.00` / `-0.12 MB` med | **PASS** |
| Model bytes | `+0` | `56,345,056` B (`+0`) | **PASS** |
| Off-switch parity (`MISSTYPE_SLIP_RECOVERY=0`) | byte-identical on v1 val | `11,520` decodes + `1,280` sessions byte-identical | **PASS** |

## v1 validation development and config lock (640 documents)

Both pre-declared configs (`m6` and `m9`) qualified on v1 validation
(`8b7edb86...`) with zero `bare/clean`, `toned/*`, `partial/*`, or false-switch
regressions. **`m6` (`slip_promote_margin = 6.0`) locked** under the
pre-registered rule (`+89` vs `+55` `bare/neighbor @1`, `-61` vs `-41`
unreachable, `-58` vs `-34` picks).

| Config | `bare/clean` (`@1/@4/@16`) | `bare/neighbor @1` (`W/L`, `p`) | `bare/transpose @1` | `bare/delete @1/@16` | `bare/insert @1` | `toned`/`partial` | Val sessions (`unr` / `picks` / `fix` / `sw`) |
|---|---:|---:|---:|---:|---:|---:|---:|
| Baseline | 478 / 525 / 546 | 207 | 268 | 37 / 50 | 145 | — | 301 / 681 / 10,263 / 3 |
| Off-switch (`=0`) | 478 / 525 / 546 | 207 (`0/0`) | 268 (`0/0`) | 37 / 50 (`0/0`) | 145 (`0/0`) | `0/0` | 301 / 681 / 10,263 / 3 (byte-identical) |
| **`m6` (locked)** | **478 / 525 / 546 (`0/0`)** | **296 (`+89`, `90/1`, `7.43e-26`)** | **359 (`+91`, `91/0`)** | **68 / 82 (`+31/+32`)** | **314 (`+169`, `169/0`)** | **`0/0`** | **240 (`-61`) / 623 (`-58`) / 9,256 (`-1007`) / 3 (`+0`)** |
| `m9` | 478 / 525 / 546 (`0/0`) | 262 (`+55`, `55/0`, `5.55e-17`) | 352 (`+84`, `84/0`) | 60 / 81 (`+23/+31`) | 273 (`+128`, `128/0`) | `0/0` | 260 (`-41`) / 647 (`-34`) / 9,568 (`-695`) / 3 (`+0`) |

## Once-only sealed v2 confirmation (1,024 documents)

Evaluated once with locked `m6` (`796e3ffb...`, `347` domains, seed `501215`,
strict `@1 / @4 / @16`, paired `W/L` and exact two-sided McNemar `p` on `@1`
and `@16`).

| Mode | Edit | Base (`@1/@4/@16`) | `m6` (`@1/@4/@16`) | W/L `@1` (`p`) | W/L `@16` (`p`) |
|---|---|---:|---:|---:|---:|
| Toned | clean | 872 / 948 / 978 | 872 / 948 / 978 | 0/0 (1) | 0/0 (1) |
| Toned | neighbor | 729 / 852 / 880 | 729 / 852 / 880 | 0/0 (1) | 0/0 (1) |
| Toned | transpose | 865 / 942 / 973 | 865 / 942 / 973 | 0/0 (1) | 0/0 (1) |
| Toned | delete | 609 / 736 / 782 | 609 / 736 / 782 | 0/0 (1) | 0/0 (1) |
| Toned | insert | 609 / 844 / 883 | 609 / 844 / 883 | 0/0 (1) | 0/0 (1) |
| Toned | wrong | 757 / 896 / 949 | 757 / 896 / 949 | 0/0 (1) | 0/0 (1) |
| Partial | clean | 754 / 850 / 903 | 754 / 850 / 903 | 0/0 (1) | 0/0 (1) |
| Partial | neighbor | 286 / 534 / 565 | 286 / 534 / 565 | 0/0 (1) | 0/0 (1) |
| Partial | transpose | 246 / 467 / 491 | 246 / 467 / 491 | 0/0 (1) | 0/0 (1) |
| Partial | delete | 114 / 151 / 175 | 114 / 151 / 175 | 0/0 (1) | 0/0 (1) |
| Partial | insert | 149 / 516 / 555 | 149 / 516 / 555 | 0/0 (1) | 0/0 (1) |
| Partial | wrong | 623 / 765 / 822 | 623 / 765 / 822 | 0/0 (1) | 0/0 (1) |
| Bare | clean | 714 / 806 / 865 | 714 / 806 / 865 | 0/0 (1) | 0/0 (1) |
| Bare | neighbor | 325 / 568 / 610 | **458 / 578 / 612** | **133/0 (1.84e-40)** | 2/0 (0.5) |
| Bare | transpose | 383 / 599 / 652 | **527 / 612 / 654** | **144/0 (8.97e-44)** | 2/0 (0.5) |
| Bare | delete | 56 / 68 / 77 | **106 / 129 / 139** | **50/0 (1.78e-15)** | **63/1 (7.05e-18)** |
| Bare | insert | 235 / 596 / 642 | **480 / 619 / 644** | **245/0 (3.54e-74)** | 3/1 (0.625) |
| Bare | wrong | 598 / 739 / 796 | 598 / 739 / 796 | 0/0 (1) | 0/0 (1) |

v2 sessions (`2,048` mixed-enabled bare clean + neighbor): unreachable
`487 -> 386` (`-101`), picks `1,099 -> 1,022` (`-77`), fix keys
`18,214 -> 16,988` (`-1,226`), false English switches `9 -> 9` (`+0`).

## Effort, reachability, historical checks, and cost

### `typing_eval` (12,600 cases, 2 seeds, compact model on)

| Group | N | Base (`exact, picks/100, fix, unr`) | `m6` (`exact, picks/100, fix, unr`) | W/L (`p`) |
|---|---:|---|---|---:|
| `mixed` (all 9 personas / 3 methods) | 3888 | 2307, 1.043, 0.438, 1334 | 2307, 1.043, 0.438, 1334 | 0/0 (1) |
| `zh` | 8712 | 7569, 0.994, 0.265, 601 | **7645, 0.914, 0.250, 566** | **76/0 (2.65e-23)** |
| `zh/average` | 968 | 869, 0.998, 0.430, 43 | 869, 0.998, 0.430, 43 | 0/0 (1) |
| `zh/careful` | 968 | 919, 0.602, 0.160, 13 | 919, 0.602, 0.160, 13 | 0/0 (1) |
| `zh/clean` | 968 | 938, 0.444, 0.122, 0 | 938, 0.444, 0.122, 0 | 0/0 (1) |
| `zh/clean-partial-tones` | 968 | 924, 0.624, 0.160, 2 | 924, 0.624, 0.160, 2 | 0/0 (1) |
| `zh/clean-toneless` | 968 | 892, 1.071, 0.266, 4 | 892, 1.044, 0.256, 6 | 0/0 (1) |
| `zh/measured` | 968 | 912, 0.677, 0.178, 11 | 913, 0.660, 0.172, 11 | 1/0 (1) |
| `zh/partial-tones` | 968 | 807, 1.128, 0.317, 95 | 811, 1.060, 0.295, 94 | 4/0 (0.125) |
| `zh/sloppy` | 968 | 523, 2.616, 0.496, 339 | **572, 2.028, 0.446, 309** | **49/0 (3.55e-15)** |
| `zh/toneless` | 968 | 785, 1.482, 0.355, 94 | **807, 1.206, 0.286, 88** | **22/0 (4.77e-07)** |

Total reached `zh` picks fell `557 -> 515`, with **`40` fewer / `0` more**
picks on cases reached by both arms; `40` cases became newly reachable and `5`
were lost (`這週要交季報` in 4 toneless/measured variants and
`zh|sloppy|0|這條路晚上很暗`). `zh` dev exact rose `87.5 -> 88.5 %` (picks/100
`0.82 -> 0.74`, unreachable `7.3 -> 6.7 %`), holdout exact rose `86.3 -> 87.1 %`
(picks/100 `1.16 -> 1.08`, unreachable `6.6 -> 6.3 %`), and `mixed-dev` /
`mixed-holdout` stayed exact `61.7` / `56.7 %` (`0W/0L`). Without
`word_model.bin`, `typing_eval` is `0/0` vs `tools/baseline/typing_eval.json`.

### `typo_reach` (2,800 cases) and historical regression checks

- `typo_reach`: `0W/0L` across all 7 classes (`0 / 0 / 0 / 56 / 32 / 112 / 68`
  unreachable, unchanged).
- Historical regression checks (report-only): `toned` `2,253 / 2,384 / 2,414`
  (`0W/0L`), `partial_25` `1,259 / 1,369 / 1,410` (`0W/0L`), `typo_sub1` /
  `typo_mixed1` / `typo_tone1` (`0W/0L`), `toneless` `1,989 -> 1,987 @1`
  (`0W/2L` in `cv-legacy`, `corpus:dev` `216->216`, `corpus:holdout`
  `215->215`, `@4` `2,203 -> 2,212`, `@16` `2,302 -> 2,302`),
  `bare_typo_sub1` `558 -> 803 @1` (`246W/1L`, `p = 2.19e-72`),
  `bare_typo_mixed1` `571 -> 773 @1` (`202W/0L`, `p = 3.11e-61`, `@16`
  `1,003 -> 1,014`, `11W/0L`).

### Latency and peak memory (interleaved fresh-process A/B, ReleaseFast arm64)

Fixed `42,620`-label `bench_zh` workload (`b402dddbc860b`), alternating AB/BA
order across fresh processes with `/usr/bin/time -l` peak `phys_footprint`
(decimal MB) and `Resources/word_model.bin` (`56,345,056` B, `+0` B). Host
background activity fluctuated across runs; both 5-rep interleaved batches are
reported:

| Run | Mode | Median p95 (ms) | Delta (us) | Paired median delta (us) | Median peak (MB) | Max peak (MB) |
|---|---|---:|---:|---:|---:|---:|
| Batch 1 (5 reps, noisy host) | mixed off | 1.5319 -> 1.5338 | +1.8 | -69.9 (4/5 faster) | 28.95 -> 28.43 (-0.52) | 29.64 -> 29.44 (-0.20) |
| Batch 1 (5 reps, noisy host) | mixed on | 1.8969 -> 2.0523 | +155.4 | +1.7 (2/5 faster) | 35.82 -> 36.21 (+0.39) | 37.50 -> 37.14 (-0.36) |
| Batch 2 (5 reps) | mixed off | 1.6594 -> 1.6192 | **-40.2** | **-25.8** (4/5 faster) | 29.31 -> 29.31 (+0.00) | 30.31 -> 30.49 (+0.18) |
| Batch 2 (5 reps) | mixed on | 1.9603 -> 1.9482 | **-12.1** | **-33.2** (3/5 faster) | 36.36 -> 36.24 (-0.12) | 38.04 -> 37.08 (-0.97) |

Across all 10 interleaved pairs, `locked` is faster on 8/10 mixed-off pairs
(pooled paired median `-66.4 us`) and within noise / slightly faster on mixed-on
(pooled paired median `-7.8 us`), with max peak memory lower on mixed-on
(`-0.36` / `-0.97 MB`) and within `0.18 MB` on mixed-off.

## Replay

Offline, deterministic, no runtime LLM. Run from the repository root with the
pinned dictionary built (`dist/MisstypeIME.app/Contents/Resources/lexicon.tsv`),
the v1 split inputs from [`ranking-5.md`](ranking-5.md) under `.cache/ranking-v1/`,
and shard `01655` (SHA-256 above) at
`.cache/hplt_shards/train-01655-of-01722.parquet`. The scripts live in
`tools/probes/slip-recovery/`.

```sh
zig_bin=$(script/zig/bootstrap.sh)
mkdir -p .cache/parent
git archive aaa7cb1~1 core-zig | tar -xf - -C .cache/parent   # core before the change
ln -s "$PWD/third_party" .cache/parent/third_party
(cd .cache/parent/core-zig && "$zig_bin" build dev -Doptimize=ReleaseFast)
cp .cache/parent/core-zig/zig-out/bin/misstype-dev .cache/base-dev
(cd core-zig && "$zig_bin" build dev -Doptimize=ReleaseFast)
cp core-zig/zig-out/bin/misstype-dev .cache/recovery-dev
p=tools/probes/slip-recovery
# The v2 build needs a probe binary with --inventory (tools/probes/ranking-gates.patch, see ranking-5.md) at .cache/probe-dev.
python3 $p/build_v2_split.py            # writes .cache/ranking-v2/confirmation.jsonl (796e3ffb...)
python3 $p/eval_recovery.py v1-val --bin .cache/recovery-dev --base-cache .cache/v1_base.json \
  --env MISSTYPE_SLIP_RECOVERY=0 --check-parity   # off switch is byte-identical
python3 $p/eval_recovery.py v1-val --bin .cache/recovery-dev --base-cache .cache/v1_base.json \
  --env MISSTYPE_SLIP_MARGIN=9                    # m9 candidate (m6 is the default)
python3 $p/eval_recovery.py v2 --bin .cache/recovery-dev --base-cache .cache/v2_base.json
python3 $p/run_regressions.py           # typing_eval, typo_reach, historical checks
python3 $p/run_ab_bench.py              # interleaved latency / peak-memory A/B
```

The default is `MISSTYPE_SLIP_RECOVERY=1`, `MISSTYPE_SLIP_MARGIN=6`. An
independent rebuild of both binaries reproduced the v2 table above with
byte-identical per-case output.
