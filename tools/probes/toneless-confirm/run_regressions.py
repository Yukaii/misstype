"""Run typing_eval (model-on paired + checked-in baseline comparison), typo_reach, and historical regression suite."""
import argparse
from collections import defaultdict
import json
import os
from pathlib import Path
import random
import subprocess
import sys

sys.path.insert(0, str(Path("tools").resolve()))
sys.path.insert(0, str(Path(__file__).resolve().parent))
import first_choice_eval  # noqa: E402
import ranking_eval  # noqa: E402
import typing_eval  # noqa: E402
import typo_reach  # noqa: E402
import eval_confirm as ec  # noqa: E402


def run_typing_and_reach(out_dir, name, binary, overrides):
    for key in list(os.environ):
        if key.startswith("MISSTYPE_"):
            del os.environ[key]
    os.environ.update(ec.env_for(overrides))
    typing_eval.BIN = first_choice_eval.APP_BIN = binary
    cases = typing_eval.build_cases(["dev", "holdout", "mixed-dev", "mixed-holdout"],
                                    2, list(typing_eval.ENGLISH_METHODS))
    typing_eval.run(cases, 6)
    summary, per_case = typing_eval.score(cases)
    typing_eval.save(out_dir / f"{name}.te", {"build": "fast"}, summary, per_case)

    rng = random.Random(7)
    z2k = typo_reach.misstype_dev.zhuyin_to_key()
    words = typo_reach.common_words(typo_reach.resources() / "lexicon.tsv", 400)
    rows = typo_reach.run([c for reading, text in words for c in typo_reach.typo_cases(reading, text, rng, z2k)], binary)
    (out_dir / f"{name}.reach").write_text("".join(json.dumps(r, ensure_ascii=False) + "\n" for r in rows))


def run_historical(out_dir, name, binary, overrides):
    cases = list(ranking_eval.regression())
    res = ec.eval_binary(binary, cases, overrides=overrides, sessions=False)[0]
    (out_dir / f"{name}.hist.json").write_text(json.dumps(res, ensure_ascii=False))
    return res


def print_paired_te(title, before_data, after_data, label):
    before = before_data["cases"]
    after = after_data["cases"]
    assert before.keys() == after.keys() and len(before) == 12600

    groups = defaultdict(list)
    for key in before:
        track, persona, _, ref = key.split("|", 3)
        group = track.split(":")[0]
        for tag in {group, track, group + "/" + persona, track + "/" + persona}:
            groups[tag].append((len(ref), before[key], after[key]))

    print(f"\n=== {title} (12,600 cases, 2 seeds) ===")
    print(f"{'group':38} {'N':>5} {'base (ex,pck,fix,unr)':>26} {f'{label} (ex,pck,fix,unr)':>26} {'W/L p':>18}")
    for tag, rows in sorted(groups.items()):
        def vals(i):
            reached = [(row[0], row[i]) for row in rows if row[i]["reached"]]
            return (sum(row[i]["exact"] for row in rows),
                    round(100 * sum(r["picks"] for _, r in reached) / sum(n for n, _ in reached), 3),
                    round(sum(r["fix_keys"] for _, r in reached) / len(reached), 3),
                    len(rows) - len(reached))
        w, l, p = ec.mcnemar([r["exact"] for _, r, _ in rows], [r["exact"] for _, _, r in rows])
        print(f"{tag:38} {len(rows):5d} {str(vals(1)):>26} {str(vals(2)):>26} {w}/{l} p={p:.4g}")

    both_reached = [k for k in before if before[k]["reached"] and after[k]["reached"]]
    print("picks fewer/more (all):",
          sum(after[k]["picks"] < before[k]["picks"] for k in before),
          sum(after[k]["picks"] > before[k]["picks"] for k in before))
    print("picks fewer/more (both reached):",
          sum(after[k]["picks"] < before[k]["picks"] for k in both_reached),
          sum(after[k]["picks"] > before[k]["picks"] for k in both_reached))
    print("total picks reached base -> cand (zh):",
          sum(before[k]["picks"] for k in before if k.startswith("zh|") and before[k]["reached"]), "->",
          sum(after[k]["picks"] for k in after if k.startswith("zh|") and after[k]["reached"]))
    print("total picks reached base -> cand (mixed):",
          sum(before[k]["picks"] for k in before if k.startswith("mixed") and before[k]["reached"]), "->",
          sum(after[k]["picks"] for k in after if k.startswith("mixed") and after[k]["reached"]))
    newly_r = [k for k in before if after[k]["reached"] and not before[k]["reached"]]
    lost_r = [k for k in before if before[k]["reached"] and not after[k]["reached"]]
    print(f"newly reachable / lost reachable: {len(newly_r)} / {len(lost_r)}")
    if lost_r:
        print("lost reachable cases:", lost_r)

    for split in ("dev", "holdout", "mixed-dev", "mixed-holdout"):
        print(f"summary ALL | {split:13}: base={before_data['summary'][f'ALL | {split}']}  {label}={after_data['summary'][f'ALL | {split}']}")


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--base-bin", type=Path, default=Path(".cache/base-dev"))
    ap.add_argument("--bin", type=Path, default=Path(".cache/ts-dev"))
    ap.add_argument("--label", default="h1h2-fast")
    ap.add_argument("--env", action="append", default=[])
    ap.add_argument("--out-dir", type=Path, default=Path(".cache/reg_v5"))
    ap.add_argument("--baseline-json", type=Path, default=Path("tools/baseline/typing_eval.json"))
    ap.add_argument("--skip-hist", action="store_true")
    args = ap.parse_args()

    out_dir = args.out_dir
    out_dir.mkdir(parents=True, exist_ok=True)
    overrides = dict(item.split("=", 1) for item in args.env)

    if not (out_dir / "base.te").exists():
        print("Running typing_eval + typo_reach for base (model on)...", flush=True)
        run_typing_and_reach(out_dir, "base", args.base_bin.resolve(), {})
    if not args.skip_hist and not (out_dir / "base.hist.json").exists():
        print("Running historical regression suite for base...", flush=True)
        run_historical(out_dir, "base", args.base_bin.resolve(), {})

    print(f"Running typing_eval + typo_reach for {args.label} (model on)...", flush=True)
    run_typing_and_reach(out_dir, args.label, args.bin.resolve(), overrides)
    if not args.skip_hist:
        print(f"Running historical regression suite for {args.label}...", flush=True)
        run_historical(out_dir, args.label, args.bin.resolve(), overrides)

    before_data = json.loads((out_dir / "base.te").read_text())
    after_data = json.loads((out_dir / f"{args.label}.te").read_text())
    print_paired_te(f"TYPING_EVAL PAIRED (MODEL ON): {args.label} vs base", before_data, after_data, args.label)

    if args.baseline_json.exists():
        bl_data = json.loads(args.baseline_json.read_text())
        print_paired_te(f"TYPING_EVAL (MODEL ON) vs {args.baseline_json}", bl_data, after_data, args.label)

        # Also run stock typing_eval.py CLI directly against --baseline (default env, model off)
        env_clean = {k: v for k, v in os.environ.items() if not k.startswith("MISSTYPE_")}
        env_clean["MISSTYPE_RESOURCES"] = str(Path("dist/MisstypeIME.app/Contents/Resources").resolve())
        print(f"\n=== TYPING_EVAL CLI (default/model-off) --baseline {args.baseline_json} ===", flush=True)
        proc = subprocess.run(
            [sys.executable, "tools/typing_eval.py", "--bin", str(args.bin.resolve()),
             "--baseline", str(args.baseline_json), "--save", str(out_dir / f"{args.label}.nomodel.te")],
            env=env_clean, capture_output=True, text=True, check=True,
        )
        print(proc.stdout, flush=True)
        nomodel_data = json.loads((out_dir / f"{args.label}.nomodel.te").read_text())
        print_paired_te(f"TYPING_EVAL (MODEL OFF) vs {args.baseline_json}", bl_data, nomodel_data, args.label)

    old_r = [json.loads(s) for s in (out_dir / "base.reach").read_text().splitlines()]
    new_r = [json.loads(s) for s in (out_dir / f"{args.label}.reach").read_text().splitlines()]
    print(f"\n=== TYPO_REACH: {args.label} (400 words x 7 classes = 2,800 cases) ===")
    for cls in typo_reach.CLASSES:
        bu = typo_reach.unreachable(old_r)[cls]
        nu = typo_reach.unreachable(new_r)[cls]
        w, l, p = ec.mcnemar([r["reached"] for r in old_r if r["cls"] == cls],
                             [r["reached"] for r in new_r if r["cls"] == cls])
        print(f"  {cls:16} unreach: {bu:3d} -> {nu:3d}  W/L={w}/{l} p={p:.4g}")

    if not args.skip_hist:
        bh = json.loads((out_dir / "base.hist.json").read_text())
        lh = json.loads((out_dir / f"{args.label}.hist.json").read_text())
        print(f"\n=== HISTORICAL REGRESSION CHECKS: {args.label} ===")
        for mode in ("toned", "toneless", "partial_25", "typo_sub1", "typo_mixed1", "typo_tone1",
                     "bare_typo_sub1", "bare_typo_mixed1"):
            br, rr = bh[mode], lh[mode]
            b1, b4, b16 = (sum(0 < r[0] <= k for r in br) for k in (1, 4, 16))
            c1, c4, c16 = (sum(0 < r[0] <= k for r in rr) for k in (1, 4, 16))
            w1, l1, p1 = ec.mcnemar([r[0] == 1 for r in br], [r[0] == 1 for r in rr])
            w16, l16, p16 = ec.mcnemar([0 < r[0] <= 16 for r in br], [0 < r[0] <= 16 for r in rr])
            print(f"  {mode:18} base={b1}/{b4}/{b16}  {args.label}={c1}/{c4}/{c16}  W/L@1={w1}/{l1} p={p1:.4g}  W/L@16={w16}/{l16} p={p16:.4g}")
        rows_all = first_choice_eval.load_corpus() + first_choice_eval.load_cv_legacy(first_choice_eval.load_reverse_lexicon())
        for mode in ("toned", "toneless"):
            for grp in ("corpus:dev", "corpus:holdout", "cv-legacy"):
                idxs = [i for i, (g, _, _) in enumerate(rows_all) if g == grp]
                b1 = sum(bh[mode][i][0] == 1 for i in idxs)
                c1 = sum(lh[mode][i][0] == 1 for i in idxs)
                b16 = sum(0 < bh[mode][i][0] <= 16 for i in idxs)
                c16 = sum(0 < lh[mode][i][0] <= 16 for i in idxs)
                print(f"  {mode:8} {grp:15} (n={len(idxs):4d}): @1 {b1}->{c1} ({c1-b1:+d})  @16 {b16}->{c16} ({c16-b16:+d})")


if __name__ == "__main__":
    main()
