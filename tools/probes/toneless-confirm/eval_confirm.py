"""Evaluate locked Part 9 h1h2-fast patch on sealed v5 (and dev parity splits)."""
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
MODES = ("toned", "partial", "bare")
EDITS = ("clean", "neighbor", "transpose", "delete", "insert", "wrong")

SPLITS = {
    "v1-val": (
        Path(".cache/ranking-v1/validation.jsonl"),
        "8b7edb863b907546b3fad00959ff7698aa0945c4481bb683cce12eecc01f805f",
        501214,
    ),
    "v2": (
        Path(".cache/ranking-v2/confirmation.jsonl"),
        "796e3ffba297dddc5317f8214e1c8080cc6ff9320c2a69ee7a2f358c15a7ede2",
        501215,
    ),
    "v3": (
        Path(".cache/ranking-v3/confirmation.jsonl"),
        "a10262e5731cca085d1e100c368c43ddb5403d0e24a0766970458b9ced346cb8",
        501216,
    ),
    "v4": (
        Path(".cache/ranking-v4/confirmation.jsonl"),
        "07cdb398be48c9a1288ec47ff9dd731747eb85cc497483d5d1fac85fc7856233",
        501217,
    ),
    "v5": (
        Path(".cache/ranking-v5/confirmation.jsonl"),
        "c50d530ec649431b7f9a05f558a53fc5ddd7690bbce4d86f2e604b0f929c83c7",
        701219,
    ),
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
    path, want_sha, seed = SPLITS[split_name]
    data = path.read_bytes()
    actual_sha = sha(data)
    assert actual_sha == want_sha, f"SHA mismatch for {split_name}: {actual_sha} != {want_sha}"
    rows = [json.loads(line) for line in data.splitlines()]
    cases = []
    for row in rows:
        doc, _, text, reading = row
        rng = random.Random(str(seed) + doc)
        v = variants_with_insert(reading, rng)
        for name, keys in v.items():
            cases.append((name, keys, text))
    return cases, len(rows)


def env_for(overrides=None):
    env = {k: v for k, v in os.environ.items() if not k.startswith("MISSTYPE_")}
    env["MISSTYPE_WORD_LM"] = str(MODEL)
    env["MISSTYPE_WORD_LM_WEIGHT"] = "0.5"
    env["MISSTYPE_RESOURCES"] = str(Path("dist/MisstypeIME.app/Contents/Resources").resolve())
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
                assert len(sess_rows) == len(sgroup)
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


def summarize(label, base, run):
    b_modes, b_sess = base
    r_modes, r_sess = run
    print(f"=== {label} ===")
    for mode in MODES:
        for edit in EDITS:
            key = f"{mode}/{edit}"
            br, rr = b_modes[key], r_modes[key]
            b1, b4, b16 = (sum(0 < r[0] <= k for r in br) for k in (1, 4, 16))
            c1, c4, c16 = (sum(0 < r[0] <= k for r in rr) for k in (1, 4, 16))
            w1, l1, p1 = mcnemar([r[0] == 1 for r in br], [r[0] == 1 for r in rr])
            w16, l16, p16 = mcnemar([0 < r[0] <= 16 for r in br], [0 < r[0] <= 16 for r in rr])
            print(
                f"  {key:18} base={b1:4}/{b4:4}/{b16:4}  new={c1:4}/{c4:4}/{c16:4} "
                f"d=({c1-b1:+4}/{c4-b4:+4}/{c16-b16:+4})  "
                f"W/L@1={w1}/{l1} p={p1:.4g}  W/L@16={w16}/{l16} p={p16:.4g}"
            )
    if r_sess:
        def sstats(ss):
            return (
                sum(s["unreachable"] for s in ss),
                sum(s["picks"] for s in ss),
                sum(s["fix_keys"] for s in ss),
                sum(bool(re.search("[A-Za-z]", s["before_fix"])) for s in ss),
            )
        bl, bp, bf, bsw = sstats(b_sess)
        rl, rp, rf, rsw = sstats(r_sess)
        print(
            f"  sessions={len(r_sess)} unreach={bl}->{rl} ({rl-bl:+d}) "
            f"picks={bp}->{rp} ({rp-bp:+d}) fix={bf}->{rf} ({rf-bf:+d}) "
            f"switch={bsw}->{rsw} ({rsw-bsw:+d})",
            flush=True,
        )


if __name__ == "__main__":
    ap = argparse.ArgumentParser()
    ap.add_argument("split", choices=tuple(SPLITS))
    ap.add_argument("--bin", type=Path, required=True)
    ap.add_argument("--base-cache", type=Path, required=True)
    ap.add_argument("--label", default="run")
    ap.add_argument("--env", action="append", default=[])
    ap.add_argument("--check-parity", action="store_true")
    ap.add_argument("--save", type=Path)
    ap.add_argument("--once-lock", type=Path)
    ap.add_argument("--base-bin", type=Path, default=Path(".cache/base-dev"))
    ap.add_argument("--no-sessions", action="store_true")
    args = ap.parse_args()

    if args.once_lock:
        args.once_lock.parent.mkdir(parents=True, exist_ok=True)
        args.once_lock.touch(exist_ok=False)

    cases, ndocs = load_cases(args.split)
    if not args.base_cache.exists():
        print(f"Computing baseline for {args.split} ({ndocs} docs, {len(cases)} decodes)...", flush=True)
        base = eval_binary(args.base_bin, cases, sessions=not args.no_sessions)
        args.base_cache.parent.mkdir(parents=True, exist_ok=True)
        args.base_cache.write_text(json.dumps(base, ensure_ascii=False))
    else:
        base = tuple(json.loads(args.base_cache.read_text()))

    overrides = dict(item.split("=", 1) for item in args.env)
    run = eval_binary(args.bin, cases, overrides=overrides, sessions=not args.no_sessions)
    if args.check_parity:
        assert run == base, "PARITY MISMATCH with baseline!"
        print(f"PARITY OK: byte-identical to baseline across all {len(cases)} decodes and {len(run[1])} sessions!", flush=True)
    summarize(args.label, base, run)
    if args.save:
        args.save.parent.mkdir(parents=True, exist_ok=True)
        args.save.write_text(json.dumps(run, ensure_ascii=False))
