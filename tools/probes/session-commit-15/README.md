# Session commit vs full decode (accuracy series, Part 15)

Question: when Return commits with no pick, why does the Session sometimes
commit a sentence that a full decode of the same keys would not choose, and
which rule fixes those without breaking the cases where the Session was
right? Results are in `docs/lab-notebook.md`, 2026-12-15 (Part 15).

Mechanism: settled pins (`Session.refresh` → `UserLexicon.settled`), which
are 1000-nat automatic character pins on words 3+ syllables back (one-character
words 4+). `MISSTYPE_NO_SETTLE` makes the commit equal to the decode in every
dev case. The fix (`Session.revisedCommit`) re-decodes the run being typed at
commit with those pins released, and takes that reading when it beats the
shown text by `Lexicon.commit_revise_margin` (1.0 nat;
`MISSTYPE_COMMIT_REVISE_MARGIN`, `inf` = off).

Development data only, the same cases as Part 13 (`homophone-diag/`):
rebuilt `v3-dev` / `v4-dev`, typing corpus `dev`, CV-legacy. dev-A / dev-B
is a sentence-hash split (`probe.py`, SHA-1 byte 0 < 64 → B). The margin
was chosen on dev-A by fixes − 2 × breaks, and dev-B was printed once after.
Set up resources as in `homophone-diag/README.md`.

```sh
export MISSTYPE_RESOURCES="$PWD/.cache/resources" MISSTYPE_WORD_LM="$PWD/Resources/word_model.bin" \
       MISSTYPE_WORD_LM_WEIGHT=0.5
# Toned Return commits: off (baseline) vs a margin sweep, dev-A only (~5 s per run).
MISSTYPE_COMMIT_REVISE_MARGIN=inf python3 tools/probes/session-commit-15/probe.py \
  --variant m1=MISSTYPE_COMMIT_REVISE_MARGIN=1 --variant nosettle=MISSTYPE_NO_SETTLE
# Toneless / partial / slip variants of the dev clauses, off vs on (~3 min).
python3 tools/probes/session-commit-15/variants.py
# Per-key and Return latency, interleaved off/on rounds.
python3 tools/probes/session-commit-15/latency.py --rounds 3
```

`--save` output contains corpus text and stays under `.cache/`.

Synthetic replay (app resources and word model, no personal state):

```sh
misstype-dev --session-trace 'w8 y94n0 fu;62ul40 fm062u4u ⏎' --show   # preview 他在三…, commits 他再三強調安全第一
misstype-dev --decode 'w8 y94n0 fu;62ul40 fm062u4u '                  # full decode top 他再三強調安全第一
```
