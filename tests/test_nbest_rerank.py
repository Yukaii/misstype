"""Unit tests for tools/nbest_rerank.py (stdlib-only MSLM/MSTL readers & scoring)."""

import math
import struct
import sys
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
sys.path.insert(0, str(ROOT / "tools"))

import nbest_rerank as nr  # noqa: E402
from word_lm import BOS, EOS, LATIN, UNK, key as fnv64  # noqa: E402


def _make_tiny_mstl(path: Path, float32: bool = False) -> None:
    """Write a valid 5-word MSTL v1 table whose distributions sum to 1."""
    words = sorted([BOS, EOS, UNK, LATIN, "我", "再", "在"], key=fnv64)
    w2i = {w: i for i, w in enumerate(words)}
    n = len(words)
    # Uniform non-BOS unigram distribution.
    p_uni = [0.0 if w == BOS else 1.0 / (n - 1) for w in words]
    # Single bigram (我 -> 再) direct mass 0.5; others back off with bo=1.0.
    w_wo, w_zai, w_at = w2i["我"], w2i["再"], w2i["在"]
    q_half = round(-math.log(0.5) * 512.0)
    d_half = math.exp(-q_half / 512.0) if not float32 else 0.5
    bo_bi = [1.0] * n
    bo_bi[w_wo] = 1.0 - d_half
    bi_offsets = [0] * (n + 1)
    for i in range(w_wo + 1, n + 1):
        bi_offsets[i] = 1
    bi_entry = struct.pack("<If", w_zai, 0.5) if float32 else struct.pack("<I", (w_zai << 14) | q_half)

    # Single trigram (<s>, 我 -> 在) direct mass 0.75 (overrides bigram 我->再).
    ctx_key = (w2i[BOS] << 18) | w_wo
    q_34 = round(-math.log(0.75) * 512.0)
    d_34 = math.exp(-q_34 / 512.0) if not float32 else 0.75
    bo3 = 1.0 - d_34
    q_bo3 = round(-math.log(bo3) * 512.0)
    tri_entry = struct.pack("<If", w_at, 0.75) if float32 else struct.pack("<I", (w_at << 14) | q_34)

    flags = 1 if float32 else 0
    header = struct.pack("<4sIIIIQQd", b"MSTL", (flags << 16) | 1, n, 1, 1, 1, 100, 0.75)
    body = bytearray(header)
    for i, w in enumerate(words):
        body += struct.pack("<Qff", fnv64(w), p_uni[i], bo_bi[i])
    body += struct.pack(f"<{n + 1}I", *bi_offsets)
    body += bi_entry
    body += struct.pack("<Q", ctx_key)
    body += struct.pack("<f", bo3) if float32 else struct.pack("<H", q_bo3)
    body += struct.pack("<II", 0, 1)
    body += tri_entry
    path.write_bytes(bytes(body))


class NBestRerankTests(unittest.TestCase):
    def test_mstl_quantized_and_float32_normalize_and_prefer_trigram(self):
        with tempfile.TemporaryDirectory() as tmp:
            for float32 in (False, True):
                path = Path(tmp) / f"tiny-{float32}.bin"
                _make_tiny_mstl(path, float32=float32)
                m = nr.TrigramModel(path)
                try:
                    self.assertAlmostEqual(sum(m.unigram), 1.0, places=5)
                    w_wo, w_zai, w_at = m.word_id("我"), m.word_id("再"), m.word_id("在")
                    # Bigram distribution sums to 1 and favors 再 after 我.
                    self.assertAlmostEqual(sum(m.bi_prob_ids(w_wo, w) for w in range(m.n)), 1.0, places=3)
                    self.assertGreater(m.bi_prob_ids(w_wo, w_zai), m.bi_prob_ids(w_wo, w_at))
                    # Trigram distribution sums to 1 and overrides to favor 在 after (<s>, 我).
                    self.assertAlmostEqual(sum(m.tri_prob_ids(m.bos, w_wo, w) for w in range(m.n)), 1.0, places=3)
                    self.assertGreater(m.tri_prob_ids(m.bos, w_wo, w_at), m.tri_prob_ids(m.bos, w_wo, w_zai))
                    s_at, _ = m.score_words(["我", "在"])
                    s_zai, _ = m.score_words(["我", "再"])
                    self.assertGreater(s_at, s_zai)
                finally:
                    m.close()

    def test_repair_guard_blocks_clamped_recovery_lane_candidate(self):
        # Recovery lane clamps a shorter repaired candidate to top0 - 0.001.
        prepared = [{
            "group": "cv-legacy",
            "mode": "toneless",
            "text": "與民間合作",
            "base_top": "與民間合作",
            "feats": [
                # (text, s_dec, s_ship, s_new, new_eos, ship_eos, n_words, repairs, s_sec, n_unk, n_single)
                ("與民間合作", -26.750, -21.06, -21.06, -3.0, -3.0, 3, 0, 0.0, 0, 1),
                ("民間合作", -26.751, -16.72, -16.72, -1.0, -1.0, 2, 1, 0.0, 0, 0),
            ],
        }]
        # With repair_guard=True, EOS cannot promote the clamped rep=1 candidate.
        summary_ok, _, broken_ok = nr.eval_prepared(
            prepared, "convex", w_lm=0.5, w_eos=0.5, repair_guard=True
        )
        self.assertEqual(summary_ok["cv-legacy | toneless"]["new_pct"], 100.0)
        self.assertEqual(len(broken_ok), 0)
        # Without repair_guard, the clamped rep=1 candidate wrongly steals top-1.
        summary_bad, _, broken_bad = nr.eval_prepared(
            prepared, "convex", w_lm=0.5, w_eos=0.5, repair_guard=False
        )
        self.assertEqual(summary_bad["cv-legacy | toneless"]["new_pct"], 0.0)
        self.assertEqual(len(broken_bad), 1)

    def test_convex_identity_and_unk_penalty(self):
        prepared = [{
            "group": "cv-legacy",
            "mode": "toned",
            "text": "實體大松",
            "base_top": "實體𡍲松",
            "feats": [
                ("實體𡍲松", -20.0, -10.0, -10.0, -2.0, -2.0, 3, 0, 0.0, 1, 2),
                ("實體大松", -20.4, -10.0, -10.0, -2.0, -2.0, 3, 0, 0.0, 0, 2),
            ],
        }]
        s0, _, _ = nr.eval_prepared(prepared, "convex", w_lm=0.5, w_unk=0.0)
        self.assertEqual(s0["cv-legacy | toned"]["new_pct"], 0.0)
        s1, fixed, _ = nr.eval_prepared(prepared, "convex", w_lm=0.5, w_unk=-1.0)
        self.assertEqual(s1["cv-legacy | toned"]["new_pct"], 100.0)
        self.assertEqual(len(fixed), 1)


if __name__ == "__main__":
    unittest.main()
