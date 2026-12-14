"""Toneless-first listwise KD + MWER training for MSNM v1 with matched hard-label control.

Trains the exact 3.65 MB per-row int8 4-layer causal character Transformer
(d=256, L=4, H=4, ff=640, vocab=4608) on mined close-candidate lists with:
  - Fused listwise loss (exact runtime formula: s_base + 0.40 * body_lp + 0.15 * eos_lp)
  - Expected character error rate (MWER) loss over the N-best list
  - Pure neural listwise ranking/distillation loss (aligning student vs 7B teacher margins)
  - Causal LM anchor on pure Tier-0 Taiwan text (prevents perplexity drift/forgetting)

Runs either `--mode distill` (soft 7B teacher listwise targets + ground truth) or
`--mode control` (matched hard-label control with identical data, batch order,
MWER, LM anchor, optimizer, and step count). Writes JSONL learning curves to disk.
"""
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

from train_char_lm import BOS, EOS, UNK, CharLM, export_msnm
from train_contrastive_lm import listwise_ce, score_candidates


def char_cer(ref: str, hyp: str) -> float:
    if ref == hyp:
        return 0.0
    m, n = len(ref), len(hyp)
    if m == 0:
        return 1.0
    prev = list(range(n + 1))
    for i, a in enumerate(ref, 1):
        cur = [i]
        for j, b in enumerate(hyp, 1):
            cur.append(min(prev[j] + 1, cur[j - 1] + 1, prev[j - 1] + (a != b)))
        prev = cur
    return min(prev[-1] / m, 1.5)


def load_scored_tsv(path: Path, char_to_id: dict[str, int], max_k: int = 5, max_len: int = 18):
    """Parse TSV: mode \\t tgt_idx \\t base_rank \\t ship_rank \\t cand|base|teacher ..."""
    rows = []
    for line in path.read_text(encoding="utf-8").splitlines():
        if not line.strip():
            continue
        parts = line.split("\t")
        if len(parts) < 6:
            continue
        mode = int(parts[0])
        tgt = int(parts[1])
        base_rank = int(parts[2])
        ship_rank = int(parts[3])
        cands = []
        for field in parts[4 : 4 + max_k]:
            txt, bs, ts = field.rsplit("|", 2)
            ids = [char_to_id.get(ch, UNK) for ch in txt[: max_len - 1]]
            cands.append((txt, ids, float(bs), float(ts)))
        if tgt >= len(cands) or len(cands) < 2:
            continue
        rows.append((mode, tgt, base_rank, ship_rank, cands))

    N = len(rows)
    x_ids = np.zeros((N, max_k, max_len), dtype=np.int32)
    y_ids = np.zeros((N, max_k, max_len), dtype=np.int32)
    body_mask = np.zeros((N, max_k, max_len), dtype=np.float32)
    eos_mask = np.zeros((N, max_k, max_len), dtype=np.float32)
    base_scores = np.full((N, max_k), -1e9, dtype=np.float32)
    teacher_lp = np.full((N, max_k), -1e9, dtype=np.float32)
    cand_cer = np.zeros((N, max_k), dtype=np.float32)
    cand_valid = np.zeros((N, max_k), dtype=np.bool_)
    tgt_idx = np.zeros((N,), dtype=np.int32)
    modes = np.zeros((N,), dtype=np.int32)
    ship_ranks = np.zeros((N,), dtype=np.int32)

    for i, (mode, tgt, _br, sr, cands) in enumerate(rows):
        modes[i] = mode
        tgt_idx[i] = tgt
        ship_ranks[i] = sr
        ref_txt = cands[tgt][0]
        for k, (txt, ids, bs, ts) in enumerate(cands):
            m = len(ids)
            x_ids[i, k, 0] = BOS
            x_ids[i, k, 1 : 1 + m] = ids
            y_ids[i, k, :m] = ids
            y_ids[i, k, m] = EOS
            body_mask[i, k, :m] = 1.0
            eos_mask[i, k, m] = 1.0
            base_scores[i, k] = bs
            teacher_lp[i, k] = ts
            cand_cer[i, k] = char_cer(ref_txt, txt)
            cand_valid[i, k] = True

    return {
        "N": N,
        "x_ids": x_ids,
        "y_ids": y_ids,
        "body_mask": body_mask,
        "eos_mask": eos_mask,
        "base_scores": base_scores,
        "teacher_lp": teacher_lp,
        "cand_cer": cand_cer,
        "cand_valid": cand_valid,
        "tgt_idx": tgt_idx,
        "modes": modes,
        "ship_ranks": ship_ranks,
    }


def listwise_kl(student_scores: mx.array, teacher_scores: mx.array, valid: mx.array, temp: float) -> mx.array:
    s_sc = mx.where(valid, student_scores / temp, -1e9)
    t_sc = mx.where(valid, teacher_scores / temp, -1e9)
    log_p = s_sc - mx.logsumexp(s_sc, axis=-1, keepdims=True)
    log_q = t_sc - mx.logsumexp(t_sc, axis=-1, keepdims=True)
    q = mx.where(valid, mx.exp(log_q), 0.0)
    kl = mx.sum(q * mx.where(valid, log_q - log_p, 0.0), axis=-1)
    return mx.mean(kl) * (temp * temp)


def mwer_loss(scores: mx.array, valid: mx.array, cer: mx.array, temp: float = 1.0) -> mx.array:
    sc = mx.where(valid, scores / temp, -1e9)
    probs = mx.where(valid, mx.exp(sc - mx.logsumexp(sc, axis=-1, keepdims=True)), 0.0)
    return mx.mean(mx.sum(probs * cer, axis=-1))


def main():
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument("--mode", choices=("distill", "control"), required=True)
    p.add_argument("--vocab", type=Path, required=True)
    p.add_argument("--lm-train", type=Path, required=True)
    p.add_argument("--lm-val", type=Path, required=True)
    p.add_argument("--resume", type=Path, required=True)
    p.add_argument("--train-tsv", type=Path, required=True)
    p.add_argument("--val-tsv", type=Path, required=True)
    p.add_argument("--out", type=Path, required=True, help="best output .msnm path")
    p.add_argument("--curve-out", type=Path, required=True, help="JSONL learning curve path")
    p.add_argument("--max-k", type=int, default=5)
    p.add_argument("--max-len", type=int, default=18)
    p.add_argument("--batch-size", type=int, default=64)
    p.add_argument("--lm-batch-size", type=int, default=64)
    p.add_argument("--steps", type=int, default=4000)
    p.add_argument("--lr", type=float, default=1.0e-4)
    p.add_argument("--min-lr", type=float, default=5.0e-6)
    p.add_argument("--warmup", type=int, default=200)
    p.add_argument("--weight-decay", type=float, default=0.01)
    p.add_argument("--w-nn", type=float, default=0.40)
    p.add_argument("--w-eos", type=float, default=0.15)
    p.add_argument("--w-teacher", type=float, default=0.50)
    p.add_argument("--w-old", type=float, default=0.0, help="weight on frozen old student in ensemble teacher target")
    p.add_argument("--old-ckpt", type=Path, default=None, help="frozen old student checkpoint (defaults to --resume)")
    p.add_argument("--beta-kd", type=float, default=0.70, help="weight on fused KL vs fused hard CE in distill mode")
    p.add_argument("--teacher-gate", action="store_true", help="gate per-example hard CE/MWER weight by teacher prob p_T(tgt)")
    p.add_argument("--temp-fused", type=float, default=1.5, help="temperature for fused KD KL")
    p.add_argument("--alpha-mwer", type=float, default=0.50, help="weight on expected CER (MWER) loss")
    p.add_argument("--alpha-pure", type=float, default=0.25, help="weight on pure neural listwise loss")
    p.add_argument("--pure-kd-ratio", type=float, default=1.0, help="fraction of alpha-pure using teacher KL vs hard CE in distill mode")
    p.add_argument("--temp-pure", type=float, default=2.0, help="temperature for pure neural listwise loss")
    p.add_argument("--smooth", type=float, default=0.03, help="label smoothing on hard CE terms")
    p.add_argument("--lambda-lm", type=float, default=0.25, help="causal LM anchor weight")
    p.add_argument("--val-every", type=int, default=400)
    p.add_argument("--save-every", type=int, default=1000)
    p.add_argument("--seed", type=int, default=42)
    args = p.parse_args()

    mx.random.seed(args.seed)
    rng = np.random.default_rng(args.seed)
    vocab_meta = json.loads(args.vocab.read_text(encoding="utf-8"))
    chars = vocab_meta["chars"]
    char_to_id = {c: i + 4 for i, c in enumerate(chars)}
    vocab = len(chars) + 4

    t0 = time.time()
    trn = load_scored_tsv(args.train_tsv, char_to_id, max_k=args.max_k, max_len=args.max_len)
    val = load_scored_tsv(args.val_tsv, char_to_id, max_k=args.max_k, max_len=args.max_len)
    lm_u16 = np.memmap(args.lm_train, dtype="<u2", mode="r")
    lm_val_u16 = np.fromfile(args.lm_val, dtype="<u2")
    n_lm_blocks = len(lm_u16) // 64
    print(
        f"[{args.mode}] Loaded train={trn['N']:,} val={val['N']:,} in {time.time()-t0:.1f}s | "
        f"Device={mx.default_device()}",
        flush=True,
    )

    model = CharLM(vocab, 512, 64, 256, 4, 4, 640, max_seq=64)
    model.load_weights(str(args.resume))
    mx.eval(model.parameters())

    # Optional frozen old-student scores for ensemble teacher distillation (distill mode only).
    eos_ratio = args.w_eos / max(args.w_nn, 1e-6)
    trn_old_nn = np.zeros((trn["N"], args.max_k), dtype=np.float32)
    val_old_nn = np.zeros((val["N"], args.max_k), dtype=np.float32)
    if args.w_old > 0.0:
        old_path = args.old_ckpt or args.resume
        old_m = CharLM(vocab, 512, 64, 256, 4, 4, 640, max_seq=64)
        old_m.load_weights(str(old_path))
        mx.eval(old_m.parameters())
        t_old = time.time()
        for ds, dst in ((trn, trn_old_nn), (val, val_old_nn)):
            for s in range(0, ds["N"], 256):
                e = min(s + 256, ds["N"])
                blp, elp = score_candidates(
                    old_m,
                    mx.array(ds["x_ids"][s:e]),
                    mx.array(ds["y_ids"][s:e]),
                    mx.array(ds["body_mask"][s:e]),
                    mx.array(ds["eos_mask"][s:e]),
                )
                sc = args.w_nn * blp + args.w_eos * elp
                mx.eval(sc)
                dst[s:e] = np.array(sc, dtype=np.float32)
        del old_m
        print(f"[{args.mode}] Precomputed frozen old-student scores ({old_path.name}) in {time.time()-t_old:.1f}s", flush=True)

    optimizer = optim.AdamW(learning_rate=args.lr, weight_decay=args.weight_decay)
    is_distill = args.mode == "distill"

    def loss_fn(model, x, y, bm, em, bs, old_nn, tlp, cer, cv, tgt, lm_x, lm_y):
        body_lp, eos_lp = score_candidates(model, x, y, bm, em)
        fused = bs + args.w_nn * body_lp + args.w_eos * eos_lp
        pure = body_lp + eos_ratio * eos_lp

        hard_fused = listwise_ce(fused, cv, tgt, 1.0, args.smooth)
        if is_distill:
            t_fused = bs + args.w_old * old_nn + args.w_teacher * tlp
            if args.teacher_gate:
                # Per-example teacher confidence on reference: high when teacher agrees
                # (full decision-boundary push), ~0.5 on ambiguous pairs (e.g. 他/她),
                # ~0 on corpus web typos (trust soft 7B teacher instead of noisy label).
                t_sc = mx.where(cv, tlp, -1e9)
                t_logp = t_sc - mx.logsumexp(t_sc, axis=-1, keepdims=True)
                ar = mx.arange(fused.shape[0])
                p_t_tgt = mx.exp(t_logp[ar, tgt])  # [B] in (0, 1)
                w_hard = (1.0 - args.beta_kd) * p_t_tgt  # [B]
                w_kd = 1.0 - w_hard  # [B]

                s_sc = mx.where(cv, fused / args.temp_fused, -1e9)
                tf_sc = mx.where(cv, t_fused / args.temp_fused, -1e9)
                log_p = s_sc - mx.logsumexp(s_sc, axis=-1, keepdims=True)
                log_q = tf_sc - mx.logsumexp(tf_sc, axis=-1, keepdims=True)
                q = mx.where(cv, mx.exp(log_q), 0.0)
                kl_vec = mx.sum(q * mx.where(cv, log_q - log_p, 0.0), axis=-1) * (args.temp_fused * args.temp_fused)

                s1 = mx.where(cv, fused, -1e9)
                lp1 = s1 - mx.logsumexp(s1, axis=-1, keepdims=True)
                nll_vec = -lp1[ar, tgt]
                loss = mx.mean(w_hard * nll_vec + w_kd * kl_vec)
                if args.alpha_mwer > 0.0:
                    probs1 = mx.where(cv, mx.exp(lp1), 0.0)
                    loss = loss + args.alpha_mwer * mx.mean(p_t_tgt * mx.sum(probs1 * cer, axis=-1))
            else:
                kd_fused = listwise_kl(fused, t_fused, cv, args.temp_fused)
                loss = (1.0 - args.beta_kd) * hard_fused + args.beta_kd * kd_fused
                if args.alpha_mwer > 0.0:
                    loss = loss + args.alpha_mwer * mwer_loss(fused, cv, cer, 1.0)
        else:
            loss = hard_fused
            if args.alpha_mwer > 0.0:
                loss = loss + args.alpha_mwer * mwer_loss(fused, cv, cer, 1.0)

        if args.alpha_pure > 0.0:
            if is_distill:
                if args.w_old > 0.0:
                    old_pure = old_nn / max(args.w_nn, 1e-6)
                    t_pure = (args.w_old * old_pure + args.w_teacher * tlp) / max(args.w_old + args.w_teacher, 1e-6)
                else:
                    t_pure = tlp
                pure_kd = listwise_kl(pure, t_pure, cv, args.temp_pure)
                if args.pure_kd_ratio < 1.0:
                    pure_hard = listwise_ce(pure, cv, tgt, args.temp_pure, args.smooth)
                    pure_loss = args.pure_kd_ratio * pure_kd + (1.0 - args.pure_kd_ratio) * pure_hard
                else:
                    pure_loss = pure_kd
                loss = loss + args.alpha_pure * pure_loss
            else:
                loss = loss + args.alpha_pure * listwise_ce(pure, cv, tgt, args.temp_pure, args.smooth)

        if args.lambda_lm > 0.0:
            loss = loss + args.lambda_lm * model.adaptive_loss(lm_x, lm_y)

        return loss

    loss_and_grad = nn.value_and_grad(model, loss_fn)
    state = [model.state, optimizer.state]

    @partial(mx.compile, inputs=state, outputs=state)
    def train_step(x, y, bm, em, bs, old_nn, tlp, cer, cv, tgt, lm_x, lm_y):
        loss, grads = loss_and_grad(model, x, y, bm, em, bs, old_nn, tlp, cer, cv, tgt, lm_x, lm_y)
        grads, _ = optim.clip_grad_norm(grads, max_norm=1.0)
        optimizer.update(model, grads)
        return loss

    def eval_val():
        tot_n = [0, 0, 0]
        tot_ok = [0, 0, 0]
        tot_ce = 0.0
        tot_kl = 0.0
        tot_mwer = 0.0
        n_ex = 0
        B = 128
        for s in range(0, val["N"], B):
            e = min(s + B, val["N"])
            x = mx.array(val["x_ids"][s:e])
            y = mx.array(val["y_ids"][s:e])
            bm = mx.array(val["body_mask"][s:e])
            em = mx.array(val["eos_mask"][s:e])
            bs = mx.array(val["base_scores"][s:e])
            tlp = mx.array(val["teacher_lp"][s:e])
            cer = mx.array(val["cand_cer"][s:e])
            cv = mx.array(val["cand_valid"][s:e])
            tgt = mx.array(val["tgt_idx"][s:e])

            body_lp, eos_lp = score_candidates(model, x, y, bm, em)
            fused_raw = bs + args.w_nn * body_lp + args.w_eos * eos_lp
            t_fused = bs + args.w_old * mx.array(val_old_nn[s:e]) + args.w_teacher * tlp
            fused = mx.where(cv, fused_raw, -1e9)
            ce = listwise_ce(fused_raw, cv, tgt, 1.0, 0.0)
            kl = listwise_kl(fused_raw, t_fused, cv, args.temp_fused)
            mw = mwer_loss(fused_raw, cv, cer, 1.0)
            pred = mx.argmax(fused, axis=-1)
            mx.eval(pred, ce, kl, mw)

            pred_np = np.array(pred)
            tgt_np = val["tgt_idx"][s:e]
            mode_np = val["modes"][s:e]
            for m in (0, 1, 2):
                mask = mode_np == m
                tot_n[m] += int(mask.sum())
                tot_ok[m] += int(((pred_np == tgt_np) & mask).sum())
            cnt = e - s
            tot_ce += float(ce) * cnt
            tot_kl += float(kl) * cnt
            tot_mwer += float(mw) * cnt
            n_ex += cnt

        lm_tot = 0.0
        for i in range(20):
            s = i * 64
            blk = lm_val_u16[s * 64 : (s + 64) * 64].reshape(64, 64)
            l_lm = model.adaptive_loss(
                mx.array(blk[:, :-1].astype(np.int32)),
                mx.array(blk[:, 1:].astype(np.int32)),
            )
            mx.eval(l_lm)
            lm_tot += float(l_lm)

        modes_acc = [tot_ok[m] / max(tot_n[m], 1) for m in (0, 1, 2)]
        overall = sum(tot_ok) / max(sum(tot_n), 1)
        # Primary selection score on held-back shard: toneless-weighted accuracy
        # (3 * toneless + 1 * partial + 1 * toned) / 5
        sel_score = (3.0 * modes_acc[2] + modes_acc[1] + modes_acc[0]) / 5.0
        return {
            "val_acc": round(100 * overall, 3),
            "val_toned": round(100 * modes_acc[0], 3),
            "val_partial": round(100 * modes_acc[1], 3),
            "val_toneless": round(100 * modes_acc[2], 3),
            "sel_score": round(100 * sel_score, 3),
            "val_ce": round(tot_ce / max(n_ex, 1), 4),
            "val_kl": round(tot_kl / max(n_ex, 1), 4),
            "val_mwer": round(100 * tot_mwer / max(n_ex, 1), 3),
            "lm_ppl": round(math.exp(lm_tot / 20.0), 2),
        }

    args.curve_out.parent.mkdir(parents=True, exist_ok=True)
    args.out.parent.mkdir(parents=True, exist_ok=True)
    curve_fh = args.curve_out.open("w", encoding="utf-8")

    v0 = eval_val()
    rec0 = {"mode": args.mode, "step": 0, "lr": 0.0, "train_loss": None, "elapsed_s": 0.0, **v0}
    curve_fh.write(json.dumps(rec0) + "\n")
    curve_fh.flush()
    print(
        f"[{args.mode}] STEP     0 | acc={v0['val_acc']:5.2f}% "
        f"[T={v0['val_toned']:5.2f}% P={v0['val_partial']:5.2f}% L={v0['val_toneless']:5.2f}%] "
        f"sel={v0['sel_score']:5.2f}% | ce={v0['val_ce']:.4f} kl={v0['val_kl']:.4f} "
        f"mwer={v0['val_mwer']:.2f}% ppl={v0['lm_ppl']:.2f}",
        flush=True,
    )

    best_sel = -1.0
    # Identical batch order across distill & control (deterministic RNG permutation)
    order = rng.permutation(trn["N"])
    pos = 0
    acc_loss = 0.0
    n_loss = 0
    t_start = time.time()
    t_log = t_start

    for step in range(1, args.steps + 1):
        if step <= args.warmup:
            lr = args.lr * step / args.warmup
        else:
            prog = (step - args.warmup) / max(args.steps - args.warmup, 1)
            lr = args.min_lr + 0.5 * (args.lr - args.min_lr) * (1.0 + math.cos(math.pi * prog))
        optimizer.learning_rate = lr

        if pos + args.batch_size > trn["N"]:
            order = rng.permutation(trn["N"])
            pos = 0
        idx = order[pos : pos + args.batch_size]
        pos += args.batch_size

        lm_start = ((step - 1) * args.lm_batch_size) % (n_lm_blocks - args.lm_batch_size)
        blk = np.array(lm_u16[lm_start * 64 : (lm_start + args.lm_batch_size) * 64]).reshape(args.lm_batch_size, 64)

        loss = train_step(
            mx.array(trn["x_ids"][idx]),
            mx.array(trn["y_ids"][idx]),
            mx.array(trn["body_mask"][idx]),
            mx.array(trn["eos_mask"][idx]),
            mx.array(trn["base_scores"][idx]),
            mx.array(trn_old_nn[idx]),
            mx.array(trn["teacher_lp"][idx]),
            mx.array(trn["cand_cer"][idx]),
            mx.array(trn["cand_valid"][idx]),
            mx.array(trn["tgt_idx"][idx]),
            mx.array(blk[:, :-1].astype(np.int32)),
            mx.array(blk[:, 1:].astype(np.int32)),
        )
        mx.eval(loss, model.parameters(), optimizer.state)
        acc_loss += float(loss)
        n_loss += 1

        if step % 200 == 0:
            now = time.time()
            print(
                f"[{args.mode}] step {step:5d}/{args.steps} | lr={lr:.6f} | "
                f"loss={acc_loss/max(n_loss,1):.4f} | {200/max(now-t_log,1e-3):.1f} step/s | {now-t_start:.0f}s",
                flush=True,
            )
            t_log = now

        if step % args.val_every == 0 or step == args.steps:
            v = eval_val()
            t_loss = round(acc_loss / max(n_loss, 1), 4)
            acc_loss = 0.0
            n_loss = 0
            rec = {
                "mode": args.mode,
                "step": step,
                "lr": round(lr, 7),
                "train_loss": t_loss,
                "elapsed_s": round(time.time() - t_start, 1),
                **v,
            }
            curve_fh.write(json.dumps(rec) + "\n")
            curve_fh.flush()
            print(
                f"  >>> [{args.mode}] VAL {step:5d} | acc={v['val_acc']:5.2f}% "
                f"[T={v['val_toned']:5.2f}% P={v['val_partial']:5.2f}% L={v['val_toneless']:5.2f}%] "
                f"sel={v['sel_score']:5.2f}% | ce={v['val_ce']:.4f} kl={v['val_kl']:.4f} "
                f"mwer={v['val_mwer']:.2f}% ppl={v['lm_ppl']:.2f}",
                flush=True,
            )
            if v["sel_score"] > best_sel:
                best_sel = v["sel_score"]
                export_msnm(model, chars, args.out)
                model.save_weights(str(args.out.with_suffix(".safetensors")))

        if args.save_every > 0 and (step % args.save_every == 0 or step == args.steps):
            ckpt = args.out.with_name(f"{args.out.stem}_step{step}.msnm")
            export_msnm(model, chars, ckpt)

    curve_fh.close()
    print(f"[{args.mode}] Done in {time.time()-t_start:.1f}s | best_sel={best_sel:.3f}%", flush=True)


if __name__ == "__main__":
    main()
