"""Step 0 diagnosis of the toned vs bare (toneless) gap on dev data (v1-val + v2).

Runs `.cache/probe-dev --decode-batch - --diag` on paired toned/clean and bare/clean
rows from v1 validation (640 docs) and v2 (1,024 docs), verifies 100% rank parity
with `.cache/base-dev`, classifies every gap row (toned @1 right, bare @1 wrong),
decomposes per-stage and per-feature score components, and runs counterfactual sweeps.
"""
from collections import Counter, defaultdict
from concurrent.futures import ThreadPoolExecutor
import hashlib
import json
import math
import os
from pathlib import Path
import random
import subprocess
import sys

sys.path.insert(0, str(Path("tools").resolve()))
from probe_forgiving import NEIGHBORS, TONE_KEYS, make_keys  # noqa: E402

MODEL = Path("Resources/word_model.bin").resolve()
BASE_BIN = Path(".cache/base-dev").resolve()
PROBE_BIN = Path(".cache/probe-dev").resolve()
RES_DIR = Path("dist/MisstypeIME.app/Contents/Resources").resolve()

DEV_SPLITS = [
    ("v1-val", Path(".cache/ranking-v1/validation.jsonl"),
     "8b7edb863b907546b3fad00959ff7698aa0945c4481bb683cce12eecc01f805f", 501214),
    ("v2", Path(".cache/ranking-v2/confirmation.jsonl"),
     "796e3ffba297dddc5317f8214e1c8080cc6ff9320c2a69ee7a2f358c15a7ede2", 501215),
]

MODES = ("toned", "partial", "bare")
EDITS = ("clean", "neighbor", "transpose", "delete", "insert", "wrong")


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


def env_for(overrides=None):
    env = {k: v for k, v in os.environ.items() if not k.startswith("MISSTYPE_")}
    env["MISSTYPE_WORD_LM"] = str(MODEL)
    env["MISSTYPE_WORD_LM_WEIGHT"] = "0.5"
    env["MISSTYPE_RESOURCES"] = str(RES_DIR)
    if overrides:
        env.update(overrides)
    return env


def load_dev_docs():
    docs = []
    for split_name, path, want_sha, seed in DEV_SPLITS:
        data = path.read_bytes()
        assert sha(data) == want_sha, f"SHA mismatch for {split_name}"
        for idx, line in enumerate(data.splitlines()):
            doc_id, domain, text, reading = json.loads(line)
            rng = random.Random(str(seed) + doc_id)
            v = variants_with_insert(reading, rng)
            docs.append({
                "split": split_name,
                "idx": idx,
                "doc_id": doc_id,
                "domain": domain,
                "text": text,
                "reading": reading,
                "toned_keys": v["toned/clean"],
                "bare_keys": v["bare/clean"],
                "bare_neighbor": v["bare/neighbor"],
            })
    return docs


def run_diag(items, overrides=None, workers=6):
    """Run probe-dev --decode-batch - --diag on [(keys, ref), ...]."""
    env = env_for(overrides)
    indexed = list(enumerate(items))

    def chunk(group):
        inp = "".join(f"{k}\t{ref}\n" for _, (k, ref) in group)
        p = subprocess.run(
            [str(PROBE_BIN), "--decode-batch", "-", "--diag"],
            input=inp, text=True, capture_output=True, check=True, env=env,
        )
        # Parse stderr audit+cand blocks
        parsed = []
        cur = None
        for line in p.stderr.splitlines():
            if line.startswith("audit\t"):
                f = line.split("\t")
                cur = {
                    "coverage": int(f[1]),
                    "search_rank": int(f[2]),
                    "tri_rank": int(f[3]),
                    "nn_elig": int(f[4]),
                    "nn_scored": bool(int(f[5])),
                    "nn_eos": bool(int(f[6])),
                    "final_rank": int(f[7]),
                    "tri_top_score": float(f[8]),
                    "tri_ref_score": float(f[9]) if f[9] != "-inf" else float("-inf"),
                    "tri_ref_idx": int(f[10]),
                    "cands": [],
                }
            elif line.startswith("cand\t") and cur is not None:
                f = line.split("\t")
                cur["cands"].append({
                    "rank": int(f[1]),
                    "text": f[2],
                    "recovered": bool(int(f[3])),
                    "promotable": bool(int(f[4])),
                    "repairs": int(f[5]),
                    "lat_score": float(f[6]),
                    "s_lat": float(f[7]),
                    "s_tri": float(f[8]),
                    "s_tri_eos": float(f[9]),
                    "tri_score": float(f[10]),
                    "n_words": int(f[11]),
                    "n_unk": int(f[12]),
                    "nn_scored": bool(int(f[13])),
                    "nn_eos": bool(int(f[14])),
                    "nn_body": float(f[15]),
                    "nn_right": float(f[16]),
                    "final_score": float(f[17]),
                    "align": f[18] if len(f) > 18 else "",
                })
            elif line == "end" and cur is not None:
                parsed.append(cur)
                cur = None
        assert len(parsed) == len(group), f"{len(parsed)} != {len(group)}"
        return [(orig_i, rec) for (orig_i, _), rec in zip(group, parsed, strict=True)]

    out = [None] * len(items)
    with ThreadPoolExecutor(workers) as pool:
        for res in pool.map(chunk, [indexed[i::workers] for i in range(workers)]):
            for orig_i, rec in res:
                out[orig_i] = rec
    return out


def run_ranks(binary, items, overrides=None, workers=6):
    env = env_for(overrides)
    indexed = list(enumerate(items))

    def chunk(group):
        inp = "".join(f"{k}\n" for _, (k, _) in group)
        p = subprocess.run(
            [str(binary), "--decode-batch", "-"],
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


def parse_spans(align_str: str) -> list[tuple[int, int]]:
    if not align_str:
        return []
    spans = []
    for part in align_str.split(","):
        a, b = part.split("-")
        spans.append((int(a), int(b)))
    return spans


def classify_error(ref: str, top1: str, toned_align: str, bare_align: str, reading_sylls: list[str]) -> str:
    if len(top1) != len(ref):
        return "syllable_split_len_diff"
    t_spans = parse_spans(toned_align)
    b_spans = parse_spans(bare_align)
    diffs = [i for i, (a, b) in enumerate(zip(ref, top1)) if a != b]
    if t_spans != b_spans:
        # Check if the differing positions cross word boundaries or change segmentation
        if len(diffs) == 1:
            return "segmentation_1char_diff"
        return "segmentation_multi_char"
    # Same word segmentation!
    if len(diffs) == 1:
        pos = diffs[0]
        # Is this differing char a standalone 1-char word or inside a multi-char word?
        span = next((s for s in b_spans if s[0] <= pos < s[1]), None)
        if span and (span[1] - span[0]) == 1:
            return "single_char_standalone"
        return "single_char_in_word"
    # Multiple chars differ under same word spans: check how many spans differ
    diff_spans = set()
    for pos in diffs:
        for si, s in enumerate(b_spans):
            if s[0] <= pos < s[1]:
                diff_spans.add(si)
    if len(diff_spans) == 1:
        return "word_homophone_single_word"
    return "multi_word_homophone"


def main():
    docs = load_dev_docs()
    print(f"Loaded {len(docs)} dev documents (v1-val={sum(d['split']=='v1-val' for d in docs)}, v2={sum(d['split']=='v2' for d in docs)})", flush=True)

    toned_items = [(d["toned_keys"], d["text"]) for d in docs]
    bare_items = [(d["bare_keys"], d["text"]) for d in docs]

    # Verify probe-dev parity with base-dev
    base_toned_r = run_ranks(BASE_BIN, toned_items)
    base_bare_r = run_ranks(BASE_BIN, bare_items)
    toned_diag = run_diag(toned_items)
    bare_diag = run_diag(bare_items)
    assert [r["final_rank"] for r in toned_diag] == base_toned_r, "Toned probe parity mismatch!"
    assert [r["final_rank"] for r in bare_diag] == base_bare_r, "Bare probe parity mismatch!"
    print("PARITY OK: probe-dev --diag matches base-dev on all 3,328 decodes.", flush=True)

    # Save raw diag cache for fast offline analysis
    cache_path = Path(".cache/toneless_gap_diag.json")
    cache_path.write_text(json.dumps({"docs": docs, "toned": toned_diag, "bare": bare_diag}, ensure_ascii=False))

    # 1. Summary per split & combined
    for split_filter in ("v1-val", "v2", "ALL"):
        idxs = [i for i, d in enumerate(docs) if split_filter == "ALL" or d["split"] == split_filter]
        n = len(idxs)
        t1 = sum(toned_diag[i]["final_rank"] == 1 for i in idxs)
        t16 = sum(0 < toned_diag[i]["final_rank"] <= 16 for i in idxs)
        b1 = sum(bare_diag[i]["final_rank"] == 1 for i in idxs)
        b4 = sum(0 < bare_diag[i]["final_rank"] <= 4 for i in idxs)
        b16 = sum(0 < bare_diag[i]["final_rank"] <= 16 for i in idxs)
        both_ok = sum(toned_diag[i]["final_rank"] == 1 and bare_diag[i]["final_rank"] == 1 for i in idxs)
        gap = [i for i in idxs if toned_diag[i]["final_rank"] == 1 and bare_diag[i]["final_rank"] != 1]
        bare_only = [i for i in idxs if toned_diag[i]["final_rank"] != 1 and bare_diag[i]["final_rank"] == 1]
        both_bad = sum(toned_diag[i]["final_rank"] != 1 and bare_diag[i]["final_rank"] != 1 for i in idxs)
        print(f"\n=== Split: {split_filter} (N={n}) ===")
        print(f"  Toned @1/@16: {t1}/{t16} ({100*t1/n:.2f}% / {100*t16/n:.2f}%)")
        print(f"  Bare  @1/@4/@16: {b1}/{b4}/{b16} ({100*b1/n:.2f}% / {100*b4/n:.2f}% / {100*b16/n:.2f}%)")
        print(f"  Paired: both_ok={both_ok}, GAP(toned_ok & bare_miss)={len(gap)}, bare_only={len(bare_only)}, both_miss={both_bad}")

    # Detailed breakdown on ALL gap rows (and by split)
    gap_idxs = [i for i in range(len(docs)) if toned_diag[i]["final_rank"] == 1 and bare_diag[i]["final_rank"] != 1]
    print(f"\n================ GAP BREAKDOWN (N={len(gap_idxs)}) ================")

    # A. Rank of reference in bare
    rank_buckets = Counter()
    for i in gap_idxs:
        r = bare_diag[i]["final_rank"]
        if r == 0:
            rank_buckets["absent (0)"] += 1
        elif r == 2:
            rank_buckets["rank 2"] += 1
        elif 3 <= r <= 4:
            rank_buckets["rank 3-4"] += 1
        elif r == 5:
            rank_buckets["rank 5"] += 1
        elif 6 <= r <= 8:
            rank_buckets["rank 6-8"] += 1
        elif 9 <= r <= 16:
            rank_buckets["rank 9-16"] += 1
        else:
            rank_buckets["rank 17-19 (rec)"] += 1
    print("\n--- A. Reference rank in bare ---")
    for k in ("rank 2", "rank 3-4", "rank 5", "rank 6-8", "rank 9-16", "rank 17-19 (rec)", "absent (0)"):
        v = rank_buckets[k]
        print(f"  {k:20s}: {v:4d} ({100*v/len(gap_idxs):5.1f}%)")

    # B. Error type (comparing bare top-1 vs toned top-1/ref)
    err_types = Counter()
    err_by_present = defaultdict(Counter)
    examples_by_err = defaultdict(list)
    for i in gap_idxs:
        d = docs[i]
        td = toned_diag[i]
        bd = bare_diag[i]
        top1_c = bd["cands"][0]
        toned_top1_c = td["cands"][0]
        et = classify_error(d["text"], top1_c["text"], toned_top1_c["align"], top1_c["align"], d["reading"].split())
        err_types[et] += 1
        pres = "rank_2_16" if 1 < bd["final_rank"] <= 16 else "absent_or_17+"
        err_by_present[pres][et] += 1
        if len(examples_by_err[et]) < 5:
            examples_by_err[et].append((d["split"], d["text"], top1_c["text"], bd["final_rank"], bd["tri_rank"], bd["nn_scored"]))
    print("\n--- B. Error taxonomy (ALL gap | rank 2-16 | absent/17+) ---")
    for k, v in err_types.most_common():
        p1 = err_by_present["rank_2_16"][k]
        p2 = err_by_present["absent_or_17+"][k]
        print(f"  {k:28s}: {v:4d} ({100*v/len(gap_idxs):5.1f}%)  | in@16={p1:3d}  abs={p2:3d}")

    # C. Stage & coverage breakdown
    print("\n--- C. Which stage decided it ---")
    cov_absent = Counter()
    stage_present = Counter()
    nn_gate_why = Counter()
    for i in gap_idxs:
        bd = bare_diag[i]
        r = bd["final_rank"]
        if r == 0:
            cov_absent[bd["coverage"]] += 1
        elif 1 < r <= 16:
            sr, tr = bd["search_rank"], bd["tri_rank"]
            if tr == 1:
                stage_present["neural_broke_tri_rank1"] += 1
            elif sr == 1 and tr != 1:
                stage_present["trigram_broke_search_rank1"] += 1
            else:
                stage_present["never_rank1_at_any_stage"] += 1
            if bd["nn_scored"]:
                nn_gate_why["scored_with_eos" if bd["nn_eos"] else "scored_body_only"] += 1
            else:
                gap_s = bd["tri_top_score"] - bd["tri_ref_score"]
                idx_t = bd["tri_ref_idx"]
                if bd["nn_elig"] < 2:
                    nn_gate_why["unscored:elig<2 (top1 runaway >3.2)"] += 1
                elif idx_t > 5 and gap_s > 3.2:
                    nn_gate_why["unscored:rank>5 AND gap>3.2"] += 1
                elif idx_t > 5:
                    nn_gate_why["unscored:rank>5 ONLY (gap<=3.2)"] += 1
                elif gap_s > 3.2:
                    nn_gate_why["unscored:gap>3.2 ONLY (rank<=5)"] += 1
                else:
                    nn_gate_why["unscored:other"] += 1
        else:
            stage_present["in_recovery_tail_17_19"] += 1

    print("  Absent (final_rank==0) coverage:")
    cov_names = {4: "4:in_split_beam_lost_merge", 3: "3:clean_path_in_caps_lost_beam", 2: "2:clean_path_uncapped_only", 1: "1:no_clean_path_split_missed", 0: "0:other"}
    for k in (4, 3, 2, 1, 0):
        if cov_absent[k]:
            print(f"    {cov_names[k]:32s}: {cov_absent[k]:4d}")
    print("  Present (rank 2-16) stage trajectory:")
    for k, v in stage_present.most_common():
        print(f"    {k:32s}: {v:4d}")
    print("  Present (rank 2-16) MSNM gate status:")
    for k, v in nn_gate_why.most_common():
        print(f"    {k:38s}: {v:4d}")

    # D. Feature & score component comparison (ref vs bare top-1) for rank 2-16
    print("\n--- D. Score component breakdown on rank 2-16 gap rows (ref - bare_top1) ---")
    present_idxs = [i for i in gap_idxs if 1 < bare_diag[i]["final_rank"] <= 16]
    prefers = Counter()
    deltas = defaultdict(list)
    unk_stats = Counter()
    for i in present_idxs:
        d = docs[i]
        bd = bare_diag[i]
        top1 = bd["cands"][0]
        ref_c = next(c for c in bd["cands"] if c["text"] == d["text"])
        # Reconstruct lex_only = lat_score - 0.5 * s_lat
        lex_top = top1["lat_score"] - 0.5 * top1["s_lat"]
        lex_ref = ref_c["lat_score"] - 0.5 * ref_c["s_lat"]
        d_lex = lex_ref - lex_top
        d_bi = ref_c["s_lat"] - top1["s_lat"]
        d_tri = ref_c["s_tri"] - top1["s_tri"]
        d_teos = ref_c["s_tri_eos"] - top1["s_tri_eos"]
        d_tri_full = 0.58 * d_tri + 0.35 * d_teos
        d_nn_b = ref_c["nn_body"] - top1["nn_body"]
        d_nn_r = ref_c["nn_right"] - top1["nn_right"]
        d_nn_full = 0.40 * d_nn_b + 0.15 * d_nn_r
        d_words = ref_c["n_words"] - top1["n_words"]
        d_unk = ref_c["n_unk"] - top1["n_unk"]

        deltas["d_lex"].append(d_lex)
        deltas["d_bi"].append(d_bi)
        deltas["d_tri"].append(d_tri)
        deltas["d_tri_eos"].append(d_teos)
        deltas["d_nn_body"].append(d_nn_b)
        deltas["d_nn_right"].append(d_nn_r)
        deltas["d_words"].append(d_words)
        deltas["d_unk"].append(d_unk)
        deltas["d_final"].append(ref_c["final_score"] - top1["final_score"])

        if d_lex > 0: prefers["lex_only > 0 (ref better)"] += 1
        if d_bi > 0: prefers["bigram_lm > 0 (ref better)"] += 1
        if d_tri > 0: prefers["trigram_lm > 0 (ref better)"] += 1
        if d_tri_full > 0: prefers["trigram+eos > 0 (ref better)"] += 1
        if d_nn_b > 0: prefers["nn_body > 0 (ref better)"] += 1
        if d_nn_full > 0: prefers["nn_body+eos > 0 (ref better)"] += 1
        if d_nn_b > 0 and not ref_c["nn_scored"]: prefers["nn_body > 0 AMONG UNSCORED"] += 1
        if d_nn_b > 0 and ref_c["nn_scored"]: prefers["nn_body > 0 AMONG SCORED"] += 1
        if d_tri_full > 0 and d_nn_full > 0: prefers["BOTH tri+eos AND nn prefer ref (lex killed it!)"] += 1
        if ref_c["n_unk"] > top1["n_unk"]: unk_stats["ref_has_more_unk"] += 1
        elif ref_c["n_unk"] < top1["n_unk"]: unk_stats["top1_has_more_unk"] += 1
        elif ref_c["n_unk"] > 0: unk_stats["both_have_equal_unk>0"] += 1
        else: unk_stats["both_zero_unk"] += 1

    print(f"  Total present rank 2-16 gap rows: {len(present_idxs)}")
    for k, v in prefers.most_common():
        print(f"    {k:52s}: {v:4d} / {len(present_idxs)} ({100*v/len(present_idxs):5.1f}%)")
    print("  Mean deltas (ref - bare_top1):")
    for k, xs in deltas.items():
        print(f"    {k:12s}: mean={sum(xs)/len(xs):+7.3f}  med={sorted(xs)[len(xs)//2]:+7.3f}")
    print("  Word-model OOV (n_unk) on rank 2-16 gap rows:", dict(unk_stats))

    # E. Offline counterfactual rerank sweep over ALL 1,664 bare/clean and toned/clean docs!
    print("\n--- E. Offline counterfactual rerank simulation on ALL 1,664 dev docs (clean) ---")
    def sim_rerank(diags, docs_list, w_lex=1.0, w_tri=0.58, w_teos=0.35, w_nn=0.40, w_neos=0.15,
                   nn_top_k=16, nn_margin=999.0, word_pen_delta=0.0):
        ok1 = 0
        for d, diag in zip(docs_list, diags):
            cands = [c for c in diag["cands"] if not c["recovered"] and c["repairs"] == 0]
            if not cands:
                cands = diag["cands"]
            if not cands:
                continue
            # Base score = w_lex * (lat_score - 0.5*s_lat) + w_tri * s_tri + w_teos * s_tri_eos + word_pen_delta * n_words
            pre = []
            for c in cands:
                lex_only = c["lat_score"] - 0.5 * c["s_lat"]
                s = w_lex * lex_only + w_tri * c["s_tri"] + w_teos * c["s_tri_eos"] + word_pen_delta * c["n_words"]
                pre.append((s, c))
            pre.sort(key=lambda x: -x[0])
            top_pre = pre[0][0]
            scored = []
            for idx, (s, c) in enumerate(pre):
                if idx < nn_top_k and s >= top_pre - nn_margin:
                    scored.append((s + w_nn * c["nn_body"] + w_neos * c["nn_right"], c))
                else:
                    scored.append((s - 100.0, c))
            scored.sort(key=lambda x: -x[0])
            if scored[0][1]["text"] == d["text"]:
                ok1 += 1
        return ok1

    b_base = sum(r["final_rank"] == 1 for r in bare_diag)
    t_base = sum(r["final_rank"] == 1 for r in toned_diag)
    print(f"  Actual baseline @1: toned={t_base}/{len(docs)}, bare={b_base}/{len(docs)}")
    configs = [
        ("sim_prod (w_lex=1, w_tri=.58, w_nn=.40, k=5, m=3.2)", dict(w_lex=1.0, w_tri=0.58, w_teos=0.35, w_nn=0.40, w_neos=0.15, nn_top_k=5, nn_margin=3.2)),
        ("wider gate k=16, m=999 (same weights)", dict(w_lex=1.0, w_tri=0.58, w_teos=0.35, w_nn=0.40, w_neos=0.15, nn_top_k=16, nn_margin=999.0)),
        ("k=16, m=8.0, w_nn=0.60, w_neos=0.20", dict(w_lex=1.0, w_tri=0.58, w_teos=0.35, w_nn=0.60, w_neos=0.20, nn_top_k=16, nn_margin=8.0)),
        ("k=16, m=8.0, w_nn=0.80, w_neos=0.25", dict(w_lex=1.0, w_tri=0.58, w_teos=0.35, w_nn=0.80, w_neos=0.25, nn_top_k=16, nn_margin=8.0)),
        ("k=16, m=8.0, w_nn=1.00, w_neos=0.30", dict(w_lex=1.0, w_tri=0.58, w_teos=0.35, w_nn=1.00, w_neos=0.30, nn_top_k=16, nn_margin=8.0)),
        ("k=16, m=999, w_lex=0.5, w_tri=0.75, w_nn=0.60", dict(w_lex=0.5, w_tri=0.75, w_teos=0.40, w_nn=0.60, w_neos=0.20, nn_top_k=16, nn_margin=999.0)),
        ("k=16, m=999, w_lex=0.3, w_tri=0.85, w_nn=0.80", dict(w_lex=0.3, w_tri=0.85, w_teos=0.40, w_nn=0.80, w_neos=0.25, nn_top_k=16, nn_margin=999.0)),
        ("k=16, m=999, w_lex=0.0, w_tri=1.00, w_nn=0.80", dict(w_lex=0.0, w_tri=1.00, w_teos=0.40, w_nn=0.80, w_neos=0.25, nn_top_k=16, nn_margin=999.0)),
        ("k=16, m=999, w_lex=0.0, w_tri=0.00, w_nn=1.00 (MSNM only)", dict(w_lex=0.0, w_tri=0.0, w_teos=0.0, w_nn=1.0, w_neos=0.35, nn_top_k=16, nn_margin=999.0)),
        ("k=16, m=999, w_lex=0.0, w_tri=1.00, w_nn=0.00 (Tri only)", dict(w_lex=0.0, w_tri=1.0, w_teos=0.35, w_nn=0.0, w_neos=0.0, nn_top_k=16, nn_margin=999.0)),
        ("k=16, m=999, w_lex=0.5, w_tri=0.58, w_nn=0.40 (half lex)", dict(w_lex=0.5, w_tri=0.58, w_teos=0.35, w_nn=0.40, w_neos=0.15, nn_top_k=16, nn_margin=999.0)),
        ("k=16, m=999, w_lex=0.0, w_tri=0.58, w_nn=0.40 (zero lex)", dict(w_lex=0.0, w_tri=0.58, w_teos=0.35, w_nn=0.40, w_neos=0.15, nn_top_k=16, nn_margin=999.0)),
    ]
    for name, kw in configs:
        b = sim_rerank(bare_diag, docs, **kw)
        t = sim_rerank(toned_diag, docs, **kw)
        print(f"  {name:58s}: bare={b:4d} ({b-b_base:+4d})  toned={t:4d} ({t-t_base:+4d})")

    # F. Real decoder sweeps with existing env flags on ALL 1,664 dev docs (bare/clean + toned/clean)
    print("\n--- F. Real decoder flag sweeps on ALL 1,664 dev docs (base-dev) ---")
    flag_runs = [
        ("baseline", {}),
        ("nn_off (w_nn=0)", {"MISSTYPE_NEURAL_WEIGHT": "0"}),
        ("cap=12", {"MISSTYPE_TONELESS_CAP": "12"}),
        ("cap=24", {"MISSTYPE_TONELESS_CAP": "24"}),
        ("nn_k=10, m=6.0", {"MISSTYPE_NEURAL_MAX_CANDS": "10", "MISSTYPE_NEURAL_MARGIN": "6.0"}),
        ("nn_k=16, m=12.0", {"MISSTYPE_NEURAL_MAX_CANDS": "16", "MISSTYPE_NEURAL_MARGIN": "12.0"}),
        ("nn_w=0.60, eos=0.22", {"MISSTYPE_NEURAL_WEIGHT": "0.60", "MISSTYPE_NEURAL_EOS_WEIGHT": "0.22"}),
        ("nn_w=0.80, eos=0.25, k=12, m=8", {"MISSTYPE_NEURAL_WEIGHT": "0.80", "MISSTYPE_NEURAL_EOS_WEIGHT": "0.25", "MISSTYPE_NEURAL_MAX_CANDS": "12", "MISSTYPE_NEURAL_MARGIN": "8.0"}),
        ("w_lm=0.70, w_tri=0.80, w_nn=0.60", {"MISSTYPE_WORD_LM_WEIGHT": "0.70", "MISSTYPE_RERANK_TRIGRAM_WEIGHT": "0.80", "MISSTYPE_NEURAL_WEIGHT": "0.60"}),
        ("w_lm=0.80, w_tri=0.90, w_nn=0.80, k=12, m=8", {"MISSTYPE_WORD_LM_WEIGHT": "0.80", "MISSTYPE_RERANK_TRIGRAM_WEIGHT": "0.90", "MISSTYPE_NEURAL_WEIGHT": "0.80", "MISSTYPE_NEURAL_MAX_CANDS": "12", "MISSTYPE_NEURAL_MARGIN": "8.0"}),
        ("w_tri=0.80, w_eos=0.50", {"MISSTYPE_RERANK_TRIGRAM_WEIGHT": "0.80", "MISSTYPE_RERANK_EOS_WEIGHT": "0.50"}),
    ]
    for label, ov in flag_runs:
        br = run_ranks(BASE_BIN, bare_items, overrides=ov)
        tr = run_ranks(BASE_BIN, toned_items, overrides=ov)
        b1 = sum(r == 1 for r in br)
        b16 = sum(0 < r <= 16 for r in br)
        t1 = sum(r == 1 for r in tr)
        t16 = sum(0 < r <= 16 for r in tr)
        print(f"  {label:46s}: bare={b1:4d}/{b16:4d} ({b1-b_base:+4d}/@16:{b16-sum(0<r<=16 for r in base_bare_r):+3d})  toned={t1:4d}/{t16:4d} ({t1-t_base:+4d})", flush=True)

    print("\n--- Sample examples per error type ---")
    for et, exs in examples_by_err.items():
        print(f"  [{et}]")
        for sp, ref, top1, fr, tr, sc in exs:
            print(f"    {sp}: ref={ref}  bare_top1={top1}  final_rk={fr} tri_rk={tr} nn_scored={sc}")


if __name__ == "__main__":
    main()
