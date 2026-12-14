"""Once-only sealed v6 confirmation evaluator (N = 2,048, seed 801223, rule A)."""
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

V6_PATH = Path(".cache/ranking-v6/confirmation.jsonl")
V6_SHA = "d5531e423099a054d83e7399d339b7d2c55e40a105513410edc165b82c0f6ef8"
V6_SEED = 801223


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


def load_v6_cases():
    data = V6_PATH.read_bytes()
    actual_sha = sha(data)
    assert actual_sha == V6_SHA, f"v6 SHA mismatch: {actual_sha} != {V6_SHA}"
    rows = [json.loads(line) for line in data.splitlines()]
    cases = []
    for row in rows:
        doc, _, text, reading = row
        rng = random.Random(str(V6_SEED) + doc)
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


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--bin", type=Path, required=True)
    ap.add_argument("--base-bin", type=Path, default=Path(".cache/base-dev"))
    ap.add_argument("--base-cache", type=Path, default=Path(".cache/ranking-v6/v6_base.json"))
    ap.add_argument("--save", type=Path, default=Path(".cache/ranking-v6/v6_locked.json"))
    ap.add_argument("--once-lock", type=Path, default=Path(".cache/ranking-v6/v6.started"))
    ap.add_argument("--label", default="v6-clean-poly-prod")
    args = ap.parse_args()

    args.once_lock.parent.mkdir(parents=True, exist_ok=True)
    args.once_lock.touch(exist_ok=False)

    cases, ndocs = load_v6_cases()
    print(f"Running sealed v6 ({ndocs} docs, {len(cases)} decodes, 4,096 sessions)...", flush=True)
    if not args.base_cache.exists():
        print("Computing base (e463141) on v6...", flush=True)
        base = eval_binary(args.base_bin, cases, sessions=True)
        args.base_cache.write_text(json.dumps(base, ensure_ascii=False))
    else:
        base = tuple(json.loads(args.base_cache.read_text()))

    print(f"Computing candidate ({args.label}) on v6...", flush=True)
    run = eval_binary(args.bin, cases, sessions=True)
    summarize(args.label, base, run)
    args.save.write_text(json.dumps(run, ensure_ascii=False))


if __name__ == "__main__":
    main()
