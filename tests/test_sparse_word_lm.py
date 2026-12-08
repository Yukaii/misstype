from pathlib import Path
import struct
import sys
import unittest

sys.path.insert(0,str(Path(__file__).resolve().parents[1]/'tools'))
from word_lm import key,BOS,EOS,UNK
from prune_word_lm import export


class SparseModelTests(unittest.TestCase):
    def setUp(self):
        self.words=sorted([(key('你'),1,1,1),(key('妳'),9,9,1),
                          (key(BOS),0,10,2),(key(EOS),10,0,0),(key(UNK),0,0,0)])

    def test_removed_mass_goes_to_unigram_not_zero(self):
        data=export(self.words,[(key(BOS),key('妳'),9)],20)
        n=struct.unpack_from('<I',data,8)[0]
        records={h:(p,b) for h,p,b in (struct.unpack_from('<Qff',data,32+i*16) for i in range(n))}
        self.assertAlmostEqual(sum(p for p,_ in records.values()),1,places=6)
        self.assertAlmostEqual(records[key(BOS)][1],.175,places=6)
        self.assertEqual(records[key('你')][1],1)
        self.assertAlmostEqual(struct.unpack_from('<f',data,len(data)-4)[0],.825,places=6)

    def test_unigram_only_is_a_valid_backoff_distribution(self):
        data=export(self.words,[],20)
        self.assertEqual(len(data),32+len(self.words)*16)
        for i in range(len(self.words)):
            self.assertEqual(struct.unpack_from('<f',data,32+i*16+12)[0],1)

    def test_invalid_duplicates_or_excess_mass_rejected(self):
        with self.assertRaises(ValueError):
            export(self.words,[(key(BOS),key('妳'),9)]*2,20)
        with self.assertRaises(ValueError):
            export(self.words,[(key(BOS),key('妳'),20)],20)


def _numpy():
    try:
        import numpy  # noqa: F401
        return True
    except ImportError:
        return False


@unittest.skipUnless(_numpy(), 'numpy not installed (prune_word_lm --lower/--weights path)')
class SmoothedExportTests(unittest.TestCase):
    """The numpy path of prune_word_lm: weighted sources, Kneser-Ney lower order."""

    def build(self, directory, name, uni, pairs):
        import json, hashlib
        from collections import Counter
        import word_lm
        data = word_lm.export(['好', '你', '們'], Counter(uni), Counter(pairs))
        path = Path(directory) / name
        path.write_bytes(data)
        path.with_suffix('.json').write_text(json.dumps({
            'model_sha256': hashlib.sha256(data).hexdigest(), 'target_tokens': sum(uni.values()),
            'pairs': len(pairs), 'lexicon_sha256': '', 'extra_lexicons': {}, 'excluded_sentences': 0}))
        return path

    def corpus(self, directory):
        # 好 follows three different words, 們 only 你 (but more often).
        uni = {'好': 3, '你': 5, '們': 4, EOS: 6}
        pairs = {(BOS, '你'): 5, (BOS, '好'): 1, ('你', '們'): 4, ('你', '好'): 1, ('們', '好'): 1,
                 ('們', EOS): 3, ('好', EOS): 3}
        return self.build(directory, 'full.bin', uni, pairs)

    def test_kn_lower_order_counts_distinct_histories(self):
        import tempfile
        import numpy as np
        from prune_word_lm import smoothed
        with tempfile.TemporaryDirectory() as d:
            path = self.corpus(d)
            hashes, kn, *_ = smoothed([path], [1.0], lower='kn', delta=0)
            hashes, ml, *_ = smoothed([path], [1.0], lower='ml')
        i = {int(h): k for k, h in enumerate(hashes)}
        self.assertAlmostEqual(float(kn.sum()), 1, places=9)
        self.assertEqual(float(kn[i[key(BOS)]]), 0)
        self.assertLess(ml[i[key('好')]], ml[i[key('們')]])  # 們 is more frequent
        self.assertGreater(kn[i[key('好')]], kn[i[key('們')]])  # 好 follows more words

    def test_abs_ml_path_matches_legacy_export(self):
        import tempfile, struct as st
        import numpy as np
        from prune_word_lm import smoothed, export_smoothed, export as legacy
        with tempfile.TemporaryDirectory() as d:
            path = self.corpus(d)
            data = path.read_bytes()
            n, m = st.unpack_from('<II', data, 8)
            words = [st.unpack_from('<QIII', data, 32 + k * 20) for k in range(n)]
            pairs = [st.unpack_from('<QQI', data, 32 + n * 20 + k * 20) for k in range(m)]
            hashes, low, h, t, c, direct, *_ , tokens = smoothed([path], [1.0])
        keep = direct > 0
        new = export_smoothed(hashes, low, h[keep], t[keep], direct[keep], .75, tokens)
        old = legacy(words, [p for p in pairs if p[2] > .75], sum(w[1] for w in words))
        self.assertEqual(new, old)

    def test_weights_scale_a_source(self):
        import tempfile
        from prune_word_lm import smoothed
        with tempfile.TemporaryDirectory() as d:
            path = self.corpus(d)
            *_, tokens_one = smoothed([path], [1.0])
            *_, tokens_two = smoothed([path, path], [1.0, .5])
        self.assertAlmostEqual(tokens_two, 1.5 * tokens_one)

    def test_drop_unk_pairs_keeps_no_pair_to_unk(self):
        import tempfile, struct as st
        from types import SimpleNamespace
        from prune_word_lm import prune_smoothed
        uni = {'你': 3, UNK: 3, EOS: 6}
        pairs = {(BOS, '你'): 3, (BOS, UNK): 3, ('你', EOS): 3, (UNK, EOS): 3}
        with tempfile.TemporaryDirectory() as d:
            import json, hashlib
            from collections import Counter
            import word_lm
            data = word_lm.export(['你'], Counter(uni), Counter(pairs))
            path = Path(d) / 'full.bin'
            path.write_bytes(data)
            path.with_suffix('.json').write_text(json.dumps({
                'model_sha256': hashlib.sha256(data).hexdigest(), 'target_tokens': 12, 'pairs': 4,
                'lexicon_sha256': '', 'extra_lexicons': {}, 'excluded_sentences': 0}))
            for drop, expected in ((False, 4), (True, 3)):
                args = SimpleNamespace(source=[path], weights=None, discounts='abs', lower='kn', mix=.5, kn_delta=1.0,
                                       rank='gain', format='v1', out=Path(d) / 'out', tag=f'drop{drop}',
                                       drop_unk_pairs=drop, symbols_ml=False)
                prune_smoothed(args, [10])
                out = (Path(d) / 'out' / f'drop{drop}-10.bin').read_bytes()
                n, m = st.unpack_from('<II', out, 8)
                self.assertEqual(m, expected)
                ids = sorted(st.unpack_from('<Q', out, 32 + i * 16)[0] for i in range(n))
                targets = {st.unpack_from('<IIf', out, 32 + n * 16 + i * 12)[1] for i in range(m)}
                self.assertEqual(ids.index(key(UNK)) in targets, not drop)
