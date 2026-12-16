"""Part 15 latency: Session per-key ms with commit revision off / on.

The Part 13 toned dev cases (`probe.py`), typed and committed with Return,
in interleaved rounds (off, on, off, on, ...) on one build. Prints per-key
p50 / p95 / p99 over all keys, over Return alone (where the extra decode
runs), and the full-sentence `--decode-batch` latency for reference.

  MISSTYPE_RESOURCES=... MISSTYPE_WORD_LM=Resources/word_model.bin \\
  MISSTYPE_WORD_LM_WEIGHT=0.5 python3 tools/probes/session-commit-15/latency.py --rounds 3
"""
from __future__ import annotations

import argparse
import json
import os
import subprocess
import sys
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path

ROOT = Path(__file__).resolve().parents[3]
sys.path.insert(0, str(ROOT / "tools/probes/homophone-diag"))
import diag  # noqa: E402


def pct(xs, q):
    xs = sorted(xs)
    return xs[min(len(xs) - 1, int(q * len(xs)))]


def run(cases, env, jobs):
    def batch(group):
        out = subprocess.run([str(diag.BIN), "--session-batch", "-"], input="".join(c["keys"] + "⏎\n" for c in group),
                             capture_output=True, text=True, check=True, env=env).stdout.splitlines()
        return [json.loads(o)["ms"] for o in out]

    with ThreadPoolExecutor(jobs) as pool:
        return [m for ms in pool.map(batch, diag.chunks(cases, jobs)) for m in ms]


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--rounds", type=int, default=3)
    ap.add_argument("--jobs", type=int, default=4)
    args = ap.parse_args()
    cases = diag.load_cases(["v3-dev", "v4-dev", "corpus", "cv-legacy"])
    base = diag.environment("app")
    envs = {"off": dict(base, MISSTYPE_COMMIT_REVISE_MARGIN="inf"), "on": dict(base)}
    envs["on"].pop("MISSTYPE_COMMIT_REVISE_MARGIN", None)
    keys = {k: [] for k in envs}
    ret = {k: [] for k in envs}
    for _ in range(args.rounds):
        for name, env in envs.items():
            for ms in run(cases, env, args.jobs):
                keys[name].extend(ms[:-1])
                ret[name].append(ms[-1])
    for name in envs:
        k, r = keys[name], ret[name]
        print(f"{name:3}: per-key (n={len(k)}) p50 {pct(k, .5):.3f} p95 {pct(k, .95):.3f} p99 {pct(k, .99):.3f} ms; "
              f"Return (n={len(r)}) p50 {pct(r, .5):.3f} p95 {pct(r, .95):.3f} p99 {pct(r, .99):.3f}; "
              f"all keys p50 {pct(k + r, .5):.3f} p95 {pct(k + r, .95):.3f}")
    dec = [ms for ms, _ in diag.decode(cases, "app", args.jobs)]
    print(f"full-sentence decode (n={len(dec)}) p50 {pct(dec, .5):.3f} p95 {pct(dec, .95):.3f} p99 {pct(dec, .99):.3f} ms")


if __name__ == "__main__":
    main()
