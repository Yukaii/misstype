"""Seeded forgiving-input probe on the corpus and first 1,000 cv-legacy rows.

Reuse the earlier public development probe's keyboard edits. partial_25 keeps
a quarter of the tones. Reset the random stream for each condition. Use the
same resources and model environment as first_choice_eval.
"""
import random
from concurrent.futures import ThreadPoolExecutor

from cursor_replay import TONE_TO_KEY, ZHUYIN_TO_KEY, load_reverse_lexicon, split_tone
from first_choice_eval import decode_chunk, load_corpus, load_cv_legacy

# QWERTY Zhuyin neighbors (matches keyboard.zig distance < 1.3)
ROWS = ["1234567890-", "qwertyuiop", "asdfghjkl;", "zxcvbnm,./"]
SHIFTS = [0.0, 0.25, 0.5, 0.75]
SYMBOL_KEYS = set("1qaz2wsxedcrfvtgbyhnujm8ik,9ol.0p;/-5")
TONE_KEYS = [" ", "6", "3", "4", "7"]
PHONETIC = {
    "u": "jm", "j": "um", "m": "uj",
    "5": "y", "y": "5", "t": "h", "h": "t",
    "g": "n", "n": "g", "s": "x", "x": "s",
    "0": ";", ";": "0", "p": "/", "/": "p",
}


def build_neighbors():
    pos = {}
    for r, row in enumerate(ROWS):
        for c, ch in enumerate(row):
            pos[ch] = (c + SHIFTS[r], float(r))
    nb = {}
    for k, (x1, y1) in pos.items():
        if k not in SYMBOL_KEYS:
            continue
        adj = []
        for o, (x2, y2) in pos.items():
            if o == k or o not in SYMBOL_KEYS:
                continue
            d = ((x1 - x2) ** 2 + (y1 - y2) ** 2) ** 0.5
            if d < 1.3:
                adj.append((d, o))
        adj.sort()
        nb[k] = [o for _, o in adj]
    return nb


NEIGHBORS = build_neighbors()


def make_keys(reading: str, cond: str, rng: random.Random) -> str:
    sylls = reading.split()
    syl_keys = []
    for syl in sylls:
        base, tone = split_tone(syl)
        ks = [ZHUYIN_TO_KEY[s] for s in base]
        tk = TONE_TO_KEY[tone]
        syl_keys.append((ks, tk))

    if cond == "toned":
        return "".join("".join(ks) + tk for ks, tk in syl_keys)
    if cond == "toneless":
        return "".join("".join(ks) for ks, _ in syl_keys)
    if cond == "partial_25":
        return "".join("".join(ks) + (tk if rng.random() < 0.25 else "") for ks, tk in syl_keys)
    if cond == "typo_tone1":
        idx = rng.randrange(len(syl_keys))
        ks, tk = syl_keys[idx]
        alt = rng.choice([t for t in TONE_KEYS if t != tk])
        syl_keys[idx] = (ks, alt)
        return "".join("".join(k) + t for k, t in syl_keys)
    if cond == "typo_sub1":
        # Pick 1 symbol key across the sentence and replace with a QWERTY neighbor
        flat = [(si, ki) for si, (ks, _) in enumerate(syl_keys) for ki in range(len(ks)) if NEIGHBORS.get(ks[ki])]
        if flat:
            si, ki = rng.choice(flat)
            ks, tk = syl_keys[si]
            ks = list(ks)
            ks[ki] = rng.choice(NEIGHBORS[ks[ki]])
            syl_keys[si] = (ks, tk)
        return "".join("".join(k) + t for k, t in syl_keys)
    if cond == "typo_mixed1":
        u = rng.random()
        if u < 0.40:
            return make_keys(reading, "typo_sub1", rng)
        elif u < 0.60:
            flat = [(si, ki) for si, (ks, _) in enumerate(syl_keys) for ki in range(len(ks)) if ks[ki] in PHONETIC]
            if flat:
                si, ki = rng.choice(flat)
                ks, tk = syl_keys[si]
                ks = list(ks)
                ks[ki] = rng.choice(PHONETIC[ks[ki]])
                syl_keys[si] = (ks, tk)
            else:
                return make_keys(reading, "typo_sub1", rng)
        elif u < 0.80:
            # Swap 2 adjacent symbol keys inside a multi-key syllable
            cands = [si for si, (ks, _) in enumerate(syl_keys) if len(ks) >= 2]
            if cands:
                si = rng.choice(cands)
                ks, tk = syl_keys[si]
                ks = list(ks)
                ki = rng.randrange(len(ks) - 1)
                ks[ki], ks[ki + 1] = ks[ki + 1], ks[ki]
                syl_keys[si] = (ks, tk)
            else:
                return make_keys(reading, "typo_sub1", rng)
        elif u < 0.90:
            # Drop 1 symbol key from a syllable of len >= 2
            cands = [si for si, (ks, _) in enumerate(syl_keys) if len(ks) >= 2]
            if cands:
                si = rng.choice(cands)
                ks, tk = syl_keys[si]
                ks = list(ks)
                ks.pop(rng.randrange(len(ks)))
                syl_keys[si] = (ks, tk)
            else:
                return make_keys(reading, "typo_sub1", rng)
        else:
            # Insert 1 neighbor symbol key into a syllable
            si = rng.randrange(len(syl_keys))
            ks, tk = syl_keys[si]
            ks = list(ks)
            ki = rng.randrange(len(ks))
            extra = rng.choice(NEIGHBORS[ks[ki]])
            ks.insert(ki + 1, extra)
            syl_keys[si] = (ks, tk)
        return "".join("".join(k) + t for k, t in syl_keys)
    raise ValueError(cond)



def main():
    rows = load_corpus() + load_cv_legacy(load_reverse_lexicon())[:1000]
    for mode in ("toned", "partial_25", "toneless", "typo_sub1", "typo_mixed1", "typo_tone1"):
        rng = random.Random(42)
        keys = [make_keys(reading, mode, rng) for _, _, reading in rows]
        with ThreadPoolExecutor(4) as pool:
            batches = list(pool.map(decode_chunk, [keys[i::4] for i in range(4)]))
        ranks = []
        for i, (_, text, _) in enumerate(rows):
            candidates = batches[i % 4][i // 4][0]
            ranks.append(candidates.index(text) + 1 if text in candidates else 0)
        print(mode, len(rows), [sum(0 < r <= k for r in ranks) for k in (1, 5, 16)], flush=True)


if __name__ == "__main__":
    main()
