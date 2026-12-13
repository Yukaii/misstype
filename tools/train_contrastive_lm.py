"""Contrastive homophone fine-tuning for MSNM v1 (tools/train_char_lm.py).

Fine-tunes a pretrained MSNM v1 character causal Transformer checkpoint on
lattice-mined same-reading candidate sets (toned, partial-tone, and toneless)
using masked listwise cross-entropy anchored by a causal LM loss on pure
in-domain text. Runtime size and architecture stay identical (3.65 MB int8).

Input TSV format (one decoded sentence per line):
    mode \\t tgt_idx \\t cand_0|base_score_0 \\t cand_1|base_score_1 ...
where mode is 0=toned, 1=partial-tone, 2=toneless and `base_score_k` is the
pre-neural lattice+trigram score from `misstype-dev`.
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


def load_contrastive_tsv(path: Path, char_to_id: dict[str, int], max_k: int = 6, max_len: int = 24):
    rows = []
    for line in path.read_text(encoding="utf-8").splitlines():
        if not line.strip():
            continue
        parts = line.split("\t")
        if len(parts) < 4:
            continue
        mode = int(parts[0])
        tgt = int(parts[1])
        cands = []
        for field in parts[2 : 2 + max_k]:
            txt, sc = field.rsplit("|", 1)
            ids = [char_to_id.get(ch, UNK) for ch in txt[: max_len - 1]]
            cands.append((ids, float(sc)))
        if tgt >= len(cands):
            continue
        rows.append((mode, tgt, cands))

    n_rows = len(rows)
    x_ids = np.zeros((n_rows, max_k, max_len), dtype=np.int32)
    y_ids = np.zeros((n_rows, max_k, max_len), dtype=np.int32)
    body_mask = np.zeros((n_rows, max_k, max_len), dtype=np.float32)
    eos_mask = np.zeros((n_rows, max_k, max_len), dtype=np.float32)
    base_scores = np.full((n_rows, max_k), -1e9, dtype=np.float32)
    cand_valid = np.zeros((n_rows, max_k), dtype=np.bool_)
    tgt_idx = np.zeros((n_rows,), dtype=np.int32)
    modes = np.zeros((n_rows,), dtype=np.int32)

    for i, (mode, tgt, cands) in enumerate(rows):
        modes[i] = mode
        tgt_idx[i] = tgt
        for k, (ids, sc) in enumerate(cands):
            m = len(ids)
            x_ids[i, k, 0] = BOS
            x_ids[i, k, 1 : 1 + m] = ids
            y_ids[i, k, :m] = ids
            y_ids[i, k, m] = EOS
            body_mask[i, k, :m] = 1.0
            eos_mask[i, k, m] = 1.0
            base_scores[i, k] = sc
            cand_valid[i, k] = True

    return {
        "N": n_rows,
        "x_ids": x_ids,
        "y_ids": y_ids,
        "body_mask": body_mask,
        "eos_mask": eos_mask,
        "base_scores": base_scores,
        "cand_valid": cand_valid,
        "tgt_idx": tgt_idx,
        "modes": modes,
    }


def score_candidates(
    model: CharLM,
    x_ids: mx.array,
    y_ids: mx.array,
    body_mask: mx.array,
    eos_mask: mx.array,
) -> tuple[mx.array, mx.array]:
    """Compute exact MSNM v1 body_logp and eos_logp for a batch of candidate lists."""
    B, K, T = x_ids.shape
    M = B * K
    x_flat = x_ids.reshape(M, T)
    y_flat = y_ids.reshape(M * T)

    mask = mx.where(model._causal[:T, :T], 0.0, -1e4).astype(mx.bfloat16)[None, None, :, :]
    x = model.emb[x_flat]
    for blk in model.blocks:
        x = blk(x, model._cos, model._sin, mask)
    h = mx.rsqrt(mx.mean(x * x, axis=-1, keepdims=True) + 1e-5) * x * model.g_final
    h_flat = h.reshape(M * T, model.d)
    h_bf = h_flat.astype(mx.bfloat16)

    n_tok = M * T
    ar = mx.arange(n_tok)
    all_tok_logits = (h_bf @ model.emb.astype(mx.bfloat16).T).astype(mx.float32) + model.b_tok
    cls_logits = (h_bf @ model.w_cls.astype(mx.bfloat16).T).astype(mx.float32) + model.b_cls

    top_logits = mx.concatenate([all_tok_logits[:, : model.head_size], cls_logits], axis=-1)
    log_z_top = mx.logsumexp(top_logits, axis=-1)

    is_tail = y_flat >= model.head_size
    cluster_id = mx.where(is_tail, (y_flat - model.head_size) // model.cluster_size, 0)
    top_target = mx.where(is_tail, model.head_size + cluster_id, y_flat)
    lp_top = top_logits[ar, top_target] - log_z_top

    tail_all = all_tok_logits[:, model.head_size :].reshape(n_tok, model.n_clusters, model.cluster_size)
    tail_k = tail_all[ar, cluster_id]
    in_c = mx.where(is_tail, (y_flat - model.head_size) % model.cluster_size, 0)
    lp_tail = mx.where(is_tail, tail_k[ar, in_c] - mx.logsumexp(tail_k, axis=-1), 0.0)

    # Match core-zig/src/neural_lm.zig UNK penalty (-4.0).
    tok_lp = (lp_top + lp_tail - mx.where(y_flat == UNK, 4.0, 0.0)).reshape(B, K, T)
    body_lp = mx.sum(tok_lp * body_mask, axis=-1)
    eos_lp = mx.sum(tok_lp * eos_mask, axis=-1)
    return body_lp, eos_lp


def listwise_ce(scores: mx.array, valid: mx.array, tgt: mx.array, temp: float, smooth: float) -> mx.array:
    """Masked listwise cross-entropy with optional label smoothing over valid candidates."""
    B, _ = scores.shape
    scaled = mx.where(valid, scores / temp, -1e9)
    log_probs = scaled - mx.logsumexp(scaled, axis=-1, keepdims=True)
    ar = mx.arange(B)
    nll_tgt = -log_probs[ar, tgt]
    if smooth <= 0.0:
        return mx.mean(nll_tgt)
    n_valid = mx.maximum(mx.sum(valid.astype(mx.float32), axis=-1), 1.0)
    nll_unif = -mx.sum(mx.where(valid, log_probs, 0.0), axis=-1) / n_valid
    return mx.mean((1.0 - smooth) * nll_tgt + smooth * nll_unif)


def main():
    p = argparse.ArgumentParser(description="Contrastive homophone fine-tuning for MSNM v1.")
    p.add_argument("--vocab", type=Path, required=True, help="char_vocab.json from train_char_lm.py")
    p.add_argument("--lm-train", type=Path, required=True, help="u16 token corpus for LM anchor")
    p.add_argument("--lm-val", type=Path, required=True, help="u16 validation token corpus")
    p.add_argument("--resume", type=Path, required=True, help="pretrained CharLM .safetensors checkpoint")
    p.add_argument("--train-tsv", type=Path, nargs="+", required=True, help="contrastive training TSV(s)")
    p.add_argument("--val-tsv", type=Path, required=True, help="contrastive validation TSV")
    p.add_argument("--out", type=Path, required=True, help="output MSNM v1 path")
    p.add_argument("--balanced-modes", action="store_true")
    p.add_argument("--batch-size", type=int, default=64)
    p.add_argument("--lm-batch-size", type=int, default=64)
    p.add_argument("--steps", type=int, default=1000)
    p.add_argument("--lr", type=float, default=1.5e-4)
    p.add_argument("--min-lr", type=float, default=5e-6)
    p.add_argument("--warmup", type=int, default=150)
    p.add_argument("--w-nn", type=float, default=0.40)
    p.add_argument("--w-eos", type=float, default=0.15)
    p.add_argument("--temp", type=float, default=1.0)
    p.add_argument("--smooth", type=float, default=0.04)
    p.add_argument("--alpha-pure", type=float, default=0.15)
    p.add_argument("--temp-pure", type=float, default=2.0)
    p.add_argument("--lambda-lm", type=float, default=0.25)
    p.add_argument("--val-every", type=int, default=250)
    p.add_argument("--seed", type=int, default=42)
    args = p.parse_args()

    mx.random.seed(args.seed)
    rng = np.random.default_rng(args.seed)
    vocab_meta = json.loads(args.vocab.read_text(encoding="utf-8"))
    chars = vocab_meta["chars"]
    char_to_id = {c: i + 4 for i, c in enumerate(chars)}
    vocab = len(chars) + 4

    t0 = time.time()
    trn_parts = [load_contrastive_tsv(tp, char_to_id) for tp in args.train_tsv]
    trn = {
        k: np.concatenate([c[k] for c in trn_parts], axis=0)
        for k in ["x_ids", "y_ids", "body_mask", "eos_mask", "base_scores", "cand_valid", "tgt_idx", "modes"]
    }
    trn["N"] = len(trn["tgt_idx"])
    val = load_contrastive_tsv(args.val_tsv, char_to_id)
    lm_u16 = np.memmap(args.lm_train, dtype="<u2", mode="r")
    lm_val_u16 = np.fromfile(args.lm_val, dtype="<u2")
    n_lm_blocks = len(lm_u16) // 64
    print(f"Loaded contrastive train={trn['N']:,} val={val['N']:,} in {time.time()-t0:.1f}s | Device={mx.default_device()}", flush=True)

    model = CharLM(vocab, 512, 64, 256, 4, 4, 640, max_seq=64)
    model.load_weights(str(args.resume))
    mx.eval(model.parameters())

    optimizer = optim.AdamW(learning_rate=args.lr, weight_decay=0.01)

    def loss_fn(model, x, y, bm, em, bs, cv, tgt, lm_x, lm_y):
        body_lp, eos_lp = score_candidates(model, x, y, bm, em)
        fused = bs + args.w_nn * body_lp + args.w_eos * eos_lp
        loss = listwise_ce(fused, cv, tgt, args.temp, args.smooth)
        if args.alpha_pure > 0.0:
            pure = body_lp + (args.w_eos / max(args.w_nn, 1e-6)) * eos_lp
            loss = loss + args.alpha_pure * listwise_ce(pure, cv, tgt, args.temp_pure, args.smooth)
        if args.lambda_lm > 0.0:
            loss = loss + args.lambda_lm * model.adaptive_loss(lm_x, lm_y)
        return loss

    loss_and_grad = nn.value_and_grad(model, loss_fn)
    state = [model.state, optimizer.state]

    @partial(mx.compile, inputs=state, outputs=state)
    def train_step(x, y, bm, em, bs, cv, tgt, lm_x, lm_y):
        loss, grads = loss_and_grad(model, x, y, bm, em, bs, cv, tgt, lm_x, lm_y)
        grads, _ = optim.clip_grad_norm(grads, max_norm=1.0)
        optimizer.update(model, grads)
        return loss

    def eval_val():
        tot_n = [0, 0, 0]
        tot_ok = [0, 0, 0]
        tot_loss = 0.0
        n_ex = 0
        B = 128
        for s in range(0, val["N"], B):
            e = min(s + B, val["N"])
            x = mx.array(val["x_ids"][s:e])
            y = mx.array(val["y_ids"][s:e])
            bm = mx.array(val["body_mask"][s:e])
            em = mx.array(val["eos_mask"][s:e])
            bs = mx.array(val["base_scores"][s:e])
            cv = mx.array(val["cand_valid"][s:e])
            tgt = mx.array(val["tgt_idx"][s:e])
            body_lp, eos_lp = score_candidates(model, x, y, bm, em)
            fused_raw = bs + args.w_nn * body_lp + args.w_eos * eos_lp
            fused = mx.where(cv, fused_raw, -1e9)
            l = listwise_ce(fused_raw, cv, tgt, 1.0, 0.0)
            pred = mx.argmax(fused, axis=-1)
            mx.eval(pred, l)
            pred_np = np.array(pred)
            tgt_np = val["tgt_idx"][s:e]
            mode_np = val["modes"][s:e]
            for m in (0, 1, 2):
                mask = mode_np == m
                tot_n[m] += int(mask.sum())
                tot_ok[m] += int(((pred_np == tgt_np) & mask).sum())
            tot_loss += float(l) * (e - s)
            n_ex += e - s

        lm_tot = 0.0
        for i in range(20):
            s = i * 64
            blk = lm_val_u16[s * 64 : (s + 64) * 64].reshape(64, 64)
            lm_tot += float(model.adaptive_loss(mx.array(blk[:, :-1].astype(np.int32)), mx.array(blk[:, 1:].astype(np.int32))))
        return tot_loss / max(n_ex, 1), sum(tot_ok) / max(sum(tot_n), 1), [tot_ok[m] / max(tot_n[m], 1) for m in (0, 1, 2)], lm_tot / 20.0

    v_loss, v_acc, v_modes, v_lm = eval_val()
    print(
        f"STEP 0: nn_acc={100*v_acc:.2f}% [toned={100*v_modes[0]:.2f}% part={100*v_modes[1]:.2f}% less={100*v_modes[2]:.2f}%] "
        f"| val_ce={v_loss:.4f} lm_ppl={math.exp(v_lm):.2f}",
        flush=True,
    )

    best_acc = v_acc
    order = rng.permutation(trn["N"])
    pos = 0
    mode_pools = [np.where(trn["modes"] == m)[0] for m in (0, 1, 2)]
    mode_ords = [rng.permutation(p) for p in mode_pools]
    mode_pos = [0, 0, 0]
    acc_loss = 0.0
    t_start = time.time()
    t_log = t_start

    for step in range(1, args.steps + 1):
        if step <= args.warmup:
            lr = args.lr * step / args.warmup
        else:
            prog = (step - args.warmup) / max(args.steps - args.warmup, 1)
            lr = args.min_lr + 0.5 * (args.lr - args.min_lr) * (1.0 + math.cos(math.pi * prog))
        optimizer.learning_rate = lr

        if args.balanced_modes:
            n0 = int(round(args.batch_size * 0.35))
            n1 = int(round(args.batch_size * 0.25))
            n2 = args.batch_size - n0 - n1
            picks = []
            for m, cnt in ((0, n0), (1, n1), (2, n2)):
                if mode_pos[m] + cnt > len(mode_ords[m]):
                    mode_ords[m] = rng.permutation(mode_pools[m])
                    mode_pos[m] = 0
                picks.append(mode_ords[m][mode_pos[m] : mode_pos[m] + cnt])
                mode_pos[m] += cnt
            idx = np.concatenate(picks, axis=0)
        else:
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
            mx.array(trn["cand_valid"][idx]),
            mx.array(trn["tgt_idx"][idx]),
            mx.array(blk[:, :-1].astype(np.int32)),
            mx.array(blk[:, 1:].astype(np.int32)),
        )
        mx.eval(loss, model.parameters(), optimizer.state)
        acc_loss += float(loss)

        if step % 200 == 0:
            now = time.time()
            print(f"step {step:5d}/{args.steps} | lr={lr:.6f} | loss={acc_loss/200:.4f} | {200/(now-t_log):.1f} step/s | {now-t_start:.0f}s", flush=True)
            acc_loss = 0.0
            t_log = now

        if step % args.val_every == 0 or step == args.steps:
            v_loss, v_acc, v_modes, v_lm = eval_val()
            print(
                f"  >>> VAL step {step}: nn_acc={100*v_acc:.2f}% "
                f"[toned={100*v_modes[0]:.2f}% part={100*v_modes[1]:.2f}% less={100*v_modes[2]:.2f}%] "
                f"| val_ce={v_loss:.4f} lm_ppl={math.exp(v_lm):.2f}",
                flush=True,
            )
            ckpt_path = args.out.with_name(f"{args.out.stem}_step{step}.msnm")
            export_msnm(model, chars, ckpt_path)
            model.save_weights(str(ckpt_path.with_suffix(".safetensors")))
            if v_acc > best_acc:
                best_acc = v_acc
                export_msnm(model, chars, args.out)
                model.save_weights(str(args.out.with_suffix(".safetensors")))

    print(f"Done in {time.time()-t_start:.1f}s | best_val_acc={100*best_acc:.2f}%", flush=True)


if __name__ == "__main__":
    main()
