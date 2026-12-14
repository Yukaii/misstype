"""Complete Step 0 diagnostics:
1. Word-model context (exact trigram / exact bigram / unigram backoff) on the 139 rank 2-16 gap rows.
2. Check all 6 edits (clean, neighbor, transpose, delete, insert, wrong) across bare & partial
   for w=tri=0.75 + cap=6 vs cap=12, k=10, m=6 on dev (v1-val + v2).
3. Check the remaining gap after w=tri=0.75, cap=12, k=10, m=6.
"""
from collections import Counter
from concurrent.futures import ThreadPoolExecutor
import hashlib
import json
import os
from pathlib import Path
import random
import struct
import subprocess
import sys

sys.path.insert(0, str(Path("tools").resolve()))
from probe_forgiving import NEIGHBORS, TONE_KEYS, make_keys  # noqa: E402

MODEL = Path("Resources/word_model.bin").resolve()
BASE_BIN = Path(".cache/base-dev").resolve()
RES_DIR = Path("dist/MisstypeIME.app/Contents/Resources").resolve()

DEV_SPLITS = [
    ("v1-val", Path(".cache/ranking-v1/validation.jsonl"), 501214),
    ("v2", Path(".cache/ranking-v2/confirmation.jsonl"), 501215),
]
MODES = ("toned", "partial", "bare")
EDITS = ("clean", "neighbor", "transpose", "delete", "insert", "wrong")


def variants_with_insert(reading: str, rng: random.Random) -> dict[str, str]:
    syllables = [make_keys(s, "toned", rng) for s in reading.split()]
    n = len(syllables)
    keep = set(rng.sample(range(n), max(1, round(n / 4))))
    pos = [(i, j) for i, s in enumerate(syllables) for j in range(len(s) - 1)]
    nb_pos = [(i, j) for i, j in pos if NEIGHBORS.get(syllables[i][j])]
    i, j = rng.choice(nb_pos)
    sub = rng.choice(NEIGHBORS[syllables[i][j]])
    drop = rng.choice(pos)
    swaps = [(a, b) for a, b in pos if b + 2 < len(syllables[a])
             and syllables[a][b] != syllables[a][b + 1]]
    a, b = rng.choice(swaps)
    wrong = rng.choice(sorted(keep))
    tone = rng.choice([t for t in TONE_KEYS if t != syllables[wrong][-1]])
    ins_i, ins_j = rng.choice(nb_pos)
    ins_key = rng.choice(NEIGHBORS[syllables[ins_i][ins_j]])
    result = {}
    for mode in MODES:
        for edit in EDITS:
            keys = []
            for si, s in enumerate(syllables):
                for ki, key in enumerate(s[:-1]):
                    if edit == "delete" and (si, ki) == drop:
                        continue
                    if edit == "neighbor" and (si, ki) == (i, j):
                        key = sub
                    if edit == "transpose" and si == a and ki in (b, b + 1):
                        key = s[2 * b + 1 - ki]
                    keys.append(key)
                    if edit == "insert" and (si, ki) == (ins_i, ins_j):
                        keys.append(ins_key)
                if edit == "wrong" and si == wrong:
                    keys.append(tone)
                elif mode == "toned" or (mode == "partial" and si in keep):
                    keys.append(s[-1])
            result[mode + "/" + edit] = "".join(keys)
    return result


class MstlReader:
    """Minimal MSTL v2 (flag 4) reader to check exact bigram & trigram membership."""
    def __init__(self, path: Path):
        b = path.read_bytes()
        magic, vf, n, m_bi, n_ctx, m_tri = struct.unpack_from("<4sIIIIQ", b, 0)
        assert magic == b"MSTL"
        flags = vf >> 16
        assert (vf & 0xFFFF) == 2 and (flags & 1) == 0
        self.b = b
        self.n = n
        self.m_bi = m_bi
        self.n_ctx = n_ctx
        self.m_tri = m_tri
        self.words_off = 44
        pos = 44 + n * 16
        self.bi_off_pos = pos
        pos += (n + 1) * 4
        self.bi_ent_pos = pos
        pos += m_bi * 4
        self.w1_off_pos = pos
        pos += (n + 1) * 4
        self.ctx_w2_pos = pos
        pos += n_ctx * 4
        self.ctx_off_pos = pos
        count = n_ctx + 1
        bases = ((count + 255) // 256) * 4 if (flags & 4) else 0
        self.bases = bases
        pos += bases + count * (2 if bases else 4)
        self.tri_ent_pos = pos
        # Build word hash -> id map
        self.word_id = {}
        for wid in range(n):
            h = struct.unpack_from("<Q", b, 44 + wid * 16)[0]
            self.word_id[h] = wid
        self.unk = self.word_id[self.fnv1a("<unk>")]
        self.bos = self.lookup("<s>")
        self.eos = self.lookup("</s>")

    @staticmethod
    def fnv1a(s: str) -> int:
        h = 0xcbf29ce484222325
        for byte in s.encode("utf-8"):
            h = ((h ^ byte) * 0x100000001b3) & 0xFFFFFFFFFFFFFFFF
        return h

    def lookup(self, w: str) -> int:
        return self.word_id.get(self.fnv1a(w), self.unk)

    def has_bi(self, h: int, t: int) -> bool:
        lo, hi = struct.unpack_from("<II", self.b, self.bi_off_pos + h * 4)
        while lo < hi:
            mid = (lo + hi) // 2
            val = struct.unpack_from("<I", self.b, self.bi_ent_pos + mid * 4)[0] >> 14
            if val == t:
                return True
            if val < t:
                lo = mid + 1
            else:
                hi = mid
        return False

    def ctx_off(self, idx: int) -> int:
        if self.bases:
            base = struct.unpack_from("<I", self.b, self.ctx_off_pos + (idx // 256) * 4)[0]
            delta = struct.unpack_from("<H", self.b, self.ctx_off_pos + self.bases + idx * 2)[0]
            return base + delta
        return struct.unpack_from("<I", self.b, self.ctx_off_pos + idx * 4)[0]

    def has_tri(self, w1: int, w2: int, w3: int) -> bool:
        lo, hi = struct.unpack_from("<II", self.b, self.w1_off_pos + w1 * 4)
        ctx = -1
        while lo < hi:
            mid = (lo + hi) // 2
            val = struct.unpack_from("<I", self.b, self.ctx_w2_pos + mid * 4)[0] >> 14
            if val == w2:
                ctx = mid
                break
            if val < w2:
                lo = mid + 1
            else:
                hi = mid
        if ctx < 0:
            return False
        tlo, thi = self.ctx_off(ctx), self.ctx_off(ctx + 1)
        while tlo < thi:
            mid = (tlo + thi) // 2
            val = struct.unpack_from("<I", self.b, self.tri_ent_pos + mid * 4)[0] >> 14
            if val == w3:
                return True
            if val < w3:
                tlo = mid + 1
            else:
                thi = mid
        return False

    def trace_sentence(self, text: str, align_str: str):
        words = []
        for part in align_str.split(","):
            if not part:
                continue
            a, b = map(int, part.split("-"))
            words.append(text[a:b])
        ids = [self.lookup(w) for w in words]
        n_tok = len(ids)
        n_unk = sum(x == self.unk for x in ids)
        n_tri = 0
        n_bi = 0
        n_uni = 0
        p2, p1 = self.bos, self.bos
        for wi, wid in enumerate(ids):
            if wid == self.unk:
                p2, p1 = p1, wid
                continue
            if wi == 0:
                if self.has_bi(self.bos, wid):
                    n_bi += 1
                else:
                    n_uni += 1
                p1 = wid
            else:
                if self.has_tri(p2, p1, wid):
                    n_tri += 1
                elif self.has_bi(p1, wid):
                    n_bi += 1
                else:
                    n_uni += 1
                p2, p1 = p1, wid
        return n_tok, n_unk, n_tri, n_bi, n_uni


def env_for(overrides=None):
    env = {k: v for k, v in os.environ.items() if not k.startswith("MISSTYPE_")}
    env["MISSTYPE_WORD_LM"] = str(MODEL)
    env["MISSTYPE_WORD_LM_WEIGHT"] = "0.5"
    env["MISSTYPE_RESOURCES"] = str(RES_DIR)
    if overrides:
        env.update(overrides)
    return env


def run_ranks(items, overrides=None, workers=6):
    env = env_for(overrides)
    indexed = list(enumerate(items))

    def chunk(group):
        inp = "".join(f"{k}\n" for _, (k, _) in group)
        p = subprocess.run(
            [str(BASE_BIN), "--decode-batch", "-"],
            input=inp, text=True, capture_output=True, check=True, env=env,
        )
        blocks = [b for b in p.stdout.split("\n\n") if b.strip()]
        res = []
        for (orig_i, (_, ref)), blk in zip(group, blocks, strict=True):
            texts = [l.split("\t")[0] for l in blk.splitlines()[1:]]
            rk = texts.index(ref) + 1 if ref in texts else 0
            res.append((orig_i, rk))
        return res

    out = [0] * len(items)
    with ThreadPoolExecutor(workers) as pool:
        for res in pool.map(chunk, [indexed[i::workers] for i in range(workers)]):
            for orig_i, rk in res:
                out[orig_i] = rk
    return out


def main():
    # 1. Word-model context (exact tri/bi/uni) on the 139 rank 2-16 gap rows
    data = json.loads(Path(".cache/toneless_gap_diag.json").read_text(encoding="utf-8"))
    docs = data["docs"]
    toned_diag = data["toned"]
    bare_diag = data["bare"]
    mstl = MstlReader(MODEL)
    gap_present = [i for i in range(len(docs))
                   if toned_diag[i]["final_rank"] == 1 and 1 < bare_diag[i]["final_rank"] <= 16]
    gap_all = [i for i in range(len(docs))
               if toned_diag[i]["final_rank"] == 1 and bare_diag[i]["final_rank"] != 1]
    ok_all = [i for i in range(len(docs))
              if toned_diag[i]["final_rank"] == 1 and bare_diag[i]["final_rank"] == 1]

    def agg_ctx(idxs, use_toned_ref=True):
        tot = Counter()
        for i in idxs:
            if use_toned_ref:
                c = toned_diag[i]["cands"][0]
            else:
                c = bare_diag[i]["cands"][0]
            nt, nu, ntri, nbi, nuni = mstl.trace_sentence(c["text"], c["align"])
            tot["tok"] += nt
            tot["unk"] += nu
            tot["tri"] += ntri
            tot["bi"] += nbi
            tot["uni"] += nuni
        return tot

    print("=== Word-model context coverage (exact MSTL v2 hits) ===")
    for label, idxs, use_t in [
        ("Both-OK ref (toned align, N=1186)", ok_all, True),
        ("GAP-all ref (toned align, N=243)", gap_all, True),
        ("GAP-present ref (toned align, N=139)", gap_present, True),
        ("GAP-present bare_top1 (N=139)", gap_present, False),
    ]:
        t = agg_ctx(idxs, use_t)
        known = t["tok"] - t["unk"]
        print(
            f"  {label:38s}: words={t['tok']:5d} unk={t['unk']:3d} ({100*t['unk']/t['tok']:4.1f}%) | "
            f"tri={100*t['tri']/known:5.1f}%  bi={100*t['bi']/known:5.1f}%  uni_bo={100*t['uni']/known:5.1f}%"
        )

    # 2. Check ALL 6 bare edits and partial/clean on dev (N=1,664) for our top 2 candidate settings
    all_cases = {f"{m}/{e}": [] for m in ("partial", "bare") for e in EDITS}
    for sp, path, seed in DEV_SPLITS:
        for line in path.read_bytes().splitlines():
            doc_id, _, text, reading = json.loads(line)
            v = variants_with_insert(reading, random.Random(str(seed) + doc_id))
            for m in ("partial", "bare"):
                for e in EDITS:
                    all_cases[f"{m}/{e}"].append((v[f"{m}/{e}"], text))

    configs = [
        ("base", {}),
        ("w75_cap6", {"MISSTYPE_WORD_LM_WEIGHT": "0.75", "MISSTYPE_RERANK_TRIGRAM_WEIGHT": "0.75"}),
        ("w75_cap12_k10_m6", {
            "MISSTYPE_WORD_LM_WEIGHT": "0.75", "MISSTYPE_RERANK_TRIGRAM_WEIGHT": "0.75",
            "MISSTYPE_TONELESS_CAP": "12", "MISSTYPE_NEURAL_MAX_CANDS": "10", "MISSTYPE_NEURAL_MARGIN": "6.0"}),
    ]
    print("\n=== Dev (N=1,664) across all bare & partial edits ===")
    base_res = {}
    for name, ov in configs:
        print(f"--- {name} ---", flush=True)
        for cond in ("bare/clean", "bare/neighbor", "bare/transpose", "bare/delete", "bare/insert", "bare/wrong", "partial/clean", "partial/neighbor"):
            r = run_ranks(all_cases[cond], ov)
            if name == "base":
                base_res[cond] = r
            c1 = sum(x == 1 for x in r)
            c4 = sum(0 < x <= 4 for x in r)
            c16 = sum(0 < x <= 16 for x in r)
            b = base_res[cond]
            w1 = sum(x == 1 and y != 1 for x, y in zip(r, b))
            l1 = sum(x != 1 and y == 1 for x, y in zip(r, b))
            d16 = c16 - sum(0 < y <= 16 for y in b)
            print(f"  {cond:18s}: {c1:4d}/{c4:4d}/{c16:4d} (d1={w1-l1:+4d} [{w1}W/{l1}L] d16={d16:+4d})", flush=True)


if __name__ == "__main__":
    main()
