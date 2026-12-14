"""Deeper Step 0 diagnostic sweeps on dev data (v1-val + v2, N=1,664).

Checks:
1. Per-split breakdown of gap (v1-val vs v2) and error subtypes (tone-only vs same-tone, shorter vs longer splits).
2. Systematic parameter sweep on base-dev across w_lm, w_tri, w_tri_eos, w_nn, w_nn_eos,
   nn_max_cands, nn_margin, word_penalty, toneless_cap (measuring bare/clean @1/@4/@16 AND bare/neighbor @1).
3. Exact analysis of why w_lm > 0.5 helps bare so much (which gap categories are recovered!).
"""
from collections import Counter
from concurrent.futures import ThreadPoolExecutor
import json
import os
from pathlib import Path
import subprocess
import sys

MODEL = Path("Resources/word_model.bin").resolve()
BASE_BIN = Path(".cache/base-dev").resolve()
RES_DIR = Path("dist/MisstypeIME.app/Contents/Resources").resolve()


def env_for(overrides=None):
    env = {k: v for k, v in os.environ.items() if not k.startswith("MISSTYPE_")}
    env["MISSTYPE_WORD_LM"] = str(MODEL)
    env["MISSTYPE_WORD_LM_WEIGHT"] = "0.5"
    env["MISSTYPE_RESOURCES"] = str(RES_DIR)
    if overrides:
        env.update(overrides)
    return env


def run_ranks(items, overrides=None, workers=6):
    env = env_for(overrides)
    indexed = list(enumerate(items))

    def chunk(group):
        inp = "".join(f"{k}\n" for _, (k, _) in group)
        p = subprocess.run(
            [str(BASE_BIN), "--decode-batch", "-"],
            input=inp, text=True, capture_output=True, check=True, env=env,
        )
        blocks = [b for b in p.stdout.split("\n\n") if b.strip()]
        assert len(blocks) == len(group)
        res = []
        for (orig_i, (_, ref)), blk in zip(group, blocks, strict=True):
            texts = [l.split("\t")[0] for l in blk.splitlines()[1:]]
            rk = texts.index(ref) + 1 if ref in texts else 0
            res.append((orig_i, rk))
        return res

    out = [0] * len(items)
    with ThreadPoolExecutor(workers) as pool:
        for res in pool.map(chunk, [indexed[i::workers] for i in range(workers)]):
            for orig_i, rk in res:
                out[orig_i] = rk
    return out


def main():
    data = json.loads(Path(".cache/toneless_gap_diag.json").read_text(encoding="utf-8"))
    docs = data["docs"]
    toned_diag = data["toned"]
    bare_diag = data["bare"]
    n = len(docs)

    # 1. Check syllable_split_len_diff shorter vs longer, and single_char same-tone vs diff-tone
    gap_idxs = [i for i in range(n) if toned_diag[i]["final_rank"] == 1 and bare_diag[i]["final_rank"] != 1]
    len_diff = Counter()
    for i in gap_idxs:
        ref = docs[i]["text"]
        top1 = bare_diag[i]["cands"][0]["text"]
        if len(top1) != len(ref):
            len_diff["shorter" if len(top1) < len(ref) else "longer"] += 1
    print("Syllable-split length diff direction:", dict(len_diff))

    # Per-split rank buckets
    for sp in ("v1-val", "v2"):
        g = [i for i in gap_idxs if docs[i]["split"] == sp]
        c = Counter()
        for i in g:
            r = bare_diag[i]["final_rank"]
            if r == 0: c["absent"] += 1
            elif r == 2: c["rk2"] += 1
            elif r <= 4: c["rk3-4"] += 1
            elif r <= 5: c["rk5"] += 1
            elif r <= 16: c["rk6-16"] += 1
            else: c["rk17-19"] += 1
        print(f"Gap ranks [{sp}] (N={len(g)}):", dict(c))

    bare_clean = [(d["bare_keys"], d["text"]) for d in docs]
    bare_nb = [(d["bare_neighbor"], d["text"]) for d in docs]

    base_c = run_ranks(bare_clean)
    base_nb = run_ranks(bare_nb)
    b1 = sum(r == 1 for r in base_c)
    b4 = sum(0 < r <= 4 for r in base_c)
    b16 = sum(0 < r <= 16 for r in base_c)
    bn1 = sum(r == 1 for r in base_nb)
    print(f"\nBaseline (N={n}): bare/clean={b1}/{b4}/{b16} ({100*b1/n:.2f}%)  bare/neighbor@1={bn1} ({100*bn1/n:.2f}%)", flush=True)

    # 2. Sweep w_lm alone (with default w_tri/w_nn scaling) and decoupled combinations
    sweeps = [
        # Vary w_lm with fixed default w_tri=0.58, w_eos=0.35, w_nn=0.40, w_neos=0.15
        ("w_lm=0.60 (default rerank)", {"MISSTYPE_WORD_LM_WEIGHT": "0.60", "MISSTYPE_RERANK_TRIGRAM_WEIGHT": "0.68"}),
        ("w_lm=0.70 (tri=0.78, nn=0.40)", {"MISSTYPE_WORD_LM_WEIGHT": "0.70", "MISSTYPE_RERANK_TRIGRAM_WEIGHT": "0.78"}),
        ("w_lm=0.80 (tri=0.88, nn=0.40)", {"MISSTYPE_WORD_LM_WEIGHT": "0.80", "MISSTYPE_RERANK_TRIGRAM_WEIGHT": "0.88"}),
        ("w_lm=0.90 (tri=0.98, nn=0.40)", {"MISSTYPE_WORD_LM_WEIGHT": "0.90", "MISSTYPE_RERANK_TRIGRAM_WEIGHT": "0.98"}),
        ("w_lm=1.00 (tri=1.08, nn=0.40)", {"MISSTYPE_WORD_LM_WEIGHT": "1.00", "MISSTYPE_RERANK_TRIGRAM_WEIGHT": "1.08"}),
        # Scale nn proportionally too!
        ("w_lm=0.70, tri=0.78, eos=0.45, nn=0.55, neos=0.20", {
            "MISSTYPE_WORD_LM_WEIGHT": "0.70", "MISSTYPE_RERANK_TRIGRAM_WEIGHT": "0.78",
            "MISSTYPE_RERANK_EOS_WEIGHT": "0.45", "MISSTYPE_NEURAL_WEIGHT": "0.55", "MISSTYPE_NEURAL_EOS_WEIGHT": "0.20"}),
        ("w_lm=0.80, tri=0.88, eos=0.50, nn=0.65, neos=0.25", {
            "MISSTYPE_WORD_LM_WEIGHT": "0.80", "MISSTYPE_RERANK_TRIGRAM_WEIGHT": "0.88",
            "MISSTYPE_RERANK_EOS_WEIGHT": "0.50", "MISSTYPE_NEURAL_WEIGHT": "0.65", "MISSTYPE_NEURAL_EOS_WEIGHT": "0.25"}),
        ("w_lm=0.90, tri=0.98, eos=0.55, nn=0.75, neos=0.28", {
            "MISSTYPE_WORD_LM_WEIGHT": "0.90", "MISSTYPE_RERANK_TRIGRAM_WEIGHT": "0.98",
            "MISSTYPE_RERANK_EOS_WEIGHT": "0.55", "MISSTYPE_NEURAL_WEIGHT": "0.75", "MISSTYPE_NEURAL_EOS_WEIGHT": "0.28"}),
        ("w_lm=1.00, tri=1.08, eos=0.60, nn=0.85, neos=0.30", {
            "MISSTYPE_WORD_LM_WEIGHT": "1.00", "MISSTYPE_RERANK_TRIGRAM_WEIGHT": "1.08",
            "MISSTYPE_RERANK_EOS_WEIGHT": "0.60", "MISSTYPE_NEURAL_WEIGHT": "0.85", "MISSTYPE_NEURAL_EOS_WEIGHT": "0.30"}),
        # Vary word_penalty with higher w_lm!
        ("w_lm=0.80, tri=0.88, eos=0.50, nn=0.65, wp=0.0", {
            "MISSTYPE_WORD_LM_WEIGHT": "0.80", "MISSTYPE_RERANK_TRIGRAM_WEIGHT": "0.88",
            "MISSTYPE_RERANK_EOS_WEIGHT": "0.50", "MISSTYPE_NEURAL_WEIGHT": "0.65", "MISSTYPE_NEURAL_EOS_WEIGHT": "0.25",
            "MISSTYPE_WORD_PENALTY": "0.0"}),
        ("w_lm=0.80, tri=0.88, eos=0.50, nn=0.65, wp=1.0", {
            "MISSTYPE_WORD_LM_WEIGHT": "0.80", "MISSTYPE_RERANK_TRIGRAM_WEIGHT": "0.88",
            "MISSTYPE_RERANK_EOS_WEIGHT": "0.50", "MISSTYPE_NEURAL_WEIGHT": "0.65", "MISSTYPE_NEURAL_EOS_WEIGHT": "0.25",
            "MISSTYPE_WORD_PENALTY": "1.0"}),
        ("w_lm=0.80, tri=0.88, eos=0.50, nn=0.65, wp=1.5", {
            "MISSTYPE_WORD_LM_WEIGHT": "0.80", "MISSTYPE_RERANK_TRIGRAM_WEIGHT": "0.88",
            "MISSTYPE_RERANK_EOS_WEIGHT": "0.50", "MISSTYPE_NEURAL_WEIGHT": "0.65", "MISSTYPE_NEURAL_EOS_WEIGHT": "0.25",
            "MISSTYPE_WORD_PENALTY": "1.5"}),
        ("w_lm=0.80, tri=0.88, eos=0.50, nn=0.65, k=10, m=6", {
            "MISSTYPE_WORD_LM_WEIGHT": "0.80", "MISSTYPE_RERANK_TRIGRAM_WEIGHT": "0.88",
            "MISSTYPE_RERANK_EOS_WEIGHT": "0.50", "MISSTYPE_NEURAL_WEIGHT": "0.65", "MISSTYPE_NEURAL_EOS_WEIGHT": "0.25",
            "MISSTYPE_NEURAL_MAX_CANDS": "10", "MISSTYPE_NEURAL_MARGIN": "6.0"}),
        ("w_lm=0.80, tri=0.88, eos=0.50, nn=0.65, cap=12, k=10, m=6", {
            "MISSTYPE_WORD_LM_WEIGHT": "0.80", "MISSTYPE_RERANK_TRIGRAM_WEIGHT": "0.88",
            "MISSTYPE_RERANK_EOS_WEIGHT": "0.50", "MISSTYPE_NEURAL_WEIGHT": "0.65", "MISSTYPE_NEURAL_EOS_WEIGHT": "0.25",
            "MISSTYPE_TONELESS_CAP": "12", "MISSTYPE_NEURAL_MAX_CANDS": "10", "MISSTYPE_NEURAL_MARGIN": "6.0"}),
        ("w_lm=0.90, tri=0.98, eos=0.55, nn=0.75, cap=12, k=10, m=6", {
            "MISSTYPE_WORD_LM_WEIGHT": "0.90", "MISSTYPE_RERANK_TRIGRAM_WEIGHT": "0.98",
            "MISSTYPE_RERANK_EOS_WEIGHT": "0.55", "MISSTYPE_NEURAL_WEIGHT": "0.75", "MISSTYPE_NEURAL_EOS_WEIGHT": "0.28",
            "MISSTYPE_TONELESS_CAP": "12", "MISSTYPE_NEURAL_MAX_CANDS": "10", "MISSTYPE_NEURAL_MARGIN": "6.0"}),
        ("w_lm=1.00, tri=1.08, eos=0.60, nn=0.85, cap=12, k=10, m=6", {
            "MISSTYPE_WORD_LM_WEIGHT": "1.00", "MISSTYPE_RERANK_TRIGRAM_WEIGHT": "1.08",
            "MISSTYPE_RERANK_EOS_WEIGHT": "0.60", "MISSTYPE_NEURAL_WEIGHT": "0.85", "MISSTYPE_NEURAL_EOS_WEIGHT": "0.30",
            "MISSTYPE_TONELESS_CAP": "12", "MISSTYPE_NEURAL_MAX_CANDS": "10", "MISSTYPE_NEURAL_MARGIN": "6.0"}),
    ]
    print("\n--- Parameter sweep on dev (N=1,664) ---")
    for label, ov in sweeps:
        rc = run_ranks(bare_clean, ov)
        rnb = run_ranks(bare_nb, ov)
        c1 = sum(r == 1 for r in rc)
        c4 = sum(0 < r <= 4 for r in rc)
        c16 = sum(0 < r <= 16 for r in rc)
        w1 = sum(r == 1 and br != 1 for r, br in zip(rc, base_c))
        l1 = sum(r != 1 and br == 1 for r, br in zip(rc, base_c))
        nb1 = sum(r == 1 for r in rnb)
        # Also split v1-val vs v2!
        v1_d = sum((r == 1) - (br == 1) for r, br, d in zip(rc, base_c, docs) if d["split"] == "v1-val")
        v2_d = sum((r == 1) - (br == 1) for r, br, d in zip(rc, base_c, docs) if d["split"] == "v2")
        print(
            f"  {label:58s}: clean={c1:4d}/{c4:4d}/{c16:4d} (d1={c1-b1:+4d} [{w1}W/{l1}L] v1:{v1_d:+3d} v2:{v2_d:+3d} d16={c16-b16:+3d})  nb@1={nb1:3d} ({nb1-bn1:+4d})",
            flush=True,
        )


if __name__ == "__main__":
    main()
