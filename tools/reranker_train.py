"""Fine-tune the MSNM v1 reranker on the decoder's own candidate lists (Part 14).

Training lists come from `tools/distill_mine.py --natural` (lines of
`mode \\t tgt \\t base_rank \\t ship_rank \\t text|base_score ...`): the clean
candidates the runtime rescores for a Tier-0 training clause, with their exact
pre-neural scores. The student starts from a shipped `.msnm` (or a float
checkpoint) and is trained with

  L = CE_fused(hard label) + beta_self * KL(frozen start || student, fused)
      + alpha_pure * CE_pure + lambda_lm * LM

where `fused = s_base + w_nn * body_logp + w_eos * eos_logp` is the runtime
combination (lexicon.zig `rerankNeural`, 0.40 / 0.15 in every mode). The KL
term keeps the student close to the start on lists where nothing is wrong
(calibration, no pronoun drift); the LM term keeps perplexity on Tier-0 text.
Candidates that differ from the reference only in a pronoun (他她它, 你妳) or
an orthographic variant (臺台, 周週…) are dropped from the list: those are a
convention or a referent, not something the reranker should learn here.

No teacher, no network. Validation: fused top-1 on the natural held-back
lists per input mode, and Tier-0 perplexity.
"""
from __future__ import annotations

import argparse
import json
import math
import time
from functools import partial
from pathlib import Path

import mlx.core as mx
import mlx.nn as nn
import mlx.optimizers as optim
import numpy as np

from train_char_lm import BOS, EOS, UNK, CharLM, export_msnm, import_msnm
from train_contrastive_lm import score_candidates

PRONOUNS = (set("他她它牠祂"), set("你妳"))
VARIANTS = [set(p) for p in ("臺台", "周週", "裡裏", "著着", "污汙", "群羣", "為爲", "麵麪", "峰峯", "床牀")]


def equivalent(ref: str, cand: str) -> bool:
    """Differs from the reference only by pronouns or orthographic variants."""
    if ref == cand or len(ref) != len(cand):
        return False
    for a, b in zip(ref, cand):
        if a != b and not any({a, b} <= g for g in PRONOUNS) and not any({a, b} <= g for g in VARIANTS):
            return False
    return True


def load_lists(path: Path, char_to_id: dict[str, int], max_k: int, max_len: int, modes: set[int] | None = None):
    rows = []
    n_eq = 0
    for line in path.read_text(encoding="utf-8").splitlines():
        parts = line.split("\t")
        if len(parts) < 6:
            continue
        mode, tgt = int(parts[0]), int(parts[1])
        if modes is not None and mode not in modes:
            continue
        cands = []
        for f in parts[4:]:
            txt, bs = f.rsplit("|", 1)
            cands.append((txt, float(bs)))
        if tgt >= len(cands):
            continue
        ref = cands[tgt][0]
        keep = [(t, s) for t, s in cands if not equivalent(ref, t)]
        n_eq += len(cands) - len(keep)
        if len(keep) < 2:
            continue
        if len(keep) > max_k:
            # Always keep the reference; keep the best-scored others.
            others = [c for c in keep if c[0] != ref][: max_k - 1]
            keep = sorted(others + [(ref, cands[tgt][1])], key=lambda c: -c[1])
        rows.append((mode, ref, keep))

    N = len(rows)
    x = np.zeros((N, max_k, max_len), np.int32)
    y = np.zeros((N, max_k, max_len), np.int32)
    bm = np.zeros((N, max_k, max_len), np.float32)
    em = np.zeros((N, max_k, max_len), np.float32)
    bs = np.full((N, max_k), -1e9, np.float32)
    cv = np.zeros((N, max_k), np.bool_)
    tgt = np.zeros((N,), np.int32)
    md = np.zeros((N,), np.int32)
    one = np.zeros((N, max_k), np.bool_)  # same length as the reference, one character differs
    for i, (mode, ref, cands) in enumerate(rows):
        md[i] = mode
        for k, (t, _) in enumerate(cands):
            one[i, k] = len(t) == len(ref) and sum(a != b for a, b in zip(t, ref)) == 1
        for k, (t, s) in enumerate(cands):
            ids = [char_to_id.get(ch, UNK) for ch in t[: max_len - 1]]
            m = len(ids)
            x[i, k, 0] = BOS
            x[i, k, 1 : 1 + m] = ids
            y[i, k, :m] = ids
            y[i, k, m] = EOS
            bm[i, k, :m] = 1.0
            em[i, k, m] = 1.0
            bs[i, k] = s
            cv[i, k] = True
            if t == ref:
                tgt[i] = k
    return {"N": N, "x": x, "y": y, "bm": bm, "em": em, "bs": bs, "cv": cv, "tgt": tgt, "mode": md, "one": one,
            "dropped_equivalent": n_eq}


def masked_logsoftmax(scores, valid, temp=1.0):
    s = mx.where(valid, scores / temp, -1e9)
    return s - mx.logsumexp(s, axis=-1, keepdims=True)


def main():
    p = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    p.add_argument("--init", type=Path, required=True, help=".msnm (dequantized) or .safetensors")
    p.add_argument("--init-msnm", type=Path, help="architecture source when --init is .safetensors")
    p.add_argument("--train", type=Path, required=True)
    p.add_argument("--val", type=Path, required=True)
    p.add_argument("--lm-train", type=Path, required=True)
    p.add_argument("--lm-val", type=Path, required=True)
    p.add_argument("--out", type=Path, required=True)
    p.add_argument("--curve", type=Path, required=True)
    p.add_argument("--modes", default="0,1,2", help="input modes to train on (0 toned, 1 partial, 2 toneless)")
    p.add_argument("--max-k", type=int, default=6)
    p.add_argument("--max-len", type=int, default=18)
    p.add_argument("--batch", type=int, default=64)
    p.add_argument("--lm-batch", type=int, default=64)
    p.add_argument("--steps", type=int, default=3000)
    p.add_argument("--lr", type=float, default=5e-5)
    p.add_argument("--min-lr", type=float, default=3e-6)
    p.add_argument("--warmup", type=int, default=200)
    p.add_argument("--wd", type=float, default=0.01)
    p.add_argument("--w-nn", type=float, default=0.40)
    p.add_argument("--w-eos", type=float, default=0.15)
    p.add_argument("--smooth", type=float, default=0.03)
    p.add_argument("--beta-self", type=float, default=0.5, help="KL to the frozen start model (fused)")
    p.add_argument("--temp-self", type=float, default=1.0)
    p.add_argument("--alpha-pure", type=float, default=0.15)
    p.add_argument("--temp-pure", type=float, default=2.0)
    p.add_argument("--lambda-lm", type=float, default=0.35)
    p.add_argument("--list-ce", type=float, default=1.0, help="weight of the listwise hard-label CE")
    p.add_argument("--pair-weight", type=float, default=0.0,
                   help="weight of the pairwise margin loss on one-character competitors")
    p.add_argument("--pair-gamma", type=float, default=0.5, help="target fused margin (nats) ref - competitor")
    p.add_argument("--pair-temp", type=float, default=1.0)
    p.add_argument("--pair-window", type=float, default=4.0,
                   help="only pairs whose pre-neural (word model) margin is within this many nats")
    p.add_argument("--resume", type=Path, help="continue from a .safetensors written by this script")
    p.add_argument("--start-step", type=int, default=0, help="step to resume from (LR schedule, batch order)")
    p.add_argument("--stop-at", type=int, default=0, help="stop after this step (split long runs)")
    p.add_argument("--val-every", type=int, default=500)
    p.add_argument("--save-every", type=int, default=500)
    p.add_argument("--seed", type=int, default=42)
    args = p.parse_args()

    mx.random.seed(args.seed)
    rng = np.random.default_rng(args.seed)
    if args.init.suffix == ".msnm":
        model, chars = import_msnm(args.init)
        start, _ = import_msnm(args.init)
    else:
        model, chars = import_msnm(args.init_msnm)
        model.load_weights(str(args.init))
        start, _ = import_msnm(args.init_msnm)
        start.load_weights(str(args.init))
    if args.resume:
        model.load_weights(str(args.resume))
        mx.eval(model.parameters())
    char_to_id = {c: i + 4 for i, c in enumerate(chars)}
    modes = {int(m) for m in args.modes.split(",")}
    t0 = time.time()
    trn = load_lists(args.train, char_to_id, args.max_k, args.max_len, modes)
    val = load_lists(args.val, char_to_id, args.max_k, args.max_len)
    lm = np.memmap(args.lm_train, dtype="<u2", mode="r")
    lm_val = np.fromfile(args.lm_val, dtype="<u2")
    n_lm = len(lm) // 64
    print(f"train {trn['N']:,} lists (modes {np.bincount(trn['mode'], minlength=3).tolist()}, "
          f"equivalent cands dropped {trn['dropped_equivalent']:,}), val {val['N']:,}, "
          f"{time.time() - t0:.1f}s", flush=True)

    def fused_scores(m, ds, s, e):
        blp, elp = score_candidates(m, mx.array(ds["x"][s:e]), mx.array(ds["y"][s:e]),
                                    mx.array(ds["bm"][s:e]), mx.array(ds["em"][s:e]))
        return blp, elp

    # Frozen start-model neural scores for the self-distillation target.
    def precompute(ds):
        out = np.zeros((ds["N"], args.max_k), np.float32)
        for s in range(0, ds["N"], 256):
            e = min(s + 256, ds["N"])
            blp, elp = fused_scores(start, ds, s, e)
            sc = args.w_nn * blp + args.w_eos * elp
            mx.eval(sc)
            out[s:e] = np.array(sc)
        return out

    t1 = time.time()

    def cached(ds, path: Path):
        key = path.with_name(f"start_{args.init.stem}_{path.stem}_{ds['N']}_{args.max_k}.npy")
        if key.exists():
            return np.load(key)
        out = precompute(ds)
        np.save(key, out)
        return out

    trn_old = cached(trn, args.train) if args.beta_self > 0 else np.zeros((trn["N"], args.max_k), np.float32)
    val_old = cached(val, args.val)
    del start
    print(f"start-model scores in {time.time() - t1:.1f}s", flush=True)

    def pair_mask(ds):
        gap = ds["bs"][np.arange(ds["N"]), ds["tgt"]][:, None] - ds["bs"]
        return (ds["one"] & ds["cv"] & (np.abs(gap) <= args.pair_window)).astype(np.float32)

    trn["pm"] = pair_mask(trn)
    val["pm"] = pair_mask(val)
    print(f"one-char pairs within {args.pair_window} nats: train {int(trn['pm'].sum()):,} "
          f"in {int((trn['pm'].sum(1) > 0).sum()):,} lists, val {int(val['pm'].sum()):,}", flush=True)

    opt = optim.AdamW(learning_rate=args.lr, weight_decay=args.wd)
    eos_ratio = args.w_eos / args.w_nn

    def loss_fn(model, x, y, bm, em, bs, old, cv, tgt, pm, lx, ly):
        blp, elp = score_candidates(model, x, y, bm, em)
        fused = bs + args.w_nn * blp + args.w_eos * elp
        ar = mx.arange(fused.shape[0])
        K = fused.shape[1]
        lp = masked_logsoftmax(fused, cv)
        nvalid = mx.sum(cv.astype(mx.float32), axis=-1)
        smooth = mx.sum(mx.where(cv, lp, 0.0), axis=-1) / nvalid
        ce = -((1 - args.smooth) * lp[ar, tgt] + args.smooth * smooth)
        loss = args.list_ce * mx.mean(ce)
        if args.pair_weight > 0:
            # Fused margin of the reference over each one-character competitor:
            # word-model score + neural score, the quantity the runtime compares.
            m = fused[ar, tgt][:, None] - fused
            lpair = mx.logaddexp(0.0, (args.pair_gamma - m) / args.pair_temp) * args.pair_temp
            loss = loss + args.pair_weight * mx.sum(lpair * pm) / mx.maximum(mx.sum(pm), 1.0)
        if args.beta_self > 0:
            lq = masked_logsoftmax(bs + old, cv, args.temp_self)
            lps = masked_logsoftmax(fused, cv, args.temp_self)
            q = mx.where(cv, mx.exp(lq), 0.0)
            kl = mx.sum(q * mx.where(cv, lq - lps, 0.0), axis=-1)
            loss = loss + args.beta_self * mx.mean(kl) * args.temp_self ** 2
        if args.alpha_pure > 0:
            lpp = masked_logsoftmax(blp + eos_ratio * elp, cv, args.temp_pure)
            loss = loss + args.alpha_pure * mx.mean(-lpp[ar, tgt])
        if args.lambda_lm > 0:
            loss = loss + args.lambda_lm * model.adaptive_loss(lx, ly)
        return loss

    lg = nn.value_and_grad(model, loss_fn)
    state = [model.state, opt.state]

    @partial(mx.compile, inputs=state, outputs=state)
    def step_fn(*a):
        loss, grads = lg(model, *a)
        grads, _ = optim.clip_grad_norm(grads, max_norm=1.0)
        opt.update(model, grads)
        return loss

    def evaluate():
        ok = np.zeros(3)
        n = np.zeros(3)
        ok_old = np.zeros(3)
        pw = np.zeros(3)
        pw_old = np.zeros(3)
        pn = np.zeros(3)
        for s in range(0, val["N"], 256):
            e = min(s + 256, val["N"])
            blp, elp = fused_scores(model, val, s, e)
            cv = mx.array(val["cv"][s:e])
            fused = mx.where(cv, mx.array(val["bs"][s:e]) + args.w_nn * blp + args.w_eos * elp, -1e9)
            pred = np.array(mx.argmax(fused, axis=-1))
            fused_np = np.array(fused)
            old_np = val["bs"][s:e] + val_old[s:e]
            pred_old = np.argmax(np.where(val["cv"][s:e], old_np, -1e9), axis=-1)
            t = val["tgt"][s:e]
            m = val["mode"][s:e]
            ar_ = np.arange(e - s)
            pmk = val["pm"][s:e] > 0
            win = (fused_np[ar_, t][:, None] > fused_np) & pmk
            win_old = (old_np[ar_, t][:, None] > old_np) & pmk
            for k in range(3):
                pn[k] += pmk[m == k].sum()
                pw[k] += win[m == k].sum()
                pw_old[k] += win_old[m == k].sum()
            for k in range(3):
                n[k] += (m == k).sum()
                ok[k] += ((pred == t) & (m == k)).sum()
                ok_old[k] += ((pred_old == t) & (m == k)).sum()
        tot = 0.0
        for i in range(20):
            blk = lm_val[i * 64 * 64:(i + 1) * 64 * 64].reshape(64, 64)
            l = model.adaptive_loss(mx.array(blk[:, :-1].astype(np.int32)), mx.array(blk[:, 1:].astype(np.int32)))
            mx.eval(l)
            tot += float(l)
        acc = (100 * ok / np.maximum(n, 1)).round(3).tolist()
        acc_old = (100 * ok_old / np.maximum(n, 1)).round(3).tolist()
        pa = (100 * pw / np.maximum(pn, 1)).round(2).tolist()
        pa_old = (100 * pw_old / np.maximum(pn, 1)).round(2).tolist()
        return {"pair": pa, "pair_start": pa_old, "val_toned": acc[0], "val_partial": acc[1], "val_toneless": acc[2],
                "start_toned": acc_old[0], "start_partial": acc_old[1], "start_toneless": acc_old[2],
                "ppl": round(math.exp(tot / 20), 3)}

    args.curve.parent.mkdir(parents=True, exist_ok=True)
    fh = args.curve.open("w")
    v = evaluate()
    fh.write(json.dumps({"step": args.start_step, **v}) + "\n")
    fh.flush()
    print(f"step 0 {v}", flush=True)
    order = rng.permutation(trn["N"])
    pos = 0
    for _ in range(args.start_step):  # replay the batch order up to the resume point
        if pos + args.batch > trn["N"]:
            order = rng.permutation(trn["N"])
            pos = 0
        pos += args.batch
    acc = 0.0
    tl = time.time()
    end_step = args.steps if not args.stop_at else min(args.steps, args.stop_at)
    for step in range(args.start_step + 1, end_step + 1):
        if step <= args.warmup:
            lr = args.lr * step / args.warmup
        else:
            pr = (step - args.warmup) / max(args.steps - args.warmup, 1)
            lr = args.min_lr + 0.5 * (args.lr - args.min_lr) * (1 + math.cos(math.pi * pr))
        opt.learning_rate = lr
        if pos + args.batch > trn["N"]:
            order = rng.permutation(trn["N"])
            pos = 0
        idx = np.sort(order[pos:pos + args.batch])
        pos += args.batch
        ls = ((step - 1) * args.lm_batch) % (n_lm - args.lm_batch)
        blk = np.array(lm[ls * 64:(ls + args.lm_batch) * 64]).reshape(args.lm_batch, 64)
        loss = step_fn(mx.array(trn["x"][idx]), mx.array(trn["y"][idx]), mx.array(trn["bm"][idx]),
                       mx.array(trn["em"][idx]), mx.array(trn["bs"][idx]), mx.array(trn_old[idx]),
                       mx.array(trn["cv"][idx]), mx.array(trn["tgt"][idx]), mx.array(trn["pm"][idx]),
                       mx.array(blk[:, :-1].astype(np.int32)), mx.array(blk[:, 1:].astype(np.int32)))
        mx.eval(loss, model.parameters(), opt.state)
        acc += float(loss)
        if step % 200 == 0:
            print(f"step {step} lr {lr:.2e} loss {acc / 200:.4f} {200 / (time.time() - tl):.1f} it/s", flush=True)
            acc = 0.0
            tl = time.time()
        if step % args.val_every == 0 or step == end_step:
            v = evaluate()
            fh.write(json.dumps({"step": step, **v}) + "\n")
            fh.flush()
            print(f"  VAL {step} {v}", flush=True)
        if step % args.save_every == 0 or step == end_step:
            ck = args.out.with_name(f"{args.out.stem}_s{step}.msnm")
            export_msnm(model, chars, ck)
            model.save_weights(str(ck.with_suffix(".safetensors")))
    fh.close()


if __name__ == "__main__":
    main()
