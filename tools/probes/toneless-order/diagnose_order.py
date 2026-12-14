"""Diagnose top-K candidate ordering under h1h2-fast on dev splits (v1-val, v3-dev, v4-dev, v5).

Records per-component score breakdowns for:
  - Group A: reference in @4 (rank 2..4) but not @1 under h1h2-fast
  - Group B: rows where h1h2-fast demoted a correct base (e463141) top-1 (losses)
  - Group C: rows where h1h2-fast promoted a base miss to @1 (wins)
  - Group D: reference in @5..@10 under h1h2-fast

Also decomposes static `entry.score` into pure unigram frequency (`best_uni_sum`) vs
polyphone reading prior (`reading_prior_sum = entry.score - max_reading_score(word)`),
and runs cross-split counterfactual scoring analyses on the logged top-10 candidate lists.
"""
import argparse
from collections import Counter, defaultdict
from concurrent.futures import ThreadPoolExecutor
import hashlib
import json
import math
import os
from pathlib import Path
import random
from statistics import mean, median
import subprocess
import sys

sys.path.insert(0, str(Path("tools").resolve()))
from probe_forgiving import NEIGHBORS, TONE_KEYS, make_keys  # noqa: E402

MODEL = Path("Resources/word_model.bin").resolve()
RES_DIR = Path("dist/MisstypeIME.app/Contents/Resources").resolve()
MODES = ("toned", "partial", "bare")
EDITS = ("clean", "neighbor", "transpose", "delete", "insert", "wrong")

DEV_SPLITS = {
    "v1-val": (Path(".cache/ranking-v1/validation.jsonl"), 501214),
    "v3-dev": (Path(".cache/ranking-v3-dev/confirmation.jsonl"), 501216),
    "v4-dev": (Path(".cache/ranking-v4-dev/confirmation.jsonl"), 501217),
    "v5": (Path(".cache/ranking-v5/confirmation.jsonl"), 701219),
}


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


def load_bare_clean(split_name: str):
    path, seed = DEV_SPLITS[split_name]
    rows = [json.loads(line) for line in path.read_text(encoding="utf-8").splitlines()]
    cases = []
    for idx, row in enumerate(rows):
        doc, domain, text, reading = row
        rng = random.Random(str(seed) + doc)
        v = variants_with_insert(reading, rng)
        cases.append((split_name, idx, doc, domain, text, reading, v["bare/clean"]))
    return cases


def load_best_entry_scores() -> dict[str, float]:
    best = {}
    for fname in ("lexicon.tsv", "local_phrases.tsv", "place_names.tsv", "toneless.tsv"):
        p = RES_DIR / fname
        if not p.exists():
            continue
        with p.open(encoding="utf-8") as f:
            for line in f:
                if not line or line.startswith("#"):
                    continue
                parts = line.rstrip("\n").split("\t")
                if len(parts) < 3:
                    continue
                word = parts[1]
                try:
                    sc = float(parts[2])
                except ValueError:
                    continue
                if word not in best or sc > best[word]:
                    best[word] = sc
    return best


def env_for():
    env = {k: v for k, v in os.environ.items() if not k.startswith("MISSTYPE_")}
    env["MISSTYPE_WORD_LM"] = str(MODEL)
    env["MISSTYPE_WORD_LM_WEIGHT"] = "0.5"
    env["MISSTYPE_RESOURCES"] = str(RES_DIR)
    return env


def decode_base_ranks(binary: Path, cases, workers=6):
    env = env_for()
    indexed = list(enumerate(cases))

    def chunk(group):
        data = "".join(c[6] + "\n" for _, c in group)
        raw = subprocess.run(
            [str(binary), "--decode-batch", "-"],
            input=data, capture_output=True, text=True, check=True, env=env,
        ).stdout
        blocks = [b for b in raw.split("\n\n") if b.strip()]
        out = []
        for (i, c), blk in zip(group, blocks, strict=True):
            _, _, body = blk.partition("\n")
            texts = [ln.split("\t")[0] for ln in body.splitlines()]
            ref = c[4]
            rk = texts.index(ref) + 1 if ref in texts else 0
            out.append((i, rk, texts[0] if texts else ""))
        return out

    flat = []
    with ThreadPoolExecutor(workers) as pool:
        for res in pool.map(chunk, [indexed[i::workers] for i in range(workers)]):
            flat.extend(res)
    flat.sort(key=lambda x: x[0])
    return flat


def decode_diag(binary: Path, cases, best_scores: dict[str, float], workers=6):
    env = env_for()
    indexed = list(enumerate(cases))

    def chunk(group):
        data = "".join(c[6] + "\n" for _, c in group)
        raw = subprocess.run(
            [str(binary), "--decode-batch", "-", "--align", "--diag-order"],
            input=data, capture_output=True, text=True, check=True, env=env,
        ).stdout
        blocks = [b for b in raw.split("\n\n") if b.strip()]
        out = []
        for (i, c), blk in zip(group, blocks, strict=True):
            _, _, body = blk.partition("\n")
            cands = []
            for rank_idx, ln in enumerate(body.splitlines(), 1):
                parts = ln.split("\t")
                text = parts[0]
                score = float(parts[1])
                rep_parts = parts[2].split()
                repairs = int(rep_parts[0].split("=")[1])
                unresolved = int(rep_parts[1].split("=")[1])
                align_str = parts[3].split("=", 1)[1]
                diag_vals = parts[4].split("=", 1)[1].split(",")
                ws_str = parts[5].split("=", 1)[1]
                word_scores = [float(x) for x in ws_str.split(",") if x]

                # Slice words from UTF-16 char spans (for BMP Han text, char index == codepoint index)
                words = []
                if align_str:
                    for seg in align_str.split(","):
                        _, cr = seg.split(":")
                        cs, ce = map(int, cr.split("-"))
                        words.append(text[cs:ce])

                # Decompose entry_sum into best_uni_sum + reading_prior_sum
                best_uni_sum = 0.0
                reading_prior_sum = 0.0
                n_poly_pen = 0
                n_single = sum(1 for w in words if len(w) == 1)
                if len(words) == len(word_scores):
                    for w, wsc in zip(words, word_scores):
                        b = best_scores.get(w, wsc)
                        best_uni_sum += b
                        rp = min(0.0, wsc - b)
                        reading_prior_sum += rp
                        if rp < -0.5:
                            n_poly_pen += 1

                cands.append({
                    "rank": rank_idx,
                    "text": text,
                    "score": score,
                    "repairs": repairs,
                    "unresolved": unresolved,
                    "recovered": int(diag_vals[0]),
                    "n_words": int(diag_vals[1]),
                    "n_unk": int(diag_vals[2]),
                    "entry_sum": float(diag_vals[3]),
                    "unk_entry_sum": float(diag_vals[4]),
                    "edge_pen": float(diag_vals[5]),
                    "word_pen": float(diag_vals[6]),
                    "lat_score": float(diag_vals[7]),
                    "prune_score": float(diag_vals[8]),
                    "s_lat": float(diag_vals[9]),
                    "s_tri": float(diag_vals[10]),
                    "s_tri_eos": float(diag_vals[11]),
                    "tri_score": float(diag_vals[12]),
                    "nn_scored": int(diag_vals[13]),
                    "nn_eos": int(diag_vals[14]),
                    "nn_body": float(diag_vals[15]),
                    "nn_right": float(diag_vals[16]),
                    "best_uni_sum": best_uni_sum,
                    "reading_prior_sum": reading_prior_sum,
                    "n_poly_pen": n_poly_pen,
                    "n_single": n_single,
                    "n_chars": len(text),
                    "words": words,
                })
            out.append((i, cands))
        return out

    flat = []
    with ThreadPoolExecutor(workers) as pool:
        for res in pool.map(chunk, [indexed[i::workers] for i in range(workers)]):
            flat.extend(res)
    flat.sort(key=lambda x: x[0])
    return flat


def summarize_group(name: str, pairs: list[tuple[dict, dict, tuple]]):
    print(f"\n=== {name} (N = {len(pairs)}) ===")
    if not pairs:
        return
    fields = [
        ("entry_sum", "static entry.score (known)"),
        ("best_uni_sum", "  best_uni_sum (max over readings)"),
        ("reading_prior_sum", "  reading_prior_sum (entry - max)"),
        ("unk_entry_sum", "unk entry.score"),
        ("edge_pen", "edge_penalty (lower better)"),
        ("word_pen", "word_penalty"),
        ("n_words", "n_words"),
        ("n_single", "n_single_char_words"),
        ("n_chars", "n_chars"),
        ("repairs", "repairs"),
        ("s_lat", "word bigram s_lat"),
        ("s_tri", "word trigram s_tri"),
        ("s_tri_eos", "word trigram EOS"),
        ("lat_score", "lattice score"),
        ("tri_score", "trigram rerank score"),
        ("prune_score", "H2 prune_score"),
        ("nn_body", "MSNM nn_body"),
        ("nn_right", "MSNM nn_right (<eos>)"),
        ("score", "final h1h2-fast score"),
    ]
    print(f"  {'component':36} {'ref mean':>10} {'top1 mean':>10} {'Δ(ref-t1) mean':>14} {'Δ med':>9} {'ref>t1':>8}")
    for key, label in fields:
        rv = [r[key] for r, _, _ in pairs]
        tv = [t[key] for _, t, _ in pairs]
        dv = [r - t for r, t in zip(rv, tv)]
        gt = sum(1 for d in dv if d > 1e-9)
        eq = sum(1 for d in dv if abs(d) <= 1e-9)
        print(f"  {label:36} {mean(rv):10.3f} {mean(tv):10.3f} {mean(dv):+14.3f} {median(dv):+9.3f} {100*gt/len(dv):6.1f}% ({gt}/{len(dv)-eq})")

    # Derived combined terms
    for label, fn in [
        ("MSNM body+0.36*right (0.55/0.20 ratio)", lambda c: c["nn_body"] + (0.20 / 0.55) * c["nn_right"]),
        ("MSNM body+right (1:1)", lambda c: c["nn_body"] + c["nn_right"]),
        ("s_tri + 0.60*s_tri_eos (0.58/0.35)", lambda c: c["s_tri"] + (0.35 / 0.58) * c["s_tri_eos"]),
        ("pure LM: s_tri+0.35*eos+nn_body+0.2*nn_r", lambda c: 0.58 * c["s_tri"] + 0.35 * c["s_tri_eos"] + 0.55 * c["nn_body"] + 0.20 * c["nn_right"]),
    ]:
        dv = [fn(r) - fn(t) for r, t, _ in pairs]
        gt = sum(1 for d in dv if d > 1e-9)
        print(f"  {label:36} {'':10} {'':10} {mean(dv):+14.3f} {median(dv):+9.3f} {100*gt/len(dv):6.1f}% ({gt}/{len(dv)})")

    # Gating and structural counts
    nn_both = sum(1 for r, _, _ in pairs if r["nn_scored"] and r["nn_eos"])
    nn_p1 = sum(1 for r, _, _ in pairs if r["nn_scored"] and not r["nn_eos"])
    nn_none = sum(1 for r, _, _ in pairs if not r["nn_scored"])
    ref_lat1 = sum(1 for r, t, _ in pairs if r["lat_score"] > t["lat_score"])
    ref_tri1 = sum(1 for r, t, _ in pairs if r["tri_score"] > t["tri_score"])
    ref_poly = sum(1 for r, _, _ in pairs if r["reading_prior_sum"] < -0.5)
    t1_poly = sum(1 for _, t, _ in pairs if t["reading_prior_sum"] < -0.5)
    fewer_words = sum(1 for r, t, _ in pairs if t["n_words"] < r["n_words"])
    same_words = sum(1 for r, t, _ in pairs if t["n_words"] == r["n_words"])
    more_words = sum(1 for r, t, _ in pairs if t["n_words"] > r["n_words"])
    shorter_t1 = sum(1 for r, t, _ in pairs if t["n_chars"] < r["n_chars"])
    print(f"  MSNM gate on ref: Pass1+2={nn_both}, Pass1_only={nn_p1}, Unscored={nn_none}")
    print(f"  Stage wins (ref>top1): lat={ref_lat1}, tri={ref_tri1}; polyphone(<-0.5): ref={ref_poly}, top1={t1_poly}")
    print(f"  Word count (top1 vs ref): fewer={fewer_words}, same={same_words}, more={more_words}; top1 shorter chars={shorter_t1}")


def mcnemar(a, b):
    w = sum(y and not x for x, y in zip(a, b, strict=True))
    l = sum(x and not y for x, y in zip(a, b, strict=True))
    p = min(1.0, 2 * sum(math.comb(w + l, i) for i in range(min(w, l) + 1)) / (1 << (w + l)))
    return w, l, p


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--base-bin", type=Path, default=Path(".cache/base-dev"))
    ap.add_argument("--diag-bin", type=Path, default=Path(".cache/diag-ts-dev"))
    ap.add_argument("--ts-bin", type=Path, default=Path(".cache/ts-dev"))
    ap.add_argument("--save", type=Path, default=Path(".cache/diag_dev_order.json"))
    args = ap.parse_args()

    best_scores = load_best_entry_scores()
    print(f"Loaded {len(best_scores)} lexicon best entry scores", flush=True)

    cases = []
    for sp in ("v1-val", "v3-dev", "v4-dev", "v5"):
        cases.extend(load_bare_clean(sp))
    print(f"Loaded {len(cases)} bare/clean dev cases across 4 splits", flush=True)

    base_res = decode_base_ranks(args.base_bin, cases)
    ts_res = decode_base_ranks(args.ts_bin, cases)
    diag_res = decode_diag(args.diag_bin, cases, best_scores)

    # Verify diag-ts-dev is 100% rank-identical to ts-dev!
    for (i1, rk1, t1), (i2, cands) in zip(ts_res, diag_res, strict=True):
        assert i1 == i2
        ref = cases[i1][4]
        texts = [c["text"] for c in cands]
        rk2 = texts.index(ref) + 1 if ref in texts else 0
        assert rk1 == rk2 and t1 == (texts[0] if texts else ""), f"Mismatch at {i1}: {rk1}!={rk2}"
    print("PARITY OK: diag-ts-dev is 100% rank-identical and top1-identical to ts-dev across all 4,736 dev rows!", flush=True)

    # Per-split overview
    print("\n=== Dev split overview (bare/clean: base e463141 vs h1h2-fast) ===")
    for sp in ("v1-val", "v3-dev", "v4-dev", "v5", "ALL"):
        idxs = [i for i, c in enumerate(cases) if sp == "ALL" or c[0] == sp]
        b1 = [base_res[i][1] == 1 for i in idxs]
        b4 = [0 < base_res[i][1] <= 4 for i in idxs]
        b16 = [0 < base_res[i][1] <= 16 for i in idxs]
        t1 = [ts_res[i][1] == 1 for i in idxs]
        t4 = [0 < ts_res[i][1] <= 4 for i in idxs]
        t10 = [0 < ts_res[i][1] <= 10 for i in idxs]
        t16 = [0 < ts_res[i][1] <= 16 for i in idxs]
        w1, l1, p1 = mcnemar(b1, t1)
        w16, l16, p16 = mcnemar(b16, t16)
        print(
            f"  {sp:8} N={len(idxs):4d}  base={sum(b1):4d}/{sum(b4):4d}/{sum(b16):4d}  "
            f"h1h2={sum(t1):4d}/{sum(t4):4d}/{sum(t10):4d}(@10)/{sum(t16):4d}  "
            f"d@1={sum(t1)-sum(b1):+4d} ({w1}W/{l1}L p={p1:.3g})  "
            f"d@4={sum(t4)-sum(b4):+4d}  d@16={sum(t16)-sum(b16):+4d} ({w16}W/{l16}L)"
        )

    group_a = []  # ref in @4, not @1 under h1h2-fast
    group_b = []  # h1h2-fast demoted correct base @1 (losses)
    group_b_in4 = []
    group_c = []  # h1h2-fast promoted base miss to @1 (wins)
    group_d = []  # ref in @5..@10 under h1h2-fast

    loss_ranks = Counter()
    for i, c in enumerate(cases):
        ref = c[4]
        brk = base_res[i][1]
        trk = ts_res[i][1]
        cands = diag_res[i][1]
        if not cands:
            continue
        top1 = cands[0]
        ref_cand = next((x for x in cands if x["text"] == ref), None)

        if 2 <= trk <= 4 and ref_cand is not None:
            group_a.append((ref_cand, top1, c))
        if 5 <= trk <= 10 and ref_cand is not None:
            group_d.append((ref_cand, top1, c))
        if brk == 1 and trk != 1:
            loss_ranks[trk] += 1
            if ref_cand is not None:
                group_b.append((ref_cand, top1, c))
                if trk <= 4:
                    group_b_in4.append((ref_cand, top1, c))
        if brk != 1 and trk == 1 and ref_cand is not None:
            # Compare against runner-up (rank 2)
            if len(cands) >= 2:
                group_c.append((ref_cand, cands[1], c))

    print(f"\nLoss rank distribution under h1h2-fast (base @1 -> h1h2 miss, total={sum(loss_ranks.values())}): {dict(sorted(loss_ranks.items()))}")

    summarize_group("Group A: ref in @2..@4 under h1h2-fast (all dev)", group_a)
    summarize_group("Group B: h1h2-fast LOSSES vs base e463141 (ref present in h1h2)", group_b)
    summarize_group("Group B (in @2..@4 only)", group_b_in4)
    summarize_group("Group D: ref in @5..@10 under h1h2-fast", group_d)
    summarize_group("Group C: h1h2-fast WINS vs base (ref @1 vs runner-up @2)", group_c)

    # Save compact dataset for fast offline counterfactual exploration
    saved = []
    for i, c in enumerate(cases):
        saved.append({
            "split": c[0],
            "ref": c[4],
            "base_rank": base_res[i][1],
            "ts_rank": ts_res[i][1],
            "cands": [
                {k: v for k, v in cand.items() if k != "words"}
                for cand in diag_res[i][1][:16]
            ],
        })
    args.save.write_text(json.dumps(saved, ensure_ascii=False))
    print(f"\nSaved {len(saved)} diagnostic rows to {args.save}", flush=True)


if __name__ == "__main__":
    main()
