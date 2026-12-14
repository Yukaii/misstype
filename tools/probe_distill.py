"""Short, paired MLX listwise fine-tune starting from the shipped float checkpoint.

Input is an existing training-only TSV with mode, target index and up to three
text|base|teacher fields. Keep teacher/reference agreement, cap teacher influence,
and run a label-only control on exactly the same rows. Never train on eval dumps.
"""
import argparse
import json
from pathlib import Path
from tempfile import TemporaryDirectory

import mlx.core as mx
import mlx.nn as nn
import mlx.optimizers as optim
import numpy as np

from train_char_lm import CharLM, export_msnm
from train_contrastive_lm import load_contrastive_tsv, score_candidates


def examples(path, ids, excluded):
    rows, labels = [], []
    for line in path.read_text().splitlines():
        mode, idx, *fields = line.split("\t")
        candidates = [field.rsplit("|", 2) for field in fields]
        if not 2 <= len(candidates) <= 3 or any(len(t) > 15 or t in excluded for t, _, _ in candidates):
            continue
        scores = np.array([float(t) for _, _, t in candidates])
        if np.argmax(scores) != int(idx):
            continue
        label = np.zeros(3, dtype=np.float32)
        p = np.exp((scores - scores.max()) / 1.5)
        label[:len(p)] = p / p.sum()
        labels.append(label)
        rows.append("\t".join([mode, idx] + [f"{t}|{s}" for t, s, _ in candidates]))
    with TemporaryDirectory() as tmp:
        stripped = Path(tmp) / "train.tsv"
        stripped.write_text("\n".join(rows))
        data = load_contrastive_tsv(stripped, ids, max_k=3, max_len=16)
    print("eligible training rows", len(rows), flush=True)
    return data, np.array(labels)


def student(checkpoint, grow):
    base = CharLM(4608, 512, 64, 256, 4, 4, 640)
    base.load_weights(str(checkpoint))
    if not grow:
        return base
    # Start the new residual branches at zero and retain all old projections.
    wide = CharLM(4608, 512, 64, 256, 8, 4, 1024)
    for name in ("emb", "w_cls", "b_tok", "b_cls", "g_final"):
        setattr(wide, name, getattr(base, name))
    for old, new in zip(base.blocks, wide.blocks[:4], strict=True):
        for name in ("g_attn", "w_qkv", "w_o", "g_ffn"):
            setattr(new, name, getattr(old, name))
        new.w_f1 = mx.concatenate([old.w_f1, new.w_f1[640:]])
        new.w_f2 = mx.pad(old.w_f2, [(0, 0), (0, 384)])
    for block in wide.blocks[4:]:
        block.w_o = mx.zeros_like(block.w_o)
        block.w_f2 = mx.zeros_like(block.w_f2)
    return wide


def fit(args, chars, data, soft, label, grow=False):
    mx.random.seed(42)
    rng = np.random.default_rng(42)
    model = student(args.checkpoint, grow)
    optimizer = optim.AdamW(learning_rate=2e-5, weight_decay=0.01)
    hard = np.eye(3, dtype=np.float32)[data["tgt_idx"]]
    targets = hard if label == "control" else .6 * hard + .4 * soft

    def loss_fn(model, x, y, body, eos, scores, valid, target):
        lp, end = score_candidates(model, x, y, body, eos)
        fused = mx.where(valid, scores + .4 * lp + .15 * end, -1e9)
        return -mx.mean(mx.sum(target * (fused - mx.logsumexp(fused, axis=-1, keepdims=True)), axis=-1))

    grad = nn.value_and_grad(model, loss_fn)
    for step in range(128):
        idx = rng.choice(len(soft), 32, replace=False)
        batch = [mx.array(data[k][idx]) for k in
                 ("x_ids", "y_ids", "body_mask", "eos_mask", "base_scores", "cand_valid")]
        loss, grads = grad(model, *batch, mx.array(targets[idx]))
        grads, _ = optim.clip_grad_norm(grads, max_norm=1.0)
        optimizer.update(model, grads)
        mx.eval(model.parameters(), optimizer.state, loss)
        if step % 32 == 0:
            print(label, step, loss.item(), flush=True)
    export_msnm(model, chars, args.out / f"{label}.msnm")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    for name in ("checkpoint", "vocab", "teacher_tsv", "exclude", "out"):
        parser.add_argument(name, type=Path)
    args = parser.parse_args()
    chars = json.loads(args.vocab.read_text())["chars"]
    ids = {c: i + 4 for i, c in enumerate(chars)}
    data, soft = examples(args.teacher_tsv, ids, set(args.exclude.read_text().splitlines()))
    for label in ("control", "kd", "grown"):
        fit(args, chars, data, soft, label, grow=label == "grown")
