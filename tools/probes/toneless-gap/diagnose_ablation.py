"""Targeted Step 0 ablation on dev (v1-val + v2, N=1,664):
1. Isolate lattice w_lm vs trigram w_tri vs neural w_nn vs cap vs neural window (k, m).
2. Inspect exact W/L examples of higher w_lm so we understand the mechanism (and why w=0.90/1.00 loses).
3. Check trigram backoff / OOV stats on gap rows.
"""
from collections import Counter
from concurrent.futures import ThreadPoolExecutor
import json
import os
from pathlib import Path
import subprocess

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


def run_top(items, overrides=None, workers=6):
    env = env_for(overrides)
    indexed = list(enumerate(items))

    def chunk(group):
        inp = "".join(f"{k}\n" for _, (k, _) in group)
        p = subprocess.run(
            [str(BASE_BIN), "--decode-batch", "-"],
            input=inp, text=True, capture_output=True, check=True, env=env,
        )
        blocks = [b for b in p.stdout.split("\n\n") if b.strip()]
        res = []
        for (orig_i, (_, ref)), blk in zip(group, blocks, strict=True):
            texts = [l.split("\t")[0] for l in blk.splitlines()[1:]]
            rk = texts.index(ref) + 1 if ref in texts else 0
            res.append((orig_i, rk, texts[0] if texts else ""))
        return res

    out = [None] * len(items)
    with ThreadPoolExecutor(workers) as pool:
        for res in pool.map(chunk, [indexed[i::workers] for i in range(workers)]):
            for orig_i, rk, top in res:
                out[orig_i] = (rk, top)
    return out


def main():
    data = json.loads(Path(".cache/toneless_gap_diag.json").read_text(encoding="utf-8"))
    docs = data["docs"]
    n = len(docs)
    bare_clean = [(d["bare_keys"], d["text"]) for d in docs]
    bare_nb = [(d["bare_neighbor"], d["text"]) for d in docs]

    base_c = run_top(bare_clean)
    base_nb = run_top(bare_nb)
    b1 = sum(r == 1 for r, _ in base_c)
    b16 = sum(0 < r <= 16 for r, _ in base_c)
    bn1 = sum(r == 1 for r, _ in base_nb)

    # Fine-grained grid around w_lm 0.65..0.85, keeping w_nn around 0.40..0.55, cap 6/8/10/12, k=5/8/10
    tests = [
        ("w_lm=0.65, tri=0.73, eos=0.35, nn=0.40", {"MISSTYPE_WORD_LM_WEIGHT": "0.65", "MISSTYPE_RERANK_TRIGRAM_WEIGHT": "0.73"}),
        ("w_lm=0.70, tri=0.78, eos=0.35, nn=0.40", {"MISSTYPE_WORD_LM_WEIGHT": "0.70", "MISSTYPE_RERANK_TRIGRAM_WEIGHT": "0.78"}),
        ("w_lm=0.75, tri=0.83, eos=0.35, nn=0.40", {"MISSTYPE_WORD_LM_WEIGHT": "0.75", "MISSTYPE_RERANK_TRIGRAM_WEIGHT": "0.83"}),
        ("w_lm=0.75, tri=0.83, eos=0.42, nn=0.45, neos=0.17", {
            "MISSTYPE_WORD_LM_WEIGHT": "0.75", "MISSTYPE_RERANK_TRIGRAM_WEIGHT": "0.83",
            "MISSTYPE_RERANK_EOS_WEIGHT": "0.42", "MISSTYPE_NEURAL_WEIGHT": "0.45", "MISSTYPE_NEURAL_EOS_WEIGHT": "0.17"}),
        ("w_lm=0.75, tri=0.83, eos=0.42, nn=0.45, k=8, m=5", {
            "MISSTYPE_WORD_LM_WEIGHT": "0.75", "MISSTYPE_RERANK_TRIGRAM_WEIGHT": "0.83",
            "MISSTYPE_RERANK_EOS_WEIGHT": "0.42", "MISSTYPE_NEURAL_WEIGHT": "0.45", "MISSTYPE_NEURAL_EOS_WEIGHT": "0.17",
            "MISSTYPE_NEURAL_MAX_CANDS": "8", "MISSTYPE_NEURAL_MARGIN": "5.0"}),
        ("w_lm=0.75, tri=0.83, eos=0.42, nn=0.45, cap=8, k=8, m=5", {
            "MISSTYPE_WORD_LM_WEIGHT": "0.75", "MISSTYPE_RERANK_TRIGRAM_WEIGHT": "0.83",
            "MISSTYPE_RERANK_EOS_WEIGHT": "0.42", "MISSTYPE_NEURAL_WEIGHT": "0.45", "MISSTYPE_NEURAL_EOS_WEIGHT": "0.17",
            "MISSTYPE_TONELESS_CAP": "8", "MISSTYPE_NEURAL_MAX_CANDS": "8", "MISSTYPE_NEURAL_MARGIN": "5.0"}),
        ("w_lm=0.75, tri=0.83, eos=0.42, nn=0.45, cap=10, k=8, m=5", {
            "MISSTYPE_WORD_LM_WEIGHT": "0.75", "MISSTYPE_RERANK_TRIGRAM_WEIGHT": "0.83",
            "MISSTYPE_RERANK_EOS_WEIGHT": "0.42", "MISSTYPE_NEURAL_WEIGHT": "0.45", "MISSTYPE_NEURAL_EOS_WEIGHT": "0.17",
            "MISSTYPE_TONELESS_CAP": "10", "MISSTYPE_NEURAL_MAX_CANDS": "8", "MISSTYPE_NEURAL_MARGIN": "5.0"}),
        ("w_lm=0.75, tri=0.83, eos=0.42, nn=0.45, cap=12, k=8, m=5", {
            "MISSTYPE_WORD_LM_WEIGHT": "0.75", "MISSTYPE_RERANK_TRIGRAM_WEIGHT": "0.83",
            "MISSTYPE_RERANK_EOS_WEIGHT": "0.42", "MISSTYPE_NEURAL_WEIGHT": "0.45", "MISSTYPE_NEURAL_EOS_WEIGHT": "0.17",
            "MISSTYPE_TONELESS_CAP": "12", "MISSTYPE_NEURAL_MAX_CANDS": "8", "MISSTYPE_NEURAL_MARGIN": "5.0"}),
        ("w_lm=0.75, tri=0.83, eos=0.42, nn=0.45, cap=12, k=10, m=6", {
            "MISSTYPE_WORD_LM_WEIGHT": "0.75", "MISSTYPE_RERANK_TRIGRAM_WEIGHT": "0.83",
            "MISSTYPE_RERANK_EOS_WEIGHT": "0.42", "MISSTYPE_NEURAL_WEIGHT": "0.45", "MISSTYPE_NEURAL_EOS_WEIGHT": "0.17",
            "MISSTYPE_TONELESS_CAP": "12", "MISSTYPE_NEURAL_MAX_CANDS": "10", "MISSTYPE_NEURAL_MARGIN": "6.0"}),
        ("w_lm=0.80, tri=0.88, eos=0.45, nn=0.50, cap=12, k=10, m=6", {
            "MISSTYPE_WORD_LM_WEIGHT": "0.80", "MISSTYPE_RERANK_TRIGRAM_WEIGHT": "0.88",
            "MISSTYPE_RERANK_EOS_WEIGHT": "0.45", "MISSTYPE_NEURAL_WEIGHT": "0.50", "MISSTYPE_NEURAL_EOS_WEIGHT": "0.18",
            "MISSTYPE_TONELESS_CAP": "12", "MISSTYPE_NEURAL_MAX_CANDS": "10", "MISSTYPE_NEURAL_MARGIN": "6.0"}),
        ("w_lm=0.70, tri=0.78, eos=0.40, nn=0.40, cap=12, k=10, m=6", {
            "MISSTYPE_WORD_LM_WEIGHT": "0.70", "MISSTYPE_RERANK_TRIGRAM_WEIGHT": "0.78",
            "MISSTYPE_RERANK_EOS_WEIGHT": "0.40", "MISSTYPE_NEURAL_WEIGHT": "0.40", "MISSTYPE_NEURAL_EOS_WEIGHT": "0.15",
            "MISSTYPE_TONELESS_CAP": "12", "MISSTYPE_NEURAL_MAX_CANDS": "10", "MISSTYPE_NEURAL_MARGIN": "6.0"}),
        ("w_lm=0.75, tri=0.75, eos=0.35, nn=0.40, cap=12 (no tri bump)", {
            "MISSTYPE_WORD_LM_WEIGHT": "0.75", "MISSTYPE_RERANK_TRIGRAM_WEIGHT": "0.75",
            "MISSTYPE_TONELESS_CAP": "12"}),
        ("w_lm=0.75, tri=0.90, eos=0.45, nn=0.45, cap=12, k=8, m=5", {
            "MISSTYPE_WORD_LM_WEIGHT": "0.75", "MISSTYPE_RERANK_TRIGRAM_WEIGHT": "0.90",
            "MISSTYPE_RERANK_EOS_WEIGHT": "0.45", "MISSTYPE_NEURAL_WEIGHT": "0.45", "MISSTYPE_NEURAL_EOS_WEIGHT": "0.17",
            "MISSTYPE_TONELESS_CAP": "12", "MISSTYPE_NEURAL_MAX_CANDS": "8", "MISSTYPE_NEURAL_MARGIN": "5.0"}),
    ]
    saved = {}
    for label, ov in tests:
        rc = run_top(bare_clean, ov)
        rnb = run_top(bare_nb, ov)
        saved[label] = rc
        c1 = sum(r == 1 for r, _ in rc)
        c4 = sum(0 < r <= 4 for r, _ in rc)
        c16 = sum(0 < r <= 16 for r, _ in rc)
        w1 = sum(r == 1 and br != 1 for (r, _), (br, _) in zip(rc, base_c))
        l1 = sum(r != 1 and br == 1 for (r, _), (br, _) in zip(rc, base_c))
        nb1 = sum(r == 1 for r, _ in rnb)
        v1_d = sum((r == 1) - (br == 1) for (r, _), (br, _), d in zip(rc, base_c, docs) if d["split"] == "v1-val")
        v2_d = sum((r == 1) - (br == 1) for (r, _), (br, _), d in zip(rc, base_c, docs) if d["split"] == "v2")
        print(
            f"  {label:60s}: {c1:4d}/{c4:4d}/{c16:4d} (d1={c1-b1:+4d} [{w1}W/{l1}L] v1:{v1_d:+3d} v2:{v2_d:+3d} d16={c16-b16:+3d}) nb={nb1:3d}({nb1-bn1:+3d})",
            flush=True,
        )

    # Inspect wins and losses of w_lm=0.75, tri=0.83, eos=0.42, nn=0.45, cap=12, k=8, m=5
    best_lbl = "w_lm=0.75, tri=0.83, eos=0.42, nn=0.45, cap=12, k=8, m=5"
    rc = saved[best_lbl]
    wins = [(docs[i], base_c[i], rc[i]) for i in range(n) if rc[i][0] == 1 and base_c[i][0] != 1]
    losses = [(docs[i], base_c[i], rc[i]) for i in range(n) if rc[i][0] != 1 and base_c[i][0] == 1]
    print(f"\n=== Inspection of {best_lbl}: {len(wins)}W / {len(losses)}L ===")
    print("  Wins by baseline bare rank:", Counter("absent" if b[0] == 0 else f"rk{b[0]}" if b[0] <= 5 else "rk6-16" if b[0] <= 16 else "rk17+" for _, b, _ in wins))
    print("  Sample wins (first 15):")
    for d, (brk, btop), (nrk, ntop) in wins[:15]:
        print(f"    [{d['split']}] ref={d['text']}  base_top={btop} (rk={brk})")
    print("  All losses (up to 25):")
    for d, (brk, btop), (nrk, ntop) in losses[:25]:
        print(f"    [{d['split']}] ref={d['text']}  new_top={ntop} (new_rk={nrk})")


if __name__ == "__main__":
    main()
