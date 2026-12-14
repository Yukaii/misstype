"""Evaluate a config across all three spent dev splits (v1-val + v2 + v3 = 2,688 docs)."""
import argparse
import json
from pathlib import Path
import re
import sys

sys.path.insert(0, str(Path(__file__).resolve().parent))
import eval_search as es  # noqa: E402

DEV_SPLITS = (
    ("v1-val", Path(".cache/v1_val_base.json")),
    ("v2", Path(".cache/v2_base.json")),
    ("v3", Path(".cache/v3_base.json")),
)


def sstats(ss):
    return (
        sum(s["unreachable"] for s in ss),
        sum(s["picks"] for s in ss),
        sum(s["fix_keys"] for s in ss),
        sum(bool(re.search("[A-Za-z]", s["before_fix"])) for s in ss),
    )


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--bin", type=Path, default=Path(".cache/ts-dev"))
    ap.add_argument("--label", required=True)
    ap.add_argument("--env", action="append", default=[])
    ap.add_argument("--out-dir", type=Path, default=Path(".cache/dev_runs"))
    args = ap.parse_args()

    overrides = dict(item.split("=", 1) for item in args.env)
    args.out_dir.mkdir(parents=True, exist_ok=True)

    comb_base = ({f"{m}/{e}": [] for m in es.MODES for e in es.EDITS}, [])
    comb_run = ({f"{m}/{e}": [] for m in es.MODES for e in es.EDITS}, [])
    per_split_clean = {}

    for split, bcache in DEV_SPLITS:
        cases, _ = es.load_cases(split)
        base = tuple(json.loads(bcache.read_text()))
        run = es.eval_binary(args.bin, cases, overrides=overrides)
        (args.out_dir / f"{args.label}_{split}.json").write_text(json.dumps(run, ensure_ascii=False))
        for k in comb_base[0]:
            comb_base[0][k].extend(base[0][k])
            comb_run[0][k].extend(run[0][k])
        comb_base[1].extend(base[1])
        comb_run[1].extend(run[1])
        br, rr = base[0]["bare/clean"], run[0]["bare/clean"]
        b1 = sum(r[0] == 1 for r in br)
        c1 = sum(r[0] == 1 for r in rr)
        b16 = sum(0 < r[0] <= 16 for r in br)
        c16 = sum(0 < r[0] <= 16 for r in rr)
        per_split_clean[split] = (c1 - b1, c16 - b16)

    es.summarize(f"{args.label} [COMBINED DEV v1-val+v2+v3, N=2688]", comb_base, comb_run)
    print(
        "  per-split bare/clean d@1 / d@16: "
        + "  ".join(f"{s}={d1:+d}/{d16:+d}" for s, (d1, d16) in per_split_clean.items()),
        flush=True,
    )


if __name__ == "__main__":
    main()
