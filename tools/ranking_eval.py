"""Paired ranking v1. Test requires the validation lock and refuses repeats."""
import argparse
from collections import defaultdict
from concurrent.futures import ThreadPoolExecutor
import json
import math
from pathlib import Path
import random
import re
import subprocess

import first_choice_eval as first
import probe_forgiving as slips
from ranking_split import BASE, ROOT, SEED, environment, partition, sha, stream

MODELS = {"base": BASE, "compact": Path(".cache/compact.bin"),
          "hard": ROOT / "hard.bin", "margin": ROOT / "margin.bin"}


def pairs(a, b):
    w = sum(y and not x for x, y in zip(a, b, strict=True))
    l = sum(x and not y for x, y in zip(a, b, strict=True))
    p = min(1., 2 * sum(math.comb(w + l, i) for i in range(min(w, l) + 1)) / (1 << (w + l)))
    return f"{w}/{l} p={p:.5g}"


def regression():
    rows = first.load_corpus() + first.load_cv_legacy(first.load_reverse_lexicon())
    assert len(rows) == 2462
    for mode in ("toned", "toneless", "partial_25", "typo_sub1", "typo_mixed1", "typo_tone1",
                 "bare_typo_sub1", "bare_typo_mixed1"):
        rng = random.Random(42)
        for _, ref, reading in rows if mode in ("toned", "toneless") else rows[:1462]:
            keys = slips.make_keys(reading, mode.removeprefix("bare_"), rng)
            if mode.startswith("bare_"):
                keys = keys.translate(str.maketrans("", "", "".join(slips.TONE_KEYS)))
            yield mode, keys, ref


def launch(name, args, data):
    binary = Path(".cache/compact" if name == "compact" else ".cache/base")
    return subprocess.run([binary, *args], input=data, capture_output=True, text=True,
                          check=True, env=environment(MODELS[name])).stdout


def evaluate(name, cases):
    def chunk(group):
        data = "".join(keys + "\n" for _, keys, _ in group)
        raw = launch(name, ["--decode-batch", "-", "--align"], data)
        blocks = [b for b in raw.split("\n\n") if b.strip()]
        rows = []
        for (mode, _, ref), block in zip(group, blocks, strict=True):
            _, _, body = block.partition("\n")
            texts = [line.split("\t")[0] for line in body.splitlines()]
            rank = texts.index(ref) + 1 if ref in texts else 0
            rows.append((mode, rank, texts[0] if texts else "", sha(body.encode())))
        data = "".join(f"{keys}\t{ref}\n" for mode, keys, ref in group
                       if mode in ("bare/clean", "bare/neighbor"))
        sessions = []
        if data:
            out = launch(name, ["--session-batch", "-", "--mixed-english", "--show"], data)
            for line in out.splitlines():
                row = json.loads(line)
                del row["ms"]
                sessions.append(row)
            assert len(sessions) == data.count("\n")
        return rows, sessions

    by_mode, sessions = defaultdict(list), []
    with ThreadPoolExecutor(6) as pool:
        for rows, batch in pool.map(chunk, [cases[i::6] for i in range(6)]):
            for mode, *result in rows:
                by_mode[mode].append(result)
            sessions.extend(batch)
    return by_mode, sessions


def report(name, base, run):
    if name == "compact" and base != run:
        raise ValueError("compact parity failure")
    hits = 0
    for mode, rows in run[0].items():
        exact = [r[0] == 1 for r in rows]
        if mode in ("bare/clean", "bare/neighbor"):
            hits += sum(exact)
        before = base[0][mode]
        print(name, mode, len(rows), *(sum(0 < r[0] <= k for r in rows) for k in (1, 4, 16)),
              pairs([r[0] == 1 for r in before], exact))
    drift = {pair: sum(any((x, y) in (tuple(pair), tuple(reversed(pair))) for x, y in zip(a[1], b[1]))
                       for key in run[0] for a, b in zip(base[0][key], run[0][key]) if len(a[1]) == len(b[1]))
             for pair in ("他她", "臺台")}
    sessions = run[1]
    lost = sum(s["unreachable"] for s in sessions)
    picks = sum(s["picks"] for s in sessions)
    print(name, "drift", drift, "sessions", len(sessions), "unreachable", lost, "picks", picks,
          "fix", sum(s["fix_keys"] for s in sessions),
          "switch", sum(bool(re.search("[A-Za-z]", s["before_fix"])) for s in sessions), flush=True)
    return lost, picks, -hits


def manifest(winner):
    return dict(winner=winner, seed=SEED, weights=[.5, .40, .15],
                files={k: sha(MODELS[k].read_bytes()) for k in ("base", winner, "compact")})


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("split", choices=("validation", "test", "regression"))
    split = parser.parse_args().split
    lock = ROOT / "locked.json"
    if split == "validation":
        if lock.exists():
            raise SystemExit("already locked")
        names = ["base", "compact", "hard", "margin"]
    else:
        frozen = json.loads(lock.read_text())
        assert frozen == manifest(frozen["winner"])
        names = list(frozen["files"])
        if split == "test":
            (ROOT / "test.started").touch(exist_ok=False)
    cases = list(regression()) if split == "regression" else [
        case for row in partition(split) for case in stream(row, False)]
    results = {}
    for name in names:
        run = evaluate(name, cases)
        if name == "base":
            base = run
        results[name] = report(name, base, run)
        (ROOT / f"{split}.{name}.json").write_text(json.dumps(run, ensure_ascii=False))
    if split == "validation":
        winner = min(("hard", "margin"), key=results.get)
        with lock.open("x") as f:
            json.dump(manifest(winner), f, indent=2)
        print(lock.read_text())


if __name__ == "__main__":
    main()
