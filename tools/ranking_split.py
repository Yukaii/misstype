"""Freeze v1 Taiwan source groups, physical edits and unranked leakage screen."""
import argparse
from collections import Counter
from concurrent.futures import ThreadPoolExecutor
import hashlib
import json
import os
from pathlib import Path
import random
import re
import subprocess
from urllib.parse import urlsplit

from cursor_replay import load_reverse_lexicon, readings_for
from distill_mine import build_exclusions
from probe_forgiving import NEIGHBORS, TONE_KEYS, make_keys
from trigram_lm import classify_taiwan_doc
from typo_reach import common_words, resources

ROOT = Path(".cache/ranking-v1")
PROBE = Path(".cache/probe/core-zig/zig-out/bin/misstype-dev")
BASE = Path(".cache/base.bin")
SEED = 501214
MODES = ("toned", "partial", "bare")
SIZES = {"test": 1024, "validation": 640, "train": 2000}


def sha(data):
    return hashlib.sha256(data).hexdigest()


def partition(split):
    data = (ROOT / (split + ".jsonl")).read_bytes()
    if sha(data) not in Path("docs/ranking-5.md").read_text().split("| " + split.capitalize() + " |")[1].splitlines()[0]:
        raise ValueError("split does not match frozen manifest")
    return [json.loads(line) for line in data.splitlines()]


def environment(model):
    env = {k: v for k, v in os.environ.items() if not k.startswith("MISSTYPE_")}
    return dict(env, MISSTYPE_WORD_LM=str(model.resolve()), MISSTYPE_WORD_LM_WEIGHT="0.5")


def source(host):
    # Group all subdomains, including hosted blogs. Over-group uncommon suffixes.
    parts = host.lower().rstrip(".").split(".")
    size = 3 if parts[-1] == "tw" and parts[-2] in "com net org edu gov idv mil".split() else 2
    return ".".join(parts[-size:])


def windows(text):
    return {text} | {text[i:i + 6] for i in range(len(text) - 5)}


def variants(reading, rng):
    syllables = [make_keys(s, "toned", rng) for s in reading.split()]
    n = len(syllables)
    keep = set(rng.sample(range(n), max(1, round(n / 4))))
    pos = [(i, j) for i, s in enumerate(syllables) for j in range(len(s) - 1)]
    i, j = rng.choice([(i, j) for i, j in pos if NEIGHBORS.get(syllables[i][j])])
    sub = rng.choice(NEIGHBORS[syllables[i][j]])
    drop = rng.choice(pos)
    swaps = [(a, b) for a, b in pos if b + 2 < len(syllables[a])
             and syllables[a][b] != syllables[a][b + 1]]
    if not swaps:
        return {}
    a, b = rng.choice(swaps)
    wrong = rng.choice(sorted(keep))
    tone = rng.choice([t for t in TONE_KEYS if t != syllables[wrong][-1]])
    result = {}
    for mode in MODES:
        for edit in ("clean", "neighbor", "delete", "transpose", "wrong"):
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
                if edit == "wrong" and si == wrong:
                    keys.append(tone)
                elif mode == "toned" or (mode == "partial" and si in keep):
                    keys.append(s[-1])
            result[mode + "/" + edit] = "".join(keys)
    return result


def stream(row, train):
    doc, _, text, reading = row
    rng = random.Random(str(SEED) + doc)
    cases = variants(reading, rng)
    if not train:
        return [(name, keys, text) for name, keys in cases.items()]
    mode = rng.choice(("toned", "partial", "partial", "bare", "bare", "bare"))
    slip = rng.choice(("neighbor", "neighbor", "delete", "transpose", "wrong"))
    rows = [(mode + "/" + e, cases[mode + "/" + e], text) for e in ("clean", slip)]
    prefix = rng.randrange(4, len(text))
    shorter = variants(" ".join(reading.split()[:prefix]), rng)
    if shorter:
        rows.append(("prefix/" + mode, shorter[mode + "/neighbor"], text[:prefix]))
    return rows


def inventory(batch):
    # Only alphabetized strings from the merger, before any reranking.
    data = "".join(keys + "\n" for group in batch for _, keys, _ in group)
    p = subprocess.run([PROBE, "--decode-batch", "-", "--inventory"], input=data,
                       text=True, capture_output=True, check=True, env=environment(BASE))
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


def main():
    import pyarrow.parquet as pq
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("shard", type=Path)
    parser.add_argument("tw_eval", type=Path)
    parser.add_argument("exclude", type=Path)
    args = parser.parse_args()
    assert sha(args.shard.read_bytes()) == "486fa68d2dae7b5803adb241b60bb894178656f92b0b3c108e55715e9b6951aa"
    assert sha(BASE.read_bytes()) == "9ceff66fcdc297e7d87b02ea9b856afba5bd17483f369306853ffd3b8c4f5b1c"
    exact, _, _, stats = build_exclusions([args.exclude])
    assert stats["sources"]["cv_all"] == 20786 and stats["sources"][args.exclude.name] == 3494
    prior = {line.split("\t")[0] for name in ("tw_news", "tw_chat")
             for line in (args.tw_eval / (name + ".tsv")).read_text().splitlines()}
    exact.update(prior)
    exact.update(t for _, t in common_words(resources() / "lexicon.tsv", 400))
    excluded = set().union(*(windows(s) for s in exact))
    reverse = load_reverse_lexicon()
    pools = {k: [] for k in SIZES}
    docs = set()
    for batch in pq.ParquetFile(args.shard).iter_batches(1024, columns=["u", "text", "doc_scores"]):
        for url, raw, scores in zip(*(c.to_pylist() for c in batch.columns)):
            if classify_taiwan_doc(url, scores, raw) != 0:
                continue
            domain = source(urlsplit(url).hostname)
            doc = sha(raw.encode())
            if doc in docs:
                continue
            docs.add(doc)
            bucket = int(sha(("v1/" + domain).encode())[:8], 16) % 10
            split = "test" if bucket < 3 else "validation" if bucket < 5 else "train"
            clauses = re.findall(r"[一-鿿]+", raw)
            if prior.intersection(clauses):
                continue
            random.Random(doc).shuffle(clauses)
            for text in clauses:
                if not 6 <= len(text) <= 12 or not excluded.isdisjoint(windows(text)):
                    continue
                try:
                    reading = readings_for(text, reverse)
                except ValueError:
                    continue
                if len(reading.split()) == len(text) and variants(reading, random.Random(0)):
                    pools[split].append((doc, domain, text, reading))
                    break
    print("eligible", {k: len(v) for k, v in pools.items()}, flush=True)
    ROOT.mkdir(parents=True, exist_ok=True)
    for split, size in SIZES.items():
        pool = sorted(pools[split])
        counts = Counter()
        chosen = []
        with ThreadPoolExecutor(5) as workers:
            for start in range(0, len(pool), 500):
                rows = pool[start:start + 500]
                groups = [stream(r, split == "train") for r in rows]
                batches = [groups[i:i + 100] for i in range(0, len(groups), 100)]
                terms = (s for results in workers.map(inventory, batches) for s in results)
                for row, keys in zip(rows, terms, strict=True):
                    domain = row[1]
                    if len(chosen) == size or counts[domain] >= size // 12 or not excluded.isdisjoint(keys):
                        continue
                    excluded.update(keys)
                    counts[domain] += 1
                    chosen.append(row)
                if len(chosen) == size:
                    break
        assert len(chosen) == size, (split, len(chosen))
        data = "".join(json.dumps(r, ensure_ascii=False) + "\n" for r in chosen).encode()
        print(split, size, len(counts), sha(data), flush=True)
        with (ROOT / (split + ".jsonl")).open("xb") as f:
            f.write(data)


if __name__ == "__main__":
    main()
