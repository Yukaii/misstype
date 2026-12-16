"""Part 13 diagnosis: are toned first-choice errors ranking or search misses?

Every sentence is typed cleanly with every tone key, then Return, through the
real Session (`--session-batch`, no picks): that commit is the first choice.
For each wrong commit the same keys are decoded (`--decode-batch`) under four
configurations of the same build and resources:

  app    MISSTYPE_WORD_LM + WEIGHT 0.5 (what the IME ships)
  nonn   app with MISSTYPE_NEURAL_WEIGHT=0 (word model + trigram rerank only)
  nowm   no word model (lexicon + homophone table: the pre-word-model ranker)
  wide   app with the MSNM window opened to 16 candidates and a 100-nat margin

and the reference is located in each list. When it is in none of the lists,
`--decode KEYS --replay REF` says whether picks can reach it (in the lattice
but pruned from the beam) or not (missing word or segmentation).

Development data only: rebuilt v3-dev / v4-dev splits (HPLT web text), the
typing corpus dev rows (synthetic chat/work) and CV-legacy (first_choice_eval
material). Output: a summary on stdout, per-case JSON with --save (local).

  MISSTYPE_RESOURCES=... MISSTYPE_WORD_LM=Resources/word_model.bin \\
  MISSTYPE_WORD_LM_WEIGHT=0.5 python3 tools/probes/homophone-diag/diag.py \\
    --save .cache/homophone-diag/run.json
"""
from __future__ import annotations

import argparse
import json
import os
import re
import subprocess
import sys
import time
from collections import Counter
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path

ROOT = Path(__file__).resolve().parents[3]
sys.path.insert(0, str(ROOT / "tools"))
from first_choice_eval import keys_for, load_cv_legacy  # noqa: E402
from cursor_replay import load_reverse_lexicon, readings_for  # noqa: E402
import typing_eval  # noqa: E402

BIN = Path(os.environ.get("MISSTYPE_DEV", ROOT / "core-zig/zig-out/bin/misstype-dev"))
SPLITS = {"v3-dev": ROOT / ".cache/ranking-v3-dev/confirmation.jsonl",
          "v4-dev": ROOT / ".cache/ranking-v4-dev/confirmation.jsonl"}
PRONOUNS = (set("他她它牠祂"), set("你妳"))
# Orthographic variants with one reading: a convention, not a homophone pick.
VARIANTS = [set(p) for p in ("臺台", "周週", "裡裏", "著着", "污汙", "群羣", "為爲", "麵麪", "峰峯", "床牀")]
# Toned (non-toneless) MSNM defaults, lexicon.zig default_neural_*.
NN_MAX, NN_MARGIN = 5, 3.2

NEWS = re.compile(r"news|media|upmedia|cna\.|udn\.|ltn\.|chinatimes|ettoday|storm\.|setn|tvbs|"
                  r"nownews|epochtimes|ntdtv|rti\.|pts\.|cts\.|ftv|mirrormedia|thenewslens|"
                  r"cheers|commonhealth|parenting|elle\.|bnext|businessweekly|gvm\.|cw\.com|"
                  r"bizman|life\.com\.tw|etlife|vogue|gq\.|womenshealth|harpersbazaar|"
                  r"ctwant|knowing|managertoday|cmmedia|newtalk|peoplenews|taiwanhot|"
                  r"technews|inside\.com|techbang|kairos|eventsinfocus|udn|yahoo|pchome")
SHOP = re.compile(r"books\.com\.tw|kingstone|e-get|goyiz|shopdiy|feebee|1111|yes123|8591|"
                  r"pubu|rakuten|park\.com|momo|shopee|ruten|buy|shop|store|mall|ec\.|"
                  r"car\.|house|loan|ipo|apk|sogi|eprice")


def register(host: str) -> str:
    if NEWS.search(host):
        return "news/magazine"
    if re.search(r"\.(gov|edu|org)\.tw$", host):
        return "gov/edu/org"
    if SHOP.search(host):
        return "commerce/listing"
    return "blog/other"


def load_cases(sets: list[str]) -> list[dict]:
    cases = []
    for name, path in SPLITS.items():
        if name not in sets:
            continue
        for line in path.read_text(encoding="utf-8").splitlines():
            doc, host, text, reading = json.loads(line)
            cases.append(dict(set=name, register=register(host), host=host, doc=doc,
                              text=text, reading=reading))
    reverse = None
    if "corpus" in sets:
        reverse = load_reverse_lexicon()
        for set_name, category, text, reading in typing_eval.load_corpus():
            if set_name != "dev" or not all("一" <= c <= "鿿" for c in text):
                continue  # dev rows only; word choice only (no English/punctuation)
            try:
                reading = reading or readings_for(text, reverse)
            except ValueError:
                continue
            cases.append(dict(set="corpus-dev", register=f"chat:{category}", host="", doc="",
                              text=text, reading=reading))
    if "cv-legacy" in sets:
        reverse = reverse or load_reverse_lexicon()
        for _, text, reading in load_cv_legacy(reverse):
            cases.append(dict(set="cv-legacy", register="read speech", host="", doc="",
                              text=text, reading=reading))
    for case in cases:
        case["keys"] = keys_for(case["reading"], True)
    return cases


def environment(config: str) -> dict:
    env = dict(os.environ)
    if not env.get("MISSTYPE_WORD_LM"):
        raise SystemExit("set MISSTYPE_WORD_LM (and _WEIGHT=0.5) to the app's word_model.bin")
    if config == "nonn":
        env["MISSTYPE_NEURAL_WEIGHT"] = "0"
    elif config == "nowm":
        env.pop("MISSTYPE_WORD_LM")
        env.pop("MISSTYPE_WORD_LM_WEIGHT", None)
    elif config == "wide":
        env["MISSTYPE_NEURAL_MAX_CANDS"] = "16"
        env["MISSTYPE_NEURAL_MARGIN"] = "100"
    return env


def chunks(items, jobs):
    size = max(1, -(-len(items) // jobs))
    return [items[i:i + size] for i in range(0, len(items), size)]


def decode(cases, config, jobs):
    """Per case: (ms, [(text, score, repairs), ...])."""
    env = environment(config)

    def batch(group):
        data = "".join(c["keys"] + "\n" for c in group)
        out = subprocess.run([str(BIN), "--decode-batch", "-"], input=data, capture_output=True,
                             text=True, check=True, env=env).stdout
        blocks = [b for b in out.split("\n\n") if b.strip()]
        assert len(blocks) == len(group), (len(blocks), len(group))
        rows = []
        for block in blocks:
            head, *lines = block.splitlines()
            ms = float(head.rsplit("decode_ms=", 1)[1])
            cands = []
            for line in lines:
                text, score, extra = line.split("\t")[:3]
                cands.append((text, float(score), int(extra.split()[0].split("=")[1])))
            rows.append((ms, cands))
        return rows

    with ThreadPoolExecutor(jobs) as pool:
        return [r for rows in pool.map(batch, chunks(cases, jobs)) for r in rows]


def session(cases, jobs, env=None, keys=None):
    """Committed text of `keys + ⏎` (or case keys) per case, and per-key ms."""
    env = env or environment("app")
    keys = keys or [c["keys"] + "⏎" for c in cases]

    def batch(group):
        data = "".join(k + "\n" for k in group)
        out = subprocess.run([str(BIN), "--session-batch", "-"], input=data, capture_output=True,
                             text=True, check=True, env=env).stdout.splitlines()
        assert len(out) == len(group)
        return [json.loads(line) for line in out]

    with ThreadPoolExecutor(jobs) as pool:
        rows = [r for rs in pool.map(batch, chunks(keys, jobs)) for r in rs]
    return [r["final"] for r in rows], [ms for r in rows for ms in r["ms"]]


def replay(case) -> int | None:
    out = subprocess.run([str(BIN), "--decode", case["keys"], "--replay", case["text"]],
                         capture_output=True, text=True, check=True,
                         env=environment("app")).stdout
    line = next(l for l in out.splitlines() if l.startswith("replay aligned"))
    picks = line.split("picks=")[1].split()[0]
    return None if picks == "-" else int(picks)


def locate(text, cands):
    """(1-based rank or 0, margin = top score - ref score or None)."""
    for i, (t, s, _) in enumerate(cands, 1):
        if t == text:
            return i, cands[0][1] - s
    return 0, None


def nn_eligible(text, cands):
    """Would the toned MSNM pass rescore `text`? Top 5 candidates with no more
    repairs than the top, within 3.2 nats (recovery-lane flags are not
    printed; with clean toned keys they are rare)."""
    if not cands:
        return False
    top_s, top_r = cands[0][1], cands[0][2]
    seen = 0
    for t, s, r in cands:
        if r > top_r:
            continue
        if seen >= NN_MAX or s < top_s - NN_MARGIN:
            return False
        seen += 1
        if t == text:
            return True
    return False


def diff(ref, got):
    if len(ref) != len(got):
        return None
    return [(i, a, b) for i, (a, b) in enumerate(zip(ref, got)) if a != b]


def pronoun_only(d):
    return bool(d) and all(any({a, b} <= g for g in PRONOUNS) for _, a, b in d)


def variant_only(d):
    return bool(d) and all(any({a, b} <= g for g in VARIANTS) for _, a, b in d)


def kind(row):
    if row["ndiff"] is None:
        return "length differs"
    if row["pronoun_only"]:
        return "pronoun-only (他她它/你妳)"
    if row["variant_only"]:
        return "variant-only (臺台, 周週…)"
    return "1 char" if row["ndiff"] == 1 else ("2 chars" if row["ndiff"] == 2 else "3+ chars")


def spans(d):
    """Contiguous differing runs as (ref, got) strings."""
    out, run = [], []
    for item in d:
        if run and item[0] != run[-1][0] + 1:
            out.append(run)
            run = []
        run.append(item)
    if run:
        out.append(run)
    return [("".join(a for _, a, _ in r), "".join(b for _, _, b in r)) for r in out]


def rank_bin(rank):
    if rank == 0:
        return "absent"
    if rank == 1:
        return "1 (decode right, Session commit differs)"
    if rank <= 4:
        return "2-4"
    if rank <= 16:
        return "5-16"
    return "17+"


def stage(row):
    """Which stage loses an in-list reference."""
    a, b, c = row["rank"]["app"], row["rank"]["nonn"], row["rank"]["nowm"]
    if a == 1:
        return "decode top right; Session commit differs"
    if b == 1:
        return "MSNM flips a correct word-model pick"
    if row["eligible"]:
        return "MSNM sees it and loses" if row["rank"]["wide"] != 1 else "MSNM sees it; loses only in the narrow window"
    if row["rank"]["wide"] == 1:
        return "outside MSNM window; wide window fixes"
    if c == 1:
        return "word model flips a correct lexicon pick; outside MSNM window"
    return "outside MSNM window; wide window does not fix"


def main():
    p = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    p.add_argument("--sets", default="v3-dev,v4-dev,corpus,cv-legacy")
    p.add_argument("--jobs", type=int, default=8)
    p.add_argument("--save", type=Path)
    args = p.parse_args()
    cases = load_cases(args.sets.split(","))
    t0 = time.perf_counter()
    finals, key_ms = session(cases, args.jobs)
    t_session = time.perf_counter() - t0
    lists, t_decode = {}, {}
    for config in ("app", "nonn", "nowm", "wide"):
        t = time.perf_counter()
        lists[config] = decode(cases, config, args.jobs)
        t_decode[config] = time.perf_counter() - t
    errors = []
    for i, (case, final) in enumerate(zip(cases, finals)):
        case["final"] = final
        case["decode_top"] = lists["app"][i][1][0][0] if lists["app"][i][1] else ""
        if final == case["text"]:
            continue
        row = dict(case)
        row["rank"], row["margin"] = {}, {}
        for config in lists:
            row["rank"][config], row["margin"][config] = locate(case["text"], lists[config][i][1])
        row["eligible"] = nn_eligible(case["text"], lists["nonn"][i][1])
        d = diff(case["text"], final)
        row["ndiff"] = len(d) if d is not None else None
        row["pronoun_only"] = pronoun_only(d) if d else False
        row["variant_only"] = variant_only(d) if d else False
        row["spans"] = spans(d) if d else []
        row["pairs"] = [(a, b) for _, a, b in d] if d else []
        errors.append(row)
    t = time.perf_counter()
    absent = [r for r in errors if r["rank"]["app"] == 0]
    with ThreadPoolExecutor(args.jobs) as pool:
        for row, picks in zip(absent, pool.map(replay, absent)):
            row["replay_picks"] = picks
    t_replay = time.perf_counter() - t

    def pct(n, d):
        return f"{n:5d} ({100 * n / d:5.1f}%)" if d else f"{n:5d}"

    print(f"cases {len(cases)}  wrong commits {len(errors)}  "
          f"session!=decode top {sum(c['final'] != c['decode_top'] for c in cases)}")
    by_set = Counter(c["set"] for c in cases)
    for s in by_set:
        n = by_set[s]
        app = [lists['app'][i][1] for i, c in enumerate(cases) if c["set"] == s]
        at = lambda k: sum(any(t == c["text"] for t, _, _ in L[:k]) for c, L in
                           zip([c for c in cases if c["set"] == s], app))
        e = sum(r["set"] == s for r in errors)
        print(f"  {s:11} n={n:5d} commit-exact {n - e:5d} ({100 * (n - e) / n:5.1f}%)  "
              f"decode @1/@4/@16 {at(1)}/{at(4)}/{at(16)}")
    print("\n== decode @1 per stage (all cases), and net change into the next stage")
    order = ("nowm", "nonn", "app", "wide")
    hit = {k: [bool(L[1]) and L[1][0][0] == c["text"] for c, L in zip(cases, lists[k])] for k in order}
    for i, k in enumerate(order):
        line = f"  {k:5} @1 {sum(hit[k]):5d} ({100 * sum(hit[k]) / len(cases):5.1f}%)"
        if i:
            prev = "nonn" if k == "wide" else order[i - 1]
            w = sum(y and not x for x, y in zip(hit[prev], hit[k]))
            l = sum(x and not y for x, y in zip(hit[prev], hit[k]))
            line += f"   vs {prev}: +{w} / -{l}"
        print(line)
    mism = [(c["final"] == c["text"], c["decode_top"] == c["text"]) for c in cases if c["final"] != c["decode_top"]]
    print(f"  Session commit != decode top: {len(mism)} (commit right {sum(a for a, _ in mism)}, "
          f"decode right {sum(b for _, b in mism)}, both wrong {sum(not a and not b for a, b in mism)})")
    groups = {"all": errors, **{s: [r for r in errors if r["set"] == s] for s in by_set}}
    for name, rows in groups.items():
        n = len(rows)
        if not n:
            continue
        print(f"\n== {name}: {n} wrong commits")
        nd = Counter("len" if r["ndiff"] is None else min(r["ndiff"], 4) for r in rows)
        print("  differing chars:", {("4+" if k == 4 else k): v for k, v in sorted(nd.items(), key=str)})
        for k, v in Counter(kind(r) for r in rows).most_common():
            print(f"  kind {k:30} {pct(v, n)}")
        bins = Counter(rank_bin(r["rank"]["app"]) for r in rows)
        for b in ("1 (decode right, Session commit differs)", "2-4", "5-16", "17+", "absent"):
            print(f"  ref rank {b:6}: {pct(bins[b], n)}")
        core = [r for r in rows if not (r["pronoun_only"] or r["variant_only"])]
        cb = Counter(rank_bin(r["rank"]["app"]) for r in core)
        print(f"  excluding pronoun/variant ({len(core)}): " +
              ", ".join(f"{b} {pct(cb[b], len(core)).strip()}" for b in
                        ("1 (decode right, Session commit differs)", "2-4", "5-16", "17+", "absent")))
        ab = [r for r in rows if r["rank"]["app"] == 0]
        if ab:
            in_other = sum(any(r["rank"][c] for c in ("nonn", "nowm", "wide")) for r in ab)
            reach = sum(r.get("replay_picks") is not None for r in ab)
            print(f"    absent: in another config's list {in_other}; reachable by picks "
                  f"(in lattice, pruned) {reach}; unreachable {len(ab) - reach}")
        inl = [r for r in rows if r["rank"]["app"] > 0]
        for k, v in Counter(stage(r) for r in inl).most_common():
            print(f"  [in-list] {k:58} {pct(v, len(inl))}")
    print("\n== register (wrong commits / cases)")
    reg_n = Counter(c["register"] if not c["register"].startswith("chat") else "chat (synthetic)"
                    for c in cases)
    reg_e = Counter(r["register"] if not r["register"].startswith("chat") else "chat (synthetic)"
                    for r in errors)
    for k, n in reg_n.most_common():
        rows = [r for r in errors if (r["register"] if not r["register"].startswith("chat")
                                      else "chat (synthetic)") == k]
        inl = sum(r["rank"]["app"] > 0 for r in rows)
        print(f"  {k:18} {reg_e[k]:4d}/{n:5d} wrong ({100 * reg_e[k] / n:5.1f}%), "
              f"exact {100 * (n - reg_e[k]) / n:5.1f}%; in-list {inl}, absent {len(rows) - inl}")
    print("\n== margins (nats, top - ref), median over in-list errors")
    inl = [r for r in errors if r["rank"]["app"] > 0]
    for config in ("nowm", "nonn", "app"):
        ms = sorted(r["margin"][config] for r in inl if r["margin"][config] is not None)
        if ms:
            q = lambda f: ms[min(len(ms) - 1, int(f * len(ms)))]
            print(f"  {config:5} n={len(ms):4d} p25 {q(.25):6.2f} median {q(.5):6.2f} p75 {q(.75):6.2f}")
    print("\n== top confusion pairs (ref -> committed), single characters")
    pairs = Counter(p for r in errors for p in r["pairs"])
    for (a, b), n in pairs.most_common(10):
        print(f"  {a}->{b} {n}")
    print("== top confusion spans (contiguous)")
    sp = Counter(s for r in errors for s in map(tuple, r["spans"]))
    for (a, b), n in sp.most_common(10):
        print(f"  {a}->{b} {n}")
    dm = sorted(ms for L in lists["app"] for ms in [L[0]])
    km = sorted(key_ms)
    print(f"\n== latency: app decode_ms p50 {dm[len(dm) // 2]:.2f} p95 {dm[int(.95 * len(dm))]:.2f}; "
          f"session per-key p50 {km[len(km) // 2]:.2f} p95 {km[int(.95 * len(km))]:.2f} ms; wall: "
          f"session {t_session:.1f}s, decode " +
          ", ".join(f"{k} {v:.1f}s" for k, v in t_decode.items()) +
          f", replay {t_replay:.1f}s ({len(absent)} cases), jobs {args.jobs}")
    if args.save:
        args.save.parent.mkdir(parents=True, exist_ok=True)
        args.save.write_text(json.dumps(errors, ensure_ascii=False, indent=0))


if __name__ == "__main__":
    main()
