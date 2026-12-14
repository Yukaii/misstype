"""Score mined close-candidate lists offline with a local Apache-2.0 7B teacher (MLX).

Uses the exact Taiwan-anchored prompt from tools/probe_teacher.py:
  ln P_7B(candidate + "。" | "臺灣：")

Accelerates scoring >2.3x on Apple Silicon via:
  1. Precomputed KV-cache for the shared "臺灣：" prefix.
  2. Compiled fixed-shape packed prefix-trie forward passes (sharing common
     candidate prefixes inside each N-best list, ~93% token fill, compiled once).
  3. Incremental disk cache so large 100k-list runs are safely resumable.

Logs per-mode teacher accuracy, fixes, disagreements, and false promotions.
Never scores or trains on evaluation datasets.
"""
import argparse
import json
import os
import time
from pathlib import Path

os.environ["HF_HUB_OFFLINE"] = "1"

import mlx.core as mx  # noqa: E402
import mlx.nn as nn  # noqa: E402
import numpy as np  # noqa: E402
from mlx_lm import load  # noqa: E402
from mlx_lm.models.cache import make_prompt_cache  # noqa: E402


class CompiledPrefixTrieScorer:
    """Compiled fixed-shape Qwen2.5 packed prefix-trie scorer with cached '臺灣：' prefix."""

    def __init__(self, model, tokenizer, N: int = 96, prompt: str = "臺灣：", max_pos: int = 64):
        self.model = model
        self.tokenizer = tokenizer
        self.N = N
        self.Q = N * 3
        self.prefix = tokenizer.encode(prompt, add_special_tokens=False)
        self.plen = len(self.prefix)

        cache0 = make_prompt_cache(model)
        p_logits = model(mx.array([self.prefix], dtype=mx.int32), cache=cache0)
        mx.eval(p_logits, [c.state for c in cache0])
        self.dtype = cache0[0].keys.dtype
        self.k_pre = [c.keys[:, :, : self.plen, :] for c in cache0]
        self.v_pre = [c.values[:, :, : self.plen, :] for c in cache0]
        self.p_lp0 = np.array(
            nn.log_softmax(p_logits[0, -1, :].astype(mx.float32)), dtype=np.float32
        )

        rope = model.model.layers[0].self_attn.rope
        head_dim = rope.dims
        half = head_dim // 2
        inv_freq = 1.0 / (
            rope.base ** (np.arange(0, half, dtype=np.float32) * 2.0 / head_dim)
        )
        angles = np.outer(np.arange(max_pos, dtype=np.float32), inv_freq)
        COS = mx.array(np.cos(angles)).astype(self.dtype)
        SIN = mx.array(np.sin(angles)).astype(self.dtype)
        has_lm_head = hasattr(model, "lm_head")
        k_pre = self.k_pre
        v_pre = self.v_pre

        @mx.compile
        def fwd(toks_arr, pos_arr, mask, qn, qt):
            h = model.model.embed_tokens(toks_arr)
            c = COS[pos_arr][None, None, :, :]
            s = SIN[pos_arr][None, None, :, :]
            for l, layer in enumerate(model.model.layers):
                r = layer.input_layernorm(h)
                attn = layer.self_attn
                q = attn.q_proj(r).reshape(1, N, attn.n_heads, head_dim).transpose(0, 2, 1, 3)
                k = attn.k_proj(r).reshape(1, N, attn.n_kv_heads, head_dim).transpose(0, 2, 1, 3)
                v = attn.v_proj(r).reshape(1, N, attn.n_kv_heads, head_dim).transpose(0, 2, 1, 3)
                q = mx.concatenate(
                    [q[..., :half] * c - q[..., half:] * s, q[..., half:] * c + q[..., :half] * s],
                    axis=-1,
                )
                k = mx.concatenate(
                    [k[..., :half] * c - k[..., half:] * s, k[..., half:] * c + k[..., :half] * s],
                    axis=-1,
                )
                k_all = mx.concatenate([k_pre[l], k], axis=2)
                v_all = mx.concatenate([v_pre[l], v], axis=2)
                out = mx.fast.scaled_dot_product_attention(q, k_all, v_all, scale=attn.scale, mask=mask)
                out = out.transpose(0, 2, 1, 3).reshape(1, N, -1)
                h = h + attn.o_proj(out)
                h = h + layer.mlp(layer.post_attention_layernorm(h))
            h = model.model.norm(h)
            logits = model.lm_head(h)[0] if has_lm_head else model.model.embed_tokens.as_linear(h)[0]
            lse = mx.logsumexp(logits.astype(mx.float32), axis=-1)
            return logits[qn, qt].astype(mx.float32) - lse[qn]

        self._fwd = fwd
        # Warmup compilation once
        mx.eval(
            self._fwd(
                mx.zeros((1, N), dtype=mx.int32),
                mx.zeros((N,), dtype=mx.int32),
                mx.ones((1, 1, N, self.plen + N), dtype=mx.bool_),
                mx.zeros((self.Q,), dtype=mx.int32),
                mx.zeros((self.Q,), dtype=mx.int32),
            )
        )

    def build_list_trie(self, clist: list[str]):
        """Tokenize one candidate list into local trie nodes + edge count."""
        ch: dict[tuple[int, int], int] = {}
        toks: list[int] = []
        pos: list[int] = []
        parents: list[int] = []
        cand_paths: list[tuple[str, list[int], list[int]]] = []
        n_edges = 0
        for text in clist:
            tids = self.tokenizer.encode(text + "。", add_special_tokens=False)
            if len(tids) < 2:
                continue
            cur = -1
            path: list[int] = []
            for depth, tid in enumerate(tids[:-1]):
                key = (cur, tid)
                nxt = ch.get(key)
                if nxt is None:
                    nxt = len(toks)
                    ch[key] = nxt
                    toks.append(tid)
                    pos.append(self.plen + depth)
                    parents.append(cur)
                cur = nxt
                path.append(cur)
            cand_paths.append((text, path, tids))
            n_edges += len(tids) - 1
        return toks, pos, parents, cand_paths, n_edges

    def eval_packed(self, packed_items) -> tuple[dict[str, float], int]:
        N, Q, plen = self.N, self.Q, self.plen
        toks: list[int] = []
        pos: list[int] = []
        parents: list[int] = []
        cand_paths: list[tuple[str, list[int], list[int]]] = []

        for lt, lp, lpar, lcp, _ in packed_items:
            base = len(toks)
            toks.extend(lt)
            pos.extend(lp)
            parents.extend(p + base if p >= 0 else -1 for p in lpar)
            for text, path, tids in lcp:
                cand_paths.append((text, [p + base for p in path], tids))

        actual_n = len(toks)
        assert 0 < actual_n <= N, f"actual_n={actual_n} > N={N}"

        toks_pad = toks + [0] * (N - actual_n)
        pos_pad = pos + [0] * (N - actual_n)
        anc = np.zeros((N, plen + N), dtype=np.bool_)
        anc[:, :plen] = True
        for i in range(actual_n):
            if parents[i] >= 0:
                anc[i] = anc[parents[i]]
            anc[i, plen + i] = True

        qn: list[int] = []
        qt: list[int] = []
        for _, path, tids in cand_paths:
            for i in range(len(path) - 1):
                qn.append(path[i])
                qt.append(tids[i + 1])
            qn.append(path[-1])
            qt.append(tids[-1])

        actual_q = len(qn)
        assert actual_q <= Q, f"actual_q={actual_q} > Q={Q}"
        qn_pad = qn + [0] * (Q - actual_q)
        qt_pad = qt + [0] * (Q - actual_q)

        qlp = self._fwd(
            mx.array([toks_pad], dtype=mx.int32),
            mx.array(pos_pad, dtype=mx.int32),
            mx.array(anc)[None, None, :, :],
            mx.array(qn_pad, dtype=mx.int32),
            mx.array(qt_pad, dtype=mx.int32),
        )
        mx.eval(qlp)
        qlp_np = np.array(qlp[:actual_q], dtype=np.float32)

        res: dict[str, float] = {}
        off = 0
        for text, _, tids in cand_paths:
            m = len(tids) - 1
            res[text] = float(self.p_lp0[tids[0]]) + float(qlp_np[off : off + m].sum())
            off += m
        return res, actual_n


def load_mined(path: Path, max_rows: int = 0) -> list[tuple[int, int, int, int, list[tuple[str, float]]]]:
    rows = []
    for line in path.read_text(encoding="utf-8").splitlines():
        if not line.strip():
            continue
        parts = line.split("\t")
        mode = int(parts[0])
        tgt_idx = int(parts[1])
        base_rank = int(parts[2])
        ship_rank = int(parts[3])
        cands = []
        for f in parts[4:]:
            txt, sc = f.rsplit("|", 1)
            cands.append((txt, float(sc)))
        rows.append((mode, tgt_idx, base_rank, ship_rank, cands))
        if max_rows > 0 and len(rows) >= max_rows:
            break
    return rows


def score_rows(
    scorer: CompiledPrefixTrieScorer,
    rows,
    scores: dict[str, float],
    cache_path: Path | None = None,
    flush_every: int = 1000,
    label: str = "set",
) -> None:
    todo_lists: list[list[str]] = []
    queued: set[str] = set()
    for _, _, _, _, cands in rows:
        missing = []
        for txt, _ in cands:
            if txt not in scores and txt not in queued:
                missing.append(txt)
                queued.add(txt)
        if missing:
            todo_lists.append(missing)

    total_strings = sum(len(cl) for cl in todo_lists)
    if total_strings == 0:
        print(f"[{label}] All candidate strings already cached.", flush=True)
        return

    print(
        f"[{label}] Scoring {total_strings:,} unique strings across {len(todo_lists):,} lists "
        f"(compiled trie N={scorer.N}, Q={scorer.Q})",
        flush=True,
    )
    if cache_path is not None:
        cache_path.parent.mkdir(parents=True, exist_ok=True)

    t0 = time.time()
    done_str = 0
    done_lists = 0
    tot_nodes = 0
    n_batches = 0
    pending_flush: list[str] = []

    packed = []
    cur_n = 0
    cur_q = 0
    next_log = 500
    n_lists = len(todo_lists)

    def flush_batch():
        nonlocal done_str, done_lists, tot_nodes, n_batches, packed, cur_n, cur_q
        if not packed:
            return
        batch_scores, actual_n = scorer.eval_packed(packed)
        tot_nodes += actual_n
        n_batches += 1
        done_lists += len(packed)
        done_str += len(batch_scores)
        for txt, val in batch_scores.items():
            scores[txt] = val
            if cache_path is not None:
                pending_flush.append(f"{txt}\t{val:.6f}\n")
        if cache_path is not None and len(pending_flush) >= flush_every:
            with cache_path.open("a", encoding="utf-8") as fh:
                fh.writelines(pending_flush)
            pending_flush.clear()
        packed = []
        cur_n = 0
        cur_q = 0

    for cl in todo_lists:
        item = scorer.build_list_trie(cl)
        ln, lq = len(item[0]), item[4]
        if ln == 0:
            continue
        if ln > scorer.N or lq > scorer.Q:
            # Rare fallback: split candidate list one-by-one if a single list exceeds N
            for single in cl:
                s_item = scorer.build_list_trie([single])
                if len(s_item[0]) == 0:
                    continue
                if cur_n + len(s_item[0]) > scorer.N or cur_q + s_item[4] > scorer.Q:
                    flush_batch()
                packed.append(s_item)
                cur_n += len(s_item[0])
                cur_q += s_item[4]
        else:
            if (cur_n + ln > scorer.N or cur_q + lq > scorer.Q) and packed:
                flush_batch()
            packed.append(item)
            cur_n += ln
            cur_q += lq

        if done_lists >= next_log:
            dt = time.time() - t0
            lps = done_lists / max(dt, 1e-3)
            cps = done_str / max(dt, 1e-3)
            tps = tot_nodes / max(dt, 1e-3)
            fill = 100.0 * tot_nodes / max(n_batches * scorer.N, 1)
            eta = (n_lists - done_lists) / max(lps, 1e-3)
            print(
                f"  [{label}] lists {done_lists:7,}/{n_lists:,} ({100*done_lists/n_lists:5.1f}%) | "
                f"str {done_str:7,}/{total_strings:,} | {lps:5.1f} list/s {cps:5.1f} cand/s "
                f"{tps:5.1f} tok/s (fill {fill:4.1f}%) | elapsed {dt:6.0f}s | eta {eta:6.0f}s",
                flush=True,
            )
            next_log = done_lists + 2000

    flush_batch()
    if cache_path is not None and pending_flush:
        with cache_path.open("a", encoding="utf-8") as fh:
            fh.writelines(pending_flush)
        pending_flush.clear()

    dt = time.time() - t0
    print(
        f"  [{label}] DONE {done_lists:,} lists ({done_str:,} strings) in {dt:.1f}s "
        f"({done_lists/max(dt,1e-3):.1f} list/s, {done_str/max(dt,1e-3):.1f} cand/s, "
        f"{tot_nodes/max(dt,1e-3):.1f} tok/s)",
        flush=True,
    )


def write_scored(rows, scores: dict[str, float], out_path: Path, w_t: float = 0.5) -> dict:
    stats = {
        m: {
            "n": 0,
            "base_ok": 0,
            "ship_ok": 0,
            "t_pure_ok": 0,
            "t_fused_ok": 0,
            "t_fixes_ship": 0,
            "t_breaks_ship": 0,
            "t_pure_disagree": 0,
        }
        for m in (0, 1, 2)
    }
    out_lines = []
    for mode, tgt_idx, base_rank, ship_rank, cands in rows:
        t_vals = [scores[t] for t, _ in cands]
        base_vals = [s for _, s in cands]
        fused_vals = [b + w_t * t for b, t in zip(base_vals, t_vals)]

        t_pure_top = int(np.argmax(t_vals))
        t_fused_top = int(np.argmax(fused_vals))

        st = stats[mode]
        st["n"] += 1
        if base_rank == 0:
            st["base_ok"] += 1
        if ship_rank == 0:
            st["ship_ok"] += 1
        if t_pure_top == tgt_idx:
            st["t_pure_ok"] += 1
        else:
            st["t_pure_disagree"] += 1
        if t_fused_top == tgt_idx:
            st["t_fused_ok"] += 1
        if ship_rank != 0 and t_fused_top == tgt_idx:
            st["t_fixes_ship"] += 1
        if ship_rank == 0 and t_fused_top != tgt_idx:
            st["t_breaks_ship"] += 1

        fields = [str(mode), str(tgt_idx), str(base_rank), str(ship_rank)]
        fields.extend(f"{t}|{b:.4f}|{tv:.4f}" for (t, b), tv in zip(cands, t_vals))
        out_lines.append("\t".join(fields))

    out_path.parent.mkdir(parents=True, exist_ok=True)
    out_path.write_text("\n".join(out_lines) + "\n", encoding="utf-8")

    summary = {}
    for m, name in ((0, "toned"), (1, "partial"), (2, "toneless")):
        st = stats[m]
        n = max(st["n"], 1)
        summary[name] = {
            **st,
            "base_pct": round(100 * st["base_ok"] / n, 2),
            "ship_pct": round(100 * st["ship_ok"] / n, 2),
            "t_pure_pct": round(100 * st["t_pure_ok"] / n, 2),
            "t_fused_pct": round(100 * st["t_fused_ok"] / n, 2),
        }
    return summary


def main():
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument("--snapshot", type=Path, required=True)
    p.add_argument("--in-train", type=Path, required=True)
    p.add_argument("--in-val", type=Path, required=True)
    p.add_argument("--out-train", type=Path, required=True)
    p.add_argument("--out-val", type=Path, required=True)
    p.add_argument("--score-cache", type=Path, required=True)
    p.add_argument("--out-meta", type=Path, required=True)
    p.add_argument("--max-train", type=int, default=100000)
    p.add_argument("--pack-nodes", type=int, default=96)
    p.add_argument("--w-teacher", type=float, default=0.5)
    args = p.parse_args()

    t0 = time.time()
    train_rows = load_mined(args.in_train, max_rows=args.max_train)
    val_rows = load_mined(args.in_val)
    print(f"Loaded train={len(train_rows):,} val={len(val_rows):,}", flush=True)

    scores: dict[str, float] = {}
    if args.score_cache.exists():
        for line in args.score_cache.read_text(encoding="utf-8").splitlines():
            if not line:
                continue
            txt, val = line.rsplit("\t", 1)
            scores[txt] = float(val)
        print(f"Loaded {len(scores):,} cached teacher scores from {args.score_cache}", flush=True)

    model, tokenizer = load(str(args.snapshot.resolve(strict=True)))
    scorer = CompiledPrefixTrieScorer(model, tokenizer, N=args.pack_nodes)
    print(f"Loaded + compiled teacher scorer (N={args.pack_nodes}) in {time.time() - t0:.1f}s", flush=True)

    # Self-check against cached scores if available
    if scores:
        sample_keys = [t for _, _, _, _, cands in val_rows[:5] for t, _ in cands if t in scores][:12]
        if sample_keys:
            item = scorer.build_list_trie(sample_keys)
            chk, _ = scorer.eval_packed([item])
            diffs = [abs(chk[k] - scores[k]) for k in chk]
            print(f"Self-check vs cache ({len(diffs)} strs): max_diff={max(diffs):.4f} mean={np.mean(diffs):.5f}", flush=True)
            assert max(diffs) < 0.2, f"Scorer mismatch: {max(diffs)}"

    # Score val first and flush scored_val immediately!
    score_rows(scorer, val_rows, scores, cache_path=args.score_cache, label="val")
    val_sum = write_scored(val_rows, scores, args.out_val, w_t=args.w_teacher)
    print("VAL teacher diagnostics:", json.dumps(val_sum, ensure_ascii=False), flush=True)

    # Score train
    score_rows(scorer, train_rows, scores, cache_path=args.score_cache, label="train")
    train_sum = write_scored(train_rows, scores, args.out_train, w_t=args.w_teacher)
    meta = {
        "elapsed_s": round(time.time() - t0, 1),
        "train_n": len(train_rows),
        "val_n": len(val_rows),
        "unique_strings_scored": len(scores),
        "w_teacher": args.w_teacher,
        "train": train_sum,
        "val": val_sum,
    }
    args.out_meta.write_text(json.dumps(meta, indent=2, ensure_ascii=False) + "\n", encoding="utf-8")
    print(json.dumps(meta, indent=2, ensure_ascii=False), flush=True)


if __name__ == "__main__":
    main()
