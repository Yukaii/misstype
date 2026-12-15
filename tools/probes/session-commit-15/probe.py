"""Part 15: does the Session's Return commit match a full decode of the keys?

Same cases and configuration as Part 13 (`homophone-diag/diag.py`): every
dev sentence typed cleanly with every tone key, then Return, through the real
Session (`--session-batch`, no picks), and the same keys decoded once
(`--decode-batch`, app configuration). Each case lands in one bucket:

  agree      commit == decode top (right or wrong)
  dec_right  decode top == reference, commit differs (Session loses it)
  com_right  commit == reference, decode top differs (Session saves it)
  both_wrong commit != decode top, neither is the reference

`--variant NAME=ENV,ENV` runs the Session again with extra environment
variables (e.g. `nosettle=MISSTYPE_NO_SETTLE`) and prints fixes / breaks
against the baseline Session per split. Splits are by sentence hash: dev-A
(about 3/4, used to choose) and dev-B (held back, printed only with
`--show-b`). Per-case JSON (corpus text) goes to `--save` under `.cache/`.

  MISSTYPE_RESOURCES=... MISSTYPE_WORD_LM=Resources/word_model.bin \\
  MISSTYPE_WORD_LM_WEIGHT=0.5 python3 tools/probes/session-commit-15/probe.py \\
    --variant nosettle=MISSTYPE_NO_SETTLE --save .cache/session-15/probe.json

The baseline Session is the build as run; compare against the change with
`MISSTYPE_COMMIT_REVISE_MARGIN=inf` set for the whole run, and the variant
`--variant on=MISSTYPE_COMMIT_REVISE_MARGIN=1`.
"""
from __future__ import annotations

import argparse
import hashlib
import json
import sys
import time
from collections import Counter
from pathlib import Path

ROOT = Path(__file__).resolve().parents[3]
sys.path.insert(0, str(ROOT / "tools/probes/homophone-diag"))
import diag  # noqa: E402


def split_of(text: str) -> str:
    """dev-B is sentences whose SHA-1 byte 0 is below 64 (about 1/4)."""
    return "B" if hashlib.sha1(text.encode()).digest()[0] < 64 else "A"


def bucket(ref: str, commit: str, top: str) -> str:
    if commit == top:
        return "agree"
    if top == ref:
        return "dec_right"
    if commit == ref:
        return "com_right"
    return "both_wrong"


def summary(cases, commits, tops, part):
    rows = [(c, m, t) for c, m, t in zip(cases, commits, tops) if part in ("all", split_of(c["text"]))]
    n = len(rows)
    exact = sum(m == c["text"] for c, m, _ in rows)
    b = Counter(bucket(c["text"], m, t) for c, m, t in rows)
    return n, exact, b


def main() -> None:
    ap = argparse.ArgumentParser()
    ap.add_argument("--sets", default="v3-dev,v4-dev,corpus,cv-legacy")
    ap.add_argument("--jobs", type=int, default=8)
    ap.add_argument("--variant", action="append", default=[], help="NAME=VAR[=VALUE],VAR...")
    ap.add_argument("--show-b", action="store_true", help="also print the held-back dev-B split")
    ap.add_argument("--split", action="append", default=[],
                    help="NAME=PATH: extra split jsonl (reference only, e.g. symlinked sealed splits); "
                         "use NAME in --sets")
    ap.add_argument("--by-set", action="store_true", help="print exact off/on per set (all rows)")
    ap.add_argument("--save")
    args = ap.parse_args()

    for spec in args.split:
        name, _, path = spec.partition("=")
        diag.SPLITS[name] = Path(path)
    cases = diag.load_cases(args.sets.split(","))
    t0 = time.time()
    base, base_ms = diag.session(cases, args.jobs)
    t_session = time.time() - t0
    t0 = time.time()
    decoded = diag.decode(cases, "app", args.jobs)
    t_decode = time.time() - t0
    tops = [c[0][0] if c else "" for _, c in decoded]
    parts = ["A", "B", "all"] if args.show_b else ["A"]

    def report(name, commits, ms):
        print(f"== {name}")
        for part in parts:
            n, exact, b = summary(cases, commits, tops, part)
            print(f"  dev-{part:3} n={n:5} exact {exact:5} ({100 * exact / n:5.2f} %)  "
                  f"agree {b['agree']:5}  dec_right {b['dec_right']:3}  com_right {b['com_right']:3}  "
                  f"both_wrong {b['both_wrong']:3}")
        ms = sorted(ms)
        if ms:
            print(f"  per-key ms p50 {ms[len(ms) // 2]:.3f} p95 {ms[int(len(ms) * 0.95)]:.3f}")

    report("baseline Session", base, base_ms)
    dms = sorted(ms for ms, _ in decoded)
    print(f"  full decode ms p50 {dms[len(dms) // 2]:.3f} p95 {dms[int(len(dms) * 0.95)]:.3f}; "
          f"wall session {t_session:.1f}s decode {t_decode:.1f}s")
    out = {"cases": [dict(set=c["set"], text=c["text"], keys=c["keys"], split=split_of(c["text"]),
                          base=m, top=t) for c, m, t in zip(cases, base, tops)]}
    for spec in args.variant:
        name, _, vars_ = spec.partition("=")
        env = diag.environment("app")
        for v in vars_.split(","):
            k, _, val = v.partition("=")
            env[k] = val or "1"
        commits, ms = diag.session(cases, args.jobs, env=env)
        report(name, commits, ms)
        for part in parts:
            fix = brk = 0
            for c, m0, m1 in zip(cases, base, commits):
                if part != "all" and split_of(c["text"]) != part:
                    continue
                fix += m0 != c["text"] and m1 == c["text"]
                brk += m0 == c["text"] and m1 != c["text"]
            print(f"  dev-{part:3} vs baseline: +{fix} / -{brk} (net {fix - brk:+d})")
        if args.by_set:
            for name in dict.fromkeys(c["set"] for c in cases):
                rows = [(c, m0, m1) for c, m0, m1 in zip(cases, base, commits) if c["set"] == name]
                x0 = sum(m0 == c["text"] for c, m0, _ in rows)
                x1 = sum(m1 == c["text"] for c, _, m1 in rows)
                fix = sum(m0 != c["text"] and m1 == c["text"] for c, m0, m1 in rows)
                brk = sum(m0 == c["text"] and m1 != c["text"] for c, m0, m1 in rows)
                print(f"  {name:10} n={len(rows):5} exact {x0} -> {x1} (+{fix} / -{brk})")
        for row, m in zip(out["cases"], commits):
            row[name] = m
    if args.save:
        Path(args.save).parent.mkdir(parents=True, exist_ok=True)
        Path(args.save).write_text(json.dumps(out, ensure_ascii=False, indent=0), encoding="utf-8")


if __name__ == "__main__":
    main()
