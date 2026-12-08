"""Sentences typed with everyday Taiwanese readings, for first_choice_eval.

Question (2026-12-08): script/prepare_lexicon.py can add colloquial readings
to words McBopomofo already has (這個 ㄓㄟˋ-ㄍㄜ˙, 垃圾 ㄌㄚ-ㄐㄧ, 不是
ㄅㄨˋ-ㄕˋ; categories in COLLOQUIAL_CATEGORIES). Every other evaluation
types the dictionary's own reading, so it can show only what such rows
cost, never what they buy. This writes the sentences of the usual sets
that contain a word with such a reading, each word typed the colloquial
way, as `text<TAB>reading` for `first_choice_eval.py --sentences`.

  python3 tools/colloquial_sentences.py --categories fusion --out .cache/colloquial/fusion.tsv
  MISSTYPE_RESOURCES=<dir with the new lexicon.tsv> \\
    python3 tools/first_choice_eval.py --sets "" --sentences .cache/colloquial/fusion.tsv

Readings come from the pinned dictionary (`.cache/mcbopomofo/lexicon.tsv`,
the build without colloquial rows); a sentence keeps its other words'
dictionary readings. Offline and deterministic.
"""

import argparse
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
sys.path.insert(0, str(Path(__file__).resolve().parent))
sys.path.insert(0, str(ROOT / "script"))
from cursor_replay import load_reverse_lexicon  # noqa: E402
from first_choice_eval import load_corpus, load_cv_legacy, words_of  # noqa: E402
from prepare_lexicon import COLLOQUIAL_CATEGORIES, colloquial_readings  # noqa: E402

LEXICON = ROOT / ".cache/mcbopomofo/lexicon.tsv"


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--categories", default=",".join(COLLOQUIAL_CATEGORIES))
    parser.add_argument("--sets", default="corpus,cv-legacy")
    parser.add_argument("--out", type=Path, required=True)
    args = parser.parse_args()
    entries = {}
    for line in LEXICON.read_text(encoding="utf-8").splitlines():
        if line.startswith("#"):
            continue
        reading, text, score = line.split("\t")
        entries[(reading, text)] = float(score)
    categories = {c for c in args.categories.split(",") if c}
    variants: dict = {}
    for reading, text in sorted(colloquial_readings(entries, ROOT / "Resources/colloquial_readings.tsv", categories)):
        variants.setdefault(text, reading)  # one colloquial reading per word
    reverse = load_reverse_lexicon()
    sets = [s for s in args.sets.split(",") if s]
    rows = (load_corpus() if "corpus" in sets else []) + (load_cv_legacy(reverse) if "cv-legacy" in sets else [])
    out = []
    for _, text, reading in rows:
        syllables = reading.split()
        if len(syllables) != len(text):
            continue
        changed = False
        for start, end in words_of(text, reverse):
            if text[start:end] in variants:
                syllables[start:end] = variants[text[start:end]].split("-")
                changed = True
        if changed:
            out.append(f"{text}\t{' '.join(syllables)}\n")
    args.out.parent.mkdir(parents=True, exist_ok=True)
    args.out.write_text("".join(out), encoding="utf-8")
    print(f"{len(out)} sentences with a colloquial reading ({','.join(sorted(categories))}): {args.out}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
