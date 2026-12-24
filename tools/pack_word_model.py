"""Pack an MSTL v2 word model (4-byte entries, optional embedded MSNM) into the
shipped 3-byte layout (flag 0x10, `compact_3b`), optionally replacing the MSNM
and appending an MSED v1 reranker (flag 0x08).

Bigram / trigram entries become `(word_id << 6) | q6`, where q6 indexes the
64-level tables `q6_bi_neg_ln` / `q6_tri_neg_ln` in `core-zig/src/trigram_lm.zig`
(kept in step with Q6_BI_GRID / Q6_TRI_GRID below; nearest level in -ln p).

Backoff weights. The source model is interpolated (`bo = 1 - sum(direct)` per
row). By default the packer keeps the source backoff weights (Part 17): the
quantized row mass then deviates from 1 by the 6-bit rounding noise only, well
inside the loader's 0.25 tolerance. `--renormalize-bo` restores the Part 16
behaviour (bo recomputed as 1 - sum(quantized)), which moved 3,193 bigram and
20,928 trigram backoff weights by more than 1 nat and flipped toneless
near-ties (docs/lab-notebook.md, Part 17).

Reproduce Resources/word_model.bin:
  python3 tools/pack_word_model.py --src SOURCE_4BYTE.bin \
      --msed-from Resources/word_model.bin --out /tmp/word_model.bin
where SOURCE_4BYTE.bin is Resources/word_model.bin at d996b7d (git LFS object
c7b67ed4ccd36f369f9cc0d8af764dfdfd9a98d294c6fff398e1d202a1d355c7).
Requires numpy.
"""
import argparse
import struct
import sys
from pathlib import Path

import numpy as np

sys.path.insert(0, str(Path(__file__).resolve().parent))
from compact_offsets import transcode  # noqa: E402

Q_BITS = 14
Q_MASK = (1 << Q_BITS) - 1
Q_STEP = 1.0 / 512.0
Q6_BI_GRID = np.concatenate([
    np.array([0.20, 0.70, 1.20, 1.70, 2.10, 2.40]),
    np.linspace(2.65, 11.20, 50),
    np.array([11.50, 11.85, 12.25, 12.70, 13.20, 13.90, 14.80, 16.20]),
])
Q6_TRI_GRID = np.concatenate([
    np.array([0.05, 0.25, 0.50]),
    np.linspace(0.70, 10.10, 56),
    np.array([10.40, 10.80, 11.30, 11.90, 12.60]),
])
HEADER = "<4sIIIIQQd"


def pack_u24(entries_u32, offsets, grid, renormalize):
    """Quantize entries to the 64-level grid. Returns (bytes, bo or None)."""
    w = (entries_u32 >> np.uint32(Q_BITS)).astype(np.uint32)
    nlp = (entries_u32 & np.uint32(Q_MASK)).astype(np.float64) * Q_STEP
    q6 = np.searchsorted(0.5 * (grid[:-1] + grid[1:]), nlp).astype(np.uint32)
    bo = None
    if renormalize:
        exp_grid = np.exp(-grid)
        rows = np.repeat(np.arange(len(offsets) - 1, dtype=np.uint32), np.diff(offsets))
        dsum = np.bincount(rows, weights=exp_grid[q6], minlength=len(offsets) - 1)
        for r in np.nonzero(dsum >= 0.9995)[0]:
            lo, hi = int(offsets[r]), int(offsets[r + 1])
            cur = q6[lo:hi].copy()
            while True:
                s = float(exp_grid[cur].sum())
                if s < 0.9995:
                    q6[lo:hi] = cur
                    dsum[r] = s
                    break
                cur = np.minimum(cur + 1, 63)
        bo = np.clip(1.0 - dsum, 1e-5, 1.0)
    packed = (w << np.uint32(6)) | q6
    out = np.empty((len(packed), 3), dtype=np.uint8)
    out[:, 0] = packed & 0xFF
    out[:, 1] = (packed >> 8) & 0xFF
    out[:, 2] = (packed >> 16) & 0xFF
    return out.tobytes(), bo


def embedded_msed(path):
    """The MSED v1 payload at the end of an existing word model."""
    b = Path(path).read_bytes()
    at = b.rfind(b"MSED\x01\x00\x00\x00")
    if at < 0:
        sys.exit(f"{path}: no embedded MSED")
    return b[at:]


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--src", required=True, help="MSTL v2 with 4-byte entries (optional MSNM)")
    ap.add_argument("--out", required=True)
    ap.add_argument("--msnm", help="replace the source MSNM with this file")
    ap.add_argument("--msed", help="append this MSED v1 file")
    ap.add_argument("--msed-from", help="append the MSED embedded in this word model")
    ap.add_argument("--renormalize-bo", action="store_true", help="Part 16 backoff renormalization")
    ap.add_argument("--no-3b", action="store_true", help="keep 4-byte entries")
    a = ap.parse_args()

    b = Path(a.src).read_bytes()
    magic, ver_flags, n, m_bi, n_ctx, m_tri, tokens, discount = struct.unpack_from(HEADER, b, 0)
    ver, flags = ver_flags & 0xFFFF, ver_flags >> 16
    if magic != b"MSTL" or ver != 2 or flags & 1 or flags & 16:
        sys.exit("source must be MSTL v2 with 4-byte quantized entries")
    if flags & 4:
        b = transcode(b, expand=True)
    pos = struct.calcsize(HEADER)
    words = np.frombuffer(b, dtype=[("h", "<u8"), ("p", "<f4"), ("b", "<f4")], count=n, offset=pos).copy()
    pos += n * 16
    bi_off = np.frombuffer(b, "<u4", n + 1, pos).copy()
    pos += (n + 1) * 4 if m_bi > 0 else 0
    bi_ent = np.frombuffer(b, "<u4", m_bi, pos).copy()
    pos += m_bi * 4
    w1_off = np.frombuffer(b, "<u4", n + 1, pos).copy()
    pos += (n + 1) * 4
    ctx_w2_bo = np.frombuffer(b, "<u4", n_ctx, pos).copy()
    pos += n_ctx * 4
    ctx_off = np.frombuffer(b, "<u4", n_ctx + 1, pos).copy()
    pos += (n_ctx + 1) * 4
    tri_ent = np.frombuffer(b, "<u4", m_tri, pos).copy()
    pos += m_tri * 4
    neural = Path(a.msnm).read_bytes() if a.msnm else (b[pos:] if flags & 2 else b"")
    electra = Path(a.msed).read_bytes() if a.msed else (embedded_msed(a.msed_from) if a.msed_from else b"")

    if a.no_3b:
        bi_bytes, tri_bytes = bi_ent.tobytes(), tri_ent.tobytes()
    else:
        bi_bytes, bo_bi = pack_u24(bi_ent, bi_off, Q6_BI_GRID, a.renormalize_bo)
        tri_bytes, bo_tri = pack_u24(tri_ent, ctx_off, Q6_TRI_GRID, a.renormalize_bo)
        if a.renormalize_bo:
            words["b"] = bo_bi.astype(np.float32)
            qbo = np.clip(np.rint(-np.log(bo_tri) * 512.0), 0, Q_MASK).astype(np.uint32)
            ctx_w2_bo = (ctx_w2_bo & ~np.uint32(Q_MASK)) | qbo
    count = n_ctx + 1
    bases = ctx_off[::256].astype("<u4")
    deltas = (ctx_off - np.repeat(bases, 256)[:count]).astype("<u2")
    new_flags = 4 | (2 if neural else 0) | (8 if electra else 0) | (0 if a.no_3b else 16)
    out = b"".join([
        struct.pack(HEADER, b"MSTL", (new_flags << 16) | 2, n, m_bi, n_ctx, m_tri, tokens, discount),
        words.tobytes(), bi_off.tobytes() if m_bi > 0 else b"", bi_bytes, w1_off.tobytes(),
        ctx_w2_bo.tobytes(), bases.tobytes() + deltas.tobytes(), tri_bytes, neural, electra,
    ])
    Path(a.out).write_bytes(out)
    print(f"{a.out}: {len(out):,} bytes (MSNM {len(neural):,}, MSED {len(electra):,}, flags {new_flags:#x}, "
          f"backoff {'renormalized' if a.renormalize_bo else 'kept'})")


if __name__ == "__main__":
    main()
