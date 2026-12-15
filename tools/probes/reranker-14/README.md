# Reranker training on the decoder's own lists (accuracy series, Part 14)

Research only: no model or default shipped. Question: can the `MSNM v1`
reranker be trained to pick the toned reference more often when it is
already in the candidate list (Part 13: ranks 2–16)? Results are in
`docs/lab-notebook.md`, 2026-12-15 (Part 14). The answer on dev data was no:
every variant tried moved dev-A by −6 to +2 sentences.

Development data only: the Part 13 mix (rebuilt `v3-dev` / `v4-dev`, typing
corpus `dev` rows, CV-legacy), split by sentence hash into dev-A (75 %, used
for selection) and dev-B (25 %, held back; printed only with `--show-dev-b`).
Training lists come from Tier-0 HPLT training shards (`t0_01460`..`t0_01630`),
validation lists from `t0_01640`. No v6, no shard 01690.

| Script | What it does |
|---|---|
| `eval.py` | Session commit + decode for each model (a `word_model.bin` or a bare `.msnm` packed onto the shipped MSTL), fixes / breaks against the first model bucketed by the reference's Part 13 rank, MSNM fix / break vs `nonn`, pronoun / variant errors separately. `model@ENV=VAL` sets environment per model. |
| `latency.py` | Interleaved per-key latency (p50/p95/p99/max) and `/usr/bin/time -l` peak footprint / max RSS over a bench TSV. |
| `forgiving.py` | The slip-recovery generator (`tools/probes/slip-recovery/eval_recovery.py`: toned / partial / bare × clean, neighbor, transpose, delete, insert, wrong tone) on the dev clauses. |

Training tools: `tools/distill_mine.py --natural --append-ref --mode-weights
--toneless-window` mines natural in-gate lists with exact pre-neural scores;
`tools/reranker_train.py` fine-tunes (listwise CE, KL to the start model,
pairwise margin on one-character competitors, LM anchor; `--resume /
--start-step / --stop-at` split runs); `tools/train_char_lm.py import_msnm`
turns a shipped `.msnm` back into float weights (byte-identical re-export).

```sh
source .cache/env.sh   # MISSTYPE_RESOURCES, MISSTYPE_WORD_LM, _WEIGHT=0.5 (see homophone-diag)
python3 tools/distill_mine.py --shards-dir SHARDS --vocab char_vocab.json \
  --extra-exclude .cache/p14/exclude_dev.txt --per-shard 40000 --val-clauses 20000 \
  --mode-weights 0.6,0.2,0.2 --toneless-window 10,6.0 --natural --append-ref \
  --out-train .cache/p14/mined_train.tsv --out-val .cache/p14/mined_val.tsv --out-meta .cache/p14/mined_meta.json
(cd tools && uv run --no-project --with mlx --with numpy python reranker_train.py \
  --init ../.cache/p14/ship.msnm --train ../.cache/p14/mined_train.tsv --val ../.cache/p14/mined_val.tsv \
  --lm-train LM.u16 --lm-val LMVAL.u16 --out ../.cache/p14/p1/p1.msnm --curve ../.cache/p14/p1/curve.jsonl \
  --steps 3000 --max-k 11 --list-ce 0.2 --pair-weight 1.0 --beta-self 1.0)
python3 tools/probes/reranker-14/eval.py .cache/p14/ship.msnm .cache/p14/p1/p1_s2000.msnm
```

Per-case output, mined lists and checkpoints contain corpus text or are
model artifacts; they stay in `.cache/`.
