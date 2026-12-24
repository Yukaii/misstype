"""tools/mix_word_lm.py insert_words: vocabulary extension keeps every table consistent."""
import sys
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "tools"))


def _numpy():
    try:
        import numpy  # noqa: F401
        return True
    except ImportError:
        return False


@unittest.skipUnless(_numpy(), "numpy not installed")
class InsertWordsTest(unittest.TestCase):
    def test_remaps_ids_and_keeps_rows(self):
        import numpy as np
        import mix_word_lm as m

        dt = np.dtype([("h", "<u8"), ("p", "<f4"), ("b", "<f4")])
        words = np.zeros(3, dtype=dt)
        words["h"] = [10, 20, 30]
        words["p"] = [0.0, 0.6, 0.4]
        words["b"] = [0.5, 0.7, 0.9]
        q = lambda w, v: (w << m.Q_BITS) | v  # noqa: E731
        # bigram rows: 0 -> {1, 2}, 2 -> {1}
        bi_off = np.array([0, 2, 2, 3], dtype="<u4")
        bi = np.array([q(1, 5), q(2, 6), q(1, 7)], dtype="<u4")
        # trigram: contexts (w1=0, w2=2) -> {1}, (w1=2, w2=1) -> {0, 2}
        w1 = np.array([0, 1, 1, 2], dtype="<u4")
        w2 = np.array([q(2, 3), q(1, 4)], dtype="<u4")
        ctx = np.array([0, 1, 3], dtype="<u4")
        tri = np.array([q(1, 8), q(0, 9), q(2, 11)], dtype="<u4")
        tail = w1.tobytes() + w2.tobytes() + ctx.tobytes() + tri.tobytes() + b"MSNM"
        out, nb_off, nb, ntail, is_new = m.insert_words(words, bi_off, bi, tail, 2, 3, {15, 25, 20})
        # 20 already exists; 15 and 25 are new -> order 10, 15, 20, 25, 30
        self.assertEqual(out["h"].tolist(), [10, 15, 20, 25, 30])
        self.assertEqual(is_new.tolist(), [False, True, False, True, False])
        self.assertEqual(out["p"].tolist()[2], np.float32(0.6))
        self.assertEqual(out["b"].tolist()[1], 1.0)
        old_to_new = {0: 0, 1: 2, 2: 4}
        self.assertEqual(nb_off.tolist(), [0, 2, 2, 2, 2, 3])
        self.assertEqual([int(x) >> m.Q_BITS for x in nb], [2, 4, 2])
        self.assertEqual([int(x) & m.Q_MASK for x in nb], [5, 6, 7])
        n = 5
        nw1 = np.frombuffer(ntail, "<u4", n + 1, 0)
        self.assertEqual(nw1.tolist(), [0, 1, 1, 1, 1, 2])
        nw2 = np.frombuffer(ntail, "<u4", 2, (n + 1) * 4)
        self.assertEqual([int(x) >> m.Q_BITS for x in nw2], [old_to_new[2], old_to_new[1]])
        ntri = np.frombuffer(ntail, "<u4", 3, (n + 1) * 4 + 2 * 4 + 3 * 4)
        self.assertEqual([int(x) >> m.Q_BITS for x in ntri], [2, 0, 4])
        self.assertEqual([int(x) & m.Q_MASK for x in ntri], [8, 9, 11])
        self.assertTrue(ntail.endswith(b"MSNM"))


if __name__ == "__main__":
    unittest.main()
