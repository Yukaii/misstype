"""Interleaved fresh-process A/B latency and peak memory benchmark (>= 5 reps)."""
import argparse
import json
import os
from pathlib import Path
import re
from statistics import median
import subprocess
import sys

sys.path.insert(0, str(Path("tools").resolve()))
import probe_pipeline as pp  # noqa: E402


def run_one(binary: Path, data: str, mixed: bool, overrides=None):
    env = {k: v for k, v in os.environ.items() if not k.startswith("MISSTYPE_")}
    env["MISSTYPE_WORD_LM"] = str(Path("Resources/word_model.bin").resolve())
    env["MISSTYPE_WORD_LM_WEIGHT"] = "0.5"
    env["MISSTYPE_RESOURCES"] = str(Path("dist/MisstypeIME.app/Contents/Resources").resolve())
    if overrides:
        env.update(overrides)
    cmd = ["/usr/bin/time", "-l", str(binary), "--session-batch", "-"] + (["--mixed-english"] if mixed else [])
    p = subprocess.run(cmd, input=data, text=True, capture_output=True, env=env, check=True)
    ms = [m for line in p.stdout.splitlines() for m in json.loads(line)["ms"]]
    assert len(ms) == 42620, len(ms)
    peak = int(re.search(r"(\d+)\s+peak memory footprint", p.stderr)[1])
    return pp.p95(ms), peak


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--base-bin", type=Path, default=Path(".cache/base-dev"))
    ap.add_argument("--bin", type=Path, default=Path(".cache/ts-dev"))
    ap.add_argument("--label", default="h1h2-fast")
    ap.add_argument("--env", action="append", default=[])
    ap.add_argument("--reps", type=int, default=5)
    ap.add_argument("--out", type=Path, default=Path(".cache/ab_latency_v5.json"))
    args = ap.parse_args()

    overrides = dict(item.split("=", 1) for item in args.env)
    arms = {
        "base": (args.base_bin.resolve(), {}),
        args.label: (args.bin.resolve(), overrides),
    }
    for name, (b, _) in arms.items():
        mode = subprocess.run([str(b), "--build-mode"], capture_output=True, text=True, check=True).stdout.strip()
        assert mode in ("fast", "ReleaseFast"), (name, mode)
    data = pp.bench_data()
    results = {m: {a: [] for a in arms} for m in (False, True)}
    for rep in range(args.reps):
        order = ("base", args.label) if rep % 2 == 0 else (args.label, "base")
        for mixed in (False, True):
            for name in order:
                b, ov = arms[name]
                p95_ms, peak_b = run_one(b, data, mixed, ov)
                results[mixed][name].append({"rep": rep, "p95_ms": p95_ms, "peak_bytes": peak_b})
                print(f"rep={rep} mixed={int(mixed)} {name:12} p95={p95_ms:.6f} ms  peak={peak_b/1e6:.3f} MB", flush=True)

    print(f"\n=== SUMMARY: {args.label} ({args.reps} interleaved fresh-process reps) ===")
    summary = {}
    for mixed in (False, True):
        key = "mixed_on" if mixed else "mixed_off"
        b_p95 = [r["p95_ms"] for r in results[mixed]["base"]]
        l_p95 = [r["p95_ms"] for r in results[mixed][args.label]]
        b_pk = [r["peak_bytes"] / 1e6 for r in results[mixed]["base"]]
        l_pk = [r["peak_bytes"] / 1e6 for r in results[mixed][args.label]]
        d_us = (median(l_p95) - median(b_p95)) * 1000.0
        pct = 100.0 * (median(l_p95) - median(b_p95)) / median(b_p95)
        paired_d = sorted((l - b) * 1000.0 for b, l in zip(b_p95, l_p95))
        print(
            f"{key:10} p95 median: {median(b_p95):.6f} -> {median(l_p95):.6f} ms ({d_us:+.3f} us, {pct:+.2f}%)  "
            f"paired_med={median(paired_d):+.3f} us  range base=[{min(b_p95):.6f}, {max(b_p95):.6f}] {args.label}=[{min(l_p95):.6f}, {max(l_p95):.6f}]"
        )
        print(
            f"{key:10} peak MB med: {median(b_pk):.3f} -> {median(l_pk):.3f} ({median(l_pk)-median(b_pk):+.3f} MB)  "
            f"max: {max(b_pk):.3f} -> {max(l_pk):.3f} ({max(l_pk)-max(b_pk):+.3f} MB)"
        )
        summary[key] = {
            "base_p95": b_p95, "cand_p95": l_p95,
            "base_peak_mb": b_pk, "cand_peak_mb": l_pk,
            "median_p95_base": median(b_p95), "median_p95_cand": median(l_p95),
            "median_p95_delta_us": d_us, "median_p95_delta_pct": pct,
            "paired_median_delta_us": median(paired_d),
            "median_peak_base_mb": median(b_pk), "median_peak_cand_mb": median(l_pk),
            "max_peak_base_mb": max(b_pk), "max_peak_cand_mb": max(l_pk),
        }
    args.out.write_text(json.dumps(summary, indent=2))


if __name__ == "__main__":
    main()
