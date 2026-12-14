"""Build the sealed v6 confirmation split under rule A (text-disjoint, domains may repeat, cap 8/domain).

Rule A:
- Source: shards 01680 + 01685 (verified SHA-256s); add 01690 only if fewer than 2,048 remain.
- Pure Tier-0 native Taiwan filter (`classify_taiwan_doc == 0`) and identical sentence filters as v5.
- NO cross-split domain exclusion (v6 may share websites with v1-v5).
- Strict text exclusion: document SHA, six-character sliding window, and unranked `--inventory`
  candidate exclusion against all training/distillation/eval exclusions from Part 10, exact v1
  (train, validation, test), rebuilt v3-dev (01651), rebuilt v4-dev (01660), and exact v5, plus
  self-deduplication across chosen v6 docs. (v2/01655 text is absent locally and unrecoverable offline.)
- Per-domain cap: 8 sentences across all shards used.
- N = 2,048, seed = 801223.
"""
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
import sys
from urllib.parse import urlsplit

sys.path.insert(0, str(Path("tools").resolve()))
from cursor_replay import load_reverse_lexicon, readings_for  # noqa: E402
from distill_mine import build_exclusions  # noqa: E402
from probe_forgiving import NEIGHBORS, TONE_KEYS, make_keys  # noqa: E402
from trigram_lm import classify_taiwan_doc  # noqa: E402
from typo_reach import common_words, resources  # noqa: E402

PRIMARY_SHARDS = (
    ("train-01680-of-01722.parquet", 346885268,
     "f114377200ddd661a6cc2272f0418153368d843cdddb427bf4714d53f3ec9c48"),
    ("train-01685-of-01722.parquet", 341700487,
     "da1ff462fe1e8bfeeedcdf38601d1b9eeecb894d6f8bfc2d68d3d145ce93d10a"),
)
FALLBACK_SHARD = (
    "train-01690-of-01722.parquet", 352144657,
    "30a792da8d60e73bbce005a3961f66490712b97bb0597bc283b7887c64330767",
)

MODEL = Path("Resources/word_model.bin")
MODEL_SHA = "c7b67ed4ccd36f369f9cc0d8af764dfdfd9a98d294c6fff398e1d202a1d355c7"
PROBE = Path(".cache/probe-dev")
V1_ROOT = Path(".cache/ranking-v1")
V3_DEV_PATH = Path(".cache/ranking-v3-dev/confirmation.jsonl")
V4_DEV_PATH = Path(".cache/ranking-v4-dev/confirmation.jsonl")
V5_PATH = Path(".cache/ranking-v5/confirmation.jsonl")
V5_SHA = "c50d530ec649431b7f9a05f558a53fc5ddd7690bbce4d86f2e604b0f929c83c7"
V6_ROOT = Path(".cache/ranking-v6")

SEED_V1 = 501214
SEED_V3 = 501216
SEED_V4 = 501217
SEED_V5 = 701219
SEED_V6 = 801223
SIZE = 2048
MAX_PER_DOMAIN = 8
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


def scan_shard(shard_path: Path, docs: set[str], prior_clauses: set[str], excluded: set[str], reverse):
    import pyarrow.parquet as pq

    out = []
    n_tier0 = 0
    n_dup_doc = 0
    for batch in pq.ParquetFile(shard_path).iter_batches(1024, columns=["u", "text", "doc_scores"]):
        for url, raw, scores in zip(*(c.to_pylist() for c in batch.columns)):
            if classify_taiwan_doc(url, scores, raw) != 0:
                continue
            n_tier0 += 1
            host = urlsplit(url).hostname
            if not host:
                continue
            domain = source(host)
            doc = sha(raw.encode())
            if doc in docs:
                n_dup_doc += 1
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
                    out.append((doc, domain, text, reading))
                    break
    print(f"{shard_path.name} tier0={n_tier0} dup_doc_skipped={n_dup_doc} eligible={len(out)}", flush=True)
    return out


def select_from_pool(pool, base_excluded: set[str]):
    excluded = set(base_excluded)
    counts = Counter()
    chosen = []
    # Pre-filter by per-domain cap? No: keep deterministic doc-hash sort order, checking cap + inventory
    # only for rows whose domain isn't already full (saves huge inventory time while keeping exact same result!).
    with ThreadPoolExecutor(6) as workers:
        idx = 0
        while idx < len(pool) and len(chosen) < SIZE:
            rows = []
            while idx < len(pool) and len(rows) < 600:
                r = pool[idx]
                idx += 1
                if counts[r[1]] < MAX_PER_DOMAIN:
                    rows.append(r)
            if not rows:
                break
            groups = [stream_row(r, SEED_V6) for r in rows]
            batches = [groups[i:i + 100] for i in range(0, len(groups), 100)]
            terms_iter = (s for results in workers.map(inventory_batch, batches) for s in results)
            for row, terms in zip(rows, terms_iter, strict=True):
                domain = row[1]
                if len(chosen) == SIZE or counts[domain] >= MAX_PER_DOMAIN or not excluded.isdisjoint(terms):
                    continue
                excluded.update(terms)
                counts[domain] += 1
                chosen.append(row)
    return chosen, counts


def main():
    ap = argparse.ArgumentParser(description=__doc__)
    ap.add_argument("--shards-dir", type=Path, default=Path.home() / ".cache/misstype/hplt/shards")
    ap.add_argument("--tw-eval", type=Path, default=Path(".cache/exclusions/tw_eval"))
    ap.add_argument("--exclude", type=Path, default=Path(".cache/exclusions/exclude.txt"))
    ap.add_argument("--distill-dir", type=Path, default=Path(".cache/exclusions/distill"))
    args = ap.parse_args()

    assert sha_file(MODEL) == MODEL_SHA, "model SHA mismatch"
    assert sha_file(V5_PATH) == V5_SHA, "v5 SHA mismatch"

    for name, want_size, want_sha in PRIMARY_SHARDS:
        p = args.shards_dir / name
        assert p.exists() and p.stat().st_size == want_size
        got = sha_file(p)
        assert got == want_sha, f"{name} SHA mismatch"
        print(f"verified {name} size={want_size} sha256={got}", flush=True)

    exact, _, _, stats = build_exclusions([args.exclude])
    print("base_exclusions", stats["sources"], flush=True)
    assert stats["sources"]["cv_all"] == 20786 and stats["sources"][args.exclude.name] == 3494

    prior = {
        line.split("\t")[0]
        for name in ("tw_news", "tw_chat")
        for line in (args.tw_eval / f"{name}.tsv").read_text(encoding="utf-8").splitlines()
        if line.strip()
    }
    exact.update(prior)

    ext_json = Path("tools/eval/external_v1.json")
    if ext_json.exists():
        for run in re.findall(r"[\u4e00-\u9fff]{2,}", ext_json.read_text(encoding="utf-8")):
            exact.add(run)

    exact.update(t for _, t in common_words(resources() / "lexicon.tsv", 400))

    n_distill = 0
    for name in ("mined_train.tsv", "mined_val.tsv"):
        dp = args.distill_dir / name
        assert dp.exists()
        with dp.open(encoding="utf-8") as f:
            for line in f:
                for item in line.rstrip("\n").split("\t")[4:]:
                    cand = item.split("|", 1)[0]
                    if cand:
                        exact.add(cand)
                        n_distill += 1
    print("distill_strings_added", n_distill, flush=True)

    prior_docs = set()
    prior_domains_v1_v5 = set()
    inventory_splits = []

    v1_rows = []
    for split in ("train", "validation", "test"):
        for line in (V1_ROOT / f"{split}.jsonl").read_text(encoding="utf-8").splitlines():
            row = json.loads(line)
            prior_docs.add(row[0]); prior_domains_v1_v5.add(row[1]); exact.add(row[2]); v1_rows.append(row)
    inventory_splits.append(("v1", v1_rows, SEED_V1))

    for label, path, seed in (
        ("v3-dev", V3_DEV_PATH, SEED_V3),
        ("v4-dev", V4_DEV_PATH, SEED_V4),
        ("v5", V5_PATH, SEED_V5),
    ):
        assert path.exists(), f"missing {path}"
        rows = []
        for line in path.read_text(encoding="utf-8").splitlines():
            row = json.loads(line)
            prior_docs.add(row[0]); prior_domains_v1_v5.add(row[1]); exact.add(row[2]); rows.append(row)
        inventory_splits.append((label, rows, seed))
        print(f"loaded {label} rows={len(rows)}", flush=True)

    excluded = set().union(*(windows(s) for s in exact))
    with ThreadPoolExecutor(6) as workers:
        for label, rows, seed in inventory_splits:
            for start in range(0, len(rows), 600):
                chunk = rows[start:start + 600]
                groups = [stream_row(r, seed) for r in chunk]
                batches = [groups[i:i + 100] for i in range(0, len(groups), 100)]
                for results in workers.map(inventory_batch, batches):
                    for terms in results:
                        excluded.update(terms)
            print(f"excluded_windows_after_{label}={len(excluded)}", flush=True)

    reverse = load_reverse_lexicon()
    docs = set(prior_docs)
    pool = []
    used_shards = []
    for name, _, _ in PRIMARY_SHARDS:
        used_shards.append(name)
        pool.extend(scan_shard(args.shards_dir / name, docs, prior, excluded, reverse))
    pool.sort()
    print(f"union_01680_01685 eligible={len(pool)}", flush=True)

    chosen, counts = select_from_pool(pool, excluded)
    print(f"after_01680_01685 chosen={len(chosen)} domains={len(counts)} max_per_domain={max(counts.values()) if counts else 0}", flush=True)

    if len(chosen) < SIZE:
        name, want_size, want_sha = FALLBACK_SHARD
        p = args.shards_dir / name
        assert p.exists() and p.stat().st_size == want_size
        got = sha_file(p)
        assert got == want_sha, f"{name} SHA mismatch"
        print(f"verified {name} size={want_size} sha256={got}", flush=True)
        used_shards.append(name)
        pool.extend(scan_shard(p, docs, prior, excluded, reverse))
        pool.sort()
        print(f"union_01680_01685_01690 eligible={len(pool)}", flush=True)
        chosen, counts = select_from_pool(pool, excluded)
        print(f"after_01680_01685_01690 chosen={len(chosen)} domains={len(counts)} max_per_domain={max(counts.values()) if counts else 0}", flush=True)

    if len(chosen) < SIZE:
        print(f"STOP: only {len(chosen)} < {SIZE} docs across {used_shards}", flush=True)
        sys.exit(2)

    chosen_domains = {r[1] for r in chosen}
    overlap_doms = len(chosen_domains & prior_domains_v1_v5)
    assert len({r[0] for r in chosen}) == SIZE
    assert len({r[0] for r in chosen} & prior_docs) == 0
    assert max(counts.values()) <= MAX_PER_DOMAIN

    V6_ROOT.mkdir(parents=True, exist_ok=True)
    data = "".join(json.dumps(r, ensure_ascii=False) + "\n" for r in chosen).encode("utf-8")
    digest = sha(data)
    out_path = V6_ROOT / "confirmation.jsonl"
    with out_path.open("xb") as f:
        f.write(data)
    print(
        f"SEALED v6 confirmation (rule A): docs={SIZE} domains={len(counts)} "
        f"cap={MAX_PER_DOMAIN} max_per_domain={max(counts.values())} "
        f"shared_domains_with_v1_v3dev_v4dev_v5={overlap_doms} "
        f"shards={','.join(used_shards)} sha256={digest} path={out_path}",
        flush=True,
    )


if __name__ == "__main__":
    main()
