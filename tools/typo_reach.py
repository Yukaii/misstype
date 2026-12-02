"""One-typo reachability sweep: can the typist still pick the intended word?

Usage:
    python3 tools/typo_reach.py [--words 400] [--bin BIN] [--save RUN.jsonl]
                                [--baseline RUN.jsonl]

Takes the most common two- and three-character words of the shipping
lexicon, types each through the real Session once per error class, and asks
`misstype-dev --session-batch` (keys<TAB>expected: the typist corrects with
the candidate panel before Return) whether the word is reached:

    toned / toneless   no error (controls)
    tone               one syllable's tone key replaced by another
    stray[-toned]      one extra neighbor key typed after a syllable key
    neighbor[-toned]   one syllable key replaced by a neighbor

Neighbors are the 3x3 grid around a key (`keynoise.NEIGHBORS`), not the
core's repair table, so some typos are ones the decoder does not model.
Seeded and offline; prints unreachable counts per class (and the change
against `--baseline`). A report, not a gate (issue #142,
tests/fixtures/typo-reachability.md).
"""

import argparse
import json
import os
import random
import subprocess
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))

import misstype_dev  # noqa: E402
from keynoise import NEIGHBORS  # noqa: E402

ROOT = Path(__file__).resolve().parent.parent
TONE_KEYS = {"ˊ": "6", "ˇ": "3", "ˋ": "4", "˙": "7"}
CLASSES = ("toned", "toneless", "tone", "stray", "stray-toned", "neighbor", "neighbor-toned")


def resources() -> Path:
    return Path(os.environ.get("MISSTYPE_RESOURCES", ROOT / "dist/MisstypeIME.app/Contents/Resources"))


def common_words(lexicon: Path, n: int) -> list[tuple[str, str]]:
    """(reading, text) of the n best-scored 2-3 character words, one per text."""
    rows = []
    for line in lexicon.read_text(encoding="utf-8").splitlines():
        parts = line.split("\t")
        if line.startswith("#") or len(parts) != 3:
            continue
        reading, text, score = parts
        syllables = reading.split("-")
        if 2 <= len(syllables) <= 3 and len(text) == len(syllables):
            rows.append((float(score), reading, text))
    rows.sort(reverse=True)
    seen, words = set(), []
    for _, reading, text in rows:
        if text not in seen:
            seen.add(text)
            words.append((reading, text))
        if len(words) == n:
            break
    return words


def syllable_keys(syllable: str, z2k) -> tuple[str, str]:
    """(symbol keys, tone key) of one toned reading; first tone is Space."""
    tone = syllable[-1] if syllable[-1] in TONE_KEYS else None
    body = syllable[:-1] if tone else syllable
    return "".join(z2k[c] for c in body), TONE_KEYS[tone] if tone else " "


def typo_cases(reading: str, text: str, rng: random.Random, z2k) -> list[tuple[str, str, str]]:
    """(class, text, keys) for one word: controls plus one typo per class."""
    syllables = [syllable_keys(s, z2k) for s in reading.split("-")]
    cases = [("toned", text, "".join(b + t for b, t in syllables)),
             ("toneless", text, "".join(b for b, _ in syllables))]
    i = rng.randrange(len(syllables))
    wrong = rng.choice([t for t in "6347 " if t != syllables[i][1]])
    cases.append(("tone", text, "".join(b + (wrong if j == i else t) for j, (b, t) in enumerate(syllables))))
    body = syllables[i][0]
    k = rng.randrange(len(body))
    near = [c for c in NEIGHBORS.get(body[k], []) if c not in "3467"]
    if near:
        c = rng.choice(near)
        for name, typo in (("stray", body[: k + 1] + c + body[k + 1:]), ("neighbor", body[:k] + c + body[k + 1:])):
            bodies = [typo if j == i else b for j, (b, _) in enumerate(syllables)]
            cases.append((name, text, "".join(bodies)))
            cases.append((name + "-toned", text, "".join(b + t for b, (_, t) in zip(bodies, syllables))))
    return cases


def run(cases: list[tuple[str, str, str]], binary: Path) -> list[dict]:
    batch = "".join(f"{keys}\t{text}\n" for _, text, keys in cases)
    out = subprocess.run([str(binary), "--session-batch", "-"], input=batch, capture_output=True,
                         text=True, check=True).stdout.splitlines()
    if len(out) != len(cases):
        raise SystemExit(f"typo_reach: {len(out)} results for {len(cases)} cases")
    rows = []
    for (cls, text, keys), line in zip(cases, out):
        r = json.loads(line)
        rows.append({"cls": cls, "text": text, "keys": keys, "final": r["final"],
                     "picks": r["picks"], "reached": r["final"] == text})
    return rows


def unreachable(rows: list[dict]) -> dict[str, int]:
    counts = {c: 0 for c in CLASSES}
    for r in rows:
        counts[r["cls"]] += not r["reached"]
    return counts


def main(argv: list[str] | None = None) -> int:
    ap = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    ap.add_argument("--words", type=int, default=400)
    ap.add_argument("--seed", type=int, default=7)
    ap.add_argument("--bin", type=Path, default=misstype_dev.BIN)
    ap.add_argument("--save", type=Path)
    ap.add_argument("--baseline", type=Path)
    args = ap.parse_args(argv)
    os.environ.setdefault("MISSTYPE_RESOURCES", str(resources()))
    z2k = misstype_dev.zhuyin_to_key()
    rng = random.Random(args.seed)
    cases = [c for reading, text in common_words(resources() / "lexicon.tsv", args.words)
             for c in typo_cases(reading, text, rng, z2k)]
    rows = run(cases, args.bin)
    if args.save:
        args.save.write_text("".join(json.dumps(r, ensure_ascii=False) + "\n" for r in rows), encoding="utf-8")
    base = None
    if args.baseline:
        base = unreachable([json.loads(line) for line in args.baseline.read_text(encoding="utf-8").splitlines()])
    total = {c: 0 for c in CLASSES}
    for r in rows:
        total[r["cls"]] += 1
    for cls, n in unreachable(rows).items():
        delta = f" (was {base[cls]})" if base else ""
        print(f"{cls:16} {total[cls]:5} cases  unreachable {n:5}{delta}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
