"""Build the sealed v5 confirmation split from unused HPLT 2.0 zho_Hant shards 01670 + 01675.

Follows tools/probes/toneless-search/build_v4_split.py and docs/ranking-5.md:
- Pure Tier-0 native Taiwan filter (`classify_taiwan_doc == 0`).
- Strict source/domain disjointness against all v1 splits (train, validation, test),
  v2 confirmation, v3 confirmation, AND v4 confirmation domains.
- Six-character sliding-window rejection against earlier eval exclusions, tw_news/tw_chat,
  external_v1, 400 common words, distillation mined train/val strings, all v1, v2, v3, and v4
  references and unranked merger candidates, and self-deduplication across chosen v5 docs.
- Unranked merger candidate inventory screen (`--inventory`, both rerankers bypassed,
  no references supplied, zero ranking metrics computed).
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

SHARDS = (
    (Path(".cache/hplt_shards/train-01670-of-01722.parquet"),
     "1918e27b62e2f9bc8595fedd4c0d62c4ec51c1ce096f064564406a3327f816aa"),
    (Path(".cache/hplt_shards/train-01675-of-01722.parquet"),
     "841266e4f81900a297f4703adc78afb0ac0cc5eb6014d3f1d79e594adc110e24"),
)
MODEL = Path("Resources/word_model.bin")
MODEL_SHA = "c7b67ed4ccd36f369f9cc0d8af764dfdfd9a98d294c6fff398e1d202a1d355c7"
PROBE = Path(".cache/probe-dev")
V1_ROOT = Path(".cache/ranking-v1")
V2_PATH = Path(".cache/ranking-v2/confirmation.jsonl")
V2_SHA = "796e3ffba297dddc5317f8214e1c8080cc6ff9320c2a69ee7a2f358c15a7ede2"
V3_PATH = Path(".cache/ranking-v3/confirmation.jsonl")
V3_SHA = "a10262e5731cca085d1e100c368c43ddb5403d0e24a0766970458b9ced346cb8"
V4_PATH = Path(".cache/ranking-v4/confirmation.jsonl")
V4_SHA = "07cdb398be48c9a1288ec47ff9dd731747eb85cc497483d5d1fac85fc7856233"
V5_ROOT = Path(".cache/ranking-v5")
SEED_V1 = 501214
SEED_V2 = 501215
SEED_V3 = 501216
SEED_V4 = 501217
SEED_V5 = 701219
SIZE = 2048
MODES = ("toned", "partial", "bare")
EDITS = ("clean", "neighbor", "transpose", "delete", "insert", "wrong")


def sha(data: bytes) -> str:
    return hashlib.sha256(data).hexdigest()


def source(host: str) -> str:
    parts = host.lower().rstrip(".").split(".")
    size = 3 if parts[-1] == "tw" and parts[-2] in ("com", "net", "org", "edu", "gov", "idv", "mil") else 2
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


def stream_row(row, seed: int) -> list[tuple[str, str, str]]:
    doc, _, text, reading = row
    rng = random.Random(str(seed) + doc)
    cases = variants_with_insert(reading, rng)
    return [(name, keys, text) for name, keys in cases.items()]


def probe_env() -> dict[str, str]:
    env = {k: v for k, v in os.environ.items() if not k.startswith("MISSTYPE_")}
    env["MISSTYPE_WORD_LM"] = str(MODEL.resolve())
    env["MISSTYPE_WORD_LM_WEIGHT"] = "0.5"
    env["MISSTYPE_RESOURCES"] = str(Path("dist/MisstypeIME.app/Contents/Resources").resolve())
    return env


def inventory_batch(batch: list[list[tuple[str, str, str]]]) -> list[set[str]]:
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


def main():
    import pyarrow.parquet as pq

    ap = argparse.ArgumentParser(description=__doc__)
    ap.add_argument("--tw-eval", type=Path, required=True)
    ap.add_argument("--exclude", type=Path, required=True)
    ap.add_argument("--distill-dir", type=Path, required=True)
    args = ap.parse_args()

    for shard_path, shard_sha in SHARDS:
        assert sha(shard_path.read_bytes()) == shard_sha, f"{shard_path.name} SHA mismatch"
    assert sha(MODEL.read_bytes()) == MODEL_SHA, "model SHA mismatch"
    assert sha(V2_PATH.read_bytes()) == V2_SHA, "v2 SHA mismatch"
    assert sha(V3_PATH.read_bytes()) == V3_SHA, "v3 SHA mismatch"
    assert sha(V4_PATH.read_bytes()) == V4_SHA, "v4 SHA mismatch"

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

    # Also exclude Han clauses from checked-in tools/eval/external_v1.json
    ext_json = Path("tools/eval/external_v1.json")
    if ext_json.exists():
        raw_ext = ext_json.read_text(encoding="utf-8")
        for run in re.findall(r"[\u4e00-\u9fff]{2,}", raw_ext):
            exact.add(run)

    exact.update(t for _, t in common_words(resources() / "lexicon.tsv", 400))

    # Exclude all distillation mined training/val sentences and candidate texts.
    n_distill = 0
    for name in ("mined_train.tsv", "mined_val.tsv"):
        dp = args.distill_dir / name
        assert dp.exists(), f"missing {dp}"
        with dp.open(encoding="utf-8") as f:
            for line in f:
                parts = line.rstrip("\n").split("\t")
                for item in parts[4:]:
                    cand = item.split("|", 1)[0]
                    if cand:
                        exact.add(cand)
                        n_distill += 1
    print("distill_strings_added", n_distill, flush=True)

    # Load all v1, v2, v3, and v4 splits for domain, doc, reference, and candidate-inventory disjointness.
    prior_domains = set()
    prior_docs = set()
    v1_rows, v2_rows, v3_rows, v4_rows = [], [], [], []
    for split in ("train", "validation", "test"):
        for line in (V1_ROOT / f"{split}.jsonl").read_text(encoding="utf-8").splitlines():
            row = json.loads(line)
            prior_docs.add(row[0])
            prior_domains.add(row[1])
            exact.add(row[2])
            v1_rows.append(row)
    for rows_list, path in ((v2_rows, V2_PATH), (v3_rows, V3_PATH), (v4_rows, V4_PATH)):
        for line in path.read_text(encoding="utf-8").splitlines():
            row = json.loads(line)
            prior_docs.add(row[0])
            prior_domains.add(row[1])
            exact.add(row[2])
            rows_list.append(row)
    print(
        f"prior_loaded v1_rows={len(v1_rows)} v2_rows={len(v2_rows)} "
        f"v3_rows={len(v3_rows)} v4_rows={len(v4_rows)} unique_domains={len(prior_domains)}",
        flush=True,
    )

    excluded = set().union(*(windows(s) for s in exact))

    # Add unranked merger candidates of all v1, v2, v3, and v4 rows to `excluded`.
    print("inventorying v1, v2, v3, and v4 splits...", flush=True)
    with ThreadPoolExecutor(6) as workers:
        for label, rows, seed in (
            ("v1", v1_rows, SEED_V1),
            ("v2", v2_rows, SEED_V2),
            ("v3", v3_rows, SEED_V3),
            ("v4", v4_rows, SEED_V4),
        ):
            for start in range(0, len(rows), 600):
                chunk = rows[start:start + 600]
                groups = [stream_row(r, seed) for r in chunk]
                batches = [groups[i:i + 100] for i in range(0, len(groups), 100)]
                for results in workers.map(inventory_batch, batches):
                    for terms in results:
                        excluded.update(terms)
            print(f"excluded_windows_after_{label}={len(excluded)}", flush=True)

    # Scan shards 01670 + 01675 for eligible native Taiwan Tier-0 documents disjoint from v1..v4 domains.
    reverse = load_reverse_lexicon()
    pool = []
    docs = set(prior_docs)
    n_tier0 = 0
    n_dom_skip = 0
    for shard_path, _ in SHARDS:
        s_tier0 = 0
        s_dom_skip = 0
        s_elig = 0
        for batch in pq.ParquetFile(shard_path).iter_batches(1024, columns=["u", "text", "doc_scores"]):
            for url, raw, scores in zip(*(c.to_pylist() for c in batch.columns)):
                if classify_taiwan_doc(url, scores, raw) != 0:
                    continue
                s_tier0 += 1
                host = urlsplit(url).hostname
                if not host:
                    continue
                domain = source(host)
                if domain in prior_domains:
                    s_dom_skip += 1
                    continue
                doc = sha(raw.encode())
                if doc in docs:
                    continue
                docs.add(doc)
                clauses = re.findall(r"[\u4e00-\u9fff]+", raw)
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
                    if len(reading.split()) == len(text) and variants_with_insert(reading, random.Random(0)):
                        pool.append((doc, domain, text, reading))
                        s_elig += 1
                        break
        n_tier0 += s_tier0
        n_dom_skip += s_dom_skip
        print(f"{shard_path.name} tier0={s_tier0} prior_domain_skipped={s_dom_skip} eligible={s_elig}", flush=True)

    pool.sort()
    print(f"union_01670_01675 tier0={n_tier0} prior_domain_skipped={n_dom_skip} eligible={len(pool)}", flush=True)

    V5_ROOT.mkdir(parents=True, exist_ok=True)
    counts = Counter()
    chosen = []
    max_per_domain = SIZE // 12
    with ThreadPoolExecutor(6) as workers:
        for start in range(0, len(pool), 600):
            rows = pool[start:start + 600]
            groups = [stream_row(r, SEED_V5) for r in rows]
            batches = [groups[i:i + 100] for i in range(0, len(groups), 100)]
            terms_iter = (s for results in workers.map(inventory_batch, batches) for s in results)
            for row, terms in zip(rows, terms_iter, strict=True):
                domain = row[1]
                if len(chosen) == SIZE or counts[domain] >= max_per_domain or not excluded.isdisjoint(terms):
                    continue
                excluded.update(terms)
                counts[domain] += 1
                chosen.append(row)
            if len(chosen) == SIZE:
                break

    assert len(chosen) == SIZE, f"Only found {len(chosen)} < {SIZE} eligible docs"
    chosen_domains = {r[1] for r in chosen}
    assert chosen_domains.isdisjoint(prior_domains)
    assert len({r[0] for r in chosen}) == SIZE
    assert max(counts.values()) <= max_per_domain

    data = "".join(json.dumps(r, ensure_ascii=False) + "\n" for r in chosen).encode("utf-8")
    digest = sha(data)
    out_path = V5_ROOT / "confirmation.jsonl"
    with out_path.open("xb") as f:
        f.write(data)
    print(
        f"SEALED v5 confirmation: docs={SIZE} domains={len(counts)} "
        f"cap={max_per_domain} max_per_domain={max(counts.values())} "
        f"sha256={digest} path={out_path}",
        flush=True,
    )


if __name__ == "__main__":
    main()
