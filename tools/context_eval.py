"""Committed context: does the word committed before a composition help it?

Question (2026-12-08): the session scores a composition's first word after
the word it last committed (`Session.before`, word model only) instead of
after sentence start. Does that help a clause typed after a commit, and
does it hurt a new sentence that follows an unrelated one with no
punctuation in between (the leak it risks)?

Two traces per sentence and mode (toned, toneless), each typed cleanly
through the real `Session` (`misstype-dev --session-batch`, a fresh session
per line), with the context on and with `MISSTYPE_NO_COMMITTED_CONTEXT`:

  split    the sentence as two commits, split at the dictionary word
           boundary nearest its middle (Return after each part): scored on
           the second part, the one the context reaches
  follow   an unrelated sentence (the previous row), Return, then this
           sentence, Return: scored on this sentence, which the context
           should not hurt (off = the sentence typed fresh)

Sets as in first_choice_eval.py (corpus = synthetic dev/holdout, cv-legacy
= Common Voice prefix). Readings from the dictionary, not human typing.
Offline and deterministic; needs a word model to show any difference:

  MISSTYPE_WORD_LM=.../word_model.bin MISSTYPE_WORD_LM_WEIGHT=0.5 \\
    python3 tools/context_eval.py [--sets corpus,cv-legacy] [--examples 10]
"""

import argparse
import json
import os
import subprocess
import sys
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
from cursor_replay import APP_BIN, load_reverse_lexicon  # noqa: E402
from first_choice_eval import keys_for, load_corpus, load_cv_legacy, words_of  # noqa: E402


def split_point(text: str, reverse: dict) -> int | None:
    """Word boundary nearest the middle with two characters on each side."""
    bounds = [end for _, end in words_of(text, reverse)[:-1] if 2 <= end <= len(text) - 2]
    return min(bounds, key=lambda b: (abs(2 * b - len(text)), b)) if bounds else None


def build(rows, reverse) -> list[dict]:
    cases = []
    for index, (group, text, reading) in enumerate(rows):
        syllables = reading.split()
        if len(syllables) != len(text):
            continue
        cut = split_point(text, reverse)
        previous = rows[index - 1] if index > 0 else rows[-1]
        for toned in (True, False):
            mode = "toned" if toned else "toneless"
            if cut is not None:
                keys = keys_for(" ".join(syllables[:cut]), toned) + "⏎" + keys_for(" ".join(syllables[cut:]), toned) + "⏎"
                cases.append({"kind": "split", "group": group, "mode": mode, "text": text, "cut": cut, "keys": keys})
            if previous[1] != text and len(previous[2].split()) == len(previous[1]):
                keys = keys_for(previous[2], toned) + "⏎" + keys_for(reading, toned) + "⏎"
                cases.append({"kind": "follow", "group": group, "mode": mode, "text": text, "before": previous[1], "keys": keys})
    return cases


def run(cases: list[dict], context: bool, jobs: int, binary: Path) -> list[str]:
    env = dict(os.environ)
    if not context:
        env["MISSTYPE_NO_COMMITTED_CONTEXT"] = "1"
    size = max(1, -(-len(cases) // jobs))
    chunks = [cases[i:i + size] for i in range(0, len(cases), size)]

    def batch(chunk):
        stdin = "".join(case["keys"] + "\n" for case in chunk)
        out = subprocess.run([str(binary), "--session-batch", "-"], input=stdin, capture_output=True,
                             text=True, check=True, env=env).stdout.splitlines()
        if len(out) != len(chunk):
            raise RuntimeError(f"misstype-dev returned {len(out)} results for {len(chunk)} traces")
        return [json.loads(line)["final"] for line in out]

    with ThreadPoolExecutor(max_workers=jobs) as pool:
        return [final for finals in pool.map(batch, chunks) for final in finals]


def scored(case: dict, final: str) -> bool:
    """The part the context reaches: the second commit, or this sentence."""
    if case["kind"] == "split":
        return final.endswith(case["text"][case["cut"]:]) and len(final) == len(case["text"])
    return final.endswith(case["text"]) and len(final) == len(case["before"]) + len(case["text"])


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--sets", default="corpus,cv-legacy")
    parser.add_argument("--jobs", type=int, default=8)
    parser.add_argument("--examples", type=int, default=0, help="print N changed cases per kind")
    parser.add_argument("--bin", type=Path, default=APP_BIN)
    args = parser.parse_args()
    if not os.environ.get("MISSTYPE_WORD_LM"):
        print("note: no MISSTYPE_WORD_LM: committed context is read only with a word model", file=sys.stderr)
    reverse = load_reverse_lexicon()
    sets = [s for s in args.sets.split(",") if s]
    rows = (load_corpus() if "corpus" in sets else []) + (load_cv_legacy(reverse) if "cv-legacy" in sets else [])
    cases = build(rows, reverse)
    on = run(cases, True, args.jobs, args.bin)
    off = run(cases, False, args.jobs, args.bin)
    groups: dict = {}
    for case, a, b in zip(cases, on, off):
        set_name = "cv-legacy" if case["group"] == "cv-legacy" else "corpus"
        row = groups.setdefault((case["kind"], set_name, case["mode"]), {"n": 0, "off": 0, "on": 0, "fixed": [], "broken": []})
        row["n"] += 1
        ok_on, ok_off = scored(case, a), scored(case, b)
        row["on"] += ok_on
        row["off"] += ok_off
        if ok_on and not ok_off:
            row["fixed"].append((case, b, a))
        if ok_off and not ok_on:
            row["broken"].append((case, b, a))
    print(f"{'kind':8} {'set':10} {'mode':9} {'n':>5} {'off%':>7} {'on%':>7} {'fixed':>6} {'broken':>6}")
    for (kind, set_name, mode), row in sorted(groups.items()):
        n = row["n"]
        print(f"{kind:8} {set_name:10} {mode:9} {n:5d} {100 * row['off'] / n:7.1f} {100 * row['on'] / n:7.1f} "
              f"{len(row['fixed']):6d} {len(row['broken']):6d}")
    if args.examples:
        for (kind, set_name, mode), row in sorted(groups.items()):
            for label in ("fixed", "broken"):
                for case, before, after in row[label][:args.examples]:
                    print(f"  {label:6} [{kind} {set_name} {mode}] {case['text']}: {before} -> {after}")
    print(f"\n{len(cases)} traces x 2, offline, {args.bin}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
