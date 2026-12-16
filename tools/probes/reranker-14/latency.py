"""Interleaved per-key latency and peak memory A/B for word models (Part 14).

Types every key sequence of a synthetic bench file (first column, e.g. the
`bench_zh.tsv` workload of earlier parts) as one Session per line through
`misstype-dev --session-batch -`, once per model per round, alternating the
order each round (A B, B A, ...) so drift does not favor one side. Reports
per-key p50 / p95 / p99 / max over all rounds, and the largest macOS
`/usr/bin/time -l` peak memory footprint and max RSS per model.

  python3 tools/probes/reranker-14/latency.py BENCH.tsv base.bin new.bin --rounds 3
"""
from __future__ import annotations

import argparse
import json
import os
import re
import subprocess
from pathlib import Path

ROOT = Path(__file__).resolve().parents[3]
BIN = ROOT / "core-zig/zig-out/bin/misstype-dev"


def once(model: Path, data: str, mixed: bool):
    env = dict(os.environ, MISSTYPE_WORD_LM=str(model), MISSTYPE_WORD_LM_WEIGHT="0.5")
    cmd = ["/usr/bin/time", "-l", str(BIN), "--session-batch", "-"] + (["--mixed-english"] if mixed else [])
    p = subprocess.run(cmd, input=data, capture_output=True, text=True, env=env, check=True)
    ms = [m for line in p.stdout.splitlines() for m in json.loads(line)["ms"]]
    fp = re.search(r"(\d+)\s+peak memory footprint", p.stderr)
    rss = re.search(r"(\d+)\s+maximum resident set size", p.stderr)
    return ms, int(fp.group(1)) if fp else 0, int(rss.group(1)) if rss else 0


def q(xs, f):
    return xs[min(len(xs) - 1, int(f * len(xs)))]


def main():
    p = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    p.add_argument("bench", type=Path)
    p.add_argument("models", nargs="+", type=Path)
    p.add_argument("--rounds", type=int, default=3)
    p.add_argument("--mixed", action="store_true", help="--mixed-english")
    args = p.parse_args()
    data = "".join(line.split("\t")[0] + "\n" for line in args.bench.read_text().splitlines() if line.strip())
    acc = {m: {"ms": [], "fp": 0, "rss": 0} for m in args.models}
    for r in range(args.rounds):
        order = args.models if r % 2 == 0 else list(reversed(args.models))
        for m in order:
            ms, fp, rss = once(m, data, args.mixed)
            acc[m]["ms"] += ms
            acc[m]["fp"] = max(acc[m]["fp"], fp)
            acc[m]["rss"] = max(acc[m]["rss"], rss)
    for m in args.models:
        xs = sorted(acc[m]["ms"])
        print(f"{m.name:28} keys {len(xs):6d}  p50 {q(xs, .5):.4f}  p95 {q(xs, .95):.4f}  "
              f"p99 {q(xs, .99):.4f}  max {xs[-1]:.3f} ms  peak fp {acc[m]['fp'] / 1e6:.2f} MB  "
              f"max RSS {acc[m]['rss'] / 1e6:.2f} MB  ({'mixed on' if args.mixed else 'mixed off'})")


if __name__ == "__main__":
    main()
