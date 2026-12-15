"""Forgiving-input regression check for a new reranker on dev clauses (Part 14).

Reuses the slip generator and decode/session evaluation of
`tools/probes/slip-recovery/eval_recovery.py` (toned / partial / bare x clean,
neighbor, transpose, delete, insert, wrong tone; bare clean+neighbor sessions)
on the Part 13 development clauses (rebuilt v3-dev + v4-dev, 2,048 docs)
instead of the used v1/v2 splits. Same binary, two word models.

  python3 tools/probes/reranker-14/forgiving.py BASE.bin NEW.bin [--save-base .cache/p14/forg_base.json]
"""
from __future__ import annotations

import argparse
import json
import os
import random
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parents[3]
os.chdir(ROOT)
sys.path.insert(0, str(ROOT / "tools/probes/slip-recovery"))
import eval_recovery as er  # noqa: E402

BIN = ROOT / "core-zig/zig-out/bin/misstype-dev"
SPLITS = [ROOT / ".cache/ranking-v3-dev/confirmation.jsonl", ROOT / ".cache/ranking-v4-dev/confirmation.jsonl"]
SEED = 140014


def load():
    cases = []
    for path in SPLITS:
        for line in path.read_text(encoding="utf-8").splitlines():
            doc, _, text, reading = json.loads(line)
            rng = random.Random(f"{SEED}{doc}")
            for name, keys in er.variants_with_insert(reading, rng).items():
                cases.append((name, keys, text))
    return cases


def run(model: Path, cases):
    resources = os.environ.get("MISSTYPE_RESOURCES") or str(ROOT / ".cache/resources")
    er.MODEL = model.resolve()
    return er.eval_binary(BIN, cases, overrides={"MISSTYPE_RESOURCES": resources})


def main():
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument("base", type=Path)
    p.add_argument("new", type=Path, nargs="+")
    p.add_argument("--base-cache", type=Path)
    args = p.parse_args()
    cases = load()
    if args.base_cache and args.base_cache.exists():
        base = tuple(json.loads(args.base_cache.read_text()))
    else:
        base = run(args.base, cases)
        if args.base_cache:
            args.base_cache.write_text(json.dumps(base, ensure_ascii=False))
        base = tuple(json.loads(json.dumps(base, ensure_ascii=False)))
    for m in args.new:
        new = tuple(json.loads(json.dumps(run(m, cases), ensure_ascii=False)))
        er.summarize(f"{m.name} vs {args.base.name} ({len(cases)} decodes)", base, new)


if __name__ == "__main__":
    main()
