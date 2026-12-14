"""Check w_lm == w_tri grid and neural window on dev (v1-val + v2, N=1,664),
plus check beam=32 and toneless.tsv effect, and check exact backoff/context stats.
"""
from collections import Counter
from concurrent.futures import ThreadPoolExecutor
import json
import os
from pathlib import Path
import struct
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
    n = len(docs)
    bare_clean = [(d["bare_keys"], d["text"]) for d in docs]
    bare_nb = [(d["bare_neighbor"], d["text"]) for d in docs]

    base_c = run_ranks(bare_clean)
    base_nb = run_ranks(bare_nb)
    b1 = sum(r == 1 for r in base_c)
    b16 = sum(0 < r <= 16 for r in base_c)
    bn1 = sum(r == 1 for r in base_nb)

    tests = [
        ("w=tri=0.65, cap=6", {"MISSTYPE_WORD_LM_WEIGHT": "0.65", "MISSTYPE_RERANK_TRIGRAM_WEIGHT": "0.65"}),
        ("w=tri=0.70, cap=6", {"MISSTYPE_WORD_LM_WEIGHT": "0.70", "MISSTYPE_RERANK_TRIGRAM_WEIGHT": "0.70"}),
        ("w=tri=0.75, cap=6", {"MISSTYPE_WORD_LM_WEIGHT": "0.75", "MISSTYPE_RERANK_TRIGRAM_WEIGHT": "0.75"}),
        ("w=tri=0.80, cap=6", {"MISSTYPE_WORD_LM_WEIGHT": "0.80", "MISSTYPE_RERANK_TRIGRAM_WEIGHT": "0.80"}),
        ("w=tri=0.70, cap=10", {"MISSTYPE_WORD_LM_WEIGHT": "0.70", "MISSTYPE_RERANK_TRIGRAM_WEIGHT": "0.70", "MISSTYPE_TONELESS_CAP": "10"}),
        ("w=tri=0.75, cap=10", {"MISSTYPE_WORD_LM_WEIGHT": "0.75", "MISSTYPE_RERANK_TRIGRAM_WEIGHT": "0.75", "MISSTYPE_TONELESS_CAP": "10"}),
        ("w=tri=0.75, cap=12", {"MISSTYPE_WORD_LM_WEIGHT": "0.75", "MISSTYPE_RERANK_TRIGRAM_WEIGHT": "0.75", "MISSTYPE_TONELESS_CAP": "12"}),
        ("w=tri=0.80, cap=12", {"MISSTYPE_WORD_LM_WEIGHT": "0.80", "MISSTYPE_RERANK_TRIGRAM_WEIGHT": "0.80", "MISSTYPE_TONELESS_CAP": "12"}),
        ("w=tri=0.75, cap=12, k=8, m=5", {
            "MISSTYPE_WORD_LM_WEIGHT": "0.75", "MISSTYPE_RERANK_TRIGRAM_WEIGHT": "0.75",
            "MISSTYPE_TONELESS_CAP": "12", "MISSTYPE_NEURAL_MAX_CANDS": "8", "MISSTYPE_NEURAL_MARGIN": "5.0"}),
        ("w=tri=0.75, cap=12, k=10, m=6", {
            "MISSTYPE_WORD_LM_WEIGHT": "0.75", "MISSTYPE_RERANK_TRIGRAM_WEIGHT": "0.75",
            "MISSTYPE_TONELESS_CAP": "12", "MISSTYPE_NEURAL_MAX_CANDS": "10", "MISSTYPE_NEURAL_MARGIN": "6.0"}),
        ("w=tri=0.75, cap=10, k=8, m=5", {
            "MISSTYPE_WORD_LM_WEIGHT": "0.75", "MISSTYPE_RERANK_TRIGRAM_WEIGHT": "0.75",
            "MISSTYPE_TONELESS_CAP": "10", "MISSTYPE_NEURAL_MAX_CANDS": "8", "MISSTYPE_NEURAL_MARGIN": "5.0"}),
        ("w=tri=0.75, eos=0.45, cap=12, k=8, m=5", {
            "MISSTYPE_WORD_LM_WEIGHT": "0.75", "MISSTYPE_RERANK_TRIGRAM_WEIGHT": "0.75",
            "MISSTYPE_RERANK_EOS_WEIGHT": "0.45", "MISSTYPE_TONELESS_CAP": "12",
            "MISSTYPE_NEURAL_MAX_CANDS": "8", "MISSTYPE_NEURAL_MARGIN": "5.0"}),
        ("w=tri=0.75, eos=0.45, nn=0.45, cap=12, k=10, m=6", {
            "MISSTYPE_WORD_LM_WEIGHT": "0.75", "MISSTYPE_RERANK_TRIGRAM_WEIGHT": "0.75",
            "MISSTYPE_RERANK_EOS_WEIGHT": "0.45", "MISSTYPE_NEURAL_WEIGHT": "0.45",
            "MISSTYPE_TONELESS_CAP": "12", "MISSTYPE_NEURAL_MAX_CANDS": "10", "MISSTYPE_NEURAL_MARGIN": "6.0"}),
        ("w=tri=0.80, eos=0.45, cap=12, k=10, m=6", {
            "MISSTYPE_WORD_LM_WEIGHT": "0.80", "MISSTYPE_RERANK_TRIGRAM_WEIGHT": "0.80",
            "MISSTYPE_RERANK_EOS_WEIGHT": "0.45", "MISSTYPE_TONELESS_CAP": "12",
            "MISSTYPE_NEURAL_MAX_CANDS": "10", "MISSTYPE_NEURAL_MARGIN": "6.0"}),
        ("w=tri=0.75, cap=16, k=10, m=6", {
            "MISSTYPE_WORD_LM_WEIGHT": "0.75", "MISSTYPE_RERANK_TRIGRAM_WEIGHT": "0.75",
            "MISSTYPE_TONELESS_CAP": "16", "MISSTYPE_NEURAL_MAX_CANDS": "10", "MISSTYPE_NEURAL_MARGIN": "6.0"}),
    ]
    for label, ov in tests:
        rc = run_ranks(bare_clean, ov)
        rnb = run_ranks(bare_nb, ov)
        c1 = sum(r == 1 for r in rc)
        c4 = sum(0 < r <= 4 for r in rc)
        c16 = sum(0 < r <= 16 for r in rc)
        w1 = sum(r == 1 and br != 1 for r, br in zip(rc, base_c))
        l1 = sum(r != 1 and br == 1 for r, br in zip(rc, base_c))
        nb1 = sum(r == 1 for r in rnb)
        v1_d = sum((r == 1) - (br == 1) for r, br, d in zip(rc, base_c, docs) if d["split"] == "v1-val")
        v2_d = sum((r == 1) - (br == 1) for r, br, d in zip(rc, base_c, docs) if d["split"] == "v2")
        print(
            f"  {label:52s}: {c1:4d}/{c4:4d}/{c16:4d} (d1={c1-b1:+4d} [{w1}W/{l1}L] v1:{v1_d:+3d} v2:{v2_d:+3d} d16={c16-b16:+3d}) nb={nb1:3d}({nb1-bn1:+3d})",
            flush=True,
        )


if __name__ == "__main__":
    main()
