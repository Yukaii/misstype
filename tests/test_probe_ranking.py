"""Synthetic cases for alignment taxonomy and the local-context diagnostic."""
import sys
import unittest
from unittest.mock import patch
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "tools"))
from probe_ranking import category, local_window  # noqa: E402
from probe_teacher import eligible  # noqa: E402


def candidate(words, repairs=0, score=0):
    return dict(words=words, text="".join(words), repairs=repairs, score=score)


class ProbeTests(unittest.TestCase):
    def test_mutually_exclusive(self):
        for reference, winner, label in [
            (["臺北"], ["台", "北"], "臺台"),
            (["妳", "好"], ["你好"], "pronoun"),
            (["寫", "得"], ["寫", "的"], "particle"),
            (["做", "菜"], ["座財"], "boundary"),
            (["做菜"], ["座財"], "multi"),
            (["做菜"], ["坐菜"], "single"),
            (["做菜"], ["座"], "length"),
        ]:
            self.assertEqual(category(candidate(reference), candidate(winner)), label)
        self.assertEqual(category(candidate(["我"]), candidate(["握"], 1)), "single+repair")

    @patch("probe_ranking.keys_for")
    def test_clip_by_word_not_character(self, encode):
        gold = candidate(["他", "今天", "要", "買", "十", "個", "梨"])
        wrong = candidate(["他", "今天", "要", "賣", "十", "個", "梨"])
        row = dict(mode="toneless", text=gold["text"], reading="ㄊㄚ ㄐㄧㄣ ㄊㄧㄢ ㄧㄠˋ ㄇㄞˇ ㄕˊ ㄍㄜ˙ ㄌㄧˊ")
        self.assertEqual(local_window(row, gold, wrong)[1:], ("今天要買十個", "今天要賣十個"))

        encode.assert_called_once_with("ㄐㄧㄣ ㄊㄧㄢ ㄧㄠˋ ㄇㄞˇ ㄕˊ ㄍㄜ˙", False)

    def test_teacher_budget(self):
        candidates = [candidate(["好"]), candidate(["號"], 1), candidate(["好啊"]),
                      candidate(["豪"], score=-3.2), candidate(["浩"], score=-3.3),
                      candidate(["耗"], score=-3.3)]
        self.assertEqual(eligible(candidates), [0, 3])
