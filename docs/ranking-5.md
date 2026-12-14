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
