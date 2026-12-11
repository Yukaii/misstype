"""Offline N-best reranker and measurement harness for Misstype top-16 candidates.

Python 3.11+, stdlib only. Reads the decoder's top-N candidate lists (from
`misstype-dev --decode --align`), parses shipped MSLM v1/v2/v3 word bigrams,
MWLM v1 full word bigrams, and MSTL v1 compact/full Kneser-Ney word trigrams
via mmap + struct, and evaluates reranking quality and latency.

Usage:
  # 1. Write evaluation exclusion list (corpus + cv-legacy, never eval-reserve):
  python3 tools/nbest_rerank.py exclude --out .cache/rerank/exclude.txt

  # 2. Dump top-N candidates with scores and word alignments:
  MISSTYPE_RESOURCES=... MISSTYPE_WORD_LM=... MISSTYPE_WORD_LM_WEIGHT=0.5 \\
    python3 tools/nbest_rerank.py dump --out .cache/rerank/nbest.json

  # 3. Evaluate or sweep reranker weights (tunes on corpus:dev + cv-legacy only;
  #    pass --holdout once for the final frozen configuration):
  python3 tools/nbest_rerank.py eval --nbest .cache/rerank/nbest.json \\
    --shipped Resources/word_model.bin --model MODEL.bin \\
    --mode replace --w-lm 0.5 --w-eos 0.0 --examples 5
"""

import argparse
import bisect
import json
import math
import mmap
import re
import struct
import subprocess
import sys
import time
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
import first_choice_eval as fce  # noqa: E402
from cursor_replay import APP_BIN, load_reverse_lexicon  # noqa: E402
from homophone_bigram import HAN, Lex  # noqa: E402
from word_lm import BOS, EOS, LATIN, UNK, key as fnv64  # noqa: E402

ROOT = Path(__file__).resolve().parent.parent
HAN_RUN4 = re.compile(r"[一-鿿]{4,}")
DEFAULT_SEGLEX = Path.home() / ".cache/misstype/hplt/seglex/lexicon.tsv"


def build_combined_seglex(base: Path, extras: list[Path], out: Path) -> Path:
    """Concatenate the pinned HPLT segmentation lexicon with extra TSVs."""
    parts = [base.read_text(encoding="utf-8")]
    for path in extras:
        parts += [
            "\t".join(line.split("\t")[:3]) + "\n"
            for line in path.read_text(encoding="utf-8").splitlines()
            if line and not line.startswith("#")
        ]
    out.parent.mkdir(parents=True, exist_ok=True)
    out.write_text("".join(parts), encoding="utf-8")
    return out


def cmd_exclude(args: argparse.Namespace) -> int:
    """Write every corpus and cv-legacy sentence plus 4+ char Han runs."""
    import typing_eval

    reverse = load_reverse_lexicon()
    excluded: set[str] = set()
    # Every sentence in typing_corpus.tsv (including mixed/punctuated).
    for _, _, text, _ in typing_eval.load_corpus():
        text = text.strip()
        if HAN.fullmatch(text):
            excluded.add(text)
        excluded.update(HAN_RUN4.findall(text))
    # Every cv-legacy sentence (2,000 pure-Han sentences).
    for _, text, _ in fce.load_cv_legacy(reverse):
        excluded.add(text)
        excluded.update(HAN_RUN4.findall(text))
    args.out.parent.mkdir(parents=True, exist_ok=True)
    lines = sorted(excluded)
    args.out.write_text("\n".join(lines) + "\n", encoding="utf-8")
    print(f"wrote {len(lines)} excluded runs to {args.out}")
    return 0


def parse_decode_align(stdout: str) -> tuple[list[dict], float]:
    lines = stdout.splitlines()
    ms = float(lines[0].rsplit("decode_ms=", 1)[1]) if lines and "decode_ms=" in lines[0] else 0.0
    cands = []
    for line in lines[1:]:
        if not line:
            continue
        fields = line.split("\t")
        if len(fields) < 2:
            continue
        text = fields[0]
        score = float(fields[1])
        repairs = 0
        unresolved = 0
        words = [text]
        for f in fields[2:]:
            if f.startswith("repairs="):
                for part in f.split():
                    k, _, v = part.partition("=")
                    if k == "repairs":
                        repairs = int(v)
                    elif k == "unresolved":
                        unresolved = int(v)
            elif f.startswith("align="):
                spans = []
                for item in f[6:].split(","):
                    if not item:
                        continue
                    _, _, char_span = item.partition(":")
                    s, _, e = char_span.partition("-")
                    spans.append((int(s), int(e)))
                if spans and spans[-1][1] == len(text):
                    words = [text[s:e] for s, e in spans]
        cands.append({
            "text": text,
            "score": score,
            "repairs": repairs,
            "unresolved": unresolved,
            "words": words,
        })
    return cands, ms


def cmd_dump(args: argparse.Namespace) -> int:
    if not APP_BIN.exists():
        raise SystemExit(f"{APP_BIN} missing")
    reverse = load_reverse_lexicon()
    rows = []
    for name in filter(None, args.sets.split(",")):
        if name == "corpus":
            rows += fce.load_corpus()
        elif name == "cv-legacy":
            rows += fce.load_cv_legacy(reverse)
        else:
            raise SystemExit(f"unknown set {name!r}")
    work = [(g, t, r, toned) for g, t, r in rows for toned in (True, False)]

    def one(item):
        group, text, reading, toned = item
        keys = fce.keys_for(reading, toned)
        out = subprocess.run(
            [str(APP_BIN), "--decode", keys, "--align"],
            capture_output=True, text=True, check=True,
        ).stdout
        cands, ms = parse_decode_align(out)
        return {
            "group": group,
            "mode": "toned" if toned else "toneless",
            "text": text,
            "reading": reading,
            "keys": keys,
            "ms": ms,
            "candidates": cands,
        }

    started = time.time()
    with ThreadPoolExecutor(max_workers=args.jobs) as pool:
        cases = list(pool.map(one, work))
    args.out.parent.mkdir(parents=True, exist_ok=True)
    args.out.write_text(
        json.dumps({"sets": args.sets, "cases": cases}, ensure_ascii=False),
        encoding="utf-8",
    )
    print(f"dumped {len(cases)} cases to {args.out} in {time.time() - started:.1f}s")
    return 0


class SparseBigram:
    """Pure-stdlib reader for MSLM v1 / v2 / v3 (same math as core-zig/src/sparse_lm.zig)."""

    def __init__(self, path: Path):
        self.path = path
        self.size_bytes = path.stat().st_size
        self._fh = path.open("rb")
        self._mm = mmap.mmap(self._fh.fileno(), 0, access=mmap.ACCESS_READ)
        magic, version, n, m, tokens, discount = struct.unpack_from("<4sIIIQd", self._mm, 0)
        if magic != b"MSLM" or version not in (1, 2, 3):
            raise ValueError(f"unsupported MSLM header in {path}: {magic!r} v{version}")
        self.version = version
        self.n = n
        self.m = m
        self.tokens = tokens
        self.discount = discount

        # Load word table into fast Python lists/dicts (141k entries -> ~15 MB, instant lookup).
        self.hash_to_id: dict[int, int] = {}
        self.unigram = [0.0] * n
        self.backoff = [0.0] * n
        word_off = 32
        for i, (h, p, b) in enumerate(struct.iter_unpack("<Qff", memoryview(self._mm)[word_off:word_off + n * 16])):
            self.hash_to_id[h] = i
            self.unigram[i] = p
            self.backoff[i] = b
        self.bos = self.hash_to_id[fnv64(BOS)]
        self.eos = self.hash_to_id[fnv64(EOS)]
        self.unk = self.hash_to_id[fnv64(UNK)]

        if version >= 2:
            self.q_bits = 14 if version == 3 else 15
            self.q_mask = (1 << self.q_bits) - 1
            step = 1.0 / 512.0 if version == 3 else 1.0 / 1024.0
            self._direct_lut = [math.exp(-q * step) for q in range(1 << self.q_bits)]
            off_start = 32 + n * 16
            self.offsets = struct.unpack_from(f"<{n + 1}I", self._mm, off_start)
            self._pairs_off = off_start + (n + 1) * 4
        else:
            # v1: build row offsets once for O(log deg) row lookup.
            self._pairs_off = 32 + n * 16
            counts = [0] * (n + 1)
            mv = memoryview(self._mm)[self._pairs_off:self._pairs_off + m * 12]
            for h_id, _, _ in struct.iter_unpack("<IIf", mv):
                counts[h_id + 1] += 1
            for i in range(n):
                counts[i + 1] += counts[i]
            self.offsets = tuple(counts)
        self._id_cache: dict[str, int] = {}

    def close(self):
        self._mm.close()
        self._fh.close()

    def word_id(self, word: str) -> int:
        wid = self._id_cache.get(word)
        if wid is None:
            wid = self.hash_to_id.get(fnv64(word), self.unk)
            self._id_cache[word] = wid
        return wid

    def prob_ids(self, h: int, w: int) -> float:
        bo = self.backoff[h] * self.unigram[w]
        lo = self.offsets[h]
        hi = self.offsets[h + 1]
        mm = self._mm
        if self.version >= 2:
            q_bits = self.q_bits
            base = self._pairs_off
            while lo < hi:
                mid = (lo + hi) >> 1
                val = struct.unpack_from("<I", mm, base + mid * 4)[0]
                have = val >> q_bits
                if have == w:
                    return self._direct_lut[val & self.q_mask] + bo
                if have < w:
                    lo = mid + 1
                else:
                    hi = mid
            return bo
        base = self._pairs_off
        while lo < hi:
            mid = (lo + hi) >> 1
            have = struct.unpack_from("<I", mm, base + mid * 12 + 4)[0]
            if have == w:
                return struct.unpack_from("<f", mm, base + mid * 12 + 8)[0] + bo
            if have < w:
                lo = mid + 1
            else:
                hi = mid
        return bo

    def score_words(self, words: list[str], include_eos: bool = False) -> tuple[float, float]:
        """Returns (sum ln P(w_i | w_{i-1}), ln P(</s> | w_last))."""
        h = self.bos
        total = 0.0
        for w in words:
            wid = self.word_id(w)
            total += math.log(self.prob_ids(h, wid))
            h = wid
        eos_lp = math.log(self.prob_ids(h, self.eos))
        if include_eos:
            total += eos_lp
        return total, eos_lp


class TrigramModel:
    """Pure-stdlib reader for MSTL v1 compact/full Kneser-Ney trigram models.

    Binary layout (MSTL v1):
      Header (48 bytes): <4sIIIIQQd
        magic   = b'MSTL'
        version = 1
        n_vocab = vocabulary size (<= 2**18)
        m_bi    = number of bigram entries (0 if external bigram table is used)
        n_ctx   = number of active trigram contexts (w1, w2)
        m_tri   = number of trigram entries
        tokens  = weighted token count
        flags   = uint64 bitfield (bit 0: float32 direct/bo instead of 14-bit q)
        (note: last field is float64 discount; flags is packed in upper 16 bits
         of version -> version_field = (flags << 16) | 1)
      Words (n_vocab * 16 bytes): <Qff (hash, p_lower_uni, bo_bi)
      If m_bi > 0:
        bi_offsets ((n_vocab + 1) * 4 bytes): <I
        bi_entries:
          if quantized (flags & 1 == 0): m_bi * 4 bytes <I (w2 << 14 | q)
          if float32   (flags & 1 == 1): m_bi * 8 bytes <If (w2, direct)
      Trigram contexts (n_ctx records, sorted by ctx_key = (w1 << 18) | w2):
        ctx_keys (n_ctx * 8 bytes): <Q  ((w1 << 18) | w2)
        ctx_bo:
          if quantized: n_ctx * 2 bytes <H (q_bo in 1/512 nat; 0 -> bo=1.0? no, exp(-q/512))
          if float32:   n_ctx * 4 bytes <f (bo_tri)
        ctx_offsets ((n_ctx + 1) * 4 bytes): <I
      Trigram entries:
        if quantized: m_tri * 4 bytes <I (w3 << 14 | q_direct)
        if float32:   m_tri * 8 bytes <If (w3, direct_3)
    """

    def __init__(self, path: Path, fallback_bigram: SparseBigram | None = None):
        self.path = path
        self.size_bytes = path.stat().st_size
        self._fh = path.open("rb")
        self._mm = mmap.mmap(self._fh.fileno(), 0, access=mmap.ACCESS_READ)
        header_fmt = "<4sIIIIQQd"
        magic, ver_flags, n, m_bi, n_ctx, m_tri, tokens, discount = struct.unpack_from(header_fmt, self._mm, 0)
        version = ver_flags & 0xFFFF
        flags = ver_flags >> 16
        if magic != b"MSTL" or version != 1:
            raise ValueError(f"unsupported MSTL header in {path}: {magic!r} v{version}")
        self.n = n
        self.m_bi = m_bi
        self.n_ctx = n_ctx
        self.m_tri = m_tri
        self.tokens = tokens
        self.discount = discount
        self.float32 = bool(flags & 1)
        self.fallback_bigram = fallback_bigram

        self.q_bits = 14
        self.q_mask = (1 << 14) - 1
        self._lut = [math.exp(-q / 512.0) for q in range(1 << 14)]

        off = struct.calcsize(header_fmt)
        self.hash_to_id: dict[int, int] = {}
        self.unigram = [0.0] * n
        self.bo_bi = [0.0] * n
        for i, (h, p, b) in enumerate(struct.iter_unpack("<Qff", memoryview(self._mm)[off:off + n * 16])):
            self.hash_to_id[h] = i
            self.unigram[i] = p
            self.bo_bi[i] = b
        off += n * 16
        self.bos = self.hash_to_id[fnv64(BOS)]
        self.eos = self.hash_to_id[fnv64(EOS)]
        self.unk = self.hash_to_id[fnv64(UNK)]

        if m_bi > 0:
            self.bi_offsets = struct.unpack_from(f"<{n + 1}I", self._mm, off)
            off += (n + 1) * 4
            self._bi_off = off
            off += m_bi * (8 if self.float32 else 4)
        else:
            self.bi_offsets = ()
            self._bi_off = 0

        self._ctx_keys_off = off
        off += n_ctx * 8
        self._ctx_bo_off = off
        off += n_ctx * (4 if self.float32 else 2)
        self._ctx_offsets_off = off
        off += (n_ctx + 1) * 4
        self._tri_off = off
        expected = off + m_tri * (8 if self.float32 else 4)
        if expected != self.size_bytes:
            raise ValueError(f"MSTL size mismatch: expected {expected}, got {self.size_bytes}")

        # Optional: map fallback bigram word IDs if using side-table mode.
        self._id_cache: dict[str, int] = {}

    def close(self):
        self._mm.close()
        self._fh.close()

    def word_id(self, word: str) -> int:
        wid = self._id_cache.get(word)
        if wid is None:
            wid = self.hash_to_id.get(fnv64(word), self.unk)
            self._id_cache[word] = wid
        return wid

    def bi_prob_ids(self, h: int, w: int) -> float:
        if self.m_bi == 0:
            if self.fallback_bigram is None:
                raise ValueError("MSTL side-table requires --shipped fallback bigram")
            return self.fallback_bigram.prob_ids(h, w)
        bo = self.bo_bi[h] * self.unigram[w]
        lo = self.bi_offsets[h]
        hi = self.bi_offsets[h + 1]
        mm = self._mm
        base = self._bi_off
        if self.float32:
            while lo < hi:
                mid = (lo + hi) >> 1
                have = struct.unpack_from("<I", mm, base + mid * 8)[0]
                if have == w:
                    return struct.unpack_from("<f", mm, base + mid * 8 + 4)[0] + bo
                if have < w:
                    lo = mid + 1
                else:
                    hi = mid
            return bo
        q_mask = self.q_mask
        while lo < hi:
            mid = (lo + hi) >> 1
            val = struct.unpack_from("<I", mm, base + mid * 4)[0]
            have = val >> 14
            if have == w:
                return self._lut[val & q_mask] + bo
            if have < w:
                lo = mid + 1
            else:
                hi = mid
        return bo

    def _find_ctx(self, key: int) -> int:
        lo = 0
        hi = self.n_ctx
        mm = self._mm
        base = self._ctx_keys_off
        while lo < hi:
            mid = (lo + hi) >> 1
            have = struct.unpack_from("<Q", mm, base + mid * 8)[0]
            if have == key:
                return mid
            if have < key:
                lo = mid + 1
            else:
                hi = mid
        return -1

    def tri_prob_ids(self, w1: int, w2: int, w3: int) -> float:
        p_bi = self.bi_prob_ids(w2, w3)
        ctx = self._find_ctx((w1 << 18) | w2)
        if ctx < 0:
            return p_bi
        mm = self._mm
        if self.float32:
            bo3 = struct.unpack_from("<f", mm, self._ctx_bo_off + ctx * 4)[0]
        else:
            q_bo = struct.unpack_from("<H", mm, self._ctx_bo_off + ctx * 2)[0]
            bo3 = self._lut[q_bo] if q_bo < len(self._lut) else math.exp(-q_bo / 512.0)
        lo, hi = struct.unpack_from("<II", mm, self._ctx_offsets_off + ctx * 4)
        base = self._tri_off
        if self.float32:
            while lo < hi:
                mid = (lo + hi) >> 1
                have = struct.unpack_from("<I", mm, base + mid * 8)[0]
                if have == w3:
                    return struct.unpack_from("<f", mm, base + mid * 8 + 4)[0] + bo3 * p_bi
                if have < w3:
                    lo = mid + 1
                else:
                    hi = mid
            return bo3 * p_bi
        q_mask = self.q_mask
        while lo < hi:
            mid = (lo + hi) >> 1
            val = struct.unpack_from("<I", mm, base + mid * 4)[0]
            have = val >> 14
            if have == w3:
                return self._lut[val & q_mask] + bo3 * p_bi
            if have < w3:
                lo = mid + 1
            else:
                hi = mid
        return bo3 * p_bi

    def score_words(self, words: list[str], include_eos: bool = False,
                    first_word_bigram: SparseBigram | None = None) -> tuple[float, float]:
        """Score a sentence w_1 ... w_k:
          w_1 uses P(w_1 | <s>) (true bigram from first_word_bigram if given, else bi_prob_ids),
          w_2 uses P(w_2 | <s>, w_1),
          w_i uses P(w_i | w_{i-2}, w_{i-1}),
          </s> uses P(</s> | w_{k-1}, w_k) (or P(</s> | <s>, w_1) if k == 1).
        """
        if not words:
            return 0.0, 0.0
        wids = [self.word_id(w) for w in words]
        total = 0.0
        if first_word_bigram is not None:
            total += math.log(first_word_bigram.prob_ids(first_word_bigram.bos, first_word_bigram.word_id(words[0])))
        else:
            total += math.log(self.bi_prob_ids(self.bos, wids[0]))
        prev2 = self.bos
        prev1 = wids[0]
        for wid in wids[1:]:
            total += math.log(self.tri_prob_ids(prev2, prev1, wid))
            prev2, prev1 = prev1, wid
        eos_lp = math.log(self.tri_prob_ids(prev2, prev1, self.eos))
        if include_eos:
            total += eos_lp
        return total, eos_lp


def load_model(path: Path, fallback_bigram: SparseBigram | None = None):
    magic = path.open("rb").read(4)
    if magic == b"MSLM":
        return SparseBigram(path)
    if magic == b"MSTL":
        return TrigramModel(path, fallback_bigram=fallback_bigram)
    raise ValueError(f"unsupported model magic {magic!r} in {path}")


def precompute_features(cases: list[dict], top_n: int, shipped: SparseBigram,
                        model, seg_lex: Lex | None = None,
                        first_word_bi: SparseBigram | None = None,
                        secondary_bi: SparseBigram | None = None) -> tuple[list[dict], list[float]]:
    """Compute per-candidate LM scores and measure per-case rerank latency (ms)."""
    prepared = []
    latencies_ms = []
    is_tri = isinstance(model, TrigramModel)
    for case in cases:
        cands = case["candidates"][:top_n]
        t0 = time.perf_counter()
        feats = []
        for c in cands:
            words = seg_lex.segment(c["text"]) if seg_lex is not None else c["words"]
            s_ship, ship_eos = shipped.score_words(words)
            if is_tri:
                s_new, new_eos = model.score_words(words, first_word_bigram=first_word_bi)
            else:
                s_new, new_eos = model.score_words(words)
            s_sec = secondary_bi.score_words(words)[0] if secondary_bi is not None else 0.0
            n_unk = sum(1 for w in words if model.word_id(w) == model.unk)
            n_single = sum(1 for w in words if len(w) == 1)
            feats.append((
                c["text"],
                c["score"],
                s_ship,
                s_new,
                new_eos,
                ship_eos,
                len(words),
                c["repairs"],
                s_sec,
                n_unk,
                n_single,
            ))
        latencies_ms.append((time.perf_counter() - t0) * 1000.0)
        prepared.append({
            "group": case["group"],
            "mode": case["mode"],
            "text": case["text"],
            "base_top": cands[0]["text"] if cands else "",
            "feats": feats,
        })
    return prepared, latencies_ms


def eval_prepared(prepared: list[dict], mode: str, w_lm: float, w_eos: float = 0.0,
                  w_words: float = 0.0, w_sec: float = 0.0, w_unk: float = 0.0,
                  w_single: float = 0.0, include_holdout: bool = False,
                  repair_guard: bool = True):
    """Score prepared cases with given weights and return summary + examples."""
    stats: dict[str, list[int]] = {}
    fixed: list[tuple[str, str, str, str]] = []
    broken: list[tuple[str, str, str, str]] = []
    for item in prepared:
        g = item["group"]
        if g == "corpus:holdout" and not include_holdout:
            continue
        key = f"{g} | {item['mode']}"
        st = stats.setdefault(key, [0, 0, 0])  # [n, base_ok, new_ok]
        st[0] += 1
        base_ok = item["base_top"] == item["text"]
        if base_ok:
            st[1] += 1
        best_text = ""
        best_score = -1e300
        top_rep = item["feats"][0][7] if item["feats"] else 0
        for text, s_dec, s_ship, s_new, new_eos, ship_eos, n_words, repairs, s_sec, n_unk, n_single in item["feats"]:
            # Respect the recovery-lane invariant (core-zig/src/lexicon.zig):
            # repaired lane candidates are clamped just below top-1 (-0.001) so
            # they sit one pick away without ever displacing a cleaner top-1.
            if repair_guard and repairs > top_rep:
                continue
            extra = w_words * n_words + w_unk * n_unk + w_single * n_single
            if mode == "replace":
                # (S_dec - 0.5 * S_ship) keeps 0.5*S_lex - penalty - repairs;
                # w_lm=0.5 is exact swap of shipped bigram for new LM.
                sc = (s_dec - 0.5 * s_ship) + w_lm * s_new + w_sec * s_sec + w_eos * new_eos + extra
            elif mode == "convex":
                # True convex weight (1 - w_lm - w_sec) * S_lex + w_lm * S_new + w_sec * S_sec - 0.5 * n_words
                # (exact for repairs==0; repairs>0 keeps its repair cost scaled with S_lex).
                s_lex_est = 2.0 * (s_dec - 0.5 * s_ship + 0.5 * n_words)
                sc = (1.0 - w_lm - w_sec) * s_lex_est + w_lm * s_new + w_sec * s_sec - 0.5 * n_words + w_eos * new_eos + extra
            elif mode == "delta":
                sc = s_dec + w_lm * (s_new - s_ship) + w_sec * s_sec + w_eos * new_eos + extra
            elif mode == "add":
                sc = s_dec + w_lm * s_new + w_sec * s_sec + w_eos * new_eos + extra
            elif mode == "shipped_eos":
                sc = s_dec + w_eos * ship_eos + extra
            else:
                raise ValueError(f"unknown mode {mode!r}")
            if sc > best_score:
                best_score = sc
                best_text = text
        new_ok = best_text == item["text"]
        if new_ok:
            st[2] += 1
        if new_ok and not base_ok:
            fixed.append((g, item["mode"], item["text"], item["base_top"]))
        elif base_ok and not new_ok:
            broken.append((g, item["mode"], item["text"], best_text))
    summary = {
        k: {
            "n": n,
            "base_pct": round(100 * b / n, 2),
            "new_pct": round(100 * a / n, 2),
            "delta_pct": round(100 * (a - b) / n, 2),
            "delta_n": a - b,
        }
        for k, (n, b, a) in sorted(stats.items())
    }
    return summary, fixed, broken


def parse_floats(spec: str) -> list[float]:
    return [float(x) for x in spec.split(",") if x.strip()]


def cmd_eval(args: argparse.Namespace) -> int:
    data = json.loads(args.nbest.read_text(encoding="utf-8"))
    cases = data["cases"]
    shipped = SparseBigram(args.shipped)
    model = load_model(args.model, fallback_bigram=shipped) if args.model else shipped
    first_word_bi = SparseBigram(args.first_word_bigram) if args.first_word_bigram else None
    secondary_bi = SparseBigram(args.secondary_bigram) if args.secondary_bigram else None
    seg_lex = Lex(args.seglex) if args.segment == "lex" else None

    prepared, latencies = precompute_features(
        cases, args.top, shipped, model, seg_lex=seg_lex,
        first_word_bi=first_word_bi, secondary_bi=secondary_bi,
    )
    lat_sorted = sorted(latencies)
    n_lat = len(lat_sorted)
    print(
        f"model={args.model or args.shipped} ({model.size_bytes / 1e6:.2f} MB) "
        f"top={args.top} seg={args.segment} | "
        f"rerank ms: mean={sum(lat_sorted)/n_lat:.3f} p50={lat_sorted[n_lat//2]:.3f} "
        f"p95={lat_sorted[min(n_lat-1, int(n_lat*0.95))]:.3f}"
    )

    w_lms = parse_floats(args.w_lm)
    w_eoss = parse_floats(args.w_eos)
    w_wordss = parse_floats(args.w_words)
    w_secs = parse_floats(args.w_sec)
    w_unks = parse_floats(args.w_unk)
    w_singles = parse_floats(args.w_single)

    best_obj = -1e9
    best_cfg = None
    best_res = None
    for w_lm in w_lms:
        for w_sec in w_secs:
            for w_eos in w_eoss:
                for w_words in w_wordss:
                    for w_unk in w_unks:
                        for w_single in w_singles:
                            summary, fixed, broken = eval_prepared(
                                prepared, args.mode, w_lm, w_eos, w_words, w_sec,
                                w_unk=w_unk, w_single=w_single,
                                include_holdout=args.holdout, repair_guard=not args.no_repair_guard,
                            )
                            # Objective on dev+cv-legacy: mean of cv-legacy toned + toneless
                            # (with corpus:dev visible in every row).
                            cv_t = summary["cv-legacy | toned"]["new_pct"]
                            cv_tl = summary["cv-legacy | toneless"]["new_pct"]
                            dev_t = summary["corpus:dev | toned"]["new_pct"]
                            dev_tl = summary["corpus:dev | toneless"]["new_pct"]
                            obj = cv_t + cv_tl + 0.25 * (dev_t + dev_tl)
                            extra_s = ""
                            if w_unk:
                                extra_s += f" w_unk={w_unk:g}"
                            if w_single:
                                extra_s += f" w_1c={w_single:g}"
                            line = (
                                f"w_lm={w_lm:g} w_sec={w_sec:g} w_eos={w_eos:g} w_w={w_words:g}{extra_s} | "
                                f"cv: {cv_t:5.2f}/{cv_tl:5.2f} "
                                f"({summary['cv-legacy | toned']['delta_pct']:+.2f}/{summary['cv-legacy | toneless']['delta_pct']:+.2f}) | "
                                f"dev: {dev_t:5.2f}/{dev_tl:5.2f} "
                                f"({summary['corpus:dev | toned']['delta_pct']:+.2f}/{summary['corpus:dev | toneless']['delta_pct']:+.2f})"
                            )
                            if args.holdout and "corpus:holdout | toned" in summary:
                                ho_t = summary["corpus:holdout | toned"]["new_pct"]
                                ho_tl = summary["corpus:holdout | toneless"]["new_pct"]
                                line += (
                                    f" | holdout: {ho_t:5.2f}/{ho_tl:5.2f} "
                                    f"({summary['corpus:holdout | toned']['delta_pct']:+.2f}/{summary['corpus:holdout | toneless']['delta_pct']:+.2f})"
                                )
                            print(line)
                            if obj > best_obj:
                                best_obj = obj
                                best_cfg = (w_lm, w_sec, w_eos, w_words, w_unk, w_single)
                                best_res = (summary, fixed, broken)

    if args.examples and best_res is not None:
        summary, fixed, broken = best_res
        print(
            f"\nBest config: w_lm={best_cfg[0]} w_sec={best_cfg[1]} w_eos={best_cfg[2]} "
            f"w_words={best_cfg[3]} w_unk={best_cfg[4]} w_single={best_cfg[5]}"
        )
        for mode in ("toned", "toneless"):
            fx = [x for x in fixed if x[1] == mode and x[0] == "cv-legacy"]
            bk = [x for x in broken if x[1] == mode and x[0] == "cv-legacy"]
            print(f"  cv-legacy {mode}: +{len(fx)} fixed / -{len(bk)} broken")
            for _, _, want, old in fx[:args.examples]:
                print(f"    FIXED  {old} -> {want}")
            for _, _, want, bad in bk[:args.examples]:
                print(f"    BROKEN {want} -> {bad}")
    shipped.close()
    if model is not shipped:
        model.close()
    if first_word_bi is not None:
        first_word_bi.close()
    if secondary_bi is not None:
        secondary_bi.close()
    return 0


def main() -> int:
    p = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    sub = p.add_subparsers(dest="cmd", required=True)

    ex = sub.add_parser("exclude", help="write evaluation exclusion list (corpus + cv-legacy)")
    ex.add_argument("--out", type=Path, required=True)

    dp = sub.add_parser("dump", help="dump top-N candidates from misstype-dev --decode --align")
    dp.add_argument("--sets", default="corpus,cv-legacy")
    dp.add_argument("--jobs", type=int, default=8)
    dp.add_argument("--out", type=Path, required=True)

    ev = sub.add_parser("eval", help="evaluate/sweep reranker on cached top-N candidates")
    ev.add_argument("--nbest", type=Path, required=True)
    ev.add_argument("--shipped", type=Path, default=ROOT / "Resources/word_model.bin")
    ev.add_argument("--model", type=Path, help="reranker model (MSLM or MSTL); defaults to --shipped")
    ev.add_argument("--first-word-bigram", type=Path, help="optional true bigram for P(w1 | <s>) with KN trigram")
    ev.add_argument("--secondary-bigram", type=Path, help="optional second bigram for interpolation")
    ev.add_argument("--top", type=int, default=16)
    ev.add_argument("--segment", choices=("align", "lex"), default="align")
    ev.add_argument("--seglex", type=Path, default=DEFAULT_SEGLEX)
    ev.add_argument("--mode", choices=("replace", "convex", "delta", "add", "shipped_eos"), default="convex")
    ev.add_argument("--no-repair-guard", action="store_true", help="allow repaired candidates to beat cleaner top-1")
    ev.add_argument("--w-lm", default="0.5")
    ev.add_argument("--w-sec", default="0.0")
    ev.add_argument("--w-eos", default="0.0")
    ev.add_argument("--w-words", default="0.0")
    ev.add_argument("--w-unk", default="0.0")
    ev.add_argument("--w-single", default="0.0")
    ev.add_argument("--examples", type=int, default=0)
    ev.add_argument("--holdout", action="store_true", help="include corpus:holdout (use only for frozen final eval)")

    args = p.parse_args()
    return {"exclude": cmd_exclude, "dump": cmd_dump, "eval": cmd_eval}[args.cmd](args)


if __name__ == "__main__":
    raise SystemExit(main())
