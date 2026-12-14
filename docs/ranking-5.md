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
