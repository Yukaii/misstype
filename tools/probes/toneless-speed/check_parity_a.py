"""Parity Gate A: exhaustive dev byte-parity verification of optimized build vs locked (07131cb) and e463141."""
import argparse
import json
import os
from pathlib import Path
import subprocess
import sys

sys.path.insert(0, str(Path("tools/probes/toneless-order").resolve()))
import eval_dev  # noqa: E402


def compare_eval(name: str, got, ref):
    g_m, g_s = got
    r_m, r_s = ref
    assert set(g_m.keys()) == set(r_m.keys()), f"{name}: mode keys differ"
    dec_diffs = 0
    for mode in sorted(g_m.keys()):
        for i, (gr, rr) in enumerate(zip(g_m[mode], r_m[mode], strict=True)):
            if gr != rr:
                if dec_diffs < 5:
                    print(f"  DECODE DIFF {name} {mode}[{i}]: got={gr} ref={rr}", flush=True)
                dec_diffs += 1
    sess_diffs = 0
    for i, (gs, rs) in enumerate(zip(g_s, r_s, strict=True)):
        if gs != rs:
            if sess_diffs < 5:
                print(f"  SESS DIFF {name} [{i}]: got={gs} ref={rs}", flush=True)
            sess_diffs += 1
    print(f"  {name:34} decodes={sum(len(v) for v in g_m.values()):6d} (diffs={dec_diffs})  sessions={len(g_s):5d} (diffs={sess_diffs})", flush=True)
    return dec_diffs, sess_diffs


def run_typing_eval(binary: Path, out_path: Path, model_on: bool, extra_env=None):
    env = {k: v for k, v in os.environ.items() if not k.startswith("MISSTYPE_")}
    env["MISSTYPE_DEV"] = str(binary.resolve())
    env["MISSTYPE_RESOURCES"] = str(Path("dist/MisstypeIME.app/Contents/Resources").resolve())
    if model_on:
        env["MISSTYPE_WORD_LM"] = str(Path("Resources/word_model.bin").resolve())
        env["MISSTYPE_WORD_LM_WEIGHT"] = "0.5"
    else:
        env["MISSTYPE_NO_WORD_MODEL"] = "1"
    if extra_env:
        env.update(extra_env)
    cmd = ["python3", "tools/typing_eval.py", "--bin", str(binary.resolve()), "--save", str(out_path)]
    p = subprocess.run(cmd, capture_output=True, text=True, env=env, check=True)
    return p.stdout


def compare_typing_json(label: str, a_path: Path, b_path: Path):
    a = json.loads(a_path.read_text())
    b = json.loads(b_path.read_text())
    # Compare every case record except timing fields if present
    def strip_ms(obj):
        if isinstance(obj, dict):
            return {k: strip_ms(v) for k, v in obj.items() if k not in ("ms", "elapsed_s", "p95_ms", "mean_ms")}
        if isinstance(obj, list):
            return [strip_ms(x) for x in obj]
        return obj
    sa, sb = strip_ms(a), strip_ms(b)
    diffs = 0
    if sa != sb:
        if isinstance(sa, dict) and "cases" in sa and "cases" in sb:
            for k in sorted(set(sa["cases"]) | set(sb["cases"])):
                if sa["cases"].get(k) != sb["cases"].get(k):
                    if diffs < 5:
                        print(f"  TE DIFF {label} {k}: got={sa['cases'].get(k)} ref={sb['cases'].get(k)}", flush=True)
                    diffs += 1
        else:
            diffs = 1
    print(f"  {label:34} typing_eval diffs={diffs}", flush=True)
    return diffs


def run_typo_reach(binary: Path):
    env = {k: v for k, v in os.environ.items() if not k.startswith("MISSTYPE_")}
    env["MISSTYPE_DEV"] = str(binary.resolve())
    env["MISSTYPE_RESOURCES"] = str(Path("dist/MisstypeIME.app/Contents/Resources").resolve())
    env["MISSTYPE_WORD_LM"] = str(Path("Resources/word_model.bin").resolve())
    env["MISSTYPE_WORD_LM_WEIGHT"] = "0.5"
    p = subprocess.run(["python3", "tools/typo_reach.py", "--bin", str(binary.resolve())], capture_output=True, text=True, env=env, check=True)
    return p.stdout


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--bin", type=Path, default=Path(".cache/opt-dev"))
    ap.add_argument("--locked-bin", type=Path, default=Path(".cache/locked-dev"))
    ap.add_argument("--base-bin", type=Path, default=Path(".cache/base-dev"))
    ap.add_argument("--ts-bin", type=Path, default=Path(".cache/ts-dev"))
    ap.add_argument("--out-dir", type=Path, default=Path(".cache/parity_a"))
    ap.add_argument("--skip-splits", action="store_true")
    args = ap.parse_args()
    args.out_dir.mkdir(parents=True, exist_ok=True)

    total_diffs = 0

    if not args.skip_splits:
        print("=== 1. Dev splits (v1-val, v3-dev, v4-dev, v5): opt vs locked & SEARCH=0 vs e463141 ===", flush=True)
        for sp in ("v1-val", "v3-dev", "v4-dev", "v5"):
            cases, _ = eval_dev.load_cases(sp)
            locked_cache = args.out_dir / f"locked_{sp}.json"
            if locked_cache.exists():
                ref_locked = tuple(json.loads(locked_cache.read_text()))
            else:
                ref_locked = eval_dev.eval_binary(args.locked_bin, cases, sessions=True)
                locked_cache.write_text(json.dumps(ref_locked, ensure_ascii=False))
            got_opt = eval_dev.eval_binary(args.bin, cases, sessions=True)
            d, s = compare_eval(f"{sp} opt vs locked", got_opt, ref_locked)
            total_diffs += d + s

            ref_base = eval_dev.get_base(sp, args.base_bin)
            got_off = eval_dev.eval_binary(args.bin, cases, overrides={"MISSTYPE_TONELESS_SEARCH": "0"}, sessions=True)
            d, s = compare_eval(f"{sp} SEARCH=0 vs e463141", got_off, ref_base)
            total_diffs += d + s

            if sp == "v1-val":
                ref_ts = eval_dev.eval_binary(args.ts_bin, cases, sessions=True)
                got_ord0 = eval_dev.eval_binary(args.bin, cases, overrides={"MISSTYPE_TONELESS_ORDER": "0"}, sessions=True)
                d, s = compare_eval(f"{sp} ORDER=0 vs h1h2-fast", got_ord0, ref_ts)
                total_diffs += d + s

    print("\n=== 2. typing_eval (12,600 cases, model-off & model-on & SEARCH=0) ===", flush=True)
    te_opt_off = args.out_dir / "te_opt_off.json"
    te_loc_off = args.out_dir / "te_loc_off.json"
    te_opt_on = args.out_dir / "te_opt_on.json"
    te_loc_on = args.out_dir / "te_loc_on.json"
    te_off_on = args.out_dir / "te_search0_on.json"
    te_bas_on = args.out_dir / "te_base_on.json"

    run_typing_eval(args.bin, te_opt_off, model_on=False)
    if not te_loc_off.exists():
        run_typing_eval(args.locked_bin, te_loc_off, model_on=False)
    total_diffs += compare_typing_json("typing_eval model-off vs locked", te_opt_off, te_loc_off)

    run_typing_eval(args.bin, te_opt_on, model_on=True)
    if not te_loc_on.exists():
        run_typing_eval(args.locked_bin, te_loc_on, model_on=True)
    total_diffs += compare_typing_json("typing_eval model-on vs locked", te_opt_on, te_loc_on)

    run_typing_eval(args.bin, te_off_on, model_on=True, extra_env={"MISSTYPE_TONELESS_SEARCH": "0"})
    if not te_bas_on.exists():
        run_typing_eval(args.base_bin, te_bas_on, model_on=True)
    total_diffs += compare_typing_json("typing_eval SEARCH=0 vs e463141", te_off_on, te_bas_on)

    print("\n=== 3. typo_reach (2,800 cases, model-on) ===", flush=True)
    tr_opt = run_typo_reach(args.bin)
    tr_loc = run_typo_reach(args.locked_bin)
    tr_diffs = 0 if tr_opt == tr_loc else 1
    print(f"  {'typo_reach opt vs locked':34} diffs={tr_diffs}", flush=True)
    if tr_diffs:
        print("  OPT:\n", tr_opt)
        print("  LOCKED:\n", tr_loc)
    total_diffs += tr_diffs

    print(f"\n=== PARITY GATE A TOTAL DIFFS: {total_diffs} ===", flush=True)
    if total_diffs != 0:
        sys.exit(1)


if __name__ == "__main__":
    main()
