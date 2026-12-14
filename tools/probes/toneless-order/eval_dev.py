"""Evaluate toneless-order dev configs across all 4 dev splits (v1-val, v3-dev, v4-dev, v5 = 4,736 docs)
over all 18 conditions (85,248 decodes) and 9,472 mixed-enabled sessions, plus off-switch byte parity."""
import argparse
from collections import defaultdict
from concurrent.futures import ThreadPoolExecutor
import hashlib
import json
import math
import os
from pathlib import Path
import random
import re
import subprocess
import sys

sys.path.insert(0, str(Path("tools").resolve()))
from probe_forgiving import NEIGHBORS, TONE_KEYS, make_keys  # noqa: E402

MODEL = Path("Resources/word_model.bin").resolve()
RES_DIR = Path("dist/MisstypeIME.app/Contents/Resources").resolve()
MODES = ("toned", "partial", "bare")
EDITS = ("clean", "neighbor", "transpose", "delete", "insert", "wrong")

SPLITS = {
    "v1-val": (Path(".cache/ranking-v1/validation.jsonl"), 501214, Path(".cache/dev_base_v1_val.json")),
    "v3-dev": (Path(".cache/ranking-v3-dev/confirmation.jsonl"), 501216, Path(".cache/dev_base_v3_dev.json")),
    "v4-dev": (Path(".cache/ranking-v4-dev/confirmation.jsonl"), 501217, Path(".cache/dev_base_v4_dev.json")),
    "v5": (Path(".cache/ranking-v5/confirmation.jsonl"), 701219, Path(".cache/ranking-v5/v5_base.json")),
}


def sha(data: bytes) -> str:
    return hashlib.sha256(data).hexdigest()


def variants_with_insert(reading: str, rng: random.Random) -> dict[str, str]:
    syllables = [make_keys(s, "toned", rng) for s in reading.split()]
    n = len(syllables)
    keep = set(rng.sample(range(n), max(1, round(n / 4))))
    pos = [(i, j) for i, s in enumerate(syllables) for j in range(len(s) - 1)]
    nb_pos = [(i, j) for i, j in pos if NEIGHBORS.get(syllables[i][j])]
    i, j = rng.choice(nb_pos)
    sub = rng.choice(NEIGHBORS[syllables[i][j]])
    drop = rng.choice(pos)
    swaps = [(a, b) for a, b in pos if b + 2 < len(syllables[a])
             and syllables[a][b] != syllables[a][b + 1]]
    if not swaps:
        return {}
    a, b = rng.choice(swaps)
    wrong = rng.choice(sorted(keep))
    tone = rng.choice([t for t in TONE_KEYS if t != syllables[wrong][-1]])
    ins_i, ins_j = rng.choice(nb_pos)
    ins_key = rng.choice(NEIGHBORS[syllables[ins_i][ins_j]])
    result = {}
    for mode in MODES:
        for edit in EDITS:
            keys = []
            for si, s in enumerate(syllables):
                for ki, key in enumerate(s[:-1]):
                    if edit == "delete" and (si, ki) == drop:
                        continue
                    if edit == "neighbor" and (si, ki) == (i, j):
                        key = sub
                    if edit == "transpose" and si == a and ki in (b, b + 1):
                        key = s[2 * b + 1 - ki]
                    keys.append(key)
                    if edit == "insert" and (si, ki) == (ins_i, ins_j):
                        keys.append(ins_key)
                if edit == "wrong" and si == wrong:
                    keys.append(tone)
                elif mode == "toned" or (mode == "partial" and si in keep):
                    keys.append(s[-1])
            result[mode + "/" + edit] = "".join(keys)
    return result


def load_cases(split_name: str):
    path, seed, _ = SPLITS[split_name]
    rows = [json.loads(line) for line in path.read_text(encoding="utf-8").splitlines()]
    cases = []
    for row in rows:
        doc, _, text, reading = row
        rng = random.Random(str(seed) + doc)
        for name, keys in variants_with_insert(reading, rng).items():
            cases.append((name, keys, text))
    return cases, len(rows)


def env_for(overrides=None):
    env = {k: v for k, v in os.environ.items() if not k.startswith("MISSTYPE_")}
    env["MISSTYPE_WORD_LM"] = str(MODEL)
    env["MISSTYPE_WORD_LM_WEIGHT"] = "0.5"
    env["MISSTYPE_RESOURCES"] = str(RES_DIR)
    if overrides:
        env.update(overrides)
    return env


def mcnemar(a, b):
    w = sum(y and not x for x, y in zip(a, b, strict=True))
    l = sum(x and not y for x, y in zip(a, b, strict=True))
    p = min(1.0, 2 * sum(math.comb(w + l, i) for i in range(min(w, l) + 1)) / (1 << (w + l)))
    return w, l, p


def eval_binary(binary: Path, cases, overrides=None, sessions=True, workers=6):
    env = env_for(overrides)
    indexed = list(enumerate(cases))

    def chunk(group):
        data = "".join(keys + "\n" for _, (_, keys, _) in group)
        raw = subprocess.run(
            [str(binary), "--decode-batch", "-", "--align"],
            input=data, capture_output=True, text=True, check=True, env=env,
        ).stdout
        blocks = [b for b in raw.split("\n\n") if b.strip()]
        rows = []
        for (orig_i, (mode, _, ref)), block in zip(group, blocks, strict=True):
            _, _, body = block.partition("\n")
            texts = [line.split("\t")[0] for line in body.splitlines()]
            rank = texts.index(ref) + 1 if ref in texts else 0
            rows.append((orig_i, mode, rank, texts[0] if texts else "", sha(body.encode())))
        sess_rows = []
        if sessions:
            sgroup = [(orig_i, keys, ref) for orig_i, (mode, keys, ref) in group
                      if mode in ("bare/clean", "bare/neighbor")]
            sdata = "".join(f"{keys}\t{ref}\n" for _, keys, ref in sgroup)
            if sdata:
                out = subprocess.run(
                    [str(binary), "--session-batch", "-", "--mixed-english", "--show"],
                    input=sdata, capture_output=True, text=True, check=True, env=env,
                ).stdout
                for (orig_i, _, _), line in zip(sgroup, out.splitlines(), strict=True):
                    r = json.loads(line)
                    del r["ms"]
                    sess_rows.append((orig_i, r))
        return rows, sess_rows

    flat_rows, flat_sess = [], []
    with ThreadPoolExecutor(workers) as pool:
        for rows, srows in pool.map(chunk, [indexed[i::workers] for i in range(workers)]):
            flat_rows.extend(rows)
            flat_sess.extend(srows)
    flat_rows.sort(key=lambda x: x[0])
    flat_sess.sort(key=lambda x: x[0])
    by_mode = defaultdict(list)
    for _, mode, *res in flat_rows:
        by_mode[mode].append(res)
    return dict(by_mode), [r for _, r in flat_sess]


def get_base(split_name: str, base_bin: Path):
    _, _, cache_path = SPLITS[split_name]
    if cache_path.exists():
        return tuple(json.loads(cache_path.read_text()))
    cases, ndocs = load_cases(split_name)
    print(f"Caching base for {split_name} ({ndocs} docs)...", flush=True)
    res = eval_binary(base_bin, cases, sessions=True)
    cache_path.parent.mkdir(parents=True, exist_ok=True)
    cache_path.write_text(json.dumps(res, ensure_ascii=False))
    return res


def sstats(ss):
    return (
        sum(s["unreachable"] for s in ss),
        sum(s["picks"] for s in ss),
        sum(s["fix_keys"] for s in ss),
        sum(bool(re.search("[A-Za-z]", s["before_fix"])) for s in ss),
    )


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--bin", type=Path, default=Path(".cache/order-dev"))
    ap.add_argument("--base-bin", type=Path, default=Path(".cache/base-dev"))
    ap.add_argument("--label", required=True)
    ap.add_argument("--env", action="append", default=[])
    ap.add_argument("--splits", default="v1-val,v3-dev,v4-dev,v5")
    ap.add_argument("--check-parity", action="store_true")
    ap.add_argument("--parity-against", type=Path)
    ap.add_argument("--no-sessions", action="store_true")
    args = ap.parse_args()

    overrides = dict(item.split("=", 1) for item in args.env)
    split_names = args.splits.split(",")

    all_base_m = defaultdict(list)
    all_run_m = defaultdict(list)
    all_base_s, all_run_s = [], []
    per_split_bc = {}

    for sp in split_names:
        cases, _ = load_cases(sp)
        base = get_base(sp, args.base_bin)
        run = eval_binary(args.bin, cases, overrides=overrides, sessions=not args.no_sessions)
        if args.check_parity:
            ref_res = base
            if args.parity_against:
                ref_res = eval_binary(args.parity_against, cases, sessions=not args.no_sessions)
            if args.no_sessions:
                assert run[0] == ref_res[0], f"PARITY MISMATCH on {sp} decodes!"
            else:
                assert run == ref_res, f"PARITY MISMATCH on {sp}!"
            print(f"PARITY OK on {sp} ({len(cases)} decodes, {len(run[1])} sessions)", flush=True)
        for k, v in base[0].items():
            all_base_m[k].extend(v)
        for k, v in run[0].items():
            all_run_m[k].extend(v)
        all_base_s.extend(base[1])
        all_run_s.extend(run[1])
        b1 = sum(r[0] == 1 for r in base[0]["bare/clean"])
        c1 = sum(r[0] == 1 for r in run[0]["bare/clean"])
        w1, l1, p1 = mcnemar([r[0] == 1 for r in base[0]["bare/clean"]], [r[0] == 1 for r in run[0]["bare/clean"]])
        per_split_bc[sp] = (c1 - b1, w1, l1, p1, len(base[0]["bare/clean"]))

    print(f"\n=== {args.label} (splits={args.splits}) ===")
    print("  bare/clean per split:", " | ".join(
        f"{sp}:{d:+d}({100*d/n:+.2f}% {w}W/{l}L p={p:.3g})" for sp, (d, w, l, p, n) in per_split_bc.items()
    ))
    tp_wl = (0, 0)
    for mode in MODES:
        for edit in EDITS:
            key = f"{mode}/{edit}"
            br, rr = all_base_m[key], all_run_m[key]
            b1, b4, b16 = (sum(0 < r[0] <= k for r in br) for k in (1, 4, 16))
            c1, c4, c16 = (sum(0 < r[0] <= k for r in rr) for k in (1, 4, 16))
            w1, l1, p1 = mcnemar([r[0] == 1 for r in br], [r[0] == 1 for r in rr])
            w16, l16, p16 = mcnemar([0 < r[0] <= 16 for r in br], [0 < r[0] <= 16 for r in rr])
            if mode in ("toned", "partial"):
                tp_wl = (tp_wl[0] + w1, tp_wl[1] + l1)
            if mode == "bare" or w1 > 0 or l1 > 0 or w16 > 0 or l16 > 0:
                print(
                    f"  {key:18} base={b1:4}/{b4:4}/{b16:4}  new={c1:4}/{c4:4}/{c16:4} "
                    f"d=({c1-b1:+4}/{c4-b4:+4}/{c16-b16:+4})  "
                    f"W/L@1={w1}/{l1} p={p1:.3g}  W/L@16={w16}/{l16} p={p16:.3g}"
                )
    print(f"  toned+partial (12 rows) total W/L@1 = {tp_wl[0]}/{tp_wl[1]}")
    if all_run_s:
        bl, bp, bf, bsw = sstats(all_base_s)
        rl, rp, rf, rsw = sstats(all_run_s)
        print(
            f"  sessions={len(all_run_s)} unreach={bl}->{rl} ({rl-bl:+d}) "
            f"picks={bp}->{rp} ({rp-bp:+d}) fix={bf}->{rf} ({rf-bf:+d}) "
            f"switch={bsw}->{rsw} ({rsw-bsw:+d})",
            flush=True,
        )


if __name__ == "__main__":
    main()
