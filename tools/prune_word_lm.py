"""Export a fixed-budget sparse model from full MWLM counts (no new corpus).

MSLM v1: same 32-byte header; word records <Qff> hash, unigram probability,
backoff mass; sorted pair records <IIf> history ID, target ID, direct mass.
All unigram vocabulary is retained. Removed discounted pair mass backs off.
This count-ranked pilot is not Stolcke's entropy-pruning algorithm.

The word record's unigram field is whatever distribution the pruned pairs
back off to, so the lower order can change with no format or runtime change.
`--lower kn` (2026-12-08, the shipped model) backs off to the Kneser-Ney
continuation probability N1+(., w) / N1+(., .) instead of add-one unigram
frequency, and `--source A --source B --weights 1,0.6` sums the counts of
`word_lm.py --split-converted` outputs with converted documents weighted
down. These options take the numpy path (`prune_smoothed`); without them the
original pure-Python path runs, and abs + ml through numpy is bit-identical.
"""
import argparse
import gzip
import hashlib
import heapq
import json
import math
import mmap
from pathlib import Path
import struct


def export(words, pairs, tokens, discount=.75):
    from word_lm import key, BOS, EOS, UNK
    if not 0 < discount < 1 or sum(row[1] for row in words) != tokens:
        raise ValueError('invalid full-model counts')
    if any(words[i-1][0] >= words[i][0] for i in range(1,len(words))):
        raise ValueError('vocabulary hashes not unique and sorted')
    ids = {h: i for i, (h, _, _, _) in enumerate(words)}
    if not {key(BOS),key(EOS),key(UNK)} <= ids.keys():raise ValueError('missing special symbols')
    if len({(h,w) for h,w,_ in pairs}) != len(pairs):raise ValueError('duplicate retained pair')
    mass = [0.0] * len(words)
    records = []
    for h, w, count in sorted(pairs):
        hi, wi = ids[h], ids[w]
        if count <= discount or words[hi][2] == 0 or w == key(BOS):raise ValueError('invalid retained pair')
        direct = (count-discount) / words[hi][2]
        mass[hi] += direct
        records.append((hi, wi, direct))
    data = bytearray(struct.pack('<4sIIIQd', b'MSLM', 1, len(words), len(records), tokens, discount))
    if any(m >= 1 for m in mass):raise ValueError('retained mass leaves no backoff')
    # BOS is a context only, not a target in the smoothed vocabulary.
    from word_lm import key, BOS
    bos = key(BOS)
    for i, (h, count, _, _) in enumerate(words):
        unigram = 0 if h == bos else (count+1) / (tokens+len(words)-1)
        data.extend(struct.pack('<Qff', h, unigram, 1-mass[i]))
    for row in records:
        data.extend(struct.pack('<IIf', *row))
    return bytes(data)


# Packed pairs: v2 17-bit target + 15-bit q in 1/1024-nat steps; v3 (for
# vocabularies over 2**17) 18-bit target + 14-bit q in 1/512-nat steps.
PACKING = {2: (17, 1 / 1024), 3: (18, 1 / 512)}
STEP = PACKING[2][1]


def compact(v1, version=None):
    """MSLM v1 -> v2/v3 (4 bytes per pair instead of 12; v3 when n > 2**17).

    v2: the v1 header with version 2; the same 16-byte word records, with
    each backoff recomputed from the quantized pairs so every distribution
    still sums to 1; (n + 1) u32 row offsets by history ID; then one u32 per
    pair, `target << 15 | q`, sorted within each row, where the direct mass
    is exp(-q * STEP).
    """
    magic, source_version, n, m, tokens, discount = struct.unpack_from('<4sIIIQd', v1)
    if (magic, source_version) != (b'MSLM', 1) or len(v1) != 32 + n * 16 + m * 12:
        raise ValueError('not an MSLM v1 model')
    version = version or (2 if n <= 1 << 17 else 3)
    target_bits, step = PACKING[version]
    q_bits = 32 - target_bits
    if n > 1 << target_bits:
        raise ValueError(f'vocabulary too large for {target_bits}-bit target IDs')
    words = [list(struct.unpack_from('<Qff', v1, 32 + i * 16)) for i in range(n)]
    mass = [0.0] * n
    offsets = [0] * (n + 1)
    packed = bytearray()
    for hi, wi, direct in struct.iter_unpack('<IIf', memoryview(v1)[32 + n * 16:]):
        q = min((1 << q_bits) - 1, round(-math.log(direct) / step))
        mass[hi] += math.exp(-q * step)
        offsets[hi + 1] += 1
        packed += struct.pack('<I', wi << q_bits | q)
    for i in range(n):
        offsets[i + 1] += offsets[i]
        if mass[i] >= 1:
            raise ValueError('quantized mass leaves no backoff')
        words[i][2] = 1 - mass[i]
    data = bytearray(struct.pack('<4sIIIQd', b'MSLM', version, n, m, tokens, discount))
    for row in words:
        data += struct.pack('<Qff', *row)
    data += struct.pack(f'<{n + 1}I', *offsets)
    return bytes(data + packed)


def load_counts(path):
    """A full MWLM model as numpy arrays: word records (hash-sorted) and pairs."""
    import numpy as np
    data = np.fromfile(path, dtype=np.uint8)
    magic, version, n, m, tokens, _ = struct.unpack_from('<4sIIIQd', data.tobytes()[:32])
    if (magic, version) != (b'MWLM', 1) or len(data) != 32 + (n + m) * 20:
        raise ValueError(f'invalid full model: {path}')
    words = np.frombuffer(data, dtype=[('h', '<u8'), ('uni', '<u4'), ('out', '<u4'), ('distinct', '<u4')],
                          count=n, offset=32)
    pairs = np.frombuffer(data, dtype=[('h', '<u8'), ('w', '<u8'), ('c', '<u4')], count=m, offset=32 + n * 20)
    return words, pairs, tokens


def smoothed(sources, weights, discounts='abs', lower='ml', mix=.5, delta=1.0, symbols_ml=False):
    """Weighted counts of several full models (e.g. native and converted
    documents) -> (hashes, lower-order distribution, pair arrays h-index,
    w-index, count, full-model direct mass, discount used, gain base).

    discounts: `abs` one discount (DISCOUNT_ABS) for every pair, the
    2026-10-14 pilot; `mkn` modified Kneser-Ney D1, D2, D3+ from the
    count-of-counts of the combined counts (Chen & Goodman 1998).
    lower: `ml` add-one unigram (as before); `kn` continuation probability,
    N1+(., w) distinct histories per target plus `delta`, so a word seen
    after many different words gets the backoff mass, not one seen often
    after a few; `mix`: `mix` * kn + (1 - mix) * ml.
    """
    import numpy as np
    from word_lm import key, BOS
    loaded = [load_counts(path) for path in sources]
    hashes = loaded[0][0]['h']
    if any(not np.array_equal(words['h'], hashes) for words, _, _ in loaded):
        raise ValueError('sources differ in vocabulary')
    n = len(hashes)
    uni = sum(w * words['uni'].astype(np.float64) for w, (words, _, _) in zip(weights, loaded))
    h = np.concatenate([np.searchsorted(hashes, pairs['h']) for _, pairs, _ in loaded])
    t = np.concatenate([np.searchsorted(hashes, pairs['w']) for _, pairs, _ in loaded])
    c = np.concatenate([w * pairs['c'].astype(np.float64) for w, (_, pairs, _) in zip(weights, loaded)])
    del loaded
    pair_id = h.astype(np.int64) * n + t
    order = np.argsort(pair_id, kind='stable')
    pair_id, c = pair_id[order], c[order]
    starts = np.flatnonzero(np.r_[True, pair_id[1:] != pair_id[:-1]])
    c = np.add.reduceat(c, starts)
    pair_id = pair_id[starts]
    h, t = (pair_id // n).astype(np.int64), (pair_id % n).astype(np.int64)
    del pair_id, order, starts
    keep = c > 0
    h, t, c = h[keep], t[keep], c[keep]
    bos = int(np.searchsorted(hashes, key(BOS)))
    if discounts == 'abs':
        d = np.full(4, DISCOUNT_ABS)
    else:
        r = np.rint(c)
        n1, n2, n3, n4 = (np.count_nonzero(r == k) for k in (1, 2, 3, 4))
        y = n1 / (n1 + 2 * n2)
        d = np.array([0, 1 - 2 * y * n2 / n1, 2 - 3 * y * n3 / n2, 3 - 4 * y * n4 / n3])
    disc = np.where(c < 1.5, d[1], np.where(c < 2.5, d[2], d[3]))
    outgoing = np.bincount(h, weights=c, minlength=n)
    direct = np.maximum(c - disc, 0) / outgoing[h]
    # Full-model backoff mass: what discounting removed from each history.
    removed = np.bincount(h, weights=np.minimum(disc, c), minlength=n)
    backoff = np.divide(removed, outgoing, out=np.ones(n), where=outgoing > 0)
    tokens = uni.sum()
    ml = (uni + 1) / (tokens + n - 1)
    ml[bos] = 0
    cont = np.bincount(t, weights=np.minimum(c, 1), minlength=n) + delta
    cont[bos] = 0
    cont /= cont.sum()
    low = {'ml': ml, 'kn': cont, 'mix': mix * cont + (1 - mix) * ml}[lower]
    if lower != 'ml' and symbols_ml:
        # </s>, <unk> and <latin> are events, not words a history continues:
        # they keep their frequency share (P(</s> | w) drives the committed
        # context's boundary mix), real words share the rest by continuation.
        from word_lm import EOS, UNK, LATIN
        special = np.isin(hashes, np.array([key(s) for s in (EOS, UNK, LATIN)], dtype=np.uint64))
        low = low.copy()
        low[~special] *= (1 - ml[special].sum()) / low[~special].sum()
        low[special] = ml[special]
    return hashes, low, h, t, c, direct, backoff, d, tokens


def export_smoothed(hashes, low, kept_h, kept_t, kept_direct, header_discount, tokens):
    """MSLM v1 bytes from a lower-order distribution and retained pairs."""
    import numpy as np
    n = len(hashes)
    order = np.lexsort((kept_t, kept_h))
    kept_h, kept_t, kept_direct = kept_h[order], kept_t[order], kept_direct[order]
    mass = np.bincount(kept_h, weights=kept_direct, minlength=n)  # float64, as export()
    if (mass >= 1).any():
        raise ValueError('retained mass leaves no backoff')
    words = np.empty(n, dtype=[('h', '<u8'), ('p', '<f4'), ('b', '<f4')])
    words['h'], words['p'], words['b'] = hashes, low, 1 - mass
    records = np.empty(len(kept_h), dtype=[('h', '<u4'), ('w', '<u4'), ('d', '<f4')])
    records['h'], records['w'], records['d'] = kept_h, kept_t, kept_direct
    header = struct.pack('<4sIIIQd', b'MSLM', 1, n, len(records), int(round(tokens)), header_discount)
    return header + words.tobytes() + records.tobytes()


DISCOUNT_ABS = .75


def prune_smoothed(args, budgets):
    """--weights / --discounts / --lower: the numpy path (needs numpy)."""
    import numpy as np
    weights = [float(w) for w in args.weights.split(',')] if args.weights else [1.0] * len(args.source)
    if len(weights) != len(args.source):
        raise ValueError('one weight per --source')
    manifests = []
    for path in args.source:
        manifest = json.loads(path.with_suffix('.json').read_text())
        if hashlib.file_digest(path.open('rb'), 'sha256').hexdigest() != manifest['model_sha256']:
            raise ValueError(f'source model hash mismatch: {path}')
        manifests.append(manifest)
    hashes, low, h, t, c, direct, backoff, d, tokens = smoothed(
        args.source, weights, args.discounts, args.lower, args.mix, args.kn_delta, args.symbols_ml)
    keep = direct > 0
    if args.drop_unk_pairs:
        # <unk> stands for every unknown word at once; pairs to it make any
        # out-of-vocabulary character as likely as the whole class.
        from word_lm import key as word_key, UNK
        keep &= hashes[t] != np.uint64(word_key(UNK))
    h, t, c, direct = h[keep], t[keep], c[keep], direct[keep]
    if args.rank == 'count':
        score = c
    else:
        base = backoff[h] * low[t]
        score = c * np.log((direct + base) / base)
    # Highest score first; ties by history then target hash, as the heap path.
    order = np.lexsort((hashes[t], hashes[h], -score))
    args.out.mkdir(parents=True, exist_ok=True)
    tag = args.tag or f'{args.rank}-{args.discounts}-{args.lower}'
    for budget in budgets:
        kept = order[:budget]
        header_discount = DISCOUNT_ABS if args.discounts == 'abs' else float(d[1])
        binary = export_smoothed(hashes, low, h[kept], t[kept], direct[kept], header_discount, tokens)
        if args.format == 'v2':
            binary = compact(binary)
        path = args.out / f'{tag}-{budget}{"" if args.format == "v1" else "-v2"}.bin'
        path.write_bytes(binary)
        meta = {'format': 'MSLM-v%d' % struct.unpack_from('<I', binary, 4)[0],
                'sources': [{'model_sha256': m['model_sha256'], 'documents': m.get('documents', 'all'),
                             'weight': w, 'target_tokens': m['target_tokens'], 'pairs': m['pairs']}
                            for m, w in zip(manifests, weights)],
                'lexicon_sha256': manifests[0]['lexicon_sha256'], 'extra_lexicons': manifests[0]['extra_lexicons'],
                'excluded_sentences': manifests[0]['excluded_sentences'],
                'discounts': args.discounts, 'discount_values': [round(float(x), 6) for x in d[1:]],
                'lower_order': args.lower, 'unk_pairs': not args.drop_unk_pairs, 'symbols_ml': args.symbols_ml, **({'mix': args.mix} if args.lower == 'mix' else {}),
                **({'kn_delta': args.kn_delta} if args.lower != 'ml' else {}),
                'vocabulary': len(hashes), 'weighted_tokens': round(float(tokens), 1),
                'pairs': int(len(kept)), 'source_pairs': int(len(h)), 'pair_budget': budget,
                'pruning': 'highest count' if args.rank == 'count' else
                           'highest count-weighted log gain over backoff to the lower order, hash order breaks ties',
                'model_sha256': hashlib.sha256(binary).hexdigest(), 'bytes': len(binary)}
        path.with_suffix('.json').write_text(json.dumps(meta, indent=2) + '\n')
        print(json.dumps(meta), flush=True)


def main():
    p=argparse.ArgumentParser(description=__doc__)
    p.add_argument('--source', type=Path, action='append',
                   help='full MWLM model (default .cache/wordlm/pilot.bin); repeat with --weights to combine '
                        'word_lm.py --split-converted outputs')
    p.add_argument('--weights', help='comma list, one per --source: counts are summed as weight * count')
    p.add_argument('--discounts', choices=('abs', 'mkn'), default='abs',
                   help='abs: one discount of 0.75; mkn: modified Kneser-Ney D1/D2/D3+ (numpy path)')
    p.add_argument('--lower', choices=('ml', 'kn', 'mix'), default='ml',
                   help='backoff distribution: ml add-one unigram; kn continuation N1+(., w); mix of both')
    p.add_argument('--mix', type=float, default=.5, help='kn share of --lower mix')
    p.add_argument('--kn-delta', type=float, default=1.0, help='pseudo-count added to every N1+(., w)')
    p.add_argument('--tag', help='output name prefix (numpy path)')
    p.add_argument('--symbols-ml', action='store_true',
                   help='with --lower kn/mix: </s>, <unk>, <latin> keep their add-one frequency share (numpy path)')
    p.add_argument('--drop-unk-pairs', action='store_true',
                   help='retain no (history, <unk>) pair: unknown words get only the lower order (numpy path)')
    p.add_argument('--out', type=Path, default=Path('.cache/wordlm/sparse'))
    p.add_argument('--rank', choices=('count', 'gain'), default='count',
                   help='count: highest pair count (2026-10-14 pilot); gain: c(h,w) * ln(P(w|h) / backoff-only '
                        'P(w|h)), the count-weighted log-probability a pair adds over backoff (a cheap '
                        'stand-in for relative-entropy pruning)')
    p.add_argument('--budgets', default='50000,200000', help='comma list of retained pair counts')
    p.add_argument('--format', choices=('v1', 'v2'), default='v1',
                   help='v1: float32 pairs, 12 bytes each; v2: quantized, 4 bytes each (see compact)')
    args=p.parse_args()
    budgets=sorted(int(b) for b in args.budgets.split(','))
    args.source=args.source or [Path('.cache/wordlm/pilot.bin')]
    if len(args.source)>1 or args.weights or args.discounts!='abs' or args.lower!='ml' or args.tag or args.drop_unk_pairs or args.symbols_ml:
        return prune_smoothed(args,budgets)
    args.source=args.source[0]
    manifest=json.loads(args.source.with_suffix('.json').read_text())
    actual=hashlib.file_digest(args.source.open('rb'),'sha256').hexdigest()
    if actual!=manifest['model_sha256']:raise ValueError('source model hash mismatch')
    with args.source.open('rb') as f, mmap.mmap(f.fileno(),0,access=mmap.ACCESS_READ) as data:
        magic,version,n,m,tokens,discount=struct.unpack_from('<4sIIIQd',data)
        if (magic,version)!=(b'MWLM',1) or len(data)!=32+(n+m)*20:raise ValueError('invalid full model')
        words=[struct.unpack_from('<QIII',data,32+i*20) for i in range(n)]
        records={h:(u,o,d) for h,u,o,d in words}
        vocabulary=len(words)
        heap=[]
        for h,w,c in struct.iter_unpack('<QQI',memoryview(data)[32+n*20:]):
            if c<=discount:continue  # nothing left after discounting: the pair is pure backoff
            if args.rank=='count':
                score=c
            else:
                _,outgoing,distinct=records[h]
                unigram=(records[w][0]+1)/(tokens+vocabulary-1)
                backoff=discount*distinct/outgoing*unigram
                score=c*math.log(((c-discount)/outgoing+backoff)/backoff)
            item=(score,-h,-w,c)
            if len(heap)<budgets[-1]:heapq.heappush(heap,item)
            elif item>heap[0]:heapq.heapreplace(heap,item)
        ranked=sorted(heap,reverse=True)
        args.out.mkdir(parents=True,exist_ok=True)
        for budget in budgets:
            kept=[(-h,-w,c) for _,h,w,c in ranked[:budget]]
            binary=export(words,kept,tokens,discount)
            if args.format=='v2':binary=compact(binary)
            suffix='' if args.format=='v1' else '-v2'
            path=args.out/(f'pairs-{budget}{suffix}.bin' if args.rank=='count' else f'{args.rank}-{budget}{suffix}.bin')
            path.write_bytes(binary)
            compressed=gzip.compress(binary,compresslevel=9,mtime=0)
            path.with_suffix('.bin.gz').write_bytes(compressed)
            meta={**manifest,'format':'MSLM-v%d'%struct.unpack_from('<I',binary,4)[0],'source_model_sha256':actual,
                  'pairs':len(kept),'source_pairs':manifest['pairs'],
                  'pruning':('highest count' if args.rank=='count' else 'highest count-weighted log gain over backoff')
                             +', hash order breaks ties','retained_pairs':len(kept),
                  'pair_budget':budget,
                  'probability_precision':'float32' if args.format=='v1' else f'ln steps of {STEP} nat',
                  'model_sha256':hashlib.sha256(binary).hexdigest(),'bytes':len(binary),
                  'gzip_bytes':len(compressed)}
            path.with_suffix('.json').write_text(json.dumps(meta,indent=2)+'\n')
            print(json.dumps(meta),flush=True)


if __name__=='__main__':main()
