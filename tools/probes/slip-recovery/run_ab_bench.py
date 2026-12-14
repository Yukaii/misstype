"""Interleaved fresh-process A/B latency and peak memory benchmark (>= 5 reps)."""
import json
import os
from pathlib import Path
import re
from statistics import median
import subprocess
import sys

sys.path.insert(0, str(Path("tools").resolve()))
import probe_pipeline as pp  # noqa: E402

REPS = 5
ARMS = {
    "base": Path(".cache/base-dev").resolve(),
    "locked": Path(".cache/recovery-dev").resolve(),
}


def run_one(binary: Path, data: str, mixed: bool):
    env = {k: v for k, v in os.environ.items() if not k.startswith("MISSTYPE_")}
    env["MISSTYPE_WORD_LM"] = str(Path("Resources/word_model.bin").resolve())
    env["MISSTYPE_WORD_LM_WEIGHT"] = "0.5"
    env["MISSTYPE_RESOURCES"] = str(Path("dist/MisstypeIME.app/Contents/Resources").resolve())
    cmd = ["/usr/bin/time", "-l", str(binary), "--session-batch", "-"] + (["--mixed-english"] if mixed else [])
    p = subprocess.run(cmd, input=data, text=True, capture_output=True, env=env, check=True)
    ms = [m for line in p.stdout.splitlines() for m in json.loads(line)["ms"]]
    assert len(ms) == 42620, len(ms)
    peak = int(re.search(r"(\d+)\s+peak memory footprint", p.stderr)[1])
    return pp.p95(ms), peak


def main():
    for name, b in ARMS.items():
        mode = subprocess.run([str(b), "--build-mode"], capture_output=True, text=True, check=True).stdout.strip()
        assert mode in ("fast", "ReleaseFast"), (name, mode)
    data = pp.bench_data()
    results = {m: {a: [] for a in ARMS} for m in (False, True)}
    for rep in range(REPS):
        order = ("base", "locked") if rep % 2 == 0 else ("locked", "base")
        for mixed in (False, True):
            for name in order:
                p95_ms, peak_b = run_one(ARMS[name], data, mixed)
                results[mixed][name].append({"rep": rep, "p95_ms": p95_ms, "peak_bytes": peak_b})
                print(f"rep={rep} mixed={int(mixed)} {name:6} p95={p95_ms:.6f} ms  peak={peak_b/1e6:.3f} MB", flush=True)

    print("\n=== SUMMARY (5 interleaved fresh-process reps) ===")
    summary = {}
    for mixed in (False, True):
        key = "mixed_on" if mixed else "mixed_off"
        b_p95 = [r["p95_ms"] for r in results[mixed]["base"]]
        l_p95 = [r["p95_ms"] for r in results[mixed]["locked"]]
        b_pk = [r["peak_bytes"] / 1e6 for r in results[mixed]["base"]]
        l_pk = [r["peak_bytes"] / 1e6 for r in results[mixed]["locked"]]
        d_us = (median(l_p95) - median(b_p95)) * 1000.0
        print(
            f"{key:10} p95 median: {median(b_p95):.6f} -> {median(l_p95):.6f} ms ({d_us:+.3f} us)  "
            f"range base=[{min(b_p95):.6f}, {max(b_p95):.6f}] locked=[{min(l_p95):.6f}, {max(l_p95):.6f}]"
        )
        print(
            f"{key:10} peak MB med: {median(b_pk):.3f} -> {median(l_pk):.3f} ({median(l_pk)-median(b_pk):+.3f} MB)  "
            f"max: {max(b_pk):.3f} -> {max(l_pk):.3f} ({max(l_pk)-max(b_pk):+.3f} MB)"
        )
        summary[key] = {
            "base_p95": b_p95, "locked_p95": l_p95,
            "base_peak_mb": b_pk, "locked_peak_mb": l_pk,
            "median_p95_base": median(b_p95), "median_p95_locked": median(l_p95),
            "median_p95_delta_us": d_us,
            "median_peak_base_mb": median(b_pk), "median_peak_locked_mb": median(l_pk),
            "max_peak_base_mb": max(b_pk), "max_peak_locked_mb": max(l_pk),
        }
    Path(".cache/ab_latency.json").write_text(json.dumps(summary, indent=2))


if __name__ == "__main__":
    main()
