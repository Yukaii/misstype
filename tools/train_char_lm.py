"""Train a compact character-level causal Transformer with 2-level tied adaptive
softmax on Apple Silicon GPU (MLX) and export per-row int8 weights as MSNM v1.

Zero runtime Python dependency: Zig's core-zig/src/neural_lm.zig loads MSNM v1
directly and scores candidate prefix tries in pure Zig SIMD.
"""
import argparse
import json
import math
import struct
import time
from functools import partial
from pathlib import Path

import mlx.core as mx
import mlx.nn as nn
import mlx.optimizers as optim
import numpy as np

BOS, EOS, LATIN, UNK = 0, 1, 2, 3


def rms_norm(x: mx.array, weight: mx.array, eps: float = 1e-5) -> mx.array:
    inv_rms = mx.rsqrt(mx.mean(x * x, axis=-1, keepdims=True) + eps)
    return x * inv_rms * weight


def build_rope_cache(max_seq: int, head_dim: int, base: float = 10000.0):
    half = head_dim // 2
    inv_freq = 1.0 / (base ** (np.arange(0, half, dtype=np.float32) * 2.0 / head_dim))
    pos = np.arange(max_seq, dtype=np.float32)
    angles = np.outer(pos, inv_freq)
    return mx.array(np.cos(angles)), mx.array(np.sin(angles))


def apply_rope(x: mx.array, cos: mx.array, sin: mx.array) -> mx.array:
    # x: [B, H, T, D], cos/sin: [T, D/2]
    T = x.shape[2]
    c = cos[:T][None, None, :, :]
    s = sin[:T][None, None, :, :]
    x0 = x[..., 0::2]
    x1 = x[..., 1::2]
    y0 = x0 * c - x1 * s
    y1 = x0 * s + x1 * c
    out = mx.stack([y0, y1], axis=-1).reshape(x.shape)
    return out


class Block(nn.Module):
    def __init__(self, d: int, n_heads: int, d_ff: int):
        super().__init__()
        self.d = d
        self.n_heads = n_heads
        self.head_dim = d // n_heads
        self.g_attn = mx.ones((d,), dtype=mx.float32)
        self.w_qkv = mx.random.normal((3 * d, d)) * (1.0 / math.sqrt(d))
        self.w_o = mx.random.normal((d, d)) * (1.0 / math.sqrt(2.0 * d))
        self.g_ffn = mx.ones((d,), dtype=mx.float32)
        self.w_f1 = mx.random.normal((d_ff, d)) * (1.0 / math.sqrt(d))
        self.w_f2 = mx.random.normal((d, d_ff)) * (1.0 / math.sqrt(2.0 * d_ff))

    def __call__(self, x: mx.array, cos: mx.array, sin: mx.array, mask: mx.array) -> mx.array:
        B, T, D = x.shape
        h = rms_norm(x, self.g_attn).astype(mx.bfloat16)
        qkv = h @ self.w_qkv.astype(mx.bfloat16).T
        q, k, v = mx.split(qkv, 3, axis=-1)
        q = q.reshape(B, T, self.n_heads, self.head_dim).transpose(0, 2, 1, 3)
        k = k.reshape(B, T, self.n_heads, self.head_dim).transpose(0, 2, 1, 3)
        v = v.reshape(B, T, self.n_heads, self.head_dim).transpose(0, 2, 1, 3)
        q = apply_rope(q, cos, sin)
        k = apply_rope(k, cos, sin)
        attn = mx.fast.scaled_dot_product_attention(q, k, v, scale=1.0 / math.sqrt(self.head_dim), mask=mask)
        attn = attn.transpose(0, 2, 1, 3).reshape(B, T, D)
        x = x + (attn @ self.w_o.astype(mx.bfloat16).T).astype(mx.float32)
        h2 = rms_norm(x, self.g_ffn).astype(mx.bfloat16)
        ff = nn.relu(h2 @ self.w_f1.astype(mx.bfloat16).T)
        ff = ff * ff
        x = x + (ff @ self.w_f2.astype(mx.bfloat16).T).astype(mx.float32)
        return x


class CharLM(nn.Module):
    def __init__(self, vocab: int, head_size: int, n_clusters: int, d: int, n_layers: int, n_heads: int, d_ff: int, max_seq: int = 64):
        super().__init__()
        self.vocab = vocab
        self.head_size = head_size
        self.n_clusters = n_clusters
        self.cluster_size = (vocab - head_size) // n_clusters
        self.d = d
        self.n_layers = n_layers
        self.n_heads = n_heads
        self.d_ff = d_ff
        self.emb = mx.random.normal((vocab, d)) * 0.05
        self.w_cls = mx.random.normal((n_clusters, d)) * 0.05
        self.b_tok = mx.zeros((vocab,), dtype=mx.float32)
        self.b_cls = mx.zeros((n_clusters,), dtype=mx.float32)
        self.g_final = mx.ones((d,), dtype=mx.float32)
        self.blocks = [Block(d, n_heads, d_ff) for _ in range(n_layers)]
        self._cos, self._sin = build_rope_cache(max_seq, d // n_heads)
        self._cos = self._cos.astype(mx.bfloat16)
        self._sin = self._sin.astype(mx.bfloat16)
        # Precompute base causal mask [1, 1, T, T] for fast SDPA
        idx = mx.arange(max_seq)
        self._causal = idx[:, None] >= idx[None, :]

    def hidden(self, x_ids: mx.array) -> mx.array:
        T = x_ids.shape[1]
        x = self.emb[x_ids]
        # Isolate attention strictly within each [BOS ... EOS] clause so training matches
        # standalone clause decoding 1:1 (RoPE is relative, so offset within block is invariant).
        cid = mx.cumsum((x_ids == BOS).astype(mx.int32), axis=1)  # [B, T]
        same_clause = cid[:, :, None] == cid[:, None, :]  # [B, T, T]
        allow = same_clause & self._causal[:T, :T][None, :, :]
        mask = mx.where(allow, 0.0, -1e4).astype(mx.bfloat16)[:, None, :, :]
        for blk in self.blocks:
            x = blk(x, self._cos, self._sin, mask)
        return rms_norm(x, self.g_final)

    def adaptive_loss(self, x_ids: mx.array, y_ids: mx.array) -> mx.array:
        cid = mx.cumsum((x_ids == BOS).astype(mx.int32), axis=1).reshape(-1)
        h = self.hidden(x_ids).reshape(-1, self.d)  # [N, d] f32
        h_bf = h.astype(mx.bfloat16)
        y = y_ids.reshape(-1)  # [N]
        N = h.shape[0]
        ar = mx.arange(N)

        # Single fast bf16 GEMM for all vocab logits + cluster logits (exact same adaptive loss!)
        all_tok_logits = (h_bf @ self.emb.astype(mx.bfloat16).T).astype(mx.float32) + self.b_tok  # [N, V]
        cls_logits = (h_bf @ self.w_cls.astype(mx.bfloat16).T).astype(mx.float32) + self.b_cls  # [N, 64]

        top_logits = mx.concatenate([all_tok_logits[:, : self.head_size], cls_logits], axis=-1)  # [N, 576]
        log_z_top = mx.logsumexp(top_logits, axis=-1)

        is_tail = y >= self.head_size
        cluster_id = mx.where(is_tail, (y - self.head_size) // self.cluster_size, 0)
        top_target = mx.where(is_tail, self.head_size + cluster_id, y)
        loss_top = log_z_top - top_logits[ar, top_target]

        # Tail cluster logsumexp: reshape [N, 64, 64] -> pick only active cluster [N, 64] (no weight gather!)
        tail_all = all_tok_logits[:, self.head_size :].reshape(N, self.n_clusters, self.cluster_size)
        tail_k = tail_all[ar, cluster_id]  # [N, 64]
        in_c = mx.where(is_tail, (y - self.head_size) % self.cluster_size, 0)
        loss_tail_raw = mx.logsumexp(tail_k, axis=-1) - tail_k[ar, in_c]
        loss_tail = mx.where(is_tail, loss_tail_raw, 0.0)

        # Mask out <bos> targets and any leading partial-clause tail (cid == 0)
        valid = ((y != BOS) & (cid > 0)).astype(mx.float32)
        return mx.sum((loss_top + loss_tail) * valid) / mx.maximum(mx.sum(valid), 1.0)


def quantize_rowwise_i8(arr: np.ndarray) -> tuple[bytes, bytes]:
    w = arr.astype(np.float32)
    max_abs = np.max(np.abs(w), axis=1)
    scales = np.where(max_abs > 1e-8, max_abs / 127.0, 1.0).astype(np.float32)
    q = np.clip(np.rint(w / scales[:, None]), -127, 127).astype(np.int8)
    return q.tobytes(), scales.tobytes()


def export_msnm(model: CharLM, chars: list[str], out_path: Path):
    out_path.parent.mkdir(parents=True, exist_ok=True)
    header = struct.pack(
        "<4sIIIIIIII",
        b"MSNM", 1,
        model.vocab, model.head_size, model.n_clusters,
        model.d, model.n_layers, model.n_heads, model.d_ff,
    )
    cp_arr = np.array([ord(c) for c in chars], dtype="<u4")
    assert len(cp_arr) == model.vocab - 4

    buf = bytearray(header)
    buf.extend(cp_arr.tobytes())

    def add_q(p: mx.array):
        qb, sb = quantize_rowwise_i8(np.array(p))
        buf.extend(qb)
        buf.extend(sb)

    def add_f32(p: mx.array):
        buf.extend(np.array(p, dtype=np.float32).astype("<f4").tobytes())

    add_q(model.emb)
    add_q(model.w_cls)
    add_f32(model.b_tok)
    add_f32(model.b_cls)
    add_f32(model.g_final)
    for blk in model.blocks:
        add_f32(blk.g_attn)
        add_q(blk.w_qkv)
        add_q(blk.w_o)
        add_f32(blk.g_ffn)
        add_q(blk.w_f1)
        add_q(blk.w_f2)

    out_path.write_bytes(bytes(buf))
    print(f"Exported MSNM v1 -> {out_path} ({len(buf):,} bytes, {len(buf)/1e6:.2f} MB)", flush=True)


def import_msnm(path: Path, max_seq: int = 64) -> tuple[CharLM, list[str]]:
    """Load an MSNM v1 file as a float CharLM (per-row int8 dequantized).

    Re-exporting the result reproduces the input bytes: each row's max |w| is
    exactly 127 * scale, so re-quantizing finds the same scale and codes. Use
    it to continue training from a shipped reranker whose float checkpoint
    was not kept.
    """
    data = path.read_bytes()
    magic, ver, vocab, head, ncl, d, n_layers, n_heads, d_ff = struct.unpack_from("<4sIIIIIIII", data, 0)
    if magic != b"MSNM" or ver != 1:
        raise ValueError(f"{path} is not MSNM v1")
    off = 36
    cps = np.frombuffer(data, dtype="<u4", count=vocab - 4, offset=off)
    off += 4 * (vocab - 4)
    chars = [chr(c) for c in cps]

    def take_q(rows: int, cols: int) -> mx.array:
        nonlocal off
        q = np.frombuffer(data, dtype=np.int8, count=rows * cols, offset=off).reshape(rows, cols)
        off += rows * cols
        s = np.frombuffer(data, dtype="<f4", count=rows, offset=off)
        off += 4 * rows
        return mx.array(q.astype(np.float32) * s[:, None])

    def take_f(n: int) -> mx.array:
        nonlocal off
        v = np.frombuffer(data, dtype="<f4", count=n, offset=off).astype(np.float32)
        off += 4 * n
        return mx.array(v)

    model = CharLM(vocab, head, ncl, d, n_layers, n_heads, d_ff, max_seq=max_seq)
    model.emb = take_q(vocab, d)
    model.w_cls = take_q(ncl, d)
    model.b_tok = take_f(vocab)
    model.b_cls = take_f(ncl)
    model.g_final = take_f(d)
    for blk in model.blocks:
        blk.g_attn = take_f(d)
        blk.w_qkv = take_q(3 * d, d)
        blk.w_o = take_q(d, d)
        blk.g_ffn = take_f(d)
        blk.w_f1 = take_q(d_ff, d)
        blk.w_f2 = take_q(d, d_ff)
    if off != len(data):
        raise ValueError(f"{path}: {len(data) - off} trailing bytes")
    mx.eval(model.parameters())
    return model, chars


def main():
    p = argparse.ArgumentParser()
    p.add_argument("--vocab", type=Path, default=Path(".cache/tw_corpus/char_vocab.json"))
    p.add_argument("--train", type=Path, default=Path(".cache/tw_corpus/train_tokens.u16"))
    p.add_argument("--val", type=Path, default=Path(".cache/tw_corpus/val_tokens.u16"))
    p.add_argument("--out", type=Path, default=Path(".cache/tw_lm/char_lm_d256_l4.msnm"))
    p.add_argument("--d-model", type=int, default=256)
    p.add_argument("--layers", type=int, default=4)
    p.add_argument("--heads", type=int, default=4)
    p.add_argument("--d-ff", type=int, default=640)
    p.add_argument("--seq-len", type=int, default=64)
    p.add_argument("--batch-size", type=int, default=128)
    p.add_argument("--steps", type=int, default=16000)
    p.add_argument("--lr", type=float, default=2e-3)
    p.add_argument("--min-lr", type=float, default=1e-4)
    p.add_argument("--warmup", type=int, default=400)
    p.add_argument("--val-every", type=int, default=1000)
    p.add_argument("--resume", type=Path, default=None)
    p.add_argument("--seed", type=int, default=42)
    args = p.parse_args()

    mx.random.seed(args.seed)
    vocab_meta = json.loads(args.vocab.read_text(encoding="utf-8"))
    chars = vocab_meta["chars"]
    vocab = len(chars) + 4
    assert vocab == 4608

    train_u16 = np.memmap(args.train, dtype="<u2", mode="r")
    val_u16 = np.fromfile(args.val, dtype="<u2")
    n_train_blocks = len(train_u16) // args.seq_len
    n_val_blocks = len(val_u16) // args.seq_len
    print(f"Device={mx.default_device()} | train_blocks={n_train_blocks:,} ({len(train_u16)/1e6:.1f}M tok) | val_blocks={n_val_blocks:,}", flush=True)

    model = CharLM(vocab, 512, 64, args.d_model, args.layers, args.heads, args.d_ff, max_seq=args.seq_len)
    if args.resume is not None:
        model.load_weights(str(args.resume))
        print(f"Resumed weights from {args.resume}", flush=True)
    mx.eval(model.parameters())
    n_params = sum(v.size for _, v in nn.utils.tree_flatten(model.parameters()))
    print(f"Model: d={args.d_model} L={args.layers} H={args.heads} ff={args.d_ff} | params={n_params:,}", flush=True)

    optimizer = optim.AdamW(learning_rate=args.lr, weight_decay=0.01)

    def loss_fn(model, x, y):
        return model.adaptive_loss(x, y)

    loss_and_grad = nn.value_and_grad(model, loss_fn)

    state = [model.state, optimizer.state]

    @partial(mx.compile, inputs=state, outputs=state)
    def train_step(x, y):
        loss, grads = loss_and_grad(model, x, y)
        # Clip global grad norm
        grads, _ = optim.clip_grad_norm(grads, max_norm=1.0)
        optimizer.update(model, grads)
        return loss

    def eval_val(max_batches=40):
        tot = 0.0
        for i in range(max_batches):
            s = i * args.batch_size
            blk = val_u16[s * args.seq_len : (s + args.batch_size) * args.seq_len].reshape(args.batch_size, args.seq_len)
            x = mx.array(blk[:, :-1].astype(np.int32))
            y = mx.array(blk[:, 1:].astype(np.int32))
            l = model.adaptive_loss(x, y)
            mx.eval(l)
            tot += float(l)
        return tot / max_batches

    rng = np.random.default_rng(args.seed)
    t0 = time.time()
    t_log = t0
    best_val = 1e9
    acc_loss = 0.0
    log_every = 200
    toks_per_step = args.batch_size * (args.seq_len - 1)

    for step in range(1, args.steps + 1):
        # Cosine schedule with linear warmup
        if step <= args.warmup:
            lr = args.lr * step / args.warmup
        else:
            prog = (step - args.warmup) / max(args.steps - args.warmup, 1)
            lr = args.min_lr + 0.5 * (args.lr - args.min_lr) * (1.0 + math.cos(math.pi * prog))
        optimizer.learning_rate = lr

        # Sequential wraparound through pre-shuffled blocks for zero-replacement epoch coverage
        start_blk = ((step - 1) * args.batch_size) % (n_train_blocks - args.batch_size)
        blk = np.array(train_u16[start_blk * args.seq_len : (start_blk + args.batch_size) * args.seq_len]).reshape(args.batch_size, args.seq_len)
        x = mx.array(blk[:, :-1].astype(np.int32))
        y = mx.array(blk[:, 1:].astype(np.int32))
        loss = train_step(x, y)
        mx.eval(loss, model.parameters(), optimizer.state)
        acc_loss += float(loss)

        if step % log_every == 0:
            now = time.time()
            tps = log_every * toks_per_step / (now - t_log)
            print(
                f"step {step:6d}/{args.steps} | lr={lr:.5f} | train_loss={acc_loss/log_every:.4f} "
                f"(ppl={math.exp(acc_loss/log_every):.2f}) | {tps/1e3:.1f}k tok/s | {now-t0:.0f}s",
                flush=True,
            )
            acc_loss = 0.0
            t_log = now

        if step % args.val_every == 0 or step == args.steps:
            vl = eval_val()
            print(f"  >>> VAL step {step}: loss={vl:.4f} (ppl={math.exp(vl):.2f})", flush=True)
            if vl < best_val:
                best_val = vl
                export_msnm(model, chars, args.out)
                # Also save fp32 weights snapshot in .cache for resume/analysis
                model.save_weights(str(args.out.with_suffix(".safetensors")))

    print(f"Finished {args.steps} steps ({args.steps * toks_per_step / 1e6:.1f}M tok) in {time.time()-t0:.1f}s; best val_loss={best_val:.4f} (ppl={math.exp(best_val):.2f})", flush=True)


if __name__ == "__main__":
    main()
