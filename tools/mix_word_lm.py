"""Interpolate CC BY 4.0 Taiwan corpus n-gram statistics and the libchewing CC BY 4.0
bigram language model into an existing MSTL v2 (+ embedded MSNM v1) `word_model.bin`.

Security & licensing boundaries:
- Parses external TSV/ARPA files strictly as untrusted data (run with `python3 -I`).
- Maps every token strictly by FNV-1a 64-bit hash onto the existing MSTL v2 vocabulary
  so no external word lists or dictionary readings are ever ingested.
- Preserves exact base probabilities for special tokens (`<s>`, `</s>`, `<unk>`,
  `<latin>`) and unattested lexicon entries (`u_E == 0`), and pins `<latin>` bigrams
  from pruning so mixed Chinese/English behavior is preserved.
- Preserves the exact embedded `MSNM v1` trailer and `m_bi <= 8,000,000` budget
  (same file size on disk, zero runtime memory or latency overhead).

Usage:
  python3 -I tools/mix_word_lm.py \\
    --base ~/.cache/misstype-exp3/base_word_model.bin \\
    --stats-dir ~/.cache/misstype-exp3/stats \\
    --arpa ~/.cache/misstype-exp3/static_lm.arpa \\
    --out Resources/word_model.bin
"""

from __future__ import annotations

import argparse
import hashlib
import struct
import time
from pathlib import Path

import numpy as np

Q_BITS = 14
Q_MASK = (1 << Q_BITS) - 1
ID_BITS = 18
ID_MASK = (1 << ID_BITS) - 1

# Source order matching the statistics archive's 1-indexed source column in all-c4.tsv.
SOURCES = (
    "news",
    "ly",
    "ptt-body",
    "wiki",
    "plurk",
    "ptt-push",
    "goss24",
    "judicial",
    "p4cap1000",
    "law",
    "press",
)
# Balanced Taiwan register weights (~26% Plurk, ~35% PTT, ~16% LY, ~16% News+Press, ~6% Wiki, ~1% Law/Judicial).
DEFAULT_WEIGHTS = (2.0, 1.0, 1.0, 1.5, 10.0, 1.0, 3.0, 0.02, 4.0, 0.15, 5.0)
DEFAULT_START_WEIGHTS = (2.0, 1.0, 1.0, 1.5, 10.0, 1.0, 3.0, 0.02, 2.0, 0.15, 5.0)


def fnv64(text: str) -> int:
    h = 0xCBF29CE484222325
    for b in text.encode("utf-8"):
        h = ((h ^ b) * 0x100000001B3) & 0xFFFFFFFFFFFFFFFF
    return h


def sha256_file(path: Path) -> str:
    h = hashlib.sha256()
    with path.open("rb") as fh:
        for chunk in iter(lambda: fh.read(1 << 20), b""):
            h.update(chunk)
    return h.hexdigest()


def quantize_q14(v: np.ndarray) -> np.ndarray:
    q = np.rint(-np.log(np.maximum(v, 1e-30)) * 512.0)
    return np.clip(q, 0.0, float(Q_MASK)).astype(np.uint32)


def insert_words(words, bi_offsets, bi_entries, tri_tail, n_ctx, m_tri, extra_hashes):
    """Insert new vocabulary entries (hash order, p=0, bo=1, no bigram/trigram rows) and remap
    every id in the bigram and trigram tables. Old ids keep their relative order, so every
    sorted row stays sorted."""
    old_h = words["h"]
    new_h = np.setdiff1d(np.array(sorted(extra_hashes), dtype=np.uint64), old_h)
    all_h = np.union1d(old_h, new_h)
    n_new = len(all_h)
    old_to_new = np.searchsorted(all_h, old_h).astype(np.uint32)
    is_new = np.ones(n_new, dtype=bool)
    is_new[old_to_new] = False
    out = np.zeros(n_new, dtype=words.dtype)
    out["h"] = all_h
    out["b"] = 1.0
    out[old_to_new] = words
    counts = np.zeros(n_new, dtype=np.int64)
    counts[old_to_new] = np.diff(bi_offsets)
    new_bi_off = np.zeros(n_new + 1, dtype="<u4")
    np.cumsum(counts, out=new_bi_off[1:])
    # rows are emitted in source-id order, which the monotone remap preserves
    w = old_to_new[bi_entries >> np.uint32(Q_BITS)]
    new_bi = ((w << np.uint32(Q_BITS)) | (bi_entries & np.uint32(Q_MASK))).astype("<u4")
    n_old = len(old_h)
    pos = 0
    w1_off = np.frombuffer(tri_tail, "<u4", n_old + 1, pos); pos += (n_old + 1) * 4
    ctx_w2 = np.frombuffer(tri_tail, "<u4", n_ctx, pos); pos += n_ctx * 4
    ctx_off = tri_tail[pos:pos + (n_ctx + 1) * 4]; pos += (n_ctx + 1) * 4
    tri = np.frombuffer(tri_tail, "<u4", m_tri, pos); pos += m_tri * 4
    rest = tri_tail[pos:]
    c1 = np.zeros(n_new, dtype=np.int64)
    c1[old_to_new] = np.diff(w1_off.astype(np.int64))
    new_w1 = np.zeros(n_new + 1, dtype="<u4")
    np.cumsum(c1, out=new_w1[1:])
    new_w2 = ((old_to_new[ctx_w2 >> np.uint32(Q_BITS)] << np.uint32(Q_BITS)) | (ctx_w2 & np.uint32(Q_MASK))).astype("<u4")
    new_tri = ((old_to_new[tri >> np.uint32(Q_BITS)] << np.uint32(Q_BITS)) | (tri & np.uint32(Q_MASK))).astype("<u4")
    tail = new_w1.tobytes() + new_w2.tobytes() + ctx_off + new_tri.tobytes() + rest
    return out, new_bi_off, new_bi, tail, is_new


def load_base_mstl(path: Path, extra_words: list[str] | None = None) -> dict:
    data = path.read_bytes()
    if len(data) < 44 or data[:4] != b"MSTL":
        raise ValueError(f"{path} is not an MSTL file")
    magic, vf, n_vocab, m_bi, n_ctx, m_tri, tokens, disc = struct.unpack_from("<4sIIIIQQd", data, 0)
    if (vf >> 16) & 4:
        # Blocked context offsets (flag 4): expand to the flat layout first.
        from compact_offsets import transcode
        data = transcode(data, expand=True)
        vf &= ~(4 << 16)
    if (vf & 0xFFFF) != 2 or ((vf >> 16) & 1) != 0:
        raise ValueError(f"expected quantized MSTL v2 (got ver={vf & 0xFFFF} flags={vf >> 16})")
    words_dt = np.dtype([("h", "<u8"), ("p", "<f4"), ("b", "<f4")])
    words = np.frombuffer(data, dtype=words_dt, count=n_vocab, offset=44).copy()
    bi_off_start = 44 + n_vocab * 16
    bi_offsets = np.frombuffer(data, dtype="<u4", count=n_vocab + 1, offset=bi_off_start).copy()
    bi_ent_start = bi_off_start + (n_vocab + 1) * 4
    bi_entries = np.frombuffer(data, dtype="<u4", count=m_bi, offset=bi_ent_start).copy()
    tri_tail_start = bi_ent_start + m_bi * 4
    tri_tail = data[tri_tail_start:]
    is_new = np.zeros(n_vocab, dtype=bool)
    if extra_words:
        words, bi_offsets, bi_entries, tri_tail, is_new = insert_words(
            words, bi_offsets, bi_entries, tri_tail, n_ctx, m_tri, {fnv64(w) for w in extra_words})
        n_vocab = len(words)
        if n_vocab > (1 << ID_BITS):
            raise ValueError(f"vocabulary {n_vocab} exceeds {1 << ID_BITS}")

    h_H = np.repeat(np.arange(n_vocab, dtype=np.uint32), np.diff(bi_offsets))
    w_H = (bi_entries >> np.uint32(Q_BITS)).astype(np.uint32)
    q_H = (bi_entries & np.uint32(Q_MASK)).astype(np.uint32)
    d_H = np.exp(-q_H.astype(np.float64) / 512.0)

    hashes = words["h"]
    hash_to_id = {int(h): i for i, h in enumerate(hashes.tolist())}
    return {
        "header_fields": (vf, n_vocab, n_ctx, m_tri, tokens, disc),
        "is_new": is_new,
        "hashes": hashes,
        "hash_to_id": hash_to_id,
        "u_H": words["p"].astype(np.float64),
        "bo_H": words["b"].astype(np.float64),
        "h_H": h_H,
        "w_H": w_H,
        "d_H": d_H,
        "tri_tail": tri_tail,
        "bos_id": hash_to_id[fnv64("<s>")],
        "eos_id": hash_to_id[fnv64("</s>")],
        "unk_id": hash_to_id[fnv64("<unk>")],
        "latin_id": hash_to_id[fnv64("<latin>")],
    }


def parse_external_stats(
    stats_dir: Path,
    arpa_path: Path,
    hash_to_id: dict[int, int],
    n_vocab: int,
    bos_id: int,
    weights: tuple[float, ...] = DEFAULT_WEIGHTS,
    start_weights: tuple[float, ...] = DEFAULT_START_WEIGHTS,
) -> dict[str, np.ndarray]:
    """Parse external Taiwan corpus statistics and libchewing ARPA into vocab-mapped arrays."""
    ck_start = np.zeros(n_vocab, dtype=np.float64)
    ck_end = np.zeros(n_vocab, dtype=np.float64)
    ck_end_raw = np.zeros(n_vocab, dtype=np.float64)

    for i, name in enumerate(SOURCES):
        w_s, sw_s = weights[i], start_weights[i]
        with (stats_dir / f"start-{name}.tsv").open("r", encoding="utf-8") as fh:
            next(fh)
            for line in fh:
                parts = line.rstrip("\n").split("\t")
                if len(parts) < 2:
                    continue
                wid = hash_to_id.get(fnv64(parts[0]))
                if wid is not None and wid != bos_id:
                    ck_start[wid] += sw_s * float(parts[1])
        with (stats_dir / f"end-{name}.tsv").open("r", encoding="utf-8") as fh:
            next(fh)
            for line in fh:
                parts = line.rstrip("\n").split("\t")
                if len(parts) < 2:
                    continue
                wid = hash_to_id.get(fnv64(parts[0]))
                if wid is not None and wid != bos_id:
                    c = float(parts[1])
                    ck_end[wid] += w_s * c
                    ck_end_raw[wid] += c

    ck_h_list: list[int] = []
    ck_w_list: list[int] = []
    ck_wc_list: list[float] = []
    ck_raw_list: list[int] = []
    ck_cont = np.zeros(n_vocab, dtype=np.int32)

    cur_str: str | None = None
    cur_hid: int | None = None
    cur_rows: dict[int, list[float]] = {}

    def flush(hid: int | None, rows: dict[int, list[float]]) -> None:
        if hid is None or not rows:
            return
        for wid, (wc, rc) in rows.items():
            if rc >= 2 and wc > 0.0:
                ck_h_list.append(hid)
                ck_w_list.append(wid)
                ck_wc_list.append(wc)
                ck_raw_list.append(int(rc))
                ck_cont[wid] += 1

    with (stats_dir / "all-c4.tsv").open("r", encoding="utf-8") as fh:
        for line in fh:
            parts = line.rstrip("\n").split("\t")
            if len(parts) != 4:
                continue
            a, b, ks, cs = parts
            if a != cur_str:
                flush(cur_hid, cur_rows)
                cur_str = a
                cur_hid = hash_to_id.get(fnv64(a))
                cur_rows = {}
            if cur_hid is None:
                continue
            wid = hash_to_id.get(fnv64(b))
            if wid is None or wid == bos_id:
                continue
            k, c = int(ks), int(cs)
            r = cur_rows.get(wid)
            if r is None:
                cur_rows[wid] = [weights[k - 1] * c, c]
            else:
                r[0] += weights[k - 1] * c
                r[1] += c
    flush(cur_hid, cur_rows)

    chew_uni = np.zeros(n_vocab, dtype=np.float64)
    ch_h_list: list[int] = []
    ch_w_list: list[int] = []
    ch_p_list: list[float] = []
    sec = 0
    with arpa_path.open("r", encoding="utf-8") as fh:
        for line in fh:
            s = line.strip()
            if s.startswith("\\1-grams"):
                sec = 1
                continue
            if s.startswith("\\2-grams"):
                sec = 2
                continue
            if s.startswith("\\end"):
                break
            if not s or sec == 0:
                continue
            parts = s.split()
            if sec == 1 and len(parts) >= 2:
                wid = hash_to_id.get(fnv64(parts[1]))
                if wid is not None and wid != bos_id:
                    chew_uni[wid] = 10.0 ** float(parts[0])
            elif sec == 2 and len(parts) == 3:
                hid = hash_to_id.get(fnv64(parts[1]))
                if hid is None:
                    continue
                wid = hash_to_id.get(fnv64(parts[2]))
                if wid is None or wid == bos_id:
                    continue
                ch_h_list.append(hid)
                ch_w_list.append(wid)
                ch_p_list.append(10.0 ** float(parts[0]))

    return {
        "ck_start": ck_start,
        "ck_end": ck_end,
        "ck_end_raw": ck_end_raw,
        "ck_cont": ck_cont,
        "ck_h": np.array(ck_h_list, dtype=np.uint32),
        "ck_w": np.array(ck_w_list, dtype=np.uint32),
        "ck_wc": np.array(ck_wc_list, dtype=np.float32),
        "ck_raw": np.array(ck_raw_list, dtype=np.uint32),
        "chew_uni": chew_uni,
        "ch_h": np.array(ch_h_list, dtype=np.uint32),
        "ch_w": np.array(ch_w_list, dtype=np.uint32),
        "ch_p": np.array(ch_p_list, dtype=np.float32),
    }


def build_external_distribution(
    ext: dict[str, np.ndarray],
    n_vocab: int,
    bos_id: int,
    eos_id: int,
    chew_mix: float = 0.30,
    discount: float = 0.75,
    min_raw: int = 5,
) -> tuple[np.ndarray, np.ndarray, np.ndarray, np.ndarray]:
    """Construct discounted Kneser-Ney external unigram & bigram direct distributions."""
    ck_cont = ext["ck_cont"].astype(np.float64)
    u_ck = ck_cont / max(ck_cont.sum(), 1.0)
    u_ck[bos_id] = 0.0
    u_ck /= max(u_ck.sum(), 1.0)

    ck_h = ext["ck_h"].astype(np.uint32)
    ck_w = ext["ck_w"].astype(np.uint32)
    ck_wc = ext["ck_wc"].astype(np.float64)
    ck_raw = ext["ck_raw"].astype(np.float64)

    ck_end = ext["ck_end"].astype(np.float64)
    ck_end_raw = ext["ck_end_raw"].astype(np.float64)
    end_idx = np.flatnonzero((ck_end > 0) & (ck_end_raw >= 2))
    end_idx = end_idx[end_idx != bos_id]

    ck_start = ext["ck_start"].astype(np.float64)
    st_idx = np.flatnonzero(ck_start > 0)
    st_idx = st_idx[(st_idx != bos_id) & (st_idx != eos_id)]

    all_ck_h = np.concatenate([ck_h, end_idx.astype(np.uint32), np.full(len(st_idx), bos_id, dtype=np.uint32)])
    all_ck_w = np.concatenate([ck_w, np.full(len(end_idx), eos_id, dtype=np.uint32), st_idx.astype(np.uint32)])
    all_ck_wc = np.concatenate([ck_wc, ck_end[end_idx], ck_start[st_idx]])
    all_ck_raw = np.concatenate([ck_raw, ck_end_raw[end_idx], np.maximum(ck_start[st_idx], float(min_raw))])

    row_wc_full = np.bincount(all_ck_h, weights=all_ck_wc, minlength=n_vocab)

    keep = (all_ck_raw >= min_raw) | (all_ck_h == bos_id) | (all_ck_w == eos_id)
    kh, kw, kwc, kraw = all_ck_h[keep], all_ck_w[keep], all_ck_wc[keep], all_ck_raw[keep]

    disc_wc = kwc * np.maximum(kraw - discount, 0.0) / np.maximum(kraw, 1.0)
    d_ck = disc_wc / np.maximum(row_wc_full[kh], 1e-30)
    row_d = np.bincount(kh, weights=d_ck, minlength=n_vocab)
    scale = np.where(row_d > 0.95, 0.95 / np.maximum(row_d, 1e-30), 1.0)
    d_ck *= scale[kh]

    chew_uni = ext["chew_uni"].astype(np.float64)
    chew_uni[bos_id] = 0.0
    u_ch = chew_uni / max(chew_uni.sum(), 1.0)

    ch_h = ext["ch_h"].astype(np.uint32)
    ch_w = ext["ch_w"].astype(np.uint32)
    ch_p = ext["ch_p"].astype(np.float64)
    ch_row_sum = np.bincount(ch_h, weights=ch_p, minlength=n_vocab)
    ch_scale = np.where(ch_row_sum > 0.90, 0.90 / np.maximum(ch_row_sum, 1e-30), 1.0)
    d_ch = ch_p * ch_scale[ch_h]

    u_E = (1.0 - chew_mix) * u_ck + chew_mix * u_ch
    u_E[bos_id] = 0.0
    u_E /= max(u_E.sum(), 1.0)

    has_ck = np.bincount(kh, minlength=n_vocab) > 0
    has_ch = ch_row_sum > 0
    both = has_ck & has_ch
    w_ck_h = np.where(both, 1.0 - chew_mix, np.where(has_ck, 1.0, 0.0))
    w_ch_h = np.where(both, chew_mix, np.where(has_ch, 1.0, 0.0))

    k_ck = (kh.astype(np.uint64) << np.uint64(ID_BITS)) | kw.astype(np.uint64)
    k_ch = (ch_h.astype(np.uint64) << np.uint64(ID_BITS)) | ch_w.astype(np.uint64)
    all_k = np.concatenate([k_ck, k_ch])
    all_d = np.concatenate([d_ck * w_ck_h[kh], d_ch * w_ch_h[ch_h]])
    order = np.argsort(all_k, kind="mergesort")
    all_k, all_d = all_k[order], all_d[order]
    starts = np.flatnonzero(np.r_[True, all_k[1:] != all_k[:-1]])
    uniq_k = all_k[starts]
    merged_d = np.add.reduceat(all_d, starts)
    e_h = (uniq_k >> np.uint64(ID_BITS)).astype(np.uint32)
    e_w = (uniq_k & np.uint64(ID_MASK)).astype(np.uint32)
    return u_E, e_h, e_w, merged_d


def interpolate_and_write(
    base: dict,
    u_E: np.ndarray,
    e_h: np.ndarray,
    e_w: np.ndarray,
    d_E: np.ndarray,
    alpha: float,
    beta: float,
    bi_budget: int,
    out_path: Path,
) -> tuple[int, int]:
    vf, n_vocab, n_ctx, m_tri, tokens, disc = base["header_fields"]
    bos_id, eos_id, unk_id, latin_id = base["bos_id"], base["eos_id"], base["unk_id"], base["latin_id"]
    u_H, h_H, w_H, d_H = base["u_H"], base["h_H"], base["w_H"], base["d_H"]

    # Unigram interpolation strictly over words observed in external stats, preserving special & OOV entries.
    special = np.zeros(n_vocab, dtype=np.bool_)
    special[[bos_id, eos_id, unk_id, latin_id]] = True
    obs = (u_E > 0.0) & (~special)
    mass_H_obs = u_H[obs].sum()
    u_E_scaled = np.zeros(n_vocab, dtype=np.float64)
    u_E_scaled[obs] = u_E[obs] * (mass_H_obs / max(u_E[obs].sum(), 1e-30))

    is_new = base["is_new"]
    a_w = np.where(is_new, 1.0, alpha)
    u_mix = u_H.copy()
    u_mix[obs] = (1.0 - a_w[obs]) * u_H[obs] + a_w[obs] * u_E_scaled[obs]
    u_mix[bos_id] = 0.0
    u_mix = np.where(np.arange(n_vocab) == bos_id, 0.0, np.maximum(u_mix, 1e-12))
    u_mix /= u_mix.sum()

    # Bigram interpolation preserving <latin> and <unk> transitions untouched.
    e_valid = (e_h != latin_id) & (e_w != latin_id) & (e_h != unk_id) & (e_w != unk_id)
    e_h_v, e_w_v, d_E_v = e_h[e_valid], e_w[e_valid], d_E[e_valid]

    has_E = np.bincount(e_h_v, minlength=n_vocab) > 0
    gamma = np.where(has_E, np.where(is_new, 1.0, beta), 0.0)
    gamma[latin_id] = 0.0
    gamma[unk_id] = 0.0

    is_prot_H = (h_H == latin_id) | (w_H == latin_id) | (h_H == unk_id) | (w_H == unk_id)
    g_H = np.where(is_prot_H, 0.0, gamma[h_H])

    k_H = (h_H.astype(np.uint64) << np.uint64(ID_BITS)) | w_H.astype(np.uint64)
    k_E = (e_h_v.astype(np.uint64) << np.uint64(ID_BITS)) | e_w_v.astype(np.uint64)

    all_k = np.concatenate([k_H, k_E])
    all_d = np.concatenate([d_H * (1.0 - g_H), d_E_v * gamma[e_h_v]])
    order = np.argsort(all_k, kind="mergesort")
    all_k, all_d = all_k[order], all_d[order]
    starts = np.flatnonzero(np.r_[True, all_k[1:] != all_k[:-1]])
    uniq_k = all_k[starts]
    merged_d = np.add.reduceat(all_d, starts)
    m_h = (uniq_k >> np.uint64(ID_BITS)).astype(np.uint32)
    m_w = (uniq_k & np.uint64(ID_MASK)).astype(np.uint32)

    row_mass = np.bincount(m_h, weights=merged_d, minlength=n_vocab)
    scale = np.where(row_mass > 0.995, 0.995 / np.maximum(row_mass, 1e-30), 1.0)
    merged_d *= scale[m_h]

    if len(merged_d) > bi_budget:
        row_mass = np.bincount(m_h, weights=merged_d, minlength=n_vocab)
        bo_est = np.maximum(1.0 - row_mass, 1e-6)
        u_h_w = u_mix.copy()
        u_h_w[bos_id] = 0.05
        bo_term = bo_est[m_h] * u_mix[m_w]
        p_full = merged_d + bo_term
        gain = u_h_w[m_h] * p_full * np.log(np.maximum(p_full / np.maximum(bo_term, 1e-30), 1.0))
        pin = (m_h == latin_id) | (m_w == latin_id)
        gain = np.where(pin, 1e9, gain)
        idx = np.argpartition(gain, -bi_budget)[-bi_budget:]
        uniq_k, merged_d = uniq_k[idx], merged_d[idx]
        s_ord = np.argsort(uniq_k, kind="mergesort")
        uniq_k, merged_d = uniq_k[s_ord], merged_d[s_ord]
        m_h = (uniq_k >> np.uint64(ID_BITS)).astype(np.uint32)
        m_w = (uniq_k & np.uint64(ID_MASK)).astype(np.uint32)

    q_b = quantize_q14(merged_d)
    d_q = np.exp(-q_b.astype(np.float64) / 512.0)
    mass_b = np.bincount(m_h, weights=d_q, minlength=n_vocab)
    for _ in range(16):
        over = mass_b >= 1.0 - 1e-5
        if not over.any():
            break
        q_b = np.where(over[m_h], np.minimum(q_b + 1, Q_MASK), q_b)
        d_q = np.exp(-q_b.astype(np.float64) / 512.0)
        mass_b = np.bincount(m_h, weights=d_q, minlength=n_vocab)
    bo_final = 1.0 - mass_b
    if not np.all((bo_final > 0.0) & (bo_final <= 1.0 + 1e-6)):
        raise ValueError(f"invalid backoff range: {bo_final.min()}..{bo_final.max()}")

    bi_counts = np.bincount(m_h, minlength=n_vocab)
    bi_offsets = np.zeros(n_vocab + 1, dtype="<u4")
    np.cumsum(bi_counts, out=bi_offsets[1:])
    bi_entries = ((m_w << np.uint32(Q_BITS)) | q_b).astype("<u4")

    words_rec = np.empty(n_vocab, dtype=[("h", "<u8"), ("p", "<f4"), ("b", "<f4")])
    words_rec["h"] = base["hashes"]
    words_rec["p"] = u_mix.astype(np.float32)
    words_rec["b"] = bo_final.astype(np.float32)

    header = struct.pack("<4sIIIIQQd", b"MSTL", vf, n_vocab, len(bi_entries), n_ctx, m_tri, tokens, disc)
    out_path.parent.mkdir(parents=True, exist_ok=True)
    with out_path.open("wb") as fh:
        fh.write(header)
        fh.write(words_rec.tobytes())
        fh.write(bi_offsets.tobytes())
        fh.write(bi_entries.tobytes())
        fh.write(base["tri_tail"])
    return out_path.stat().st_size, len(bi_entries)


def main() -> int:
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--base", type=Path, required=True, help="base MSTL v2 (+ embedded MSNM v1) model")
    ap.add_argument("--stats-dir", type=Path, required=True, help="extracted CC BY 4.0 Taiwan corpus stats directory")
    ap.add_argument("--arpa", type=Path, required=True, help="libchewing CC BY 4.0 static_lm.arpa")
    ap.add_argument("--out", type=Path, required=True, help="output MSTL v2 (+ embedded MSNM v1) model path")
    ap.add_argument("--alpha", type=float, default=0.50, help="unigram mixing weight")
    ap.add_argument("--beta", type=float, default=0.35, help="bigram mixing weight")
    ap.add_argument("--chew-mix", type=float, default=0.30, help="libchewing share within external distribution")
    ap.add_argument("--discount", type=float, default=0.75, help="absolute discount for external bigram counts")
    ap.add_argument("--min-raw", type=int, default=5, help="minimum raw pair count in external corpus stats")
    ap.add_argument("--bi-budget", type=int, default=8_000_000, help="maximum bigram entries kept")
    ap.add_argument("--extra-words", type=Path, help="file of words (lexicon-TSV rows or one word per line) added to the vocabulary")
    ap.add_argument("--weights", help="comma-separated per-source weights in SOURCES order (default: DEFAULT_WEIGHTS)")
    ap.add_argument("--start-weights", help="comma-separated per-source sentence-start weights (default: DEFAULT_START_WEIGHTS)")
    args = ap.parse_args()
    weights = tuple(float(x) for x in args.weights.split(",")) if args.weights else DEFAULT_WEIGHTS
    start_weights = tuple(float(x) for x in args.start_weights.split(",")) if args.start_weights else DEFAULT_START_WEIGHTS
    if len(weights) != len(SOURCES) or len(start_weights) != len(SOURCES):
        ap.error(f"--weights / --start-weights need {len(SOURCES)} values ({','.join(SOURCES)})")

    t0 = time.time()
    extra = None
    if args.extra_words:
        extra = []
        for line in args.extra_words.read_text(encoding="utf-8").splitlines():
            if not line or line.startswith("#"):
                continue
            f = line.split("\t")
            extra.append(f[1] if len(f) >= 3 else f[0])
    base = load_base_mstl(args.base, extra)
    if extra:
        print(f"added {int(base['is_new'].sum()):,} vocabulary entries ({len(extra):,} requested)")
    n_vocab = base["header_fields"][1]
    ext = parse_external_stats(args.stats_dir, args.arpa, base["hash_to_id"], n_vocab, base["bos_id"], weights, start_weights)
    u_E, e_h, e_w, d_E = build_external_distribution(
        ext, n_vocab, base["bos_id"], base["eos_id"],
        chew_mix=args.chew_mix, discount=args.discount, min_raw=args.min_raw,
    )
    size, m_bi = interpolate_and_write(
        base, u_E, e_h, e_w, d_E, args.alpha, args.beta, args.bi_budget, args.out,
    )
    digest = sha256_file(args.out)
    print(f"wrote {args.out}: {size:,} B, m_bi={m_bi:,}, sha256={digest} ({time.time() - t0:.1f}s)")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
