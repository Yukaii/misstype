# Homophone diagnosis (accuracy series, Part 13)

Diagnosis only: no decoder, model or default changes. Question: when a clean,
toned sentence typed and committed with Return (no picks) comes out wrong,
is the reference among the decoder's candidates but outranked (ranking), or
missing (search / lexicon)? Results and the Part 14 recommendation are in
`docs/lab-notebook.md`, 2026-12-15.

Development data only: rebuilt `v3-dev` / `v4-dev` (HPLT web clauses), the
typing corpus `dev` rows and CV-legacy. Sealed splits are symlinked, never
copied (`~/.cache/misstype/sealed/README.md`). No v6, no shard 01690.

```sh
python3 script/prepare_lexicon.py
(cd core-zig && "$(../script/zig/bootstrap.sh)" build -Doptimize=ReleaseFast)
mkdir -p .cache/resources
for f in .cache/mcbopomofo/lexicon.tsv .cache/mcbopomofo/toneless.tsv \
         .cache/frequencywords/english.tsv Resources/local_phrases.tsv \
         Resources/homophone.bin Resources/word_model.bin Resources/place_names.tsv; do
  ln -sf "$PWD/$f" .cache/resources/
done
for v in v3-dev v4-dev; do ln -sfn ~/.cache/misstype/sealed/splits/ranking-$v .cache/ranking-$v; done
export MISSTYPE_RESOURCES="$PWD/.cache/resources" MISSTYPE_WORD_LM="$PWD/Resources/word_model.bin" \
       MISSTYPE_WORD_LM_WEIGHT=0.5

# Main table: commits, ranks per stage, MSNM window, replay reachability,
# register, margins, confusion pairs, latency (~12 s on 8 jobs).
python3 tools/probes/homophone-diag/diag.py --save .cache/homophone-diag/run.json

# Optional: the real preceding clause from the source document as committed
# context (reads shards 01651 / 01660 read-only; ~17 s the first time).
uv run --no-project --with pyarrow python tools/probes/homophone-diag/context.py
```

Stages are separated with existing environment switches of one build:
`app` (as shipped), `nonn` (`MISSTYPE_NEURAL_WEIGHT=0`), `nowm` (no word
model) and `wide` (`MISSTYPE_NEURAL_MAX_CANDS=16`, `MISSTYPE_NEURAL_MARGIN=100`).
"MSNM sees it" means the reference is among the toned rerank window in the
`nonn` list (5 candidates with no more repairs than the top, within 3.2 nats;
recovery-lane flags are not printed, so this is approximate). `--save` output
and `.cache/homophone-diag/previous.json` contain corpus text and stay local.
