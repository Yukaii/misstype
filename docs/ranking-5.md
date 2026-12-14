# Production ranking trial and lossless offsets, 2026-12-14

Hypothesis A. Fine-tuning the shipped int8 student on natural gated lists
with paired slips can buy 0.3 percentage points of clean bare first choices
or 1 point on bare neighbor substitutions. Start with a small matched
trial, fixed body/EOS weights 0.40/0.15 and word weight 0.5. Compare frozen,
hard and offline teacher margins. Use only full-stream validation to choose
between trained quantized checkpoints, minimizing unreachable sessions,
then total picks, then maximizing bare clean plus neighbor hits, then hard
labels in ties. Compare the winner to frozen once. Reject if neither target
is reached, effort increases, perplexity grows over 2%, either 他/她 or
臺/台 preference shifts, or any shipping gate fails. Historical sets only
check regressions. Do not retry after opening test.

Hypothesis B. One little-endian u32 base per 256 offsets plus u16 deltas
saves at least 2 MB. Require an exact inverse, byte-identical candidates
and Session outputs (excluding timing), and no peak or p95 regression.
Use alternating fresh processes on the fixed pipeline-review workload.

## Frozen v1 protocol

Use the training-eligible, native Taiwan filter on HPLT 01650, outside the
32 count shards and earlier distillation. Remove earlier evaluation clauses
(including the two 2023 Taiwan lists), then choose one readable 6–12 Han
clause per unique document. Group sites by domain, assign the whole group
by SHA-256, cap any one site at 1/12 per split. Before freezing, inventory
alphabetized strings straight from the merger, with both rerankers bypassed
and no references supplied. Reject exact or six-character sliding matches
across groups, including candidates, prefixes and evaluation exclusions.
Paired variants of one document stay together. No ranking metrics in this
step. Seed 501214, same physical edits across tone modes. Partial keeps
about one quarter, bare wrong-tone adds one incorrect key. Test is sealed
until the validation winner, file hashes and all runtime parameters are locked.

| Partition | Documents | Domains | SHA-256 of UTF-8 JSONL |
|---|---:|---:|---|
| Train | 2000 | 668 | 0c8b9f739f1e83549fdb7893a41a05869e3446424db93e63798662398e5a2335 |
| Validation | 640 | 287 | 8b7edb863b907546b3fad00959ff7698aa0945c4481bb683cce12eecc01f805f |
| Test | 1024 | 332 | a7ae5c51c613ac9b36ebe43bd23eeedc4e3d19d443f3541a70842d48815bb317 |

Fit one endpoint per arm, 96 steps of 32 lists with identical sampled
indices and train-only causal anchors. Keep the baseline frozen on the
same batches. Validation effort covers both bare clean and neighbor keys
through Session, including mixed-English detection on Chinese input.
Score all 15 conditions on each validation and test document. Use exact
two-sided McNemar tests within each condition. Keep all checkpoints local.

## Training and lock before test

Across 2,000 full clauses, their paired edits and 2,000 noisy prefixes
(6,000 total), 2,921 first choices were correct, including 1,337 that
skipped the network. Of 3,079 misses, 2,364 were outside the gate, including
1,836 absent from the output. 4,510 inputs triggered body scoring, 3,035
used EOS, 1,651 included scored recovery. The probe records actual body,
EOS, pre-lift scores and recovery thresholds, followed by final Zig order.
Mixed detection on these Chinese-only keys produced 32 Latin switches.
Only one of them had the reference in the gate and entered ranking training.
There is very little direct evidence here for changing English detection.

All 2,299 rankable lists went to the local cached 7B scorer (9,177 unique
strings, zero validation or test strings). Of these, 1,584 were natural
wins, 715 misses, 947 included recovery, 1,375 used EOS, 774 were prefixes.
479 toned, 739 partial and 1,081 bare. All 2,000 train documents form the
causal anchor pool. The matched draw with replacement touched 1,711 unique
lists including the English negative. Batch index SHA-256
`3d7855e3efe1399c6bee20a8a7bc89f23b56cb21ade63aa4f3814f89945e5f25`.

Dequantize the shipped rows, AdamW at 0.000015 with 0.01 decay and norm
clip 1. Fused list CE with smoothing 0.03, expected CER 0.25 and causal
anchor 0.35. The margin arm replaces 45% of CE with temperature 1.25 KL
to a blend of 45% frozen logits and 55% base plus teacher. Recompute the
1.5-nat EOS gate dynamically. For top choice only, the shared lift cancels
and subtracting the actual 5/9 recovery margin expresses the promotion
threshold. Replay of logged scores matched all 2,299 training winners.
Zig handles full finalization and all reported ranks. Validation perplexity
uses the dequantized exported weights with MLX arithmetic, BOS through EOS.

| Validation | Toned | Partial | Bare | Bare neighbor | Unreachable | Picks | Fix keys | PPL |
|---|---:|---:|---:|---:|---:|---:|---:|---:|
| Frozen | 557 | 497 | 478 | 207 | 301 | 681 | 10263 | 59.92 |
| Hard | 558 | 500 | 480 | 209 | 300 | 681 | 10244 | 59.59 |
| Margins | 558 | 499 | 479 | 208 | 300 | 684 | 10256 | 59.30 |

640 per condition, 1,280 sessions. No paired pronoun or orthography
substitutions on validation. **Lock hard** on fewer picks at equal
reachability between trained endpoints. Bare clean wins/losses 3/1
(p=.625), bare neighbor 2/0 (p=.5). Margins 2/1 and 2/1 (both p=1).
All MSNM trailers are 3,651,092 bytes. Lock file before test follows.

```json
{
  "winner": "hard",
  "seed": 501214,
  "weights": [
    0.5,
    0.4,
    0.15
  ],
  "files": {
    "base": "9ceff66fcdc297e7d87b02ea9b856afba5bd17483f369306853ffd3b8c4f5b1c",
    "hard": "176ec9d0025d2fa50baf63b489cb605d1d373a21fa8bed3750a74547ea0ecaae",
    "compact": "c7b67ed4ccd36f369f9cc0d8af764dfdfd9a98d294c6fff398e1d202a1d355c7"
  }
}
```

## Once-only test and decision

**Reject the retrain.** The lock at `6aa7c3a` preceded the one test run.
The clean bare rate fell 69.34% → 69.24% (−0.10 pp). With a neighboring
key it rose 31.35% → 31.64% (+0.29 pp). Both miss the thresholds. Two
neighbor conditions changed 他 to 她, none swapped 臺 and 台. Across
2,048 mixed-enabled Chinese sessions, unreachable fell 462 → 459 (3/0
newly reachable/lost), picks rose 1,190 → 1,191 and fix keys rose
16,824 → 16,848. Both switched to Latin 13 times. In the rest of this
report frozen also describes compact, with 0 wins, 0 losses and p=1
against frozen throughout.

Counts are strict @1 / @4 / @16, 1,024 documents per condition. W/L and
two-sided exact McNemar p are paired on @1 within a row. Each row uses
one observation per document. Rows share documents and should not be
pooled as independent trials. Partial keeps roughly 25% of tones. The
bare wrong-tone row adds one incorrect tone to otherwise bare input.

| Input | Edit | Frozen or compact | Hard | W/L | p |
|---|---|---:|---:|---:|---:|
| Toned | Clean | 860 / 951 / 974 | 861 / 952 / 974 | 2/1 | 1 |
| Toned | Neighbor | 732 / 850 / 873 | 732 / 851 / 873 | 1/1 | 1 |
| Toned | Delete | 631 / 753 / 771 | 632 / 754 / 771 | 2/1 | 1 |
| Toned | Transpose | 850 / 944 / 968 | 851 / 945 / 968 | 2/1 | 1 |
| Toned | Wrong tone | 763 / 902 / 938 | 763 / 903 / 938 | 1/1 | 1 |
| Partial | Clean | 749 / 849 / 893 | 752 / 848 / 893 | 3/0 | .25 |
| Partial | Neighbor | 287 / 518 / 550 | 291 / 518 / 550 | 4/0 | .125 |
| Partial | Delete | 116 / 154 / 173 | 117 / 154 / 173 | 1/0 | 1 |
| Partial | Transpose | 219 / 440 / 473 | 220 / 439 / 473 | 1/0 | 1 |
| Partial | Wrong tone | 631 / 769 / 828 | 632 / 770 / 828 | 2/1 | 1 |
| Bare | Clean | 710 / 814 / 865 | 709 / 813 / 865 | 2/3 | 1 |
| Bare | Neighbor | 321 / 579 / 614 | 324 / 580 / 615 | 6/3 | .508 |
| Bare | Delete | 54 / 76 / 82 | 53 / 76 / 82 | 0/1 | 1 |
| Bare | Transpose | 383 / 593 / 643 | 383 / 594 / 643 | 1/1 | 1 |
| Bare | Wrong tone | 608 / 740 / 798 | 607 / 740 / 798 | 2/3 | 1 |

For bare deletions the correct answer was outside the first 16 in
942/1,024 cases. Reordering existing alternatives cannot fix those.
The next experiment should measure candidate generation after one
missing symbol separately from ranking.

## Regression checks only

Same strict ranks. First two rows cover all 2,462 first-choice inputs per
mode. The remaining rows use the prior 1,462-input forgiveness protocol,
seed 42, including stripping tones after the same edits.

| Input | Frozen or compact | Hard | W/L | p |
|---|---:|---:|---:|---:|
| Toned | 2253 / 2384 / 2414 | 2251 / 2384 / 2414 | 1/3 | .625 |
| Bare | 1989 / 2203 / 2302 | 1985 / 2201 / 2302 | 4/8 | .388 |
| Partial | 1259 / 1369 / 1410 | 1259 / 1369 / 1410 | 2/2 | 1 |
| Toned neighbor | 1193 / 1328 / 1345 | 1188 / 1327 / 1346 | 1/6 | .125 |
| Toned mixed edit | 1194 / 1337 / 1359 | 1193 / 1336 / 1359 | 2/3 | 1 |
| Wrong tone | 1227 / 1390 / 1424 | 1223 / 1389 / 1424 | 0/4 | .125 |
| Bare neighbor | 558 / 1022 / 1070 | 557 / 1021 / 1070 | 3/4 | 1 |
| Bare mixed edit | 571 / 944 / 1003 | 568 / 946 / 1003 | 0/3 | .25 |

Clean dev @1 stays 221 toned and 216 bare out of 226. Holdout stays 228
toned and falls 215 → 214 bare out of 236. Legacy falls 1,804 → 1,802 and
1,558 → 1,555 of 2,000. In the 400-word typo reachability probe each
variant misses 0 toned, 0 bare, 0 wrong-tone, 56 bare stray, 32 toned
stray, 112 bare neighbor and 68 toned neighbor. Zero paired reachability
flips in every class.

### Session effort with the model enabled

Two seeds, 12,600 cases. Each cell gives exact before correction, picks per
100 reached characters, mean fix keys on reached inputs and unreachable
count. W/L and p compare exact cases. Repeated seeds and personas share
sentences, so these case-level p-values are descriptive. In particular
the 16 mixed losses are all variants of one sentence. Grouping all
variants by sentence and testing the direction of net wins gives 0/1
mixed and 1/1 Chinese (two-sided sign p=1 for each). Chinese reached
picks rise 557 → 563, mixed 252 → 268. On cases reached by both, 0 fewer
and 23 more selections. Including attempts on unreachable cases gives
3 fewer and 42 more. One measured case became reachable and one sloppy
case was lost. Mixed holdout exact fell 1,041 → 1,025 and picks/100 rose
1.28 → 1.43. Mixed dev stayed at 1,266 exact and 0.85 picks/100.

| Track / persona | N | Frozen or compact | Hard | W/L | p |
|---|---:|---|---|---:|---:|
| mixed | 3888 | 2307, 1.043, 0.438, 1334 | 2291, 1.109, 0.441, 1334 | 0/16 | 3.0518e-05 |
| mixed/average | 432 | 266, 0.871, 0.352, 142 | 263, 0.98, 0.379, 142 | 0/3 | 0.25 |
| mixed/careful | 432 | 285, 0.852, 0.303, 122 | 281, 0.989, 0.342, 122 | 0/4 | 0.125 |
| mixed/clean | 432 | 294, 0.731, 0.278, 116 | 290, 0.864, 0.316, 116 | 0/4 | 0.125 |
| mixed/clean-partial-tones | 432 | 282, 0.924, 0.362, 123 | 281, 0.958, 0.359, 123 | 0/1 | 1 |
| mixed/clean-toneless | 432 | 270, 1.375, 0.636, 124 | 270, 1.375, 0.604, 124 | 0/0 | 1 |
| mixed/measured | 432 | 285, 0.85, 0.365, 122 | 284, 0.884, 0.339, 122 | 0/1 | 1 |
| mixed/partial-tones | 432 | 245, 1.142, 0.502, 157 | 242, 1.257, 0.538, 157 | 0/3 | 0.25 |
| mixed/sloppy | 432 | 150, 1.235, 0.321, 264 | 150, 1.235, 0.292, 264 | 0/0 | 1 |
| mixed/toneless | 432 | 230, 1.586, 0.825, 164 | 230, 1.586, 0.787, 164 | 0/0 | 1 |
| mixed:no-switch | 1296 | 940, 1.163, 0.226, 239 | 932, 1.243, 0.241, 239 | 0/8 | 0.0078125 |
| mixed:shift-after | 1296 | 308, 0.709, 0.459, 969 | 308, 0.709, 0.459, 969 | 0/0 | 1 |
| mixed:shift-first | 1296 | 1059, 1.016, 0.623, 126 | 1051, 1.086, 0.616, 126 | 0/8 | 0.0078125 |
| zh | 8712 | 7569, 0.994, 0.265, 601 | 7563, 1.005, 0.266, 601 | 1/7 | 0.070312 |
| zh/average | 968 | 869, 0.998, 0.43, 43 | 869, 0.998, 0.43, 43 | 0/0 | 1 |
| zh/careful | 968 | 919, 0.602, 0.16, 13 | 919, 0.602, 0.16, 13 | 0/0 | 1 |
| zh/clean | 968 | 938, 0.444, 0.122, 0 | 938, 0.444, 0.122, 0 | 0/0 | 1 |
| zh/clean-partial-tones | 968 | 924, 0.624, 0.16, 2 | 922, 0.653, 0.165, 2 | 0/2 | 0.5 |
| zh/clean-toneless | 968 | 892, 1.071, 0.266, 4 | 890, 1.101, 0.27, 4 | 0/2 | 0.5 |
| zh/measured | 968 | 912, 0.677, 0.178, 11 | 912, 0.691, 0.18, 10 | 1/1 | 1 |
| zh/partial-tones | 968 | 807, 1.128, 0.317, 95 | 807, 1.128, 0.317, 95 | 0/0 | 1 |
| zh/sloppy | 968 | 523, 2.616, 0.496, 339 | 523, 2.594, 0.494, 340 | 0/0 | 1 |
| zh/toneless | 968 | 785, 1.482, 0.355, 94 | 783, 1.515, 0.359, 94 | 0/2 | 0.5 |

## Lossless format checks

Flag 4 in the high half of the MSTL v2 version word is independent of the
embedded model flag. There are 1,165,320 offsets including the sentinel,
4,553 bases and a maximum delta of 19,676. The offset section shrinks
4,661,280 → 2,348,852 bytes. The inverse reproduced the complete original
file byte for byte, including the neural trailer.

The same frozen student in the two formats had identical candidate output
for all 9,600 validation, 15,360 test and 13,696 regression decodes.
The comparison hashes the candidate lines with text, scores, repair counts,
unresolved counts and alignments. Also identical were 3,328 validation/test
Session results with per-key views, all 12,600 saved typing results, all
2,800 typo reachability records and all 4,924 clean first-choice records,
excluding timing. Golden files were unchanged. Exact decoder 1,344,
candidate/touch/Unicode 43,788, replay 48,081 records matched. The focused
deep suite and Docker Linux Debug and ReleaseFast tests, C ABI, fcitx5 and
IBus C1–C15 passed. Used the prebuilt Linux image with the local daemon.

WASI linear memory in bytes was identical at each step. With the model
explicitly loaded, `tools/probes/wasm-load.mjs` measured 45,023,232
after creating the lexicon, 112,132,096 after allocating the upload,
251,592,704 after the engine copy and freeing the upload, 253,231,104
after typing. The upload and the engine-owned copy both contain fewer
payload bytes. Linear capacity does not shrink on free. JS buffers and
resident memory are outside that measurement.

### Native cost and disposition

ReleaseFast on macOS arm64. Three rotated serial repetitions with a fresh
process per model and setting, using the review fixture of 2,420 Chinese
sessions (42,620 labels). Mixed on enables detection on Chinese input.
The peak is the largest `phys_footprint` from macOS time -l, in decimal MB.
p95 is the median run p95 of Session.handle in ms, excluding corrections
and Return. Training, quality runs and builds had finished before these
passes. Other host activity was uncontrolled.

| Variant | Model bytes | Peak off / on MB | p95 off / on ms |
|---|---:|---:|---:|
| Frozen | 58,657,484 | 28.197 / 34.128 | 1.315750 / 1.604917 |
| Hard | 58,657,484 | 28.066 / 35.259 | 1.316375 / 1.626083 |
| Compact | 56,345,056 | 26.674 / 33.768 | 1.318417 / 1.606250 |

**Keep the flat file bundled.** The compact format passed the 2 MB and
parity requirements. Median p95 rose by 2.667 µs off and 1.333 µs on.
These differences are within the baseline ranges (1.315625–1.319458
and 1.595750–1.618750 ms), so three runs give little evidence for a
repeatable slowdown. They still miss the strict no-increase gate. The
reader and inverse converter are available for further tests. Neither
candidate replaces the original LFS file. No prefix caching was attempted.
Runtime remains offline.

## Replay and scope

Use the pinned dictionary and the local public text inputs described above.
Set SHARD to the HPLT 2.0 Traditional Chinese train parquet 01650 of 01722
(SHA-256 `486fa68d2dae7b5803adb241b60bb894178656f92b0b3c108e55715e9b6951aa`),
TW_EVAL to the directory containing tw_chat.tsv and tw_news.tsv and EXCLUDE
to the prior 3,494-line exclude.txt (SHA-256
`3e1e32b2d87730ef9d6eb136a940670ab509c1cd01be26254f85b080259c1d13`).
The public validated sentences TSV must be in the usual first-choice
cache. SNAPSHOT is the local Apache-2.0 4-bit 7B snapshot
`fd815ff0a73b38d0fb29c00a57cca80fe778462c`. Use PyArrow for the split,
MLX, mlx-lm and NumPy for fitting. Use an empty ignored experiment
directory for reproduction. The old and compact binaries below must be
ReleaseFast. Session timing requires macOS.

```sh
unset MISSTYPE_RESOURCES
res=dist/MisstypeIME.app/Contents/Resources
test -s "$res/lexicon.tsv"
export HF_HUB_OFFLINE=1 MISSTYPE_WORD_LM_WEIGHT=0.5
export MISSTYPE_WORD_LM="$PWD/.cache/base.bin"
zig_bin=$(script/zig/bootstrap.sh)
mkdir -p .cache/original .cache/probe
git archive 0782d65 core-zig | tar -xf - -C .cache/original
git show 0782d65:Resources/word_model.bin | git lfs smudge > .cache/base.bin
cp -R .cache/original/core-zig .cache/probe/
for dir in original probe; do
  ln -s "$PWD/third_party" ".cache/$dir/third_party"
done
patch -d .cache/probe/core-zig -p1 < tools/probes/ranking-gates.patch
for dir in .cache/original/core-zig .cache/probe/core-zig core-zig; do
  (cd "$dir" && "$zig_bin" build dev -Doptimize=ReleaseFast)
done
cp .cache/original/core-zig/zig-out/bin/misstype-dev .cache/base
cp core-zig/zig-out/bin/misstype-dev .cache/compact
python3 tools/compact_offsets.py .cache/base.bin .cache/compact.bin
d=.cache/ranking-v1
python3 tools/ranking_split.py "$SHARD" "$TW_EVAL" "$EXCLUDE"
python3 tools/ranking_mine.py
python3 tools/distill_teacher.py --snapshot "$SNAPSHOT" \
  --in-train "$d/lists.tsv" --in-val /dev/null --out-train "$d/scored.tsv" \
  --out-val "$d/empty" --score-cache "$d/teacher.tsv" --out-meta "$d/teacher.json"
python3 tools/ranking_train.py
python3 tools/ranking_eval.py validation
# Historical reproduction only. This test is spent for future selection.
python3 tools/ranking_eval.py test
python3 tools/ranking_eval.py regression
python3 tools/ranking_sessions.py run
python3 tools/ranking_sessions.py bench
```

The split hashes fix the data. A GPU or library change can change an
exported checkpoint, so verify the lock too. Candidate windows refer to
the unranked Chinese merger output for the frozen examples. The mixed
Session probe is a negative control and its alternatives never become
teacher inputs. Source disjointness applies to this split. Earlier model
training and the teacher can contain related public web material. One
short continuation on one shard has limited power for sub-point gains.
