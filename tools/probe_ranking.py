"""Summarize strict ranks and inspect alignment changes on our first-choice sets.

Run with a first_choice_eval --save file. --dump replays those same cases with
--align under the current model, verifies the ranks, and saves the N-best lists
for probe_teacher.py. The per-case dump is local only.
"""
import argparse
import json
import subprocess
from collections import Counter
from pathlib import Path

from first_choice_eval import APP_BIN, decode_chunk, keys_for
from nbest_rerank import parse_decode_align


def category(reference, winner):
    a, b = reference["text"], winner["text"]
    if len(a) != len(b):
        return "length"
    changes = [x + y for x, y in zip(a, b) if x != y]
    if all(set(pair) == set("臺台") for pair in changes):
        return "臺台"
    if all(set(pair) <= set("她他它牠祂") or set(pair) <= set("你妳") for pair in changes):
        return "pronoun"
    if all(set(pair) <= set("的得地") or set(pair) <= set("在再") for pair in changes):
        return "particle"
    if list(map(len, reference["words"])) != list(map(len, winner["words"])):
        return "boundary"
    if len(changes) == 1:
        return "single" if reference["repairs"] == winner["repairs"] == 0 else "single+repair"
    return "multi"


def local_window(row, reference, winner):
    """Clip to the changed word and two surrounding words on either side."""
    words = reference["words"]
    index = next(i for i, word in enumerate(words) if word != winner["words"][i])
    start = sum(map(len, words[:max(index - 2, 0)]))
    end = sum(map(len, words[:index + 3]))
    if start == 0 and end == len(row["text"]):
        return None
    syllables = row["reading"].split()
    if len(syllables) != len(row["text"]):
        return None
    keys = keys_for(" ".join(syllables[start:end]), row["mode"] == "toned")
    return keys, row["text"][start:end], winner["text"][start:end]


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("baseline", type=Path)
    parser.add_argument("--dump", type=Path)
    parser.add_argument("--compare", type=Path, nargs="+", default=[])
    args = parser.parse_args()
    rows = json.loads(args.baseline.read_text())["cases"]
    for path in [args.baseline, *args.compare]:
        cases = json.loads(path.read_text())["cases"]
        if any(a[k] != b[k] for a, b in zip(rows, cases, strict=True)
               for k in ("mode", "text", "reading", "group")):
            raise ValueError(f"{path}: different cases or order")
        for mode in ("toned", "toneless"):
            pairs = [(a["rank"], b["rank"]) for a, b in zip(rows, cases, strict=True)
                     if a["mode"] == mode]
            rates = [round(100 * sum(0 < b <= k for _, b in pairs) / len(pairs), 2)
                     for k in (1, 4, 16)]
            print(path.stem, mode, len(pairs), rates, "wins", sum(a != 1 == b for a, b in pairs),
                  "losses", sum(a == 1 != b for a, b in pairs))
    if not args.dump:
        return
    keys = [keys_for(r["reading"], r["mode"] == "toned") for r in rows]
    out = subprocess.run([APP_BIN, "--decode-batch", "-", "--align"], check=True,
                         text=True, input="\n".join(keys) + "\n", stdout=subprocess.PIPE).stdout
    counts, windows = {}, {}
    for row, block in zip(rows, out.strip().split("\n\n"), strict=True):
        cs, _ = parse_decode_align(block)
        rank = next((i for i, c in enumerate(cs, 1) if c["text"] == row["text"]), 0)
        if cs[0]["text"] != row["top"] or rank != row["rank"]:
            raise ValueError("replay differs from the saved model")
        if 1 < rank <= 16:
            group = row["mode"], row["group"]
            kind = category(cs[rank - 1], cs[0])
            counts.setdefault(group, Counter())[kind] += 1
            if kind == "single":
                window = local_window(row, cs[rank - 1], cs[0])
                if window:
                    windows.setdefault(row["mode"], []).append(window)
    args.dump.write_text(out)
    for group, count in sorted(counts.items()):
        print(group, count.total(), count)
    for mode, probes in windows.items():
        clipped = decode_chunk([key for key, _, _ in probes])
        changes = Counter()
        for (_, gold, wrong), (texts, _) in zip(probes, clipped, strict=True):
            if gold not in texts or wrong not in texts:
                changes["missing"] += 1
            elif texts.index(gold) < texts.index(wrong):
                changes["reversed"] += 1
            else:
                changes["still wrong"] += 1
        print(mode, "two-word context", len(probes), changes)


if __name__ == "__main__":
    main()
