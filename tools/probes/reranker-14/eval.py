"""Part 14 checkpoint evaluation on the Part 13 development mix.

For each candidate word model (an MSTL v2 file with an embedded MSNM trailer,
or a bare `.msnm` that is packed onto the shipped MSTL on the fly), every dev
sentence is typed and committed through the real Session (`--session-batch`)
and decoded (`--decode-batch`) with the model and with `MISSTYPE_NEURAL_WEIGHT=0`.
Reported per model, against the first model (the baseline):

  * commit exact on dev-A (tuning, ~75 %), dev-B (held back, ~25 %) and all;
    dev-B is printed only with --show-dev-b so selection never looks at it
  * fixed / broken against the baseline, bucketed by where the reference sat
    in the baseline's list (Part 13 buckets: rank 2-4, 5-16, outside 16)
  * pronoun-only and orthographic-variant errors separately (not optimized)
  * MSNM fixes / breaks: decode @1 with the model vs `nonn` (neural weight 0)

`--toneless` drops every tone key (same sentences) as a regression check.
Development data only (the Part 13 sets). Per-case output stays in .cache.
"""
from __future__ import annotations

import argparse
import hashlib
import json
import os
import sys
import tempfile
from collections import Counter
from pathlib import Path

ROOT = Path(__file__).resolve().parents[3]
sys.path.insert(0, str(ROOT / "tools/probes/homophone-diag"))
sys.path.insert(0, str(ROOT / "tools"))
import diag  # noqa: E402
from first_choice_eval import keys_for  # noqa: E402

SHIPPED = ROOT / "Resources/word_model.bin"


def dev_part(text: str) -> str:
    """Stable 75/25 split of the dev mix by sentence hash."""
    return "B" if int(hashlib.sha256(text.encode()).hexdigest()[-1], 16) >= 12 else "A"


def mstl_body(path: Path) -> bytes:
    data = path.read_bytes()
    i = data.rfind(b"MSNM")
    flags = int.from_bytes(data[6:8], "little")
    if not flags & 2:
        return data
    body = bytearray(data[:i])
    body[6:8] = (flags & ~2).to_bytes(2, "little")
    return bytes(body)


def as_word_model(path: Path, tmp: Path) -> Path:
    if path.read_bytes()[:4] == b"MSTL":
        return path
    body = bytearray(mstl_body(SHIPPED))
    flags = int.from_bytes(body[6:8], "little")
    body[6:8] = (flags | 2).to_bytes(2, "little")
    out = tmp / (path.stem + ".bin")
    out.write_bytes(bytes(body) + path.read_bytes())
    return out


def bucket(rank: int) -> str:
    if rank == 0:
        return "outside16"
    if rank == 1:
        return "rank1"
    return "rank2-4" if rank <= 4 else "rank5-16"


def run(model: Path, cases, jobs: int, extra: dict):
    env = dict(os.environ, MISSTYPE_WORD_LM=str(model), MISSTYPE_WORD_LM_WEIGHT="0.5")
    env.pop("MISSTYPE_NEURAL_WEIGHT", None)
    env.update(extra)
    finals, key_ms = diag.session(cases, jobs, env=env, keys=[c["keys"] + "⏎" for c in cases])
    saved_env = dict(os.environ)
    os.environ["MISSTYPE_WORD_LM"] = str(model)
    os.environ.update(extra)
    try:
        app = diag.decode(cases, "app", jobs)
    finally:
        os.environ.clear()
        os.environ.update(saved_env)
    return finals, app, key_ms


def main():
    p = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    p.add_argument("models", nargs="+", help="baseline first: word_model.bin or .msnm, optionally "
                   "followed by @ENV=VAL,ENV=VAL (e.g. ship.msnm@MISSTYPE_NEURAL_WEIGHT=0.5)")
    p.add_argument("--sets", default="v3-dev,v4-dev,corpus,cv-legacy")
    p.add_argument("--toneless", action="store_true")
    p.add_argument("--jobs", type=int, default=8)
    p.add_argument("--show-dev-b", action="store_true")
    p.add_argument("--save", type=Path, help="per-case JSON (local, contains corpus text)")
    args = p.parse_args()

    cases = diag.load_cases(args.sets.split(","))
    for c in cases:
        if args.toneless:
            c["keys"] = keys_for(c["reading"], False)
        c["part"] = dev_part(c["text"])
    nonn = diag.decode(cases, "nonn", args.jobs)
    nonn_top = [L[1][0][0] if L[1] else "" for L in nonn]

    results = []
    with tempfile.TemporaryDirectory() as td:
        for spec in args.models:
            path, _, extra = spec.partition("@")
            extra = dict(kv.split("=", 1) for kv in extra.split(",") if kv)
            wm = as_word_model(Path(path), Path(td))
            finals, app, key_ms = run(wm, cases, args.jobs, extra)
            results.append((spec, finals, app, key_ms))

    base_finals, base_app = results[0][1], results[0][2]
    base_rank = [diag.locate(c["text"], L[1])[0] for c, L in zip(cases, base_app)]

    def kind_of(c, got):
        d = diag.diff(c["text"], got)
        if d and diag.pronoun_only(d):
            return "pronoun"
        if d and diag.variant_only(d):
            return "variant"
        return "core"

    parts = ["A", "B", "all"] if args.show_dev_b else ["A"]
    sel = lambda part: [i for i, c in enumerate(cases) if part == "all" or c["part"] == part]
    tag = "toneless" if args.toneless else "toned"
    print(f"{tag}: {len(cases)} cases (A {len(sel('A'))}, B {len(sel('B'))})")
    per_case = []
    for m, finals, app, key_ms in results:
        top = [L[1][0][0] if L[1] else "" for L in app]
        km = sorted(key_ms)
        dm = sorted(L[0] for L in app)
        print(f"\n== {Path(m).name}  per-key p50 {km[len(km)//2]:.2f} p95 {km[int(.95*len(km))]:.2f} ms;"
              f" decode p50 {dm[len(dm)//2]:.2f} p95 {dm[int(.95*len(dm))]:.2f} ms")
        for part in parts:
            idx = sel(part)
            ok = sum(finals[i] == cases[i]["text"] for i in idx)
            fixed = Counter()
            broke = Counter()
            for i in idx:
                was = base_finals[i] == cases[i]["text"]
                now = finals[i] == cases[i]["text"]
                if was == now:
                    continue
                k = kind_of(cases[i], base_finals[i] if not was else finals[i])
                key = (bucket(base_rank[i]) if not was else "") + ("" if k == "core" else f"/{k}")
                (fixed if now else broke)[key or "core"] += 1
            nn_fix = sum(top[i] == cases[i]["text"] and nonn_top[i] != cases[i]["text"] for i in idx)
            nn_break = sum(top[i] != cases[i]["text"] and nonn_top[i] == cases[i]["text"] for i in idx)
            wrong = [i for i in idx if finals[i] != cases[i]["text"]]
            kinds = Counter(kind_of(cases[i], finals[i]) for i in wrong)
            print(f"  dev-{part:3} exact {ok:5d}/{len(idx)} ({100*ok/len(idx):5.2f}%)  "
                  f"+{sum(fixed.values())}/-{sum(broke.values())} vs base  "
                  f"MSNM fix/break vs nonn {nn_fix}/{nn_break}  "
                  f"wrong: core {kinds['core']} pronoun {kinds['pronoun']} variant {kinds['variant']}")
            if fixed or broke:
                print(f"         fixed {dict(sorted(fixed.items()))}  broke {dict(sorted(broke.items()))}")
        per_case.append({"model": str(m), "finals": finals, "top": top})
    if args.save:
        args.save.parent.mkdir(parents=True, exist_ok=True)
        args.save.write_text(json.dumps({"cases": [{k: c[k] for k in ("set", "text", "part")} for c in cases],
                                         "nonn_top": nonn_top, "runs": per_case}, ensure_ascii=False))


if __name__ == "__main__":
    main()
