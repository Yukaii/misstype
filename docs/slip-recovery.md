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
change, preserve the replayable patch under `tools/probes/slip-recovery.patch`,
and revert `core-zig/` to baseline. Do not retune or re-open v2.
