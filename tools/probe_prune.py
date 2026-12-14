"""Post-hoc pruning probes for the embedded quantized MSTL v2 file (NumPy).

No original counts needed. Keeps the highest approximate expected log gains,
backs off dropped probability mass, and optionally replaces the neural trailer.
Output is for experiments only.
"""
import argparse
import struct
from pathlib import Path

import numpy as np

from compact_offsets import FLAG, transcode
from mix_word_lm import Q_BITS, Q_MASK, load_base_mstl, quantize_q14


def offsets(ids, size):
    return np.r_[0, np.bincount(ids, minlength=size).cumsum()].astype("<u4")


def select(gains, k):
    if not 0 < k <= len(gains):
        raise ValueError("budget must be positive and no larger than the source table")
    return np.sort(np.argpartition(gains, -k)[-k:])


def prune(src, out, bi, tri, neural=None):
    with src.open("rb") as f:
        header = f.read(8)
    if struct.unpack_from("<I", header, 4)[0] & FLAG:
        # Pruning changes row boundaries. Rebuild flat, then compact separately.
        import tempfile
        with tempfile.TemporaryDirectory() as tmp:
            flat = Path(tmp) / "flat.bin"
            flat.write_bytes(transcode(src.read_bytes(), expand=True))
            return prune(flat, out, bi, tri, neural)
    base = load_base_mstl(src)
    vf, n, nc, nt, tokens, disc = base["header_fields"]
    h, w, d = (base[k] for k in ("h_H", "w_H", "d_H"))
    tail = base["tri_tail"]
    count = n + 1 + nc + nc + 1 + nt
    trailer = tail[count * 4:]
    if neural:
        if not trailer.startswith(b"MSNM"):
            raise ValueError("expected an embedded neural model")
        trailer = neural.read_bytes()
        if not trailer.startswith(b"MSNM"):
            raise ValueError("expected a replacement MSNM")
    if bi == len(h) and tri == nt:
        with out.open("xb") as f:
            f.write(src.read_bytes()[:src.stat().st_size - len(tail) + count * 4])
            f.write(trailer)
        return
    u, bo = base["u_H"], base["bo_H"]
    prior = u.copy()
    prior[base["bos_id"]] = .05
    back = bo[h] * u[w]
    gain = prior[h] * (d + back) * np.log1p(d / back)
    gain[(h == base["latin_id"]) | (w == base["latin_id"])] = np.inf
    b = select(gain, bi)
    del gain, back
    words = np.empty(n, dtype=[("hash", "<u8"), ("u", "<f4"), ("bo", "<f4")])
    words["hash"], words["u"] = base["hashes"], u
    words["bo"] = 1 - np.bincount(h[b], weights=d[b], minlength=n)
    pairs = (w[b] << Q_BITS) | quantize_q14(d[b])

    first, ctx, starts, entries = np.split(np.frombuffer(tail, "<u4", count),
                                         [n + 1, n + 1 + nc, n + 2 + 2 * nc])
    a = np.repeat(np.arange(n, dtype=np.uint32), np.diff(first))
    mid = ctx >> Q_BITS
    row = np.repeat(np.arange(nc, dtype=np.uint32), np.diff(starts))
    direct = np.exp(-(entries & Q_MASK).astype(float) / 512)
    keys = h.astype(np.int64) * n + w

    def bigram(x, y):
        want = x.astype(np.int64) * n + y
        pos = np.minimum(np.searchsorted(keys, want), len(keys) - 1)
        return bo[x] * u[y] + np.where(keys[pos] == want, d[pos], 0)

    joint = prior[a] * bigram(a, mid)
    joint[(a == base["bos_id"]) & (mid == base["bos_id"])] = .05
    lower = np.exp(-(ctx & Q_MASK).astype(float) / 512)[row] * bigram(mid[row], entries >> Q_BITS)
    t = select(joint[row] * (direct + lower) * np.log1p(direct / lower), tri)
    kept, ids = np.unique(row[t], return_inverse=True)
    back3 = 1 - np.bincount(ids, weights=direct[t])
    contexts = (mid[kept] << Q_BITS) | quantize_q14(back3)
    header = struct.pack("<4sIIIIQQd", b"MSTL", vf, n, bi, len(kept), tri, tokens, disc)
    with out.open("xb") as f:
        f.write(header)
        for block in (words, offsets(h[b], n), pairs, offsets(a[kept], n), contexts,
                      offsets(ids, len(kept)), entries[t]):
            f.write(block.tobytes())
        f.write(trailer)
    print(out, out.stat().st_size, "bytes including", len(trailer), "neural bytes")


if __name__ == "__main__":
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument("out", type=Path)
    p.add_argument("bigrams", type=int)
    p.add_argument("trigrams", type=int)
    p.add_argument("--neural", type=Path, help="replace the existing MSNM trailer")
    args = p.parse_args()
    prune(Path("Resources/word_model.bin"), args.out, args.bigrams, args.trigrams, args.neural)
