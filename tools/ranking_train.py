"""Matched frozen, hard and margin arms initialized from the shipped int8 bytes."""
from functools import partial
import json
import math
import struct

import mlx.core as mx
import mlx.nn as nn
import mlx.optimizers as optim
import numpy as np

from distill_train import load_scored_tsv, listwise_kl, mwer_loss
from ranking_split import BASE, ROOT, SEED, partition, sha
from train_char_lm import CharLM, BOS, EOS, UNK, export_msnm
from train_contrastive_lm import score_candidates, listwise_ce

SIZE = 3651092


def unpack(data):
    """Inverse of export_msnm, using the stored row scales as float initialization."""
    assert struct.unpack_from("<4s8I", data) == (b"MSNM", 1, 4608, 512, 64, 256, 4, 4, 640)
    pos = 36

    def take(dtype, count):
        nonlocal pos
        values = np.frombuffer(data, dtype, count, pos)
        pos += values.nbytes
        return values

    chars = [chr(v) for v in take("<u4", 4604)]
    model = CharLM(4608, 512, 64, 256, 4, 4, 640)
    for obj, fields in [(model, "emb w_cls b_tok b_cls g_final")] + [
            (b, "g_attn w_qkv w_o g_ffn w_f1 w_f2") for b in model.blocks]:
        for name in fields.split():
            shape = getattr(obj, name).shape
            if len(shape) == 2:
                values = take("i1", math.prod(shape)).reshape(shape) * take("<f4", shape[0])[:, None]
            else:
                values = take("<f4", shape[0])
            setattr(obj, name, mx.array(values))
    assert pos == len(data)
    return model, chars


def fused(base, recovery_cost, valid, body, eos):
    # For a single Chinese run the lift cancels. Subtracting the promotion
    # threshold is equivalent for top-1. Lower, clamped ranks stay Zig-only.
    score = base + .40 * body
    best = mx.max(mx.where(valid & (recovery_cost == 0), score, -1e9), axis=1, keepdims=True)
    close = valid & (score >= best - 1.5)
    use = mx.sum(close, axis=1, keepdims=True) >= 2
    right = mx.max(mx.where(close, eos, -1e9), axis=1, keepdims=True)
    shift = mx.where(close, eos - right, -2.)
    return score + mx.where(use, .15 * shift, 0.) - recovery_cost


def anchors(split, ids):
    # BOS padding is ignored by adaptive_loss. Include every reference,
    # even when its candidate is missing. Never insert it in a ranked list.
    rows = partition(split)
    out = np.full((len(rows), 14), BOS, dtype=np.int32)
    for i, (_, _, text, _) in enumerate(rows):
        out[i, 1:len(text) + 2] = [ids.get(c, UNK) for c in text] + [EOS]
    return out


def lists(ids):
    ds = load_scored_tsv(ROOT / "scored.tsv", ids, max_k=8, max_len=16)
    cost = np.zeros_like(ds["base_scores"])
    scores = np.full_like(cost, -1e9)
    kept = 0
    for line in (ROOT / "audit.jsonl").read_text().splitlines():
        row = json.loads(line)
        names = [g[0] for g in row["gate"]]
        if row["ref"] not in names:
            continue
        i = kept
        kept += 1
        assert names[ds["tgt_idx"][i]] == row["ref"]
        for k, (name, base, recovered, lp) in enumerate(row["gate"]):
            assert len(name) < 16 and ds["cand_valid"][i, k]
            cost[i, k] = recovered * row["margin"]
            assert abs(ds["base_scores"][i, k] - (base - cost[i, k])) < 1e-3
            ds["base_scores"][i, k] = base
            edge = row["eos"]
            right = edge.get(name, max(edge.values()) - 2) - max(edge.values()) if edge else 0
            scores[i, k] = base + .4 * lp + .15 * right - cost[i, k]
        assert names[np.argmax(scores[i])] == row["final"][0]
    assert kept == ds["N"]
    return [ds[k] for k in ("x_ids", "y_ids", "body_mask", "eos_mask", "base_scores",
                             "teacher_lp", "cand_valid", "cand_cer", "tgt_idx")] + [cost, scores]


def fit(arm, model, data, lm, batches):
    optimizer = optim.AdamW(learning_rate=1.5e-5, weight_decay=.01)

    def objective(model, x, y, bm, em, base, teacher, valid, cer, target, cost, old, anchor):
        body, eos = score_candidates(model, x, y, bm, em)
        logits = fused(base, cost, valid, body, eos)
        ce = listwise_ce(logits, valid, target, 1., .03)
        if arm == "margin":
            soft = .45 * old + .55 * (base - cost + teacher)
            ce = .55 * ce + .45 * listwise_kl(logits, soft, valid, 1.25)
        return (ce + .25 * mwer_loss(logits, valid, cer)
                + .35 * model.adaptive_loss(anchor[:, :-1], anchor[:, 1:]))

    grad = nn.value_and_grad(model, objective)
    state = [model.state, optimizer.state]

    @partial(mx.compile, inputs=state, outputs=state)
    def step(*args):
        if arm == "frozen":
            return objective(model, *args)
        loss, grads = grad(model, *args)
        optimizer.update(model, optim.clip_grad_norm(grads, 1.)[0])
        return loss

    losses = []
    for idx, anchor in batches:
        loss = step(*(mx.array(t[idx]) for t in data), mx.array(lm[anchor]))
        mx.eval(state, loss)
        losses.append(loss.item())
    print(arm, "mean training objective", np.mean(losses), flush=True)


def main():
    mx.random.seed(SEED)
    rng = np.random.default_rng(SEED)
    source = BASE.read_bytes()
    student = source[-SIZE:]
    assert sha(student) == "09c93a95cfabffae92e6c5f749e543a8058a4f74924856b2d00fc25d26433743"
    _, chars = unpack(student)
    ids = {ch: i + 4 for i, ch in enumerate(chars)}
    data = lists(ids)
    lm = anchors("train", ids)
    val = mx.array(anchors("validation", ids))
    batches = [(rng.integers(len(data[0]), size=32), rng.integers(len(lm), size=32)) for _ in range(96)]
    print("batch hash", sha(np.array(batches, dtype="<i4").tobytes()))
    for name in ("frozen", "hard", "margin"):
        model, _ = unpack(student)
        fit(name, model, data, lm, batches)
        raw = student
        if name != "frozen":
            out = ROOT / (name + ".msnm")
            export_msnm(model, chars, out)
            raw = out.read_bytes()
            assert len(raw) == SIZE
            (ROOT / (name + ".bin")).write_bytes(source[:-SIZE] + raw)
        quantized, _ = unpack(raw)
        ppl = math.exp(quantized.adaptive_loss(val[:, :-1], val[:, 1:]).item())
        print(name, sha(raw), "validation perplexity", ppl, flush=True)


if __name__ == "__main__":
    main()
