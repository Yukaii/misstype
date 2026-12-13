"""Build and prune Kneser-Ney word trigram models (MSTL v1) from pinned HPLT shards.

Counts word trigrams over the four pinned HPLT shards with the exact same
segmentation lexicon, Simplified->Traditional conversion marker split, and
evaluation exclusions as `tools/word_lm.py`.

To stay within ~2-3 GB RAM on 440M tokens (~150M distinct trigrams), counting
partitions trigrams (w1, w2, w3) into 32 disk buckets by `w2 & 31`. Because
every trigram sharing `(w1, w2)` or `(w2, w3)` lands in the same bucket, each
bucket is completely self-contained for:
  - exact trigram counts c(w1, w2, w3) and context totals c(w1, w2, .)
  - exact continuation bigram counts N1+(., w2, w3) and totals N1+(., w2, .)
  - exact Kneser-Ney backoff weights and count-weighted log-gain pruning.

Usage (requires pyarrow + numpy for counting/building; querying in nbest_rerank.py
is Python stdlib only):
  # 1. Stream shards -> 32 merged count buckets (~12 min, <2 GB RAM):
  python3 tools/trigram_lm.py count \\
    --extra-lexicon Resources/place_names.tsv \\
    --extra-lexicon Resources/local_phrases.tsv \\
    --exclude .cache/rerank/exclude.txt \\
    --out-dir .cache/rerank/tri-buckets

  # 2. Export full unpruned or gain-pruned MSTL v1 models:
  python3 tools/trigram_lm.py export \\
    --buckets .cache/rerank/tri-buckets \\
    --weights 1,0.6 --discounts abs --bi-mode kn \\
    --budgets 0 --out .cache/rerank/tri-models --tag full-kn
"""

import argparse
import array
import hashlib
import json
import math
import re
import struct
import sys
import time
from collections import Counter
from multiprocessing import Pool
from pathlib import Path
from urllib.parse import urlparse

sys.path.insert(0, str(Path(__file__).resolve().parent))
from homophone_bigram import HAN, Lex  # noqa: E402
from word_lm import BOS, CLAUSE, CONVERTED, EOS, LATIN, PIECE, UNK, key as fnv64  # noqa: E402

NUM_BUCKETS = 32
BUCKET_MASK = NUM_BUCKETS - 1
ID_BITS = 18
ID_MASK = (1 << ID_BITS) - 1
CONV_SHIFT = 54
DISCOUNT_ABS = 0.75

# Worker globals
_LEX: Lex | None = None
_WORD_TO_ID: dict[str, int] = {}
_EXCLUDE: frozenset[str] = frozenset()
_BOS_ID = 0
_EOS_ID = 0
_UNK_ID = 0
_LATIN_ID = 0


def build_vocab(seglex_path: Path) -> tuple[list[int], dict[str, int]]:
    """Return hash-sorted word hashes and word->id mapping (identical to word_lm/MSLM)."""
    lex = Lex(seglex_path)
    vocab = set(lex.score.keys()) | {BOS, EOS, UNK, LATIN}
    hashes = {w: fnv64(w) for w in vocab}
    if len(set(hashes.values())) != len(hashes):
        raise ValueError("word hash collision")
    sorted_words = sorted(vocab, key=hashes.get)
    sorted_hashes = [hashes[w] for w in sorted_words]
    word_to_id = {w: i for i, w in enumerate(sorted_words)}
    if len(sorted_words) > (1 << ID_BITS):
        raise ValueError(f"vocabulary {len(sorted_words)} exceeds {ID_BITS}-bit IDs")
    return sorted_hashes, word_to_id


def _init_worker(seglex_path: str, word_to_id: dict[str, int], excluded: frozenset[str]):
    global _LEX, _WORD_TO_ID, _EXCLUDE, _BOS_ID, _EOS_ID, _UNK_ID, _LATIN_ID
    _LEX = Lex(Path(seglex_path))
    _WORD_TO_ID = word_to_id
    _EXCLUDE = excluded
    _BOS_ID = word_to_id[BOS]
    _EOS_ID = word_to_id[EOS]
    _UNK_ID = word_to_id[UNK]
    _LATIN_ID = word_to_id[LATIN]


CANTONESE_RE = re.compile(r"[咗喺啲佢嘅唔咁冇乜嘢]")
CN_LEX_RE = re.compile(
    r"軟件|視頻|博客|服務器|程序員|這周|上周|下周|家里|鼠標|硬盤|內存|優盤|快遞|打印機|人工智能|激光|公交車|信息技術|互聯網"
)
TW_DOMAINS = (
    "udn.com", "chinatimes.com", "ettoday.net", "setn.com", "storm.mg",
    "nownews.com", "techbang.com", "cnyes.com", "pixnet.net", "xuite.net",
    "mobile01.com", "ptt.cc", "disp.cc", "yam.com", "womany.net", "peopo.org",
    "mirrormedia.mg", "thenewslens.com", "upmedia.mg", "pansci.asia",
    "cool3c.com", "popdaily.com.tw", "beauty321.com", "niusnews.com",
    "twreporter.org", "vocus.cc", "tw.news.yahoo.com", "tw.stock.yahoo.com",
    "tw.sports.yahoo.com", "tw.buy.yahoo.com", "tw.lifestyle.yahoo.com",
    "tw.tv.yahoo.com", "tw.movies.yahoo.com", "tw.autos.yahoo.com",
)
DROP_DOMAINS = (
    "hk01.com", "hket.com", "mingpao.com", "stheadline.com", "on.cc",
    "bastillepost.com", "secretchina.com", "aboluowang.com", "epochhk.com",
    "wenweipo.com", "takungpao.com", "sina.com", "sohu.com", "163.com",
    "qq.com", "ifeng.com", "china.com", "people.com", "xinhuanet.com",
    "rfa.org", "voachinese.com", "bbc.com",
)


def classify_taiwan_doc(url: str, doc_scores, text: str) -> int:
    """Return 0 for Tier-1 native Taiwan, 1 for Tier-2 clean neutral Traditional, -1 to drop."""
    if not text or not doc_scores or doc_scores[0] < 5.5:
        return -1
    host = urlparse(url or "").netloc.lower()
    if host.endswith((".cn", ".hk", ".mo")) or host.startswith("big5.") or any(d in host for d in DROP_DOMAINS):
        return -1
    if len(CANTONESE_RE.findall(text)) >= 2:
        return -1
    if CONVERTED.search(text):
        return -1
    if len(CN_LEX_RE.findall(text)) >= 2:
        return -1
    if host.endswith(".tw") or any(d in host for d in TW_DOMAINS):
        return 0
    if doc_scores[0] >= 7.0 and not CANTONESE_RE.search(text) and not CN_LEX_RE.search(text):
        return 1
    return -1


def _count_batch(items):
    """Tokenize documents (either str or (tier, str)) and return bucketed uint64 trigrams + stats."""
    lex = _LEX
    seg = lex.segment
    lex_score = lex.score
    w2i = _WORD_TO_ID
    excl = _EXCLUDE
    bos, eos, unk, latin = _BOS_ID, _EOS_ID, _UNK_ID, _LATIN_ID

    buckets = [array.array("Q") for _ in range(NUM_BUCKETS)]
    bos_native: Counter[int] = Counter()
    bos_conv: Counter[int] = Counter()
    uni_native: Counter[int] = Counter()
    uni_conv: Counter[int] = Counter()
    excluded_runs = 0
    converted_docs = 0

    for item in items:
        if isinstance(item, tuple):
            conv, text = item
        else:
            text = item
            conv = 1 if CONVERTED.search(text) else 0
        if conv:
            converted_docs += 1
        conv_bits = conv << CONV_SHIFT
        bos_c = bos_conv if conv else bos_native
        uni_c = uni_conv if conv else uni_native

        for match in CLAUSE.finditer(text):
            pieces = PIECE.findall(match.group())
            if not any(HAN.fullmatch(p) for p in pieces):
                continue
            if any(p in excl for p in pieces):
                excluded_runs += 1
                continue
            wids: list[int] = []
            for piece in pieces:
                if not HAN.fullmatch(piece):
                    if not wids or wids[-1] != latin:
                        wids.append(latin)
                    continue
                for w in seg(piece):
                    wids.append(w2i[w] if w in lex_score else unk)
            if not wids:
                continue
            wids.append(eos)
            uni_c.update(wids)
            w1 = wids[0]
            bos_c[w1] += 1
            # Emit trigrams (bos, w1, w2), (w1, w2, w3), ..., (w_{k-1}, w_k, eos).
            prev2 = bos
            prev1 = w1
            for wid in wids[1:]:
                buckets[prev1 & BUCKET_MASK].append(conv_bits | (prev2 << 36) | (prev1 << 18) | wid)
                prev2 = prev1
                prev1 = wid

    return (
        [b.tobytes() for b in buckets],
        bos_native,
        bos_conv,
        uni_native,
        uni_conv,
        excluded_runs,
        converted_docs,
    )


def _flush_bucket(buf: bytearray, fh):
    """Pre-aggregate a raw uint64 buffer into sorted (key: u64, count: u32) records."""
    import numpy as np

    if not buf:
        return
    arr = np.frombuffer(buf, dtype=np.uint64)
    vals, cnts = np.unique(arr, return_counts=True)
    del arr
    rec = np.empty(len(vals), dtype=[("k", "<u8"), ("c", "<u4")])
    rec["k"] = vals
    rec["c"] = cnts.astype(np.uint32)
    fh.write(rec.tobytes())
    buf.clear()


def cmd_count(args: argparse.Namespace) -> int:
    import numpy as np
    import pyarrow.parquet as pq

    t0 = time.time()
    excluded: set[str] = set()
    for path in args.exclude:
        excluded.update(
            line.split("\t", 1)[0].strip()
            for line in path.read_text(encoding="utf-8").splitlines()
        )
    excluded.discard("")

    root = Path(__file__).resolve().parent.parent
    sources = json.loads((root / "third_party/HPLT/sources.json").read_text())
    lex_hash = hashlib.sha256(args.lexicon.read_bytes()).hexdigest()
    if not args.allow_lexicon_diff and lex_hash != sources["segmentation_lexicon"]["sha256"]:
        raise ValueError("segmentation lexicon differs from pinned HPLT build")

    if args.shard_files:
        shard_specs = [(p.name, None, p) for p in args.shard_files]
    else:
        shard_specs = [(name, expected, args.shards / Path(name).name) for name, expected in sources["files"].items()]

    out_dir = args.out_dir
    out_dir.mkdir(parents=True, exist_ok=True)
    seglex = args.lexicon
    extra_hashes = {}
    if args.extra_lexicon:
        seglex = out_dir / "seglex.tsv"
        parts = [args.lexicon.read_text(encoding="utf-8")]
        for path in args.extra_lexicon:
            extra_hashes[str(path)] = hashlib.sha256(path.read_bytes()).hexdigest()
            parts += [
                "\t".join(line.split("\t")[:3]) + "\n"
                for line in path.read_text(encoding="utf-8").splitlines()
                if line and not line.startswith("#")
            ]
        seglex.write_text("".join(parts), encoding="utf-8")

    sorted_hashes, word_to_id = build_vocab(seglex)
    n_vocab = len(sorted_hashes)
    print(f"vocab={n_vocab:,}, excluded={len(excluded):,}", flush=True)

    raw_paths = [out_dir / f"raw_{b:02d}.bin" for b in range(NUM_BUCKETS)]
    raw_fhs = [p.open("wb") for p in raw_paths]
    bufs = [bytearray() for _ in range(NUM_BUCKETS)]
    flush_bytes = 24 * 1024 * 1024  # 3M uint64s per bucket flush (~768 MB max across 32 buckets)

    bos_native = np.zeros(n_vocab, dtype=np.uint64)
    bos_conv = np.zeros(n_vocab, dtype=np.uint64)
    uni_native = np.zeros(n_vocab, dtype=np.uint64)
    uni_conv = np.zeros(n_vocab, dtype=np.uint64)
    total_excluded = 0
    total_converted = 0
    provenance = []
    limit = args.documents or None

    try:
        with Pool(
            args.jobs,
            initializer=_init_worker,
            initargs=(str(seglex), word_to_id, frozenset(excluded)),
        ) as pool:
            for name, expected, path in shard_specs:
                digest = hashlib.file_digest(path.open("rb"), "sha256").hexdigest()
                if expected is not None and digest != expected:
                    raise ValueError(f"shard hash mismatch: {path}")
                items = []
                if args.taiwan_filter:
                    for batch in pq.ParquetFile(path).iter_batches(batch_size=2048, columns=["u", "doc_scores", "text"]):
                        for u, ds, t in zip(batch.column(0).to_pylist(), batch.column(1).to_pylist(), batch.column(2).to_pylist()):
                            tier = classify_taiwan_doc(u, ds, t)
                            if tier == 0 or (tier > 0 and not args.tier0_only):
                                items.append((tier, t))
                                if limit and len(items) == limit:
                                    break
                        if limit and len(items) == limit:
                            break
                else:
                    for batch in pq.ParquetFile(path).iter_batches(batch_size=1024, columns=["text"]):
                        items.extend(batch.column(0).to_pylist()[: (limit or 1 << 62) - len(items)])
                        if limit and len(items) == limit:
                            break
                chunks = [items[i : i + 100] for i in range(0, len(items), 100)]
                for b_bytes, bn, bc, un, uc, ex_n, cd_n in pool.imap(_count_batch, chunks):
                    total_excluded += ex_n
                    total_converted += cd_n
                    for k, v in bn.items():
                        bos_native[k] += v
                    for k, v in bc.items():
                        bos_conv[k] += v
                    for k, v in un.items():
                        uni_native[k] += v
                    for k, v in uc.items():
                        uni_conv[k] += v
                    for b in range(NUM_BUCKETS):
                        bufs[b].extend(b_bytes[b])
                        if len(bufs[b]) >= flush_bytes:
                            _flush_bucket(bufs[b], raw_fhs[b])
                provenance.append({"file": name, "sha256": digest, "documents": len(items)})
                print(
                    f"{name}: {len(items)} docs, tokens tier0={int(uni_native.sum()):,} "
                    f"tier1={int(uni_conv.sum()):,} ({time.time() - t0:.1f}s)",
                    flush=True,
                )
        for b in range(NUM_BUCKETS):
            _flush_bucket(bufs[b], raw_fhs[b])
    finally:
        for fh in raw_fhs:
            fh.close()

    # Merge each raw bucket into sorted deduplicated (tri_key: u64, c_native: u32, c_conv: u32).
    print("merging 32 buckets...", flush=True)
    total_unique_tri = 0
    rec_dtype = np.dtype([("k", "<u8"), ("c", "<u4")])
    merged_dtype = np.dtype([("k", "<u8"), ("cn", "<u4"), ("cc", "<u4")])
    for b in range(NUM_BUCKETS):
        raw = np.fromfile(raw_paths[b], dtype=rec_dtype)
        if len(raw) == 0:
            merged = np.empty(0, dtype=merged_dtype)
        else:
            conv = (raw["k"] >> np.uint64(CONV_SHIFT)).astype(np.uint8)
            tri_k = raw["k"] & np.uint64((1 << CONV_SHIFT) - 1)
            cnt = raw["c"].astype(np.uint64)
            del raw
            order = np.argsort(tri_k, kind="mergesort")
            tri_k = tri_k[order]
            conv = conv[order]
            cnt = cnt[order]
            del order
            starts = np.flatnonzero(np.r_[True, tri_k[1:] != tri_k[:-1]])
            cn = np.add.reduceat(np.where(conv == 0, cnt, np.uint64(0)), starts)
            cc = np.add.reduceat(np.where(conv == 1, cnt, np.uint64(0)), starts)
            uniq_k = tri_k[starts]
            del tri_k, conv, cnt, starts
            merged = np.empty(len(uniq_k), dtype=merged_dtype)
            merged["k"] = uniq_k
            merged["cn"] = cn.astype(np.uint32)
            merged["cc"] = cc.astype(np.uint32)
            del uniq_k, cn, cc
        merged.tofile(out_dir / f"bucket_{b:02d}.bin")
        total_unique_tri += len(merged)
        raw_paths[b].unlink()
        if (b + 1) % 8 == 0 or b == NUM_BUCKETS - 1:
            print(f"  merged bucket {b + 1}/{NUM_BUCKETS}, total unique trigrams={total_unique_tri:,}", flush=True)

    np.array(sorted_hashes, dtype="<u8").tofile(out_dir / "vocab_hashes.bin")
    bos_native.tofile(out_dir / "bos_native.bin")
    bos_conv.tofile(out_dir / "bos_conv.bin")
    uni_native.tofile(out_dir / "uni_native.bin")
    uni_conv.tofile(out_dir / "uni_conv.bin")

    meta = {
        "version": 1,
        "num_buckets": NUM_BUCKETS,
        "vocabulary": n_vocab,
        "unique_trigrams": total_unique_tri,
        "sources": provenance,
        "lexicon_sha256": lex_hash,
        "extra_lexicons": extra_hashes,
        "excluded_sentences": len(excluded),
        "excluded_runs": total_excluded,
        "converted_documents": total_converted,
        "target_tokens_native": int(uni_native.sum()),
        "target_tokens_converted": int(uni_conv.sum()),
        "elapsed_s": round(time.time() - t0, 1),
    }
    (out_dir / "meta.json").write_text(json.dumps(meta, indent=2) + "\n", encoding="utf-8")
    print(json.dumps(meta, indent=2), flush=True)
    return 0


def _load_bucket(buckets_dir: Path, b: int, w_native: float, w_conv: float):
    """Return (w1: u32, w2: u32, w3: u32, c: f64) for bucket b where c > 0."""
    import numpy as np

    dt = np.dtype([("k", "<u8"), ("cn", "<u4"), ("cc", "<u4")])
    raw = np.fromfile(buckets_dir / f"bucket_{b:02d}.bin", dtype=dt)
    if len(raw) == 0:
        e32 = np.empty(0, dtype=np.uint32)
        return e32, e32, e32, np.empty(0, dtype=np.float64)
    c = w_native * raw["cn"].astype(np.float64) + w_conv * raw["cc"].astype(np.float64)
    if w_native == 0 or w_conv == 0:
        keep = c > 0
        raw = raw[keep]
        c = c[keep]
    k = raw["k"]
    w1 = ((k >> np.uint64(36)) & np.uint64(ID_MASK)).astype(np.uint32)
    w2 = ((k >> np.uint64(18)) & np.uint64(ID_MASK)).astype(np.uint32)
    w3 = (k & np.uint64(ID_MASK)).astype(np.uint32)
    return w1, w2, w3, c


def _mkn_discounts(counts_n1_n4: list[int]) -> tuple[float, float, float]:
    n1, n2, n3, n4 = counts_n1_n4
    y = n1 / (n1 + 2.0 * n2)
    d1 = 1.0 - 2.0 * y * n2 / n1
    d2 = 2.0 - 3.0 * y * n3 / n2
    d3 = 3.0 - 4.0 * y * n4 / n3
    return d1, d2, d3


def _quantize_q14(vals):
    import numpy as np

    q = np.rint(-np.log(np.maximum(vals, 1e-30)) * 512.0).astype(np.int64)
    return np.clip(q, 0, (1 << 14) - 1).astype(np.uint32)


def _quantize_q16(vals):
    import numpy as np

    q = np.rint(-np.log(np.maximum(vals, 1e-30)) * 512.0).astype(np.int64)
    return np.clip(q, 0, (1 << 16) - 1).astype(np.uint16)


def cmd_export(args: argparse.Namespace) -> int:
    """Export full or gain-pruned Kneser-Ney trigram models in MSTL v1 format."""
    import numpy as np

    t0 = time.time()
    bdir = args.buckets
    meta = json.loads((bdir / "meta.json").read_text())
    n_vocab = meta["vocabulary"]
    hashes = np.fromfile(bdir / "vocab_hashes.bin", dtype="<u8")
    bos_n = np.fromfile(bdir / "bos_native.bin", dtype="<u8").astype(np.float64)
    bos_c = np.fromfile(bdir / "bos_conv.bin", dtype="<u8").astype(np.float64)
    uni_n = np.fromfile(bdir / "uni_native.bin", dtype="<u8").astype(np.float64)
    uni_c = np.fromfile(bdir / "uni_conv.bin", dtype="<u8").astype(np.float64)

    w_nat, w_conv = [float(x) for x in args.weights.split(",")]
    uni = w_nat * uni_n + w_conv * uni_c
    bos_counts = w_nat * bos_n + w_conv * bos_c
    tokens = float(uni.sum())

    bos_id = int(np.searchsorted(hashes, np.uint64(fnv64(BOS))))
    eos_id = int(np.searchsorted(hashes, np.uint64(fnv64(EOS))))
    unk_id = int(np.searchsorted(hashes, np.uint64(fnv64(UNK))))
    latin_id = int(np.searchsorted(hashes, np.uint64(fnv64(LATIN))))

    # Optional external shipped bigram for side-table mode (--bi-mode shipped).
    shipped_bi = None
    if args.bi_mode == "shipped":
        import nbest_rerank as nr

        shipped_bi = nr.SparseBigram(args.shipped)
        if shipped_bi.n != n_vocab:
            raise ValueError(f"shipped vocab {shipped_bi.n} != {n_vocab}")

    ambig_mask = None
    if args.ambiguous_only:
        lex_amb = Lex(bdir / "seglex.tsv", ambiguity="toneless")
        amb_words = lex_amb.ambiguous | {EOS}
        amb_hashes = np.array(sorted(fnv64(w) for w in amb_words), dtype="<u8")
        ambig_mask = np.isin(hashes, amb_hashes)
        print(f"  ambiguous-only filter: {int(ambig_mask.sum()):,}/{n_vocab:,} target words", flush=True)

    # Pass 1: compute global KN unigram continuation counts + count-of-counts for MKN.
    print("Pass 1: global KN unigram continuation and count-of-counts...", flush=True)
    n1_uni = np.zeros(n_vocab, dtype=np.float64)
    tri_coc = [0, 0, 0, 0]
    bi_coc = [0, 0, 0, 0]
    for b in range(NUM_BUCKETS):
        w1, w2, w3, c = _load_bucket(bdir, b, w_nat, w_conv)
        if len(c) == 0:
            continue
        if args.discounts == "mkn":
            r = np.rint(c)
            for k in range(4):
                tri_coc[k] += int(np.count_nonzero(r == (k + 1)))
        # Group by (w2, w3) to get bigram continuation / raw counts.
        pair_k = w2.astype(np.uint64) * np.uint64(n_vocab) + w3.astype(np.uint64)
        order = np.argsort(pair_k, kind="mergesort")
        pair_k = pair_k[order]
        if args.bi_mode == "kn":
            w_contrib = np.minimum(c[order], 1.0)
        else:
            w_contrib = c[order]
        starts = np.flatnonzero(np.r_[True, pair_k[1:] != pair_k[:-1]])
        c2 = np.add.reduceat(w_contrib, starts)
        uniq_w3 = (pair_k[starts] % np.uint64(n_vocab)).astype(np.int64)
        n1_uni += np.bincount(uniq_w3, weights=np.minimum(c2, 1.0), minlength=n_vocab)
        if args.discounts == "mkn":
            r2 = np.rint(c2)
            for k in range(4):
                bi_coc[k] += int(np.count_nonzero(r2 == (k + 1)))

    # Add BOS bigrams into n1_uni too (for words seen at sentence start).
    n1_uni += np.minimum(bos_counts, 1.0)
    ml = (uni + 1.0) / (tokens + n_vocab - 1.0)
    ml[bos_id] = 0.0
    cont = n1_uni + 1.0
    cont[bos_id] = 0.0
    cont /= cont.sum()
    p_low = cont.copy()
    if args.symbols_ml:
        special = np.array([eos_id, unk_id, latin_id], dtype=np.int64)
        mask = np.zeros(n_vocab, dtype=bool)
        mask[special] = True
        p_low[~mask] *= (1.0 - ml[mask].sum()) / p_low[~mask].sum()
        p_low[mask] = ml[mask]

    if args.discounts == "abs":
        d3 = (DISCOUNT_ABS, DISCOUNT_ABS, DISCOUNT_ABS)
        d2 = (DISCOUNT_ABS, DISCOUNT_ABS, DISCOUNT_ABS)
    else:
        d3 = _mkn_discounts(tri_coc)
        d2 = _mkn_discounts(bi_coc)
    print(f"  discounts: d3={tuple(round(x, 4) for x in d3)}, d2={tuple(round(x, 4) for x in d2)}", flush=True)

    budgets = [int(x) for x in args.budgets.split(",")]
    max_budget = max(budgets)
    keep_all = (0 in budgets)

    # Pre-build bigram lookup for shipped mode (in-memory arrays for fast vectorized lookup).
    ship_offsets = None
    ship_targets = None
    ship_direct = None
    ship_bo = None
    ship_uni = None
    if shipped_bi is not None:
        ship_bo = np.array(shipped_bi.backoff, dtype=np.float64)
        ship_uni = np.array(shipped_bi.unigram, dtype=np.float64)
        ship_offsets = np.array(shipped_bi.offsets, dtype=np.int64)
        raw_pairs = np.frombuffer(
            shipped_bi._mm, dtype="<u4", count=shipped_bi.m, offset=shipped_bi._pairs_off
        )
        ship_targets = (raw_pairs >> np.uint32(shipped_bi.q_bits)).astype(np.uint32)
        q_vals = (raw_pairs & np.uint32(shipped_bi.q_mask)).astype(np.int64)
        lut = np.array(shipped_bi._direct_lut, dtype=np.float64)
        ship_direct = lut[q_vals]

    def lookup_shipped_bi(w2_arr, w3_arr):
        bo = ship_bo[w2_arr] * ship_uni[w3_arr]
        lo = ship_offsets[w2_arr]
        hi = ship_offsets[w2_arr + 1]
        out = bo.copy()
        # Vectorized binary search per row (fast for 4.7M entries: ~12 iterations).
        active = np.flatnonzero(lo < hi)
        if len(active) == 0:
            return out
        a_lo = lo[active]
        a_hi = hi[active]
        a_w3 = w3_arr[active]
        while len(active) > 0:
            mid = (a_lo + a_hi) >> 1
            have = ship_targets[mid]
            eq = have == a_w3
            if eq.any():
                out[active[eq]] += ship_direct[mid[eq]]
            lt = have < a_w3
            gt = (~eq) & (~lt)
            a_lo = np.where(lt, mid + 1, a_lo)
            a_hi = np.where(gt, mid, a_hi)
            cont_mask = (~eq) & (a_lo < a_hi)
            active = active[cont_mask]
            a_lo = a_lo[cont_mask]
            a_hi = a_hi[cont_mask]
            a_w3 = a_w3[cont_mask]
        return out

    # Pass 2: per bucket, compute exact bigram & trigram direct masses and gains.
    # For keep_all (full unpruned), write bucket outputs to temp files and concatenate.
    # For pruned budgets > 0, keep top candidates per bucket (or above min_gain).
    print("Pass 2: computing exact KN bigrams, trigrams, and pruning gains...", flush=True)
    out_dir = args.out
    out_dir.mkdir(parents=True, exist_ok=True)
    tmp_dir = out_dir / f".tmp-{args.tag}"
    tmp_dir.mkdir(parents=True, exist_ok=True)

    # First handle BOS bigram row (row bos_id) for standalone modes.
    bi_bo_all = np.ones(n_vocab, dtype=np.float64)
    bi_rows_w2 = []
    bi_rows_w3 = []
    bi_rows_d = []
    bi_rows_gain = []

    if args.bi_mode != "shipped":
        bos_w3 = np.flatnonzero(bos_counts > 0).astype(np.uint32)
        bos_c_nz = bos_counts[bos_w3]
        disc_b = np.where(bos_c_nz < 1.5, d2[0], np.where(bos_c_nz < 2.5, d2[1], d2[2]))
        bos_out = bos_c_nz.sum()
        bos_d = np.maximum(bos_c_nz - disc_b, 0.0) / bos_out
        if args.drop_unk_pairs:
            bos_d = np.where(bos_w3 == unk_id, 0.0, bos_d)
        keep_b = bos_d > 0
        bos_w3_k = bos_w3[keep_b]
        bos_d_k = bos_d[keep_b]
        bos_bo = 1.0 - float(bos_d_k.sum())
        bi_bo_all[bos_id] = bos_bo
        bi_rows_w2.append(np.full(len(bos_w3_k), bos_id, dtype=np.uint32))
        bi_rows_w3.append(bos_w3_k)
        bi_rows_d.append(bos_d_k.astype(np.float32))
        base_b = bos_bo * p_low[bos_w3_k]
        bi_rows_gain.append((bos_c_nz[keep_b] * np.log((bos_d_k + base_b) / base_b)).astype(np.float32))

    # Store pruned candidate pools across buckets (only trigrams with direct3 > 0 and gain >= min_gain).
    # For exact top-K up to max_budget, keeping top max_budget per bucket (Wait: across 32 buckets,
    # keeping gain >= threshold or top-K per bucket? Keeping top min(len, max_budget) would be too large
    # if max_budget=10M; instead we keep ALL trigrams with c >= min_count or top per-bucket proportional,
    # OR even cleaner: keep a global top-K heap / merge every 4 buckets!).
    pruned_k = np.empty(0, dtype=np.uint64)
    pruned_d = np.empty(0, dtype=np.float32)
    pruned_g = np.empty(0, dtype=np.float32)

    full_ctx_keys_list = []
    full_ctx_bo_list = []
    full_ctx_counts_list = []
    full_tri_files = []
    total_full_tri = 0
    total_full_ctx = 0

    for b in range(NUM_BUCKETS):
        w1, w2, w3, c = _load_bucket(bdir, b, w_nat, w_conv)
        if len(c) == 0:
            continue

        # 1. Bigram probability P_bi(w3 | w2) for every trigram in this bucket.
        if args.bi_mode == "shipped":
            p_bi = lookup_shipped_bi(w2, w3)
        else:
            pair_k = w2.astype(np.uint64) * np.uint64(n_vocab) + w3.astype(np.uint64)
            p_ord = np.argsort(pair_k, kind="mergesort")
            pk_sorted = pair_k[p_ord]
            w_contrib = np.minimum(c[p_ord], 1.0) if args.bi_mode == "kn" else c[p_ord]
            starts = np.flatnonzero(np.r_[True, pk_sorted[1:] != pk_sorted[:-1]])
            c2 = np.add.reduceat(w_contrib, starts)
            uniq_pk = pk_sorted[starts]
            u_w2 = (uniq_pk // np.uint64(n_vocab)).astype(np.uint32)
            u_w3 = (uniq_pk % np.uint64(n_vocab)).astype(np.uint32)
            # Map each original trigram back to its unique (w2, w3) index.
            inv = np.empty(len(c), dtype=np.int64)
            seg_ids = np.repeat(np.arange(len(starts), dtype=np.int64), np.diff(np.r_[starts, len(c)]))
            inv[p_ord] = seg_ids
            del p_ord, pk_sorted, seg_ids

            disc2 = np.where(c2 < 1.5, d2[0], np.where(c2 < 2.5, d2[1], d2[2]))
            out2 = np.bincount(u_w2, weights=c2, minlength=n_vocab)
            d2_mass = np.maximum(c2 - disc2, 0.0) / out2[u_w2]
            if args.drop_unk_pairs:
                d2_mass = np.where(u_w3 == unk_id, 0.0, d2_mass)
            mass2_by_w2 = np.bincount(u_w2, weights=d2_mass, minlength=n_vocab)
            # Only touch w2 values actually in this bucket.
            seen_w2 = np.unique(u_w2)
            bi_bo_all[seen_w2] = 1.0 - mass2_by_w2[seen_w2]
            p_bi_uniq = d2_mass + bi_bo_all[u_w2] * p_low[u_w3]
            p_bi = p_bi_uniq[inv]

            keep2 = d2_mass > 0
            u_w2_k, u_w3_k, d2_k, c2_k = u_w2[keep2], u_w3[keep2], d2_mass[keep2], c2[keep2]
            bi_rows_w2.append(u_w2_k)
            bi_rows_w3.append(u_w3_k)
            bi_rows_d.append(d2_k.astype(np.float32))
            base2 = bi_bo_all[u_w2_k] * p_low[u_w3_k]
            bi_rows_gain.append((c2_k * np.log((d2_k + base2) / base2)).astype(np.float32))
            del uniq_pk, u_w2, u_w3, c2, d2_mass, inv, p_bi_uniq

        # 2. Exact trigram direct mass and context backoff bo3(w1, w2).
        # Trigrams in bucket b are already sorted by (w1, w2, w3)!
        ctx_k = (w1.astype(np.uint64) << np.uint64(ID_BITS)) | w2.astype(np.uint64)
        c_starts = np.flatnonzero(np.r_[True, ctx_k[1:] != ctx_k[:-1]])
        out3_per_ctx = np.add.reduceat(c, c_starts)
        ctx_lens = np.diff(np.r_[c_starts, len(c)])
        ctx_idx = np.repeat(np.arange(len(c_starts), dtype=np.int64), ctx_lens)

        disc3 = np.where(c < 1.5, d3[0], np.where(c < 2.5, d3[1], d3[2]))
        d3_mass = np.maximum(c - disc3, 0.0) / out3_per_ctx[ctx_idx]
        if args.drop_unk_pairs:
            d3_mass = np.where(w3 == unk_id, 0.0, d3_mass)
        keep3 = d3_mass > 0
        if args.min_tri_count > 0:
            keep3 &= c >= args.min_tri_count
        if ambig_mask is not None:
            keep3 &= ambig_mask[w3]

        if not keep3.any():
            continue

        k_w1 = w1[keep3]
        k_w2 = w2[keep3]
        k_w3 = w3[keep3]
        k_c = c[keep3]
        k_d3 = d3_mass[keep3]
        k_pbi = p_bi[keep3]
        k_ctx = ctx_k[keep3]
        k_cidx = ctx_idx[keep3]

        # Full-model backoff per context (sum of kept direct masses in full model).
        mass3_full = np.bincount(k_cidx, weights=k_d3, minlength=len(c_starts))
        bo3_full = 1.0 - mass3_full
        base3 = bo3_full[k_cidx] * k_pbi
        gain3 = k_c * np.log((k_d3 + base3) / base3)

        if keep_all:
            # Quantize or keep float32 for this bucket and spill packed entries to disk.
            # Notice contexts in bucket b are sorted by ctx_k, wait: across buckets
            # ctx_k = (w1 << 18) | w2 is NOT partitioned by w1, so we write (ctx_k, w3, d3)
            # or sort contexts globally? Wait: if we write full unpruned, we need global
            # ctx_k order for binary search! Let's write bucket_tri_{b} and merge-sort
            # contexts across 32 buckets (32-way merge is trivial and O(1) RAM!).
            b_starts = np.flatnonzero(np.r_[True, k_ctx[1:] != k_ctx[:-1]])
            b_ctx_keys = k_ctx[b_starts]
            b_ctx_lens = np.diff(np.r_[b_starts, len(k_ctx)]).astype(np.uint32)
            if args.float32:
                b_bo = (1.0 - np.add.reduceat(k_d3, b_starts)).astype(np.float32)
                entries = np.empty(len(k_w3), dtype=[("w", "<u4"), ("d", "<f4")])
                entries["w"] = k_w3
                entries["d"] = k_d3.astype(np.float32)
            else:
                q_d = _quantize_q14(k_d3)
                d_quant = np.exp(-q_d.astype(np.float64) / 512.0)
                b_mass_q = np.add.reduceat(d_quant, b_starts)
                # Ensure quantized mass < 1 (clamp single-entry overshoot if any).
                overshoot = b_mass_q >= 1.0 - 1e-6
                if overshoot.any():
                    # Bump q by 1 on entries of overshooting contexts.
                    ov_entry = np.repeat(overshoot, b_ctx_lens)
                    q_d = np.where(ov_entry, np.minimum(q_d + 1, (1 << 14) - 1), q_d)
                    d_quant = np.exp(-q_d.astype(np.float64) / 512.0)
                    b_mass_q = np.add.reduceat(d_quant, b_starts)
                b_bo = _quantize_q16(np.maximum(1.0 - b_mass_q, 1e-12))
                entries = ((k_w3 << np.uint32(14)) | q_d).astype("<u4")
            tpath = tmp_dir / f"tri_{b:02d}.bin"
            entries.tofile(tpath)
            full_tri_files.append(tpath)
            full_ctx_keys_list.append(b_ctx_keys)
            full_ctx_bo_list.append(b_bo)
            full_ctx_counts_list.append(b_ctx_lens)
            total_full_tri += len(k_w3)
            total_full_ctx += len(b_ctx_keys)

        if max_budget > 0:
            # Keep top max_budget globally by merging every bucket and truncating to max_budget.
            tri_key_b = (k_ctx << np.uint64(ID_BITS)) | k_w3.astype(np.uint64)
            # Filter inside bucket first if len > max_budget.
            if len(gain3) > max_budget:
                idx = np.argpartition(gain3, -max_budget)[-max_budget:]
                tri_key_b = tri_key_b[idx]
                k_d3_f = k_d3[idx].astype(np.float32)
                g_f = gain3[idx].astype(np.float32)
            else:
                k_d3_f = k_d3.astype(np.float32)
                g_f = gain3.astype(np.float32)
            pruned_k = np.concatenate([pruned_k, tri_key_b])
            pruned_d = np.concatenate([pruned_d, k_d3_f])
            pruned_g = np.concatenate([pruned_g, g_f])
            if len(pruned_g) > max_budget * 2:
                idx = np.argpartition(pruned_g, -max_budget)[-max_budget:]
                pruned_k = pruned_k[idx]
                pruned_d = pruned_d[idx]
                pruned_g = pruned_g[idx]

        if (b + 1) % 8 == 0 or b == NUM_BUCKETS - 1:
            print(f"  processed bucket {b + 1}/{NUM_BUCKETS} ({time.time() - t0:.1f}s)", flush=True)

    # Assemble bigram table (if standalone).
    bi_offsets = None
    bi_entries_bytes = b""
    bi_bo_final = bi_bo_all.copy()
    m_bi = 0
    if args.bi_mode != "shipped":
        all_bw2 = np.concatenate(bi_rows_w2)
        all_bw3 = np.concatenate(bi_rows_w3)
        all_bd = np.concatenate(bi_rows_d)
        all_bg = np.concatenate(bi_rows_gain)
        del bi_rows_w2, bi_rows_w3, bi_rows_d, bi_rows_gain
        if args.bi_budget > 0 and len(all_bg) > args.bi_budget:
            idx = np.argpartition(all_bg, -args.bi_budget)[-args.bi_budget:]
            all_bw2 = all_bw2[idx]
            all_bw3 = all_bw3[idx]
            all_bd = all_bd[idx]
        del all_bg
        ord_b = np.lexsort((all_bw3, all_bw2))
        all_bw2, all_bw3, all_bd = all_bw2[ord_b], all_bw3[ord_b], all_bd[ord_b]
        del ord_b
        m_bi = len(all_bw2)
        bi_counts = np.bincount(all_bw2, minlength=n_vocab)
        bi_offsets = np.zeros(n_vocab + 1, dtype="<u4")
        np.cumsum(bi_counts, out=bi_offsets[1:])
        if args.float32:
            mass_b = np.bincount(all_bw2, weights=all_bd.astype(np.float64), minlength=n_vocab)
            bi_bo_final = 1.0 - mass_b
            bi_rec = np.empty(m_bi, dtype=[("w", "<u4"), ("d", "<f4")])
            bi_rec["w"] = all_bw3
            bi_rec["d"] = all_bd
            bi_entries_bytes = bi_rec.tobytes()
        else:
            q_b = _quantize_q14(all_bd.astype(np.float64))
            d_bq = np.exp(-q_b.astype(np.float64) / 512.0)
            mass_b = np.bincount(all_bw2, weights=d_bq, minlength=n_vocab)
            over = mass_b >= 1.0 - 1e-6
            if over.any():
                q_b = np.where(over[all_bw2], np.minimum(q_b + 1, (1 << 14) - 1), q_b)
                d_bq = np.exp(-q_b.astype(np.float64) / 512.0)
                mass_b = np.bincount(all_bw2, weights=d_bq, minlength=n_vocab)
            bi_bo_final = 1.0 - mass_b
            bi_entries_bytes = ((all_bw3 << np.uint32(14)) | q_b).astype("<u4").tobytes()
        del all_bw2, all_bw3, all_bd
        print(f"  assembled bigram table: {m_bi:,} pairs", flush=True)

    words_rec = np.empty(n_vocab, dtype=[("h", "<u8"), ("p", "<f4"), ("b", "<f4")])
    words_rec["h"] = hashes
    words_rec["p"] = p_low.astype(np.float32)
    words_rec["b"] = bi_bo_final.astype(np.float32)
    words_bytes = words_rec.tobytes()
    bi_prefix_bytes = (bi_offsets.tobytes() + bi_entries_bytes) if m_bi > 0 else b""
    flags = 1 if args.float32 else 0
    fmt_ver = 2 if args.format == "v2" else 1
    if fmt_ver == 2 and args.float32:
        raise ValueError("MSTL v2 does not support --float32")
    ver_flags = (flags << 16) | fmt_ver
    entry_bytes = 8 if args.float32 else 4

    # Export full unpruned model (budget == 0) via 32-way merge of bucket files.
    if keep_all:
        print(f"Writing full unpruned MSTL ({total_full_ctx:,} contexts, {total_full_tri:,} trigrams)...", flush=True)
        # Concatenate context metadata and sort globally by ctx_key, keeping (bucket_id, local_byte_offset, byte_len).
        all_ck = np.concatenate(full_ctx_keys_list)
        all_cbo = np.concatenate(full_ctx_bo_list)
        all_clen = np.concatenate(full_ctx_counts_list)
        bucket_ids = np.concatenate([
            np.full(len(x), i, dtype=np.uint8) for i, x in enumerate(full_ctx_keys_list)
        ])
        local_offs = np.concatenate([
            np.r_[0, np.cumsum(x[:-1], dtype=np.uint64)] if len(x) > 0 else np.empty(0, dtype=np.uint64)
            for x in full_ctx_counts_list
        ])
        del full_ctx_keys_list, full_ctx_bo_list, full_ctx_counts_list

        g_ord = np.argsort(all_ck, kind="mergesort")
        all_ck = all_ck[g_ord]
        all_cbo = all_cbo[g_ord]
        all_clen = all_clen[g_ord]
        bucket_ids = bucket_ids[g_ord]
        local_offs = local_offs[g_ord]
        del g_ord

        ctx_offsets = np.zeros(len(all_ck) + 1, dtype="<u4")
        np.cumsum(all_clen, out=ctx_offsets[1:])

        out_path = out_dir / f"{args.tag}-full.bin"
        header = struct.pack(
            "<4sIIIIQQd", b"MSTL", ver_flags, n_vocab, m_bi, len(all_ck), total_full_tri,
            int(round(tokens)), float(d3[0]),
        )
        # Stream trigram entries in chunks via mmap of the 32 temp files.
        import mmap as mmap_mod

        fhs = [p.open("rb") for p in full_tri_files]
        mms = [mmap_mod.mmap(f.fileno(), 0, access=mmap_mod.ACCESS_READ) for f in fhs]
        try:
            with out_path.open("wb") as out_fh:
                out_fh.write(header)
                out_fh.write(words_bytes)
                out_fh.write(bi_prefix_bytes)
                out_fh.write(all_ck.astype("<u8").tobytes())
                out_fh.write(all_cbo.tobytes())
                out_fh.write(ctx_offsets.tobytes())
                # Write entries in ctx_key sorted order (buffered in 16 MB chunks).
                chunk = bytearray()
                eb = entry_bytes
                for bi, lo, ln in zip(bucket_ids.tolist(), local_offs.tolist(), all_clen.tolist()):
                    s = lo * eb
                    chunk.extend(mms[bi][s : s + ln * eb])
                    if len(chunk) >= 16 * 1024 * 1024:
                        out_fh.write(chunk)
                        chunk.clear()
                if chunk:
                    out_fh.write(chunk)
        finally:
            for m in mms:
                m.close()
            for f in fhs:
                f.close()
            for p in full_tri_files:
                p.unlink(missing_ok=True)
        size = out_path.stat().st_size
        info = {
            "path": str(out_path),
            "bytes": size,
            "mb": round(size / 1e6, 2),
            "bi_mode": args.bi_mode,
            "m_bi": m_bi,
            "n_ctx": int(len(all_ck)),
            "m_tri": int(total_full_tri),
            "discounts": args.discounts,
            "d3": [round(x, 6) for x in d3],
            "d2": [round(x, 6) for x in d2],
            "float32": args.float32,
        }
        out_path.with_suffix(".json").write_text(json.dumps(info, indent=2) + "\n")
        print(json.dumps(info), flush=True)
        del all_ck, all_cbo, all_clen, bucket_ids, local_offs, ctx_offsets

    # Export gain-pruned budgets > 0.
    pos_budgets = sorted(b for b in budgets if b > 0)
    if pos_budgets:
        if len(pruned_g) > pos_budgets[-1]:
            idx = np.argpartition(pruned_g, -pos_budgets[-1])[-pos_budgets[-1]:]
            pruned_k, pruned_d, pruned_g = pruned_k[idx], pruned_d[idx], pruned_g[idx]
        rank_ord = np.argsort(-pruned_g, kind="mergesort")
        pruned_k, pruned_d = pruned_k[rank_ord], pruned_d[rank_ord]
        del pruned_g, rank_ord

        for budget in pos_budgets:
            tk = pruned_k[:budget]
            td = pruned_d[:budget]
            s_ord = np.argsort(tk, kind="mergesort")
            tk = tk[s_ord]
            td = td[s_ord].astype(np.float64)
            ctx_k = tk >> np.uint64(ID_BITS)
            w3 = (tk & np.uint64(ID_MASK)).astype(np.uint32)
            starts = np.flatnonzero(np.r_[True, ctx_k[1:] != ctx_k[:-1]])
            uniq_ck = ctx_k[starts]
            c_lens = np.diff(np.r_[starts, len(ctx_k)]).astype(np.uint32)
            ctx_offsets = np.zeros(len(uniq_ck) + 1, dtype="<u4")
            np.cumsum(c_lens, out=ctx_offsets[1:])

            if args.float32:
                bo_arr = (1.0 - np.add.reduceat(td, starts)).astype(np.float32)
                entries = np.empty(len(w3), dtype=[("w", "<u4"), ("d", "<f4")])
                entries["w"] = w3
                entries["d"] = td.astype(np.float32)
                entries_bytes = entries.tobytes()
            else:
                q_d = _quantize_q14(td)
                d_q = np.exp(-q_d.astype(np.float64) / 512.0)
                mass_q = np.add.reduceat(d_q, starts)
                over = mass_q >= 1.0 - 1e-6
                if over.any():
                    ov_e = np.repeat(over, c_lens)
                    q_d = np.where(ov_e, np.minimum(q_d + 1, (1 << 14) - 1), q_d)
                    d_q = np.exp(-q_d.astype(np.float64) / 512.0)
                    mass_q = np.add.reduceat(d_q, starts)
                bo_arr = _quantize_q16(np.maximum(1.0 - mass_q, 1e-12))
                entries_bytes = ((w3 << np.uint32(14)) | q_d).astype("<u4").tobytes()

            out_path = out_dir / f"{args.tag}-{budget}.bin"
            header = struct.pack(
                "<4sIIIIQQd", b"MSTL", ver_flags, n_vocab, m_bi, len(uniq_ck), len(w3),
                int(round(tokens)), float(d3[0]),
            )
            with out_path.open("wb") as out_fh:
                out_fh.write(header)
                out_fh.write(words_bytes)
                out_fh.write(bi_prefix_bytes)
                if fmt_ver == 2:
                    c_w1 = (uniq_ck >> np.uint64(ID_BITS)).astype(np.uint32)
                    c_w2 = (uniq_ck & np.uint64(ID_MASK)).astype(np.uint32)
                    w1_counts = np.bincount(c_w1, minlength=n_vocab)
                    w1_offsets = np.zeros(n_vocab + 1, dtype="<u4")
                    np.cumsum(w1_counts, out=w1_offsets[1:])
                    q_bo14 = np.minimum(bo_arr.astype(np.uint32), np.uint32((1 << 14) - 1))
                    ctx_w2_bo = ((c_w2 << np.uint32(14)) | q_bo14).astype("<u4")
                    out_fh.write(w1_offsets.tobytes())
                    out_fh.write(ctx_w2_bo.tobytes())
                else:
                    out_fh.write(uniq_ck.astype("<u8").tobytes())
                    out_fh.write(bo_arr.tobytes())
                out_fh.write(ctx_offsets.tobytes())
                out_fh.write(entries_bytes)
            size = out_path.stat().st_size
            info = {
                "path": str(out_path),
                "bytes": size,
                "mb": round(size / 1e6, 2),
                "bi_mode": args.bi_mode,
                "m_bi": m_bi,
                "n_ctx": int(len(uniq_ck)),
                "m_tri": int(len(w3)),
                "pair_budget": budget,
                "discounts": args.discounts,
                "float32": args.float32,
            }
            out_path.with_suffix(".json").write_text(json.dumps(info, indent=2) + "\n")
            print(json.dumps(info), flush=True)

    try:
        tmp_dir.rmdir()
    except OSError:
        pass
    print(f"done in {time.time() - t0:.1f}s", flush=True)
    return 0


def cmd_pack(args: argparse.Namespace) -> int:
    """Embed an MSNM v1 neural reranker inside an MSTL v2 word model (flags |= 2)."""
    mstl = bytearray(args.mstl.read_bytes())
    neural = args.neural.read_bytes()
    if len(mstl) < 44 or mstl[:4] != b"MSTL":
        raise ValueError(f"{args.mstl} is not an MSTL file")
    ver_flags = struct.unpack_from("<I", mstl, 4)[0]
    ver = ver_flags & 0xFFFF
    flags = ver_flags >> 16
    if ver != 2 or (flags & 1) != 0:
        raise ValueError(f"pack requires MSTL v2 quantized input (got v{ver} flags={flags})")
    if (flags & 2) != 0:
        raise ValueError(f"{args.mstl} already has an embedded MSNM payload")
    if len(mstl) % 4 != 0:
        raise ValueError(f"MSTL v2 length {len(mstl)} is not 4-byte aligned")
    if len(neural) < 36 or neural[:4] != b"MSNM":
        raise ValueError(f"{args.neural} is not an MSNM file")
    struct.pack_into("<I", mstl, 4, ver | ((flags | 2) << 16))
    args.out.parent.mkdir(parents=True, exist_ok=True)
    with args.out.open("wb") as fh:
        fh.write(mstl)
        fh.write(neural)
    total = args.out.stat().st_size
    print(f"Packed MSTL v2 ({len(mstl):,} B) + MSNM v1 ({len(neural):,} B) -> {args.out} ({total:,} B, {total/1e6:.2f} MB)", flush=True)
    return 0


def main() -> int:
    p = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    sub = p.add_subparsers(dest="cmd", required=True)

    c = sub.add_parser("count", help="stream HPLT shards into 32 merged trigram count buckets")
    c.add_argument("--shards", type=Path, default=Path.home() / ".cache/misstype/hplt/shards")
    c.add_argument("--shard-file", dest="shard_files", type=Path, action="append", default=[],
                   help="explicit parquet shard paths (overrides third_party/HPLT/sources.json file list)")
    c.add_argument("--taiwan-filter", action="store_true",
                   help="filter to clean Taiwan Tier-1 (conv=0) and clean neutral Traditional Tier-2 (conv=1)")
    c.add_argument("--tier0-only", action="store_true",
                   help="with --taiwan-filter, keep only native Taiwan Tier-0 documents (conv=0)")
    c.add_argument("--allow-lexicon-diff", action="store_true",
                   help="allow lexicon.tsv differing from sources.json segmentation_lexicon sha256")
    c.add_argument("--lexicon", type=Path, default=Path.home() / ".cache/misstype/hplt/seglex/lexicon.tsv")
    c.add_argument("--extra-lexicon", type=Path, action="append", default=[])
    c.add_argument("--exclude", type=Path, action="append", default=[])
    c.add_argument("--documents", type=int, default=0, help="documents per shard (0 = all)")
    c.add_argument("--jobs", type=int, default=6)
    c.add_argument("--out-dir", type=Path, required=True)

    e = sub.add_parser("export", help="export full or gain-pruned MSTL v1 trigram models")
    e.add_argument("--buckets", type=Path, required=True)
    e.add_argument("--weights", default="1,0.6", help="native,converted weights")
    e.add_argument("--discounts", choices=("abs", "mkn"), default="abs")
    e.add_argument("--bi-mode", choices=("kn", "raw", "shipped"), default="kn",
                   help="kn: continuation bigram; raw: standard bigram; shipped: external word_model.bin side-table")
    e.add_argument("--shipped", type=Path, default=Path("Resources/word_model.bin"))
    e.add_argument("--bi-budget", type=int, default=0, help="0 = unpruned bigrams, >0 = gain-pruned bigram count")
    e.add_argument("--budgets", default="0", help="comma list of trigram budgets (0 = full unpruned)")
    e.add_argument("--min-tri-count", type=float, default=0.0, help="drop trigrams with weighted count < this")
    e.add_argument("--ambiguous-only", action="store_true",
                   help="keep only trigrams whose target w3 has a toneless homophone (or is </s>)")
    e.add_argument("--symbols-ml", action="store_true", default=True)
    e.add_argument("--no-symbols-ml", dest="symbols_ml", action="store_false")
    e.add_argument("--drop-unk-pairs", action="store_true", default=True)
    e.add_argument("--no-drop-unk-pairs", dest="drop_unk_pairs", action="store_false")
    e.add_argument("--float32", action="store_true", help="store float32 probabilities instead of 14-bit quantized")
    e.add_argument("--format", choices=("v1", "v2"), default="v1", help="MSTL binary format version")
    e.add_argument("--out", type=Path, required=True)
    e.add_argument("--tag", default="tri")

    pk = sub.add_parser("pack", help="embed an MSNM v1 neural model inside an MSTL v2 file")
    pk.add_argument("--mstl", type=Path, required=True)
    pk.add_argument("--neural", type=Path, required=True)
    pk.add_argument("--out", type=Path, required=True)

    args = p.parse_args()
    return {"count": cmd_count, "export": cmd_export, "pack": cmd_pack}[args.cmd](args)


if __name__ == "__main__":
    raise SystemExit(main())
