"""Synthetic ranking-v1 fixtures. No MLX, source text or learned weights needed."""
from pathlib import Path
import random
import sys
import unittest

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "tools"))
from ranking_eval import pairs
from ranking_split import MODES, NEIGHBORS, TONE_KEYS, source, variants, windows


class RankingTrialTests(unittest.TestCase):
    def test_domain_and_window_boundaries(self):
        self.assertEqual(source("news.example.com.tw"), source("a.example.com.tw"))
        self.assertNotEqual(source("example.com.tw"), source("another.com.tw"))
        self.assertEqual(source("a.b.example.tw"), "example.tw")
        self.assertEqual(windows("abcdefg") & windows("xbcdefgh"), {"bcdefg"})
        self.assertEqual(windows("abc"), {"abc"})

    def test_same_physical_edit_with_and_without_tones(self):
        remove = str.maketrans("", "", "".join(TONE_KEYS))
        for seed in range(12):
            rows = variants("ㄋㄧˇ ㄏㄠˇ ㄐㄧㄣ ㄊㄧㄢ ㄒㄧㄥ ㄑㄧˊ", random.Random(seed))
            self.assertEqual(len(rows), 15)
            clean = rows["bare/clean"]
            for mode in MODES:
                for edit in ("clean", "neighbor", "delete", "transpose"):
                    self.assertEqual(rows[mode + "/" + edit].translate(remove), rows["bare/" + edit])
                self.assertEqual(rows[mode + "/wrong"].translate(remove), clean)
                self.assertNotEqual(rows[mode + "/wrong"], rows[mode + "/clean"])
            self.assertEqual(len(rows["bare/wrong"]), len(clean) + 1)
            self.assertEqual(len(rows["bare/delete"]), len(clean) - 1)
            changes = [(x, y) for x, y in zip(clean, rows["bare/neighbor"], strict=True) if x != y]
            self.assertEqual(len(changes), 1)
            x, y = changes[0]
            self.assertIn(y, NEIGHBORS[x])
            self.assertTrue(any(clean[:i] + clean[i:i+2][::-1] + clean[i+2:] == rows["bare/transpose"]
                                for i in range(len(clean) - 1)))

    def test_exact_mcnemar(self):
        self.assertEqual(pairs([True], [True]), "0/0 p=1")
        self.assertEqual(pairs([False] * 4, [True] * 4), "4/0 p=0.125")
        self.assertEqual(pairs([False] * 3 + [True], [True] * 3 + [False]), "3/1 p=0.625")
