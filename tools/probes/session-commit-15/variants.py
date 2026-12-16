"""Part 15: commit revision on toneless, partial-tone and slipped input.

The slip generator of `tools/probes/slip-recovery/eval_recovery.py` (as in
Part 14's `forgiving.py`, seed 140014) on the Part 13 development clauses
(rebuilt v3-dev + v4-dev): toned / partial / bare x clean, neighbor,
transpose, delete, insert, wrong tone. Every variant is typed through the
Session and committed with Return, no picks, once with commit revision off
(`MISSTYPE_COMMIT_REVISE_MARGIN=inf`) and once as built. Prints exact commits
and fixes / breaks per row, plus the panel typist's picks and unreachable
counts on bare clean / neighbor (the `forgiving.py` sessions).

  MISSTYPE_RESOURCES=... MISSTYPE_WORD_LM=Resources/word_model.bin \\
  MISSTYPE_WORD_LM_WEIGHT=0.5 python3 tools/probes/session-commit-15/variants.py
"""
from __future__ import annotations

import json
import os
import random
import subprocess
import sys
from collections import defaultdict
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path

ROOT = Path(__file__).resolve().parents[3]
sys.path.insert(0, str(ROOT / "tools/probes/slip-recovery"))
import eval_recovery as er  # noqa: E402

BIN = ROOT / "core-zig/zig-out/bin/misstype-dev"
SPLITS = [ROOT / ".cache/ranking-v3-dev/confirmation.jsonl", ROOT / ".cache/ranking-v4-dev/confirmation.jsonl"]
SEED = 140014
JOBS = 8


def load():
    cases = []
    for path in SPLITS:
        for line in path.read_text(encoding="utf-8").splitlines():
            doc, _, text, reading = json.loads(line)
            rng = random.Random(f"{SEED}{doc}")
            for name, keys in er.variants_with_insert(reading, rng).items():
                cases.append((name, keys, text))
    return cases


def sessions(lines, env, extra=()):
    def batch(group):
        out = subprocess.run([str(BIN), "--session-batch", "-", *extra], input="".join(g + "\n" for g in group),
                             capture_output=True, text=True, check=True, env=env).stdout.splitlines()
        assert len(out) == len(group)
        return [json.loads(o) for o in out]

    size = max(1, -(-len(lines) // JOBS))
    with ThreadPoolExecutor(JOBS) as pool:
        return [r for rs in pool.map(batch, [lines[i:i + size] for i in range(0, len(lines), size)]) for r in rs]


def main():
    if not os.environ.get("MISSTYPE_WORD_LM"):
        raise SystemExit("set MISSTYPE_WORD_LM (and _WEIGHT=0.5) to the app's word_model.bin")
    cases = load()
    off = dict(os.environ, MISSTYPE_COMMIT_REVISE_MARGIN="inf")
    on = dict(os.environ)
    on.pop("MISSTYPE_COMMIT_REVISE_MARGIN", None)
    plain = [k + "⏎" for _, k, _ in cases]
    res = {name: sessions(plain, env) for name, env in (("off", off), ("on", on))}
    rows = defaultdict(lambda: [0, 0, 0, 0, 0])  # n, exact off, exact on, fix, break
    for (mode, _, ref), a, b in zip(cases, res["off"], res["on"]):
        r = rows[mode]
        r[0] += 1
        r[1] += a["final"] == ref
        r[2] += b["final"] == ref
        r[3] += a["final"] != ref and b["final"] == ref
        r[4] += a["final"] == ref and b["final"] != ref
    print(f"{'variant':22} {'n':>5} {'off':>6} {'on':>6}  fix/break  (Return, no picks)")
    for mode in sorted(rows):
        n, x0, x1, f, b = rows[mode]
        print(f"{mode:22} {n:5} {x0:6} {x1:6}  +{f}/-{b}")
    tot = [sum(r[i] for r in rows.values()) for i in range(5)]
    print(f"{'all':22} {tot[0]:5} {tot[1]:6} {tot[2]:6}  +{tot[3]}/-{tot[4]}")
    # Panel typist (fixes by picks, then Return) on bare clean / neighbor.
    panel = [(m, k, t) for m, k, t in cases if m in ("bare/clean", "bare/neighbor")]
    lines = [f"{k}\t{t}" for _, k, t in panel]
    for name, env in (("off", off), ("on", on)):
        out = sessions(lines, env, ("--mixed-english", "--show"))
        picks = sum(r["picks"] for r, (_, _, t) in zip(out, panel) if r["final"] == t)
        unreach = sum(r["final"] != t for r, (_, _, t) in zip(out, panel))
        print(f"panel {name}: bare clean+neighbor n={len(panel)} unreachable {unreach} picks {picks}")


if __name__ == "__main__":
    main()
