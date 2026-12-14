"""Local teacher diagnostic on the close candidates in a --decode-batch --align dump.

Requires mlx-lm, an existing local model snapshot and HF_HUB_OFFLINE=1.
Only writes aggregate results. Never trains on evaluation cases.
"""
import argparse
import json
import os
from pathlib import Path

from nbest_rerank import parse_decode_align


def eligible(cands):
    top = cands[0]
    return [i for i, c in enumerate(cands[:5])
            if top["score"] - c["score"] <= 3.2 and c["repairs"] == top["repairs"]
            and len(c["text"]) == len(top["text"])]


def score(snapshot, texts):
    os.environ["HF_HUB_OFFLINE"] = "1"
    import mlx.core as mx
    import mlx.nn as nn
    from mlx_lm import load

    model, tokenizer = load(str(snapshot.resolve(strict=True)))
    prefix = tokenizer.encode("臺灣：", add_special_tokens=False)
    seqs = [(prefix + tokenizer.encode(t + "。", add_special_tokens=False), t) for t in texts]
    seqs.sort()
    seqs.sort(key=lambda x: len(x[0]))
    print(f"{len(seqs)} distinct strings", flush=True)
    scores = {}
    for start in range(0, len(seqs), 32):
        batch = seqs[start:start + 32]
        width = len(batch[-1][0])
        ids = mx.array([s + [0] * (width - len(s)) for s, _ in batch])
        logits = model(ids[:, :-1])
        nll = nn.losses.cross_entropy(logits.astype(mx.float32), ids[:, 1:], reduction="none")
        for (s, text), losses in zip(batch, nll.tolist(), strict=True):
            scores[text] = -sum(losses[len(prefix) - 1:len(s) - 1])
        if start % 512 == 0:
            print(start + len(batch), flush=True)
    return scores


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("snapshot", type=Path)
    parser.add_argument("baseline", type=Path)
    parser.add_argument("dump", type=Path)
    args = parser.parse_args()
    cases = json.loads(args.baseline.read_text())["cases"]
    lists = [parse_decode_align(b)[0] for b in args.dump.read_text().strip().split("\n\n")]
    texts = set()
    for row, cs in zip(cases, lists, strict=True):
        assert cs[0]["text"] == row["top"]
        indices = eligible(cs)
        if len(indices) > 1:
            texts.update(cs[i]["text"] for i in indices)
    lp = score(args.snapshot, texts)
    for mode in ("toned", "toneless"):
        ranks = []
        for row, cs in zip(cases, lists, strict=True):
            if row["mode"] != mode:
                continue
            indices = eligible(cs)
            if len(indices) > 1:
                ordered = sorted((cs[i] for i in indices),
                                 key=lambda c: c["score"] + 0.5 * lp[c["text"]], reverse=True)
                for i, cand in zip(indices, ordered, strict=True):
                    cs[i] = cand
            ranks.append((row["rank"], next((i for i, c in enumerate(cs, 1)
                                             if c["text"] == row["text"]), 0)))
        print(mode, len(ranks), [sum(0 < b <= k for a, b in ranks) for k in (1, 4, 16)],
              "wins", sum(a != 1 and b == 1 for a, b in ranks),
              "losses", sum(a == 1 and b != 1 for a, b in ranks))


if __name__ == "__main__":
    main()
