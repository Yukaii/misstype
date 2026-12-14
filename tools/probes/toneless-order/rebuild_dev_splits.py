"""Rebuild dev-only v3 (shard 01651) and v4 (shard 01660) splits offline when v2 (shard 01655) is absent.

Original build_v3_split.py / build_v4_split.py require .cache/ranking-v2/confirmation.jsonl (from
shard 01655, absent locally). This script runs the same Tier-0 + sentence + inventory-dedup pipeline
on shards 01651 (seed 501216) and 01660 (seed 501217), disjoint from exact v1 and exact v5 (and from
each other), and records their SHA-256s alongside the historical v3/v4 hashes.
"""
from collections import Counter
from concurrent.futures import ThreadPoolExecutor
import hashlib
import json
import os
from pathlib import Path
import random
import re
import subprocess
import sys
from urllib.parse import urlsplit

sys.path.insert(0, str(Path("tools").resolve()))
from cursor_replay import load_reverse_lexicon, readings_for  # noqa: E402
from distill_mine import build_exclusions  # noqa: E402
from probe_forgiving import NEIGHBORS, TONE_KEYS, make_keys  # noqa: E402
from trigram_lm import classify_taiwan_doc  # noqa: E402
from typo_reach import common_words, resources  # noqa: E402

SHARDS_DIR = Path.home() / ".cache/misstype/hplt/shards"
SHARD_V3 = (SHARDS_DIR / "train-01651-of-01722.parquet",
            "a71aaf70aaf5cd17754b93dd1ea03b26ab2160b02acf0bf9a78de1cfd1207285")
SHARD_V4 = (SHARDS_DIR / "train-01660-of-01722.parquet",
            "d077ca2f3e6025d85e7c2a9edb9db59c0b7f9d293bc93b394aff1ba5474401fd")
MODEL = Path("Resources/word_model.bin")
PROBE = Path(".cache/probe-dev")
V1_ROOT = Path(".cache/ranking-v1")
V5_PATH = Path(".cache/ranking-v5/confirmation.jsonl")
V3_OUT = Path(".cache/ranking-v3-dev/confirmation.jsonl")
V4_OUT = Path(".cache/ranking-v4-dev/confirmation.jsonl")
HIST_V3_SHA = "a10262e5731cca085d1e100c368c43ddb5403d0e24a0766970458b9ced346cb8"
HIST_V4_SHA = "07cdb398be48c9a1288ec47ff9dd731747eb85cc497483d5d1fac85fc7856233"
SEED_V1, SEED_V3, SEED_V4, SEED_V5 = 501214, 501216, 501217, 701219
SIZE = 1024
MODES = ("toned", "partial", "bare")
EDITS = ("clean", "neighbor", "transpose", "delete", "insert", "wrong")


def sha(data: bytes) -> str:
    return hashlib.sha256(data).hexdigest()


def sha_file(path: Path) -> str:
    h = hashlib.sha256()
    with path.open("rb") as f:
        for chunk in iter(lambda: f.read(1 << 20), b""):
            h.update(chunk)
    return h.hexdigest()


def source(host: str) -> str:
    parts = host.lower().rstrip(".").split(".")
    size = 3 if len(parts) >= 3 and parts[-1] == "tw" and parts[-2] in ("com", "net", "org", "edu", "gov", "idv", "mil") else 2
    return ".".join(parts[-size:])


def windows(text: str) -> set[str]:
    if len(text) < 6:
        return {text} if text else set()
    return {text} | {text[i:i + 6] for i in range(len(text) - 5)}


def variants_with_insert(reading: str, rng: random.Random) -> dict[str, str]:
    syllables = [make_keys(s, "toned", rng) for s in reading.split()]
    n = len(syllables)
    keep = set(rng.sample(range(n), max(1, round(n / 4))))
    pos = [(i, j) for i, s in enumerate(syllables) for j in range(len(s) - 1)]
    nb_pos = [(i, j) for i, j in pos if NEIGHBORS.get(syllables[i][j])]
    if not nb_pos:
        return {}
    i, j = rng.choice(nb_pos)
    sub = rng.choice(NEIGHBORS[syllables[i][j]])
    drop = rng.choice(pos)
    swaps = [(a, b) for a, b in pos if b + 2 < len(syllables[a])
             and syllables[a][b] != syllables[a][b + 1]]
    if not swaps:
        return {}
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


def stream_row(row, seed: int):
    doc, _, text, reading = row
    rng = random.Random(str(seed) + doc)
    return [(name, keys, text) for name, keys in variants_with_insert(reading, rng).items()]


def probe_env():
    env = {k: v for k, v in os.environ.items() if not k.startswith("MISSTYPE_")}
    env["MISSTYPE_WORD_LM"] = str(MODEL.resolve())
    env["MISSTYPE_WORD_LM_WEIGHT"] = "0.5"
    env["MISSTYPE_RESOURCES"] = str(Path("dist/MisstypeIME.app/Contents/Resources").resolve())
    return env


def inventory_batch(batch):
    data = "".join(keys + "\n" for group in batch for _, keys, _ in group)
    p = subprocess.run(
        [str(PROBE), "--decode-batch", "-", "--inventory"],
        input=data, text=True, capture_output=True, check=True, env=probe_env(),
    )
    lines = iter(p.stdout.splitlines())
    result = []
    for group in batch:
        terms = set()
        for _, _, ref in group:
            terms.update(windows(ref))
            for name in next(lines).split("\t"):
                if name:
                    terms.update(windows(name))
        result.append(terms)
    assert next(lines, None) is None
    return result


def build_split(label, shard_path, seed, prior_domains, docs, prior_clauses, excluded, reverse, out_path, hist_sha):
    import pyarrow.parquet as pq

    pool = []
    for batch in pq.ParquetFile(shard_path).iter_batches(1024, columns=["u", "text", "doc_scores"]):
        for url, raw, scores in zip(*(c.to_pylist() for c in batch.columns)):
            if classify_taiwan_doc(url, scores, raw) != 0:
                continue
            host = urlsplit(url).hostname
            if not host:
                continue
            domain = source(host)
            if domain in prior_domains:
                continue
            doc = sha(raw.encode())
            if doc in docs:
                continue
            docs.add(doc)
            clauses = re.findall(r"[\u4e00-\u9fff]+", raw)
            if prior_clauses.intersection(clauses):
                continue
            random.Random(doc).shuffle(clauses)
            for text in clauses:
                if not 6 <= len(text) <= 12 or not excluded.isdisjoint(windows(text)):
                    continue
                try:
                    reading = readings_for(text, reverse)
                except ValueError:
                    continue
                if len(reading.split()) == len(text) and variants_with_insert(reading, random.Random(0)):
                    pool.append((doc, domain, text, reading))
                    break
    pool.sort()
    counts = Counter()
    chosen = []
    max_per_domain = SIZE // 12
    with ThreadPoolExecutor(6) as workers:
        for start in range(0, len(pool), 600):
            rows = pool[start:start + 600]
            groups = [stream_row(r, seed) for r in rows]
            batches = [groups[i:i + 100] for i in range(0, len(groups), 100)]
            terms_iter = (s for results in workers.map(inventory_batch, batches) for s in results)
            for row, terms in zip(rows, terms_iter, strict=True):
                dom = row[1]
                if len(chosen) == SIZE or counts[dom] >= max_per_domain or not excluded.isdisjoint(terms):
                    continue
                excluded.update(terms)
                counts[dom] += 1
                chosen.append(row)
            if len(chosen) == SIZE:
                break
    assert len(chosen) == SIZE, f"{label}: only {len(chosen)}"
    out_path.parent.mkdir(parents=True, exist_ok=True)
    data = "".join(json.dumps(r, ensure_ascii=False) + "\n" for r in chosen).encode("utf-8")
    digest = sha(data)
    out_path.write_bytes(data)
    prior_domains.update(r[1] for r in chosen)
    match = "EXACT_MATCH" if digest == hist_sha else f"DIFFERS_FROM_HIST({hist_sha[:12]}..., expected_without_v2)"
    print(f"{label}: docs={SIZE} domains={len(counts)} max_dom={max(counts.values())} sha256={digest} [{match}]", flush=True)
    return chosen


def main():
    assert sha_file(SHARD_V3[0]) == SHARD_V3[1]
    assert sha_file(SHARD_V4[0]) == SHARD_V4[1]

    exact, _, _, _ = build_exclusions([Path(".cache/exclusions/exclude.txt")])
    prior = {
        line.split("\t")[0]
        for name in ("tw_news", "tw_chat")
        for line in (Path(".cache/exclusions/tw_eval") / f"{name}.tsv").read_text(encoding="utf-8").splitlines()
        if line.strip()
    }
    exact.update(prior)
    for run in re.findall(r"[\u4e00-\u9fff]{2,}", Path("tools/eval/external_v1.json").read_text(encoding="utf-8")):
        exact.add(run)
    exact.update(t for _, t in common_words(resources() / "lexicon.tsv", 400))
    for name in ("mined_train.tsv", "mined_val.tsv"):
        with (Path(".cache/exclusions/distill") / name).open(encoding="utf-8") as f:
            for line in f:
                for item in line.rstrip("\n").split("\t")[4:]:
                    cand = item.split("|", 1)[0]
                    if cand:
                        exact.add(cand)

    prior_domains, prior_docs = set(), set()
    v1_rows, v5_rows = [], []
    for split in ("train", "validation", "test"):
        for line in (V1_ROOT / f"{split}.jsonl").read_text(encoding="utf-8").splitlines():
            row = json.loads(line)
            prior_docs.add(row[0]); prior_domains.add(row[1]); exact.add(row[2]); v1_rows.append(row)
    for line in V5_PATH.read_text(encoding="utf-8").splitlines():
        row = json.loads(line)
        prior_docs.add(row[0]); prior_domains.add(row[1]); exact.add(row[2]); v5_rows.append(row)

    excluded = set().union(*(windows(s) for s in exact))
    with ThreadPoolExecutor(6) as workers:
        for label, rows, seed in (("v1", v1_rows, SEED_V1), ("v5", v5_rows, SEED_V5)):
            for start in range(0, len(rows), 600):
                chunk = rows[start:start + 600]
                groups = [stream_row(r, seed) for r in chunk]
                batches = [groups[i:i + 100] for i in range(0, len(groups), 100)]
                for results in workers.map(inventory_batch, batches):
                    for terms in results:
                        excluded.update(terms)
            print(f"excluded_after_{label}={len(excluded)}", flush=True)

    reverse = load_reverse_lexicon()
    build_split("v3-dev", SHARD_V3[0], SEED_V3, prior_domains, prior_docs, prior, excluded, reverse, V3_OUT, HIST_V3_SHA)
    build_split("v4-dev", SHARD_V4[0], SEED_V4, prior_domains, prior_docs, prior, excluded, reverse, V4_OUT, HIST_V4_SHA)


if __name__ == "__main__":
    main()
