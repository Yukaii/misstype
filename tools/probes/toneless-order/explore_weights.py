"""Focused offline analysis of top-K ordering weights, polyphone reading prior,
word_penalty, recovered-promotion effect, and 4-fold cross-split validation on dev."""
import json
import math
from pathlib import Path

DATA = json.loads(Path(".cache/diag_dev_order.json").read_text(encoding="utf-8"))
SPLITS = ("v1-val", "v3-dev", "v4-dev", "v5")


def mcnemar(a, b):
    w = sum(y and not x for x, y in zip(a, b, strict=True))
    l = sum(x and not y for x, y in zip(a, b, strict=True))
    p = min(1.0, 2 * sum(math.comb(w + l, i) for i in range(min(w, l) + 1)) / (1 << (w + l)))
    return w, l, p


# Check why recon_lat differed from lat_score on any row
diff_cases = 0
for row in DATA:
    for c in row["cands"]:
        if c["recovered"]:
            continue
        recon = 0.5 * c["entry_sum"] + 0.5 * c["s_lat"] + c["unk_entry_sum"] - c["edge_pen"] - 100.0 * c["unresolved"]
        if abs(recon - c["lat_score"]) > 1e-3:
            diff_cases += 1
            if diff_cases <= 5:
                print(f"diff: ref={row['ref']} text={c['text']} recon={recon:.4f} lat={c['lat_score']:.4f} diff={c['lat_score']-recon:.4f} rep={c['repairs']} unr={c['unresolved']}")
print(f"Total non-recovered candidates with |recon - lat_score| > 1e-3: {diff_cases}")

# Inspect the 13 rows where h1h2-fast top1 was recovered==1 while ref was clean!
rec_losses = []
for row in DATA:
    cands = row["cands"]
    if not cands:
        continue
    if cands[0]["recovered"] == 1:
        clean_cands = [c for c in cands if not c["recovered"]]
        ref_clean = clean_cands and clean_cands[0]["text"] == row["ref"]
        rec_losses.append((row["split"], row["ref"], cands[0]["text"], row["base_rank"], row["ts_rank"], ref_clean, cands[0]["score"] - (clean_cands[0]["score"] if clean_cands else 0)))
print(f"\nRows on bare/clean where h1h2-fast top1 has recovered==1: {len(rec_losses)}, of which clean[0]==ref: {sum(x[5] for x in rec_losses)}")
for x in rec_losses[:15]:
    print(" ", x)


def eval_formula(name, score_fn, k_max=10, include_promoted_recovered=True):
    """If include_promoted_recovered=True, keep any recovered candidate that beat clean top1 in h1h2-fast
    unless a re-scored clean candidate beats its re-scored value (honest simulation)."""
    by_sp = {sp: ([], [], []) for sp in SPLITS}
    for row in DATA:
        sp = row["split"]
        ref = row["ref"]
        cands = row["cands"]
        if not cands:
            by_sp[sp][0].append(row["base_rank"] == 1)
            by_sp[sp][1].append(row["ts_rank"] == 1)
            by_sp[sp][2].append(False)
            continue

        # In real decoder: rerankNeural runs BEFORE finalizeRecovered, scoring up to k_max clean
        # candidates (with repairs <= top_rep) PLUS promotable recovered candidates within promo_min_score.
        # To simulate honestly: include non-recovered up to k_max (repairs <= top_rep) AND any
        # recovered candidate that actually appeared at rank 1 in h1h2-fast (promotable).
        clean_top = next((c for c in cands if not c["recovered"]), None)
        if clean_top is None:
            pred = cands[0]["text"]
        else:
            top_rep = clean_top["repairs"]
            pool = []
            clean_n = 0
            for c in cands:
                if c["recovered"]:
                    if include_promoted_recovered and c["rank"] == 1:
                        pool.append(c)
                    continue
                if c["repairs"] > top_rep:
                    continue
                if clean_n >= k_max:
                    continue
                clean_n += 1
                pool.append(c)
            best = max(pool, key=score_fn) if pool else cands[0]
            pred = best["text"]

        by_sp[sp][0].append(row["base_rank"] == 1)
        by_sp[sp][1].append(row["ts_rank"] == 1)
        by_sp[sp][2].append(pred == ref)

    all_b, all_t, all_n = [], [], []
    parts = []
    for sp in SPLITS:
        b, t, n = by_sp[sp]
        all_b.extend(b); all_t.extend(t); all_n.extend(n)
        d = sum(n) - sum(b)
        parts.append(f"{sp}:{d:+3d}({100*d/len(b):+.2f}%)")
    w_b, l_b, p_b = mcnemar(all_b, all_n)
    d_all = sum(all_n) - sum(all_b)
    w5, l5, p5 = mcnemar(by_sp["v5"][0], by_sp["v5"][2])
    print(
        f"{name:48} ALL:{d_all:+4d}({100*d_all/len(all_b):+.2f}% {w_b:3d}W/{l_b:3d}L p={p_b:.2e}) | "
        + " ".join(parts) + f" | v5:{w5}/{l5}(p={p5:.2g})"
    )
    return d_all, {sp: sum(by_sp[sp][2]) - sum(by_sp[sp][0]) for sp in SPLITS}


print("\n=== Honest pool (includes promoted recovered top1) ===")
eval_formula("h1h2-fast baseline (exact)", lambda c: c["score"], k_max=10, include_promoted_recovered=True)

print("\n--- A. Pure entry.score down-weighting (NO lexicon best-score lookup needed) ---")
# Notice: residual = lat_score - 0.5*entry_sum - 0.5*s_lat  (captures unk_entry_sum, -edge_pen, -100*unr, learned, etc. EXACTLY!)
for ae in (0.50, 0.35, 0.25, 0.20, 0.15, 0.10, 0.05, 0.00):
    wt = 1.0 - ae
    for wn in (0.40, 0.50, 0.60, 0.70):
        wr = 0.20 if wn <= 0.55 else 0.25
        eval_formula(
            f"A: ae={ae:.2f} wt={wt:.2f} wn={wn:.2f} wr={wr:.2f}",
            lambda c, ae=ae, wt=wt, wn=wn, wr=wr: (
                (c["lat_score"] - 0.5 * c["entry_sum"] - 0.5 * c["s_lat"])
                + ae * c["entry_sum"] + wt * c["s_tri"] + 0.35 * c["s_tri_eos"]
                + wn * c["nn_body"] + wr * c["nn_right"]
            ),
        )

print("\n--- B. Polyphone-preserving split: a_uni * best_uni + a_rp * reading_prior + wt * s_tri + MSNM ---")
for au in (0.20, 0.10, 0.05, 0.00):
    for ar in (0.50, 0.75, 1.00):
        wt = 1.0 - au
        for wn in (0.45, 0.55, 0.65):
            wr = 0.22
            eval_formula(
                f"B: uni={au:.2f} rp={ar:.2f} wt={wt:.2f} wn={wn:.2f}",
                lambda c, au=au, ar=ar, wt=wt, wn=wn, wr=wr: (
                    (c["lat_score"] - 0.5 * c["entry_sum"] - 0.5 * c["s_lat"])
                    + au * c["best_uni_sum"] + ar * c["reading_prior_sum"]
                    + wt * c["s_tri"] + 0.35 * c["s_tri_eos"]
                    + wn * c["nn_body"] + wr * c["nn_right"]
                ),
            )

print("\n--- C. Check word_penalty removal / tuning + s_tri_eos + nn_right ---")
for au, ar, wt in [(0.10, 0.75, 0.90), (0.10, 1.00, 0.90), (0.05, 1.00, 0.95), (0.15, 0.15, 0.85), (0.20, 0.20, 0.80)]:
    for wp_add in (0.0, 0.25, 0.50):  # +wp_add * n_words (note word_pen = 0.5*n_words, so +0.5 cancels word_pen)
        for wn, wr in [(0.50, 0.20), (0.55, 0.25), (0.60, 0.25), (0.65, 0.30)]:
            eval_formula(
                f"C: u={au:.2f} rp={ar:.2f} +wp={wp_add:.2f} wn={wn:.2f} wr={wr:.2f}",
                lambda c, au=au, ar=ar, wt=wt, wpa=wp_add, wn=wn, wr=wr: (
                    (c["lat_score"] - 0.5 * c["entry_sum"] - 0.5 * c["s_lat"])
                    + au * c["best_uni_sum"] + ar * c["reading_prior_sum"]
                    + wpa * c["n_words"]
                    + wt * c["s_tri"] + 0.35 * c["s_tri_eos"]
                    + wn * c["nn_body"] + wr * c["nn_right"]
                ),
            )
