# Protected beam trial · 2026-12-14

Hypothesis. The next word can identify a prematurely discarded reading
in a mostly untoned run. Protecting one or two such prefixes in the
existing width of 16 should recover at least seven clean references at
strict @16, two clean first choices and thirteen neighbor first choices
on the 640-document frozen validation split. A single slip means a bare
neighbor for the primary threshold. Report all five edits separately.

Use the shipped model as a lookahead scorer without fitting anything.
Compare one and two slots, weak and strong right context and conservative
versus lower promotion thresholds. Rank validation trials by number of
primary thresholds met, then total net hits across the three endpoints,
then fewer slots. Lock one trial even if unsuccessful, measure it once
on the requested v1 test for diagnosis and stop development on failure.
The v1 documents have been reported before. They cannot supply a new
blind estimate. Historical suites check regressions only.

Require unchanged mixed and Latin handling, no additional false switches
or newly unreachable typo, no regression on toned, partial, wrong-key
or typing effort, no higher peak or p95 and no additional model bytes.
Measure both arms offline with identical resources and interleaved
fresh processes. Retain a replayable patch only if rejected.

## Result and disposition

**Reject and leave production code unchanged.** Retain the replayable
patch at `tools/probes/slip-beam.patch`.

The locked configuration (`slip_slots=2`, `slip_weight=0.5`,
`slip_margin=6.0`) recovered substantial bare-slip first choices and cut
validation/test session effort and p95 latency, with zero toned, partial,
mixed-English, false-switch, or `typo_reach` regressions. It still missed
two of the three pre-registered validation thresholds (`+6` vs `>= +7`
clean `@16`; `+0` vs `>= +2` clean `@1`; `+89` vs `>= +13` bare neighbor
`@1`). An upper-bound oracle check on validation showed that even
doubling the entire beam width to 32 recovers only `+8` clean `@16` and
`+1` clean `@1` (`+12` / `+4` at width 64), so protected slots inside
width 16 cannot clear the clean `@1` bar. A component ablation also
showed that the bare-slip `@1` gains came primarily from recovery
promotion (`slip_margin` plus length-normalized shorter-by-1 promotion)
and `slotCompletions` on isolated syllables (`+31`/`+33` bare delete),
while protected beam slots themselves contributed `+6` clean `@16` and
`+0` clean `@1`.

## Prototype review and refinements

Starting from the uncompiled prototype (`ca4c0dc`), five changes were
made before running the validation grid (saved in
`tools/probes/slip-beam.patch`):

1. **Field ordering & exact `Beam` projection caching.** Moved `Beam`
   fields ahead of declarations so Zig compiles, cached per-slot
   projected scores (`proj[beam_width]`) lazily on full beams, and
   replaced the loose heuristic `cutoff(score + 3)` with the exact
   lower bound `min_proj` (valid because `log P(right | h) <= 0`).
2. **2-syllable clean lookahead & OOV filtering (`rightWords`).**
   Skipped `unk_id` and allowed clean 2-syllable dictionary words at
   `(i, i+1)` when their lexical score beats two singles
   (`best1[i] + best1[i+1] - word_penalty`), lifting validation
   `bare/clean @16` from `+4` to `+6`.
3. **Length-normalized shorter-by-1 promotion.** Unnormalized
   shorter-by-1 promotion at `margin=3` caused 26/30 `bare/clean @1`
   losses on validation because one fewer character saves ~6 nats of
   LM log-prob. Adding a `+6.0` offset for `active and c.utf16_len <
   best_clean_len` eliminated clean false promotions (`0/0` at `m=6`).
4. **Scoped protected beam & 1-edit recovery cap.** Restricted
   protected slots to the primary split (`budget == 12`) plus the
   recovery lane, capped recovery paths at `top.repairs + 1` (including
   join variants), and disabled protected slots on join variants. This
   turned a `+68 / +182 us` p95 regression into a `-15 / -21 us`
   speedup while keeping all `+6` clean `@16` and `+89` neighbor `@1`
   gains.
5. **Off-switch parity.** Verified `MISSTYPE_SLIP_SLOTS=0` (keeping
   deferred raw fallbacks) matches baseline byte-for-byte on all 11,520
   validation decodes and 1,280 validation sessions.

## Validation grid and lock (640 documents)

All trials ran offline against the compact 56,345,056-byte
`Resources/word_model.bin` (`MISSTYPE_WORD_LM_WEIGHT=0.5`) on the frozen
v1 validation split (`8b7edb86...`), with an added seeded physical
neighbor-insertion condition drawn after the original five edits so all
original conditions remain identical to `docs/ranking-5.md`.

| Config (`slots`, `weight`, `margin`) | Primary met | Clean `@16` (`>=+7`) | Clean `@1` (`>=+2`) | Neighbor `@1` (`>=+13`) | Net | Unreach Δ | Picks Δ | Fix keys Δ | Switch Δ |
|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|
| **`s2_w0.5_m6` (locked)** | **1 / 3** | **+6** | **+0** | **+89** | **+95** | **-61** | **-59** | **-1015** | **+0** |
| `s1_w0.5_m6` | 1 / 3 | +3 | +0 | +89 | +92 | -61 | -60 | -1026 | +0 |
| `s2_w1.0_m6` | 1 / 3 | +5 | -1 | +88 | +92 | -61 | -58 | -1004 | +0 |
| `s1_w1.0_m6` | 1 / 3 | +2 | -1 | +88 | +89 | -61 | -59 | -1000 | +0 |
| `s2_w0.5_m9` | 1 / 3 | +6 | -1 | +55 | +60 | -41 | -35 | -717 | +0 |
| `s1_w0.5_m9` | 1 / 3 | +3 | +0 | +55 | +58 | -41 | -36 | -728 | +0 |
| `s2_w1.0_m9` | 1 / 3 | +5 | -2 | +54 | +57 | -41 | -35 | -709 | +0 |
| `s1_w1.0_m9` | 1 / 3 | +2 | -1 | +54 | +55 | -41 | -36 | -705 | +0 |

### Locked validation detail (`s2_w0.5_m6`, 640 docs per row)

Strict `@1 / @4 / @16`; paired W/L and exact two-sided McNemar `p` on
`@1` and `@16`.

| Mode | Edit | Base (`@1/@4/@16`) | Locked (`@1/@4/@16`) | W/L `@1` (`p`) | W/L `@16` (`p`) |
|---|---|---:|---:|---:|---:|
| Toned | clean | 557 / 600 / 617 | 557 / 600 / 617 | 0/0 (1) | 0/0 (1) |
| Toned | neighbor | 469 / 528 / 539 | 469 / 528 / 539 | 0/0 (1) | 0/0 (1) |
| Toned | transpose | 549 / 594 / 611 | 549 / 594 / 611 | 0/0 (1) | 0/0 (1) |
| Toned | delete | 398 / 462 / 484 | 398 / 462 / 484 | 0/0 (1) | 0/0 (1) |
| Toned | insert | 406 / 540 / 561 | 406 / 540 / 561 | 0/0 (1) | 0/0 (1) |
| Toned | wrong | 486 / 568 / 593 | 486 / 568 / 593 | 0/0 (1) | 0/0 (1) |
| Partial | clean | 497 / 542 / 560 | 497 / 542 / 560 | 0/0 (1) | 0/0 (1) |
| Partial | neighbor | 169 / 332 / 347 | 169 / 332 / 347 | 0/0 (1) | 0/0 (1) |
| Partial | transpose | 167 / 300 / 313 | 167 / 300 / 313 | 0/0 (1) | 0/0 (1) |
| Partial | delete | 86 / 104 / 111 | 86 / 104 / 111 | 0/0 (1) | 0/0 (1) |
| Partial | insert | 79 / 323 / 346 | 79 / 323 / 346 | 0/0 (1) | 0/0 (1) |
| Partial | wrong | 411 / 495 / 523 | 411 / 495 / 523 | 0/0 (1) | 0/0 (1) |
| Bare | clean | 478 / 525 / 546 | 478 / 526 / 552 | 0/0 (1) | 6/0 (0.03125) |
| Bare | neighbor | 207 / 371 / 387 | 296 / 381 / 393 | 90/1 (7.43e-26) | 7/1 (0.0703) |
| Bare | transpose | 268 / 398 / 424 | 359 / 403 / 426 | 91/0 (8.08e-28) | 2/0 (0.5) |
| Bare | delete | 37 / 46 / 50 | 68 / 78 / 83 | 31/0 (9.31e-10) | 33/0 (2.33e-10) |
| Bare | insert | 145 / 383 / 416 | 314 / 404 / 416 | 169/0 (2.67e-51) | 3/3 (1) |
| Bare | wrong | 403 / 484 / 512 | 404 / 492 / 520 | 1/0 (1) | 9/1 (0.0215) |

Validation sessions (1,280 mixed-enabled bare clean + neighbor):
unreachable `301 -> 240` (`-61`), picks `681 -> 622` (`-59`), fix keys
`10,263 -> 9,248` (`-1,015`), false Latin switches `3 -> 3` (`+0`).

## Once-only v1 test-split diagnosis (1,024 documents)

Run once after locking `s2_w0.5_m6` (v1 test `a7ae5c51...`; previously
reported in `docs/ranking-5.md`, diagnostic only).

| Mode | Edit | Base (`@1/@4/@16`) | Locked (`@1/@4/@16`) | W/L `@1` (`p`) | W/L `@16` (`p`) |
|---|---|---:|---:|---:|---:|
| Toned | clean | 860 / 951 / 974 | 860 / 951 / 974 | 0/0 (1) | 0/0 (1) |
| Toned | neighbor | 732 / 850 / 873 | 732 / 850 / 873 | 0/0 (1) | 0/0 (1) |
| Toned | transpose | 850 / 944 / 968 | 850 / 944 / 968 | 0/0 (1) | 0/0 (1) |
| Toned | delete | 631 / 753 / 771 | 631 / 753 / 771 | 0/0 (1) | 0/0 (1) |
| Toned | insert | 623 / 854 / 877 | 623 / 854 / 877 | 0/0 (1) | 0/0 (1) |
| Toned | wrong | 763 / 902 / 938 | 763 / 902 / 938 | 0/0 (1) | 0/0 (1) |
| Partial | clean | 749 / 849 / 893 | 749 / 849 / 893 | 0/0 (1) | 0/0 (1) |
| Partial | neighbor | 287 / 518 / 550 | 287 / 518 / 550 | 0/0 (1) | 0/0 (1) |
| Partial | transpose | 219 / 440 / 473 | 219 / 440 / 473 | 0/0 (1) | 0/0 (1) |
| Partial | delete | 116 / 154 / 173 | 116 / 154 / 173 | 0/0 (1) | 0/0 (1) |
| Partial | insert | 116 / 500 / 541 | 116 / 500 / 541 | 0/0 (1) | 0/0 (1) |
| Partial | wrong | 631 / 769 / 828 | 631 / 769 / 828 | 0/0 (1) | 0/0 (1) |
| Bare | clean | 710 / 814 / 865 | 710 / 817 / 869 | 1/1 (1) | 4/0 (0.125) |
| Bare | neighbor | 321 / 579 / 614 | 450 / 596 / 622 | 129/0 (2.94e-39) | 9/1 (0.0215) |
| Bare | transpose | 383 / 593 / 643 | 522 / 606 / 645 | 139/0 (2.87e-42) | 3/1 (0.625) |
| Bare | delete | 54 / 76 / 82 | 92 / 124 / 131 | 38/0 (7.28e-12) | 49/0 (3.55e-15) |
| Bare | insert | 215 / 597 / 637 | 472 / 622 / 638 | 257/0 (8.64e-78) | 2/1 (1) |
| Bare | wrong | 608 / 740 / 798 | 609 / 741 / 803 | 1/0 (1) | 7/2 (0.180) |

Test sessions (2,048 mixed-enabled bare clean + neighbor): unreachable
`462 -> 367` (`-95`), picks `1,190 -> 1,103` (`-87`), fix keys
`16,824 -> 15,505` (`-1,319`), false Latin switches `13 -> 13` (`+0`).

## Regressions, typing effort, and cost

- **`typing_eval` (12,600 cases, 2 seeds, model on):**
  - `mixed` (3,888 cases, all 9 personas and 3 methods): `0W / 0L`,
    identical exact (`2,307`), picks/100 (`1.043`), fix keys (`0.438`),
    and unreachable (`1,334`) across `mixed-dev` (`1,266`) and
    `mixed-holdout` (`1,041`).
  - `zh` (8,712 cases): exact `7,569 -> 7,645` (`76W / 0L`,
    `p = 2.65e-23`), picks/100 `0.994 -> 0.930` (`557 -> 524` reached
    picks; `40` fewer / `4` more on both-reached), unreachable
    `601 -> 561` (`41` newly reachable / `1` lost reachable on
    `zh|sloppy|0|這條路晚上很暗`).
  - Per-persona highlights: `zh/sloppy` `523 -> 572` (`49W/0L`, picks
    `2.616 -> 2.049`, unreach `339 -> 308`); `zh/toneless` `785 -> 807`
    (`22W/0L`, picks `1.482 -> 1.238`, unreach `94 -> 87`);
    `zh/partial-tones` `807 -> 811` (`4W/0L`, picks `1.128 -> 1.060`);
    `zh/measured` `912 -> 913` (`1W/0L`, unreach `11 -> 10`);
    `zh/clean-toneless` exact `892 -> 892` (`0W/0L`) but picks/100
    `1.071 -> 1.101` (all 4 both-reached pick increases came from one
    sentence, `這週要交季報`, `1 -> 2` picks).
- **`typo_reach` (2,800 cases):** `0W / 0L` across all 7 classes
  (unreachable `0 / 0 / 0 / 56 / 32 / 112 / 68` unchanged).
- **Historical regression checks:** `toned` `2,253 / 2,384 / 2,414`
  unchanged (`0W/0L`); `toneless` `1,989 / 2,203 / 2,302 -> 1,990 /
  2,213 / 2,310` (`3W/2L @1`, `8W/0L @16`, `p = 0.0078`); `partial_25`
  `+0 @1 / +3 @16`; `typo_sub1`, `typo_mixed1`, `typo_tone1` `0W/0L`;
  `bare_typo_sub1` `558 -> 801 @1` (`245W/2L`, `38.17% -> 54.79%`);
  `bare_typo_mixed1` `571 -> 772 @1` (`201W/0L`, `39.06% -> 52.80%`).
- **Cost (5 interleaved fresh-process A/B reps on the 42,620-label
  workload, ReleaseFast arm64):**
  - Model bytes: `56,345,056` (`+0`).
  - Median p95 mixed off: `1.320291 -> 1.305333 ms` (`-14.958 us`).
  - Median p95 mixed on: `1.627625 -> 1.607042 ms` (`-20.583 us`).
  - Peak `phys_footprint` mixed off: max `29.148 -> 29.459 MB`
    (`+0.311 MB`, median `27.116 -> 27.263 MB`); mixed on: max
    `36.848 -> 36.504 MB` (`-0.344 MB`, median `34.423 -> 34.849 MB`).

## Replay

Apply `tools/probes/slip-beam.patch` to a copy of `core-zig/`, build
`misstype-dev` with `-Doptimize=ReleaseFast`, and run with
`MISSTYPE_WORD_LM=$PWD/Resources/word_model.bin`,
`MISSTYPE_WORD_LM_WEIGHT=0.5`, `MISSTYPE_SLIP_SLOTS=2`,
`MISSTYPE_SLIP_WEIGHT=0.5`, `MISSTYPE_SLIP_MARGIN=6`.
