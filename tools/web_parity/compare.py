"""Compares native.py and wasm.mjs output record by record: every view after
every key, and every commit. Exit 1 on any difference."""
import json
import sys


def records(path):
    out = {}
    meta = {}
    for line in open(path, encoding="utf-8"):
        r = json.loads(line)
        if "id" in r:
            out[r["id"]] = r
        else:
            meta.update(r)
    return out, meta


def main() -> int:
    a, ma = records(sys.argv[1])
    b, mb = records(sys.argv[2])
    keys = views = diff_cases = 0
    first = None
    for cid, ra in a.items():
        rb = b.get(cid)
        if rb is None:
            diff_cases += 1
            first = first or (cid, "missing in wasm")
            continue
        keys += len(ra["views"])
        bad = ra != rb
        views += sum(x == y for x, y in zip(ra["views"], rb["views"]))
        if bad:
            diff_cases += 1
            if first is None:
                i = next((i for i, (x, y) in enumerate(zip(ra["views"], rb["views"])) if x != y), None)
                first = (cid, f"key {i}: native {ra['views'][i] if i is not None else ra['commits']} / wasm {rb['views'][i] if i is not None else rb['commits']}")
    print(f"native word_model={ma.get('word_model')} wasm word_model={mb.get('word_model')} wasm memory={mb.get('memory_mb')} MB")
    print(f"cases={len(a)} keys={keys} identical views={views} differing cases={diff_cases}")
    if first:
        print("first difference:", first[0], str(first[1])[:600])
    same = diff_cases == 0 and len(a) == len(b) and ma.get("word_model") == mb.get("word_model")
    print("MATCH" if same else "DIFFER")
    return 0 if same else 1


if __name__ == "__main__":
    raise SystemExit(main())
