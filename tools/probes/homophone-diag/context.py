"""Part 13, optional: does the real preceding clause fix toned first-choice errors?

For each v3-dev / v4-dev sentence, its source document is found again in the
shard the split was built from (doc id = sha256 of the document text, as in
tools/probes/toneless-order/rebuild_dev_splits.py) and the Han clause just
before it is taken as before-context. One fresh Session per sentence types

  previous clause (toned) ⏎ sentence (toned) ⏎

with committed context on (the app) and with MISSTYPE_NO_COMMITTED_CONTEXT
(same trace, context off), and the sentence part is scored; `alone` is the
sentence typed by itself. This approximates host text-before-caret with what
the Session already reads today: the last committed word (word model and
MSNM prefix). It is a lower bound on what richer host context could do.

Needs pyarrow for the shards (read-only):
  uv run --no-project --with pyarrow python tools/probes/homophone-diag/context.py
"""
from __future__ import annotations

import argparse
import hashlib
import json
import os
import re
import sys
from pathlib import Path

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE))
import diag  # noqa: E402
from cursor_replay import load_reverse_lexicon, readings_for  # noqa: E402

SHARDS = Path.home() / ".cache/misstype/hplt/shards"
SOURCE = {"v3-dev": "train-01651-of-01722.parquet", "v4-dev": "train-01660-of-01722.parquet"}
CACHE = diag.ROOT / ".cache/homophone-diag/previous.json"  # corpus text: local only


def previous_clauses(cases):
    if CACHE.exists():
        return json.loads(CACHE.read_text())
    import pyarrow.parquet as pq
    wanted = {}
    for c in cases:
        wanted.setdefault(c["set"], {}).setdefault(c["doc"], []).append(c["text"])
    found = {}
    for split, docs in wanted.items():
        for batch in pq.ParquetFile(SHARDS / SOURCE[split]).iter_batches(1024, columns=["text"]):
            for raw in batch.column(0).to_pylist():
                doc = hashlib.sha256(raw.encode()).hexdigest()
                if doc not in docs:
                    continue
                clauses = re.findall(r"[一-鿿]+", raw)
                for text in docs[doc]:
                    i = clauses.index(text) if text in clauses else -1
                    found[doc + text] = clauses[i - 1] if i > 0 else None
    CACHE.parent.mkdir(parents=True, exist_ok=True)
    CACHE.write_text(json.dumps(found, ensure_ascii=False))
    return found


def main():
    p = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    p.add_argument("--jobs", type=int, default=8)
    p.add_argument("--max-prev", type=int, default=16, help="keep the last N characters of the clause")
    args = p.parse_args()
    cases = diag.load_cases(["v3-dev", "v4-dev"])
    prev = previous_clauses(cases)
    reverse = load_reverse_lexicon()
    usable = []
    for c in cases:
        before = prev.get(c["doc"] + c["text"])
        if not before:
            continue
        before = before[-args.max_prev:]
        try:
            reading = readings_for(before, reverse)
        except ValueError:
            continue
        if len(reading.split()) != len(before):
            continue
        c["before"] = before
        c["context_keys"] = diag.keys_for(reading, True) + "⏎" + c["keys"] + "⏎"
        usable.append(c)
    alone, _ = diag.session(usable, args.jobs)
    on, _ = diag.session(usable, args.jobs, keys=[c["context_keys"] for c in usable])
    env = diag.environment("app")
    env["MISSTYPE_NO_COMMITTED_CONTEXT"] = "1"
    off, _ = diag.session(usable, args.jobs, env=env, keys=[c["context_keys"] for c in usable])

    def ok(c, final):
        return len(final) == len(c["before"]) + len(c["text"]) and final.endswith(c["text"])

    n = len(usable)
    a = [f == c["text"] for c, f in zip(usable, alone)]
    b = [ok(c, f) for c, f in zip(usable, on)]
    x = [ok(c, f) for c, f in zip(usable, off)]
    print(f"sentences with a recoverable previous clause: {n} of {len(cases)}")
    print(f"  alone exact {sum(a)}  prev+ctx off {sum(x)}  prev+ctx on {sum(b)}")
    print(f"  errors alone {n - sum(a)}: fixed by context (on, wrong alone) "
          f"{sum(y and not z for y, z in zip(b, a))}; broken {sum(z and not y for y, z in zip(b, a))}")
    print(f"  on vs off (same trace): fixed {sum(y and not z for y, z in zip(b, x))}, "
          f"broken {sum(z and not y for y, z in zip(b, x))}")
    pron = [diag.pronoun_only(diag.diff(c["text"], f) or []) for c, f in zip(usable, alone)]
    print(f"  pronoun-only errors alone {sum(p for p, ok_ in zip(pron, a) if not ok_)}, "
          f"fixed by context {sum(p and y and not z for p, y, z in zip(pron, b, a))}")


if __name__ == "__main__":
    main()
