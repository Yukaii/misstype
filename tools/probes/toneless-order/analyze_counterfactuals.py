"""Offline counterfactual analysis & 4-fold cross-split validation on logged dev top-K candidates.

Reads .cache/diag_dev_order.json (4,736 dev rows: v1-val 640, v3-dev 1024, v4-dev 1024, v5 2048)
and evaluates exact top-K (K <= 10) re-ordering formulas against production base e463141 and h1h2-fast.
"""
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


def eval_scorer(name: str, score_fn, k_max: int = 10, margin: float | None = None, filter_repairs: bool = False):
    """Re-rank top-K eligible candidates using score_fn(cand) and compare @1 vs base e463141."""
    by_sp = {sp: ([], [], []) for sp in SPLITS}  # (base_ok, ts_ok, new_ok)
    for row in DATA:
        sp = row["split"]
        ref = row["ref"]
        cands = row["cands"]
        if not cands:
            by_sp[sp][0].append(row["base_rank"] == 1)
            by_sp[sp][1].append(row["ts_rank"] == 1)
            by_sp[sp][2].append(False)
            continue

        # Eligible pool: non-recovered candidates (same top_rep guard as rerankNeural), up to k_max
        clean_top = next((c for c in cands if not c["recovered"]), None)
        if clean_top is None:
            pred = cands[0]["text"]
        else:
            top_rep = clean_top["repairs"]
            pool = []
            for c in cands:
                if c["recovered"]:
                    continue
                if filter_repairs and c["repairs"] > top_rep:
                    continue
                if not filter_repairs and c["repairs"] > top_rep:
                    continue
                if margin is not None and c["tri_score"] < clean_top["tri_score"] - margin:
                    continue
                pool.append(c)
                if len(pool) >= k_max:
                    break
            if not pool:
                pred = cands[0]["text"]
            else:
                best = max(pool, key=score_fn)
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
        pct = 100.0 * d / len(b)
        parts.append(f"{sp}:{d:+d}({pct:+.2f}%)")
    w_b, l_b, p_b = mcnemar(all_b, all_n)
    w_t, l_t, p_t = mcnemar(all_t, all_n)
    d_all = sum(all_n) - sum(all_b)
    pct_all = 100.0 * d_all / len(all_b)
    w5, l5, p5 = mcnemar(by_sp["v5"][0], by_sp["v5"][2])
    print(
        f"{name:46} ALL:{d_all:+4d}({pct_all:+.2f}% {w_b:3d}W/{l_b:2d}L p={p_b:.2e}) "
        f"vs_h1h2:{sum(all_n)-sum(all_t):+4d}({w_t:3d}/{l_t:2d}) | "
        + " ".join(parts) + f" | v5_WL={w5}/{l5}(p={p5:.2g})"
    )
    return d_all, w_b, l_b


def main():
    # First check oracle ceilings and current h1h2-fast
    eval_scorer("h1h2-fast (current final score)", lambda c: c["score"], k_max=16)
    eval_scorer("h1h2-fast (top-10 final score)", lambda c: c["score"], k_max=10)
    eval_scorer("tri_score only (w_nn=0)", lambda c: c["tri_score"], k_max=10)
    eval_scorer("H2 prune_score only", lambda c: c["prune_score"], k_max=10)
    eval_scorer("MSNM body only (top-10)", lambda c: c["nn_body"], k_max=10)
    eval_scorer("MSNM body+right (1:1, top-10)", lambda c: c["nn_body"] + c["nn_right"], k_max=10)
    eval_scorer("MSNM body+0.5*right (top-10)", lambda c: c["nn_body"] + 0.5 * c["nn_right"], k_max=10)
    eval_scorer("MSNM body+0.36*right (top-10)", lambda c: c["nn_body"] + 0.36 * c["nn_right"], k_max=10)
    eval_scorer("MSNM body+right (top-4)", lambda c: c["nn_body"] + c["nn_right"], k_max=4)

    print("\n--- Sweep 1: Keep tri_score + vary MSNM weights (all top-10 scored, no Pass2 drop) ---")
    for wn in (0.35, 0.45, 0.55, 0.70, 0.85, 1.0):
        for wr in (0.15, 0.25, 0.35, 0.50):
            if wr > wn:
                continue
            eval_scorer(
                f"tri + {wn:.2f}*nn_b + {wr:.2f}*nn_r",
                lambda c, wn=wn, wr=wr: c["tri_score"] + wn * c["nn_body"] + wr * c["nn_right"],
                k_max=10,
            )

    print("\n--- Sweep 2: Replace static entry.score weight alpha (0..0.50) + s_tri + MSNM ---")
    # Note: raw_base_no_entry = -edge_pen + unk_entry_sum (plus word_pen already inside edge_pen!)
    # Recall: lat_score = (1 - 0.5)*entry_sum + 0.5*s_lat + unk_entry_sum - edge_pen
    #         tri_score = 0.5*entry_sum + 0.58*s_tri + 0.35*s_tri_eos + unk_entry_sum - edge_pen (+ lift)
    # Verify reconstruction error first!
    errs = []
    for row in DATA[:200]:
        for c in row["cands"][:4]:
            if c["recovered"]:
                continue
            recon = 0.5 * c["entry_sum"] + 0.5 * c["s_lat"] + c["unk_entry_sum"] - c["edge_pen"]
            errs.append(abs(recon - c["lat_score"]))
    print(f"  [sanity] max |recon_lat - lat_score| = {max(errs):.6f}, med = {sorted(errs)[len(errs)//2]:.6f}")

    for alpha_e in (0.50, 0.35, 0.25, 0.20, 0.15, 0.10, 0.05, 0.00):
        w_tri = 1.0 - alpha_e
        for wn in (0.55, 0.75, 0.90, 1.10):
            wr = 0.35 * wn
            eval_scorer(
                f"ae={alpha_e:.2f} wt={w_tri:.2f} wn={wn:.2f} wr={wr:.2f}",
                lambda c, ae=alpha_e, wt=w_tri, wn=wn, wr=wr: (
                    ae * c["entry_sum"] + wt * c["s_tri"] + 0.35 * c["s_tri_eos"]
                    + c["unk_entry_sum"] - c["edge_pen"] + wn * c["nn_body"] + wr * c["nn_right"]
                ),
                k_max=10,
            )

    print("\n--- Sweep 3: Split entry.score into best_uni_sum (a_uni) vs reading_prior_sum (a_rp) ---")
    for a_uni in (0.20, 0.10, 0.05, 0.00):
        for a_rp in (0.25, 0.50, 0.75, 1.00):
            for wn in (0.70, 0.90, 1.10):
                wr = 0.40 * wn
                wt = 1.0 - a_uni
                eval_scorer(
                    f"uni={a_uni:.2f} rp={a_rp:.2f} wt={wt:.2f} wn={wn:.2f}",
                    lambda c, au=a_uni, ar=a_rp, wt=wt, wn=wn, wr=wr: (
                        au * c["best_uni_sum"] + ar * c["reading_prior_sum"]
                        + wt * c["s_tri"] + 0.35 * c["s_tri_eos"]
                        + c["unk_entry_sum"] - c["edge_pen"] + wn * c["nn_body"] + wr * c["nn_right"]
                    ),
                    k_max=10,
                )

    print("\n--- Sweep 4: Varying word_penalty / edge_penalty + reading_prior + s_tri + MSNM ---")
    # Note: edge_pen = syllable_option_cost + word_pen, where word_pen = 0.5 * n_words
    # Adding +gamma * word_pen cancels word_penalty (gamma=1 removes word_penalty completely; gamma>1 rewards more words?)
    for a_uni in (0.10, 0.05, 0.00):
        for a_rp in (0.50, 0.75):
            for wp_mult in (1.0, 0.5, 0.0):  # weight on word_pen (1.0 = default -0.5*n_words, 0.0 = remove word_pen)
                for wt in (0.65, 0.80, 0.95):
                    for wn in (0.80, 1.00, 1.20):
                        wr = 0.45 * wn
                        eval_scorer(
                            f"u={a_uni:.2f} rp={a_rp:.2f} wp={wp_mult:.1f} wt={wt:.2f} wn={wn:.2f}",
                            lambda c, au=a_uni, ar=a_rp, wpm=wp_mult, wt=wt, wn=wn, wr=wr: (
                                au * c["best_uni_sum"] + ar * c["reading_prior_sum"]
                                + wt * c["s_tri"] + 0.35 * c["s_tri_eos"]
                                + c["unk_entry_sum"] - (c["edge_pen"] - c["word_pen"]) - wpm * c["word_pen"]
                                + wn * c["nn_body"] + wr * c["nn_right"]
                            ),
                            k_max=10,
                        )


if __name__ == "__main__":
    main()
