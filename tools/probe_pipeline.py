"""Offline pipeline audit on the repository's synthetic and legacy sets.

Build the two isolated research CLIs as in docs/pipeline-review.md.
Run from the repository root. No learned user state or trace files required.
"""
import argparse
from collections import Counter
import hashlib
import json
import os
from pathlib import Path
import random
import re
from statistics import mean
import subprocess

import first_choice_eval as fce
import probe_forgiving
import typing_eval

BASE = Path("core-zig/zig-out/bin/misstype-dev")
EARLY = Path(".cache/early") / BASE
PROFILE = Path(".cache/profile") / BASE
RUNS = {"base": (BASE, {}), "cap": (BASE, {"MISSTYPE_TONELESS_CAP": "12"}), "early": (EARLY, {})}
STAGES = "session parse split search recovery trigram neural english".split()


def run(cmd, data="", overrides=None):
    env = {k: v for k, v in os.environ.items() if not k.startswith("MISSTYPE_")}
    env.update(MISSTYPE_WORD_LM=str(Path("Resources/word_model.bin").resolve()),
               MISSTYPE_WORD_LM_WEIGHT="0.5")
    env.update(overrides or {})
    p = subprocess.run(cmd, input=data, text=True, capture_output=True, env=env)
    if p.returncode:
        raise RuntimeError(f"{cmd}: {p.stderr[-500:]}")
    return p


def counts(ranks):
    return [sum(0 < r <= k for r in ranks) for k in (1, 4, 16)]


def changes(before, after, k):
    pairs = Counter((0 < a <= k, 0 < b <= k) for a, b in zip(before, after, strict=True))
    return pairs[False, True], pairs[True, False]


def decode(binary, overrides, keys, targets):
    data = "".join(f"{k}\t{t}\n" if binary == PROFILE else f"{k}\n"
                   for k, t in zip(keys, targets, strict=True))
    p = run([binary, "--decode-batch", "-"], data, overrides)
    blocks = [b for b in p.stdout.split("\n\n") if b.strip()]
    ranks = []
    for block, text in zip(blocks, targets, strict=True):
        cands = [line.split("\t")[0] for line in block.splitlines()[1:]]
        ranks.append(cands.index(text) + 1 if text in cands else 0)
    if binary == PROFILE:
        return [tuple(map(int, s.split()[1:])) for s in p.stderr.splitlines() if s.startswith("audit ")]
    return ranks


def quality():
    rows = fce.load_corpus() + fce.load_cv_legacy(fce.load_reverse_lexicon())
    if len(rows) != 2462 or any(not 1 <= len(t) <= 64 or len(t.encode()) != 3 * len(t)
                                or len(t) != len(r.split()) for _, t, r in rows):
        raise ValueError("Expected the pinned Han-only 1:1 evaluation set")
    for mode in ("toned", "toneless", "partial_25", "typo_sub1", "typo_mixed1", "typo_tone1",
                 "bare_typo_sub1", "bare_typo_mixed1"):
        clean = mode in ("toned", "toneless")
        subset = rows if clean else rows[:1462]
        rng = random.Random(42)
        # Same edit at the same physical key, with and without tone evidence.
        keys = [probe_forgiving.make_keys(r, mode.removeprefix("bare_"), rng) for _, _, r in subset]
        if mode.startswith("bare_"):
            strip = str.maketrans("", "", "".join(probe_forgiving.TONE_KEYS))
            keys = [k.translate(strip) for k in keys]
        targets = [t for _, t, _ in subset]
        results = {name: decode(binary, env, keys, targets) for name, (binary, env) in RUNS.items()}
        base = results["base"]
        for name, ranks in results.items():
            held = [rank for (group, _, _), rank in zip(subset, ranks) if group == "corpus:holdout"]
            print(mode, name, len(ranks), counts(ranks), "holdout", len(held), counts(held),
                  "W/L @1", changes(base, ranks, 1), "@16", changes(base, ranks, 16), flush=True)
        if clean:
            audit = decode(PROFILE, {}, keys, targets)
            if [a[-1] for a in audit] != base:
                raise ValueError("Instrumented ranks differ from baseline")
            search, tri = ([a[i] for a in audit] for i in (1, 2))
            print("search", counts(search), "tri", counts(tri), "W/L", changes(search, tri, 1),
                  "neural + finalize W/L", changes(tri, base, 1))
            no_nn = decode(BASE, {"MISSTYPE_NEURAL_WEIGHT": "0"}, keys, targets)
            print("finalized without neural", counts(no_nn), "W/L vs off", changes(no_nn, base, 1))
            print("rank histogram", sorted(Counter(base).items()))
            print("scored at ranks 2-16", Counter(s for _, _, _, s, r in audit if 2 <= r <= 16))
            print("coverage if absent", Counter(level for level, _, _, _, r in audit if not r))


def bench_data():
    personas = {"clean", "clean-toneless", "toneless", "sloppy", "measured"}
    cases = typing_eval.build_cases(["dev", "holdout"], 1, [])
    data = "".join(f"{c.keys}\t{c.expected}\n" for c in cases if c.persona in personas)
    if not hashlib.sha256(data.encode()).hexdigest().startswith("b402dddbc860b"):
        raise ValueError("Session fixture changed")
    return data


def p95(xs):
    return sorted(xs)[int(.95 * len(xs))]


def bench(profile):
    data = bench_data()
    for rep in range(1 if profile else 3):
        for mixed in (False, True):
            order = list(RUNS)
            for name in (["profile"] if profile else order[rep:] + order[:rep]):
                binary, env = (PROFILE, {}) if profile else RUNS[name]
                cmd = [binary, "--session-batch", "-"] + ["--mixed-english"] * mixed
                p = run(cmd if profile else ["/usr/bin/time", "-l", *cmd], data, env)
                ms = [m for line in p.stdout.splitlines() for m in json.loads(line)["ms"]]
                if len(ms) != 42620:
                    raise ValueError("Unexpected label count")
                if profile:
                    samples = [[int(n) / 1e6 for n in line.split()[1:]]
                               for line in p.stderr.splitlines() if line.startswith("ns ")]
                    if len(samples) != len(ms):
                        raise ValueError("Incomplete stage sample")
                    print("mixed", mixed, "mean/p95 ms", mean(ms), p95(ms))
                    for stage, xs in zip(STAGES, zip(*samples, strict=True), strict=True):
                        print(stage, round(mean(xs), 5), round(p95(xs), 5))
                else:
                    peak = int(re.search(r"(\d+)\s+peak memory footprint", p.stderr)[1])
                    print(rep, mixed, name, p95(ms), peak, flush=True)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("task", choices=["quality", "bench", "profile"])
    task = parser.parse_args().task
    for binary in (BASE, EARLY, PROFILE):
        if run([binary, "--build-mode"]).stdout.strip() not in ("fast", "ReleaseFast"):
            parser.error(f"Expected ReleaseFast for {binary}")
    if task == "quality":
        quality()
    else:
        bench(task == "profile")
