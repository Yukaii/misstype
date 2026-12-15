"""Mine fresh close-candidate training and validation lists for toneless-first distillation.

Uses the current shipped decoder (Resources/word_model.bin, MSTL v2 + MSNM v1)
in two passes on pure Tier-0 Taiwan training text:
  - Pass A (MISSTYPE_NEURAL_WEIGHT=0): exact pre-neural lattice+trigram base scores
    and the exact in-gate candidate set (top-5 clean candidates within 3.2 nats).
  - Pass B (shipped defaults): exact shipped decoder ranking to identify misses,
    false promotions (base right, shipped wrong), and neural fixes.

Strictly excludes every evaluation sentence in typing_corpus.tsv (dev, holdout,
mixed), cursor_replay.py, and Common Voice (cv-legacy + all validated_sentences.tsv)
by exact match, 6-7 char sentence substring match, and 8-char sliding-window overlap
across both reference text and every candidate string.
"""
import argparse
import json
import os
import random
import re
import subprocess
import sys
import time
from concurrent.futures import ProcessPoolExecutor, as_completed
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
sys.path.insert(0, str(ROOT / "tools"))
import cursor_replay as cr  # noqa: E402
from cursor_replay import TONE_TO_KEY, ZHUYIN_TO_KEY, load_reverse_lexicon, readings_for, split_tone  # noqa: E402

DEV_BIN = ROOT / "core-zig/zig-out/bin/misstype-dev"
HAN_RUN4 = re.compile(r"[\u4e00-\u9fff]{4,}")


def build_exclusions(extra_files: list[Path]) -> tuple[set[str], set[str], set[str], dict]:
    """Return (excl_exact, excl_8grams, excl_67, stats) from all public eval sets."""
    sources: dict[str, int] = {}
    raw_strings: set[str] = set()

    def add_str(s: str):
        s = s.strip()
        if not s:
            return
        raw_strings.add(s)
        for run in HAN_RUN4.findall(s):
            raw_strings.add(run)

    # 1. tools/eval/typing_corpus.tsv (dev, holdout, mixed-dev, mixed-holdout)
    tc = ROOT / "tools/eval/typing_corpus.tsv"
    n_tc = 0
    if tc.exists():
        for line in tc.read_text(encoding="utf-8").splitlines():
            if line.strip() and not line.startswith("#"):
                parts = line.split("\t")
                if len(parts) >= 3:
                    add_str(parts[2])
                    n_tc += 1
    sources["typing_corpus"] = n_tc

    # 2. cursor_replay built-in SEED, DEV_EXTRA, HOLDOUT
    n_cr = 0
    for text, _ in cr.SEED:
        add_str(text)
        n_cr += 1
    for text in list(cr.DEV_EXTRA) + list(cr.HOLDOUT):
        add_str(text)
        n_cr += 1
    sources["cursor_replay"] = n_cr

    # 3. Common Voice validated_sentences.tsv (all rows -> covers cv-legacy and external_v1)
    cv = Path.home() / ".cache/misstype/cv/validated_sentences.tsv"
    n_cv = 0
    if cv.exists():
        for line in cv.read_text(encoding="utf-8").splitlines()[1:]:
            parts = line.split("\t")
            if len(parts) >= 2:
                add_str(parts[1])
                n_cv += 1
    sources["cv_all"] = n_cv

    # 4. Optional extra exclusion lists (e.g. previous exclude.txt)
    for ep in extra_files:
        if ep.exists():
            n_ep = 0
            for line in ep.read_text(encoding="utf-8").splitlines():
                s = line.strip()
                if s:
                    add_str(s)
                    n_ep += 1
            sources[str(ep.name)] = n_ep

    excl_exact = set(raw_strings)
    excl_8grams: set[str] = set()
    excl_67: set[str] = set()
    for s in raw_strings:
        n = len(s)
        if n >= 8:
            for i in range(n - 7):
                excl_8grams.add(s[i : i + 8])
        elif 6 <= n <= 7:
            excl_67.add(s)

    stats = {
        "sources": sources,
        "excl_exact": len(excl_exact),
        "excl_8grams": len(excl_8grams),
        "excl_67": len(excl_67),
    }
    return excl_exact, excl_8grams, excl_67, stats


def check_excluded(text: str, excl_exact: set[str], excl_8grams: set[str], excl_67: set[str]) -> str | None:
    if text in excl_exact:
        return "exact"
    n = len(text)
    if n >= 8:
        for i in range(n - 7):
            if text[i : i + 8] in excl_8grams:
                return "8gram"
    if n >= 6:
        for L in (6, 7):
            if n >= L:
                for i in range(n - L + 1):
                    if text[i : i + L] in excl_67:
                        return "sub67"
    return None


def is_pure_han(s: str) -> bool:
    for c in s:
        if not ("\u4e00" <= c <= "\u9fff"):
            return False
    return True


def keys_for_mode(reading: str, mode: int, rng: random.Random) -> str:
    """mode: 0=toned, 1=partial-tone (15-55% tones, mixed), 2=toneless."""
    sylls = reading.split()
    n = len(sylls)
    if mode == 1 and n >= 2:
        p_tone = rng.uniform(0.15, 0.55)
        keep = [rng.random() < p_tone for _ in range(n)]
        if not any(keep):
            keep[rng.randrange(n)] = True
        if all(keep):
            keep[rng.randrange(n)] = False
    else:
        keep = [mode == 0] * n

    out = []
    for syl, kt in zip(sylls, keep):
        base, tone = split_tone(syl)
        out.extend(ZHUYIN_TO_KEY[s] for s in base)
        if kt:
            out.append(TONE_TO_KEY[tone])
    return "".join(out)


def parse_clean_cands(blk: str) -> list[tuple[str, float]]:
    cands = []
    for line in blk.splitlines()[1:]:
        parts = line.split("\t")
        if len(parts) < 3:
            continue
        if "repairs=0" not in parts[2]:
            continue
        cands.append((parts[0], float(parts[1])))
    return cands


def process_shard_worker(task):
    (
        shard_path,
        max_clauses,
        seed,
        is_val,
        excl_exact,
        excl_8grams,
        excl_67,
        vocab_chars,
        model_path,
        margin,
        max_k,
        close_win_keep,
        easy_keep,
        opts,
    ) = task

    rng = random.Random(seed)
    reverse = load_reverse_lexicon()

    lines = shard_path.read_text(encoding="utf-8", errors="ignore").splitlines()
    rng.shuffle(lines)

    seen: set[str] = set()
    sampled: list[tuple[str, int, str]] = []
    rej = {"exact": 0, "8gram": 0, "sub67": 0}

    # Mode input weights:
    # For natural val: 55% toneless, 25% partial-tone, 20% toned (2.75:1 toneless:toned)
    # For train: 50% toneless, 25% partial-tone, 25% toned (because toned has slightly
    # lower in-gate rate, giving ~2.5-3.0:1 toneless:toned in the final mined set)
    w_toned = 0.20 if is_val else 0.25
    w_part = 0.25
    if opts.get("mode_weights"):
        w_toned, w_part, _ = opts["mode_weights"]

    for raw in lines:
        if len(sampled) >= max_clauses:
            break
        if "\t" in raw:
            continue
        text = raw.strip()
        n = len(text)
        if n < 4 or n > 15:
            continue
        if text in seen:
            continue
        if not is_pure_han(text):
            continue
        reason = check_excluded(text, excl_exact, excl_8grams, excl_67)
        if reason is not None:
            rej[reason] += 1
            continue
        if sum(1 for c in text if c not in vocab_chars) > 1:
            continue
        try:
            rdg = readings_for(text, reverse)
        except ValueError:
            continue
        seen.add(text)
        u = rng.random()
        mode = 0 if u < w_toned else (1 if u < w_toned + w_part else 2)
        keys = keys_for_mode(rdg, mode, rng)
        sampled.append((text, mode, keys))

    base_env = os.environ.copy()
    base_env["MISSTYPE_WORD_LM"] = str(model_path)
    base_env["MISSTYPE_WORD_LM_WEIGHT"] = "0.5"
    base_env["MISSTYPE_NEURAL_WEIGHT"] = "0"

    ship_env = os.environ.copy()
    ship_env["MISSTYPE_WORD_LM"] = str(model_path)
    ship_env["MISSTYPE_WORD_LM_WEIGHT"] = "0.5"
    ship_env.pop("MISSTYPE_NEURAL_WEIGHT", None)

    kept_rows: list[tuple[str, str]] = []  # (tgt_text, tsv_line)
    counters = {
        "decoded": 0,
        "in_gate": 0,
        "cand_excl": 0,
        "ship_miss": 0,
        "false_promo": 0,
        "neural_fix": 0,
        "close_win": 0,
        "easy_win": 0,
        "mode_0": 0,
        "mode_1": 0,
        "mode_2": 0,
    }

    chunk_size = 4000
    for start in range(0, len(sampled), chunk_size):
        chunk = sampled[start : start + chunk_size]
        inp = "\n".join(item[2] for item in chunk) + "\n"

        proc_base = subprocess.run(
            [str(DEV_BIN), "--decode-batch", "-"],
            input=inp, env=base_env, capture_output=True, text=True, check=True,
        )
        proc_ship = subprocess.run(
            [str(DEV_BIN), "--decode-batch", "-"],
            input=inp, env=ship_env, capture_output=True, text=True, check=True,
        )
        blocks_base = [b for b in proc_base.stdout.split("\n\n") if b.strip()]
        blocks_ship = [b for b in proc_ship.stdout.split("\n\n") if b.strip()]
        if len(blocks_base) != len(chunk) or len(blocks_ship) != len(chunk):
            raise RuntimeError(f"{shard_path.name}: batch count mismatch")

        for (tgt, mode, _keys), blk_b, blk_s in zip(chunk, blocks_base, blocks_ship):
            counters["decoded"] += 1
            cands_b = parse_clean_cands(blk_b)
            if len(cands_b) < 2:
                continue
            top_b = cands_b[0][1]
            # Exact runtime MSNM v1 eligibility gate: top max_k clean candidates within margin nats
            # (fully toneless runs of >= 4 syllables use the wider toneless window).
            k_m, w_m = max_k, margin
            if opts.get("toneless_window") and mode == 2 and len(tgt) >= 4:
                k_m, w_m = opts["toneless_window"]
            elig = [(t, s) for t, s in cands_b[:k_m] if top_b - s <= w_m]
            if len(elig) < 2:
                continue
            base_rank = next((i for i, (t, _) in enumerate(elig) if t == tgt), -1)
            if base_rank < 0 and opts.get("append_ref"):
                # Reference outside the rerank window but inside the clean 16-best:
                # keep it as an extra (harder) training candidate.
                full_rank = next((i for i, (t, _) in enumerate(cands_b[:16]) if t == tgt), -1)
                if full_rank >= 0:
                    elig = elig + [cands_b[full_rank]]
                    base_rank = len(elig) - 1
            if base_rank < 0:
                continue

            # Exclude if ANY candidate in the list hits evaluation exclusion
            if any(check_excluded(t, excl_exact, excl_8grams, excl_67) is not None for t, _ in elig):
                counters["cand_excl"] += 1
                continue

            counters["in_gate"] += 1

            cands_s = parse_clean_cands(blk_s)
            ship_rank = next((i for i, (t, _) in enumerate(cands_s) if t == tgt), -1)
            ship_gap = (cands_s[0][1] - cands_s[1][1]) if len(cands_s) >= 2 else 99.0
            base_gap = elig[0][1] - elig[1][1]

            is_ship_miss = ship_rank != 0
            is_false_promo = (base_rank == 0) and (ship_rank != 0)
            is_neural_fix = (base_rank > 0) and (ship_rank == 0)
            is_close_win = (base_rank == 0) and (ship_rank == 0) and (base_gap <= 2.0 or ship_gap <= 2.0)

            if not is_val and not opts.get("natural"):
                # Keep 100% of shipped misses, false promotions, and neural fixes;
                # subsample easy agreements to keep high density of informative pairs
                # while retaining strong calibration coverage.
                if is_ship_miss:
                    pass
                elif is_neural_fix:
                    pass
                elif is_close_win:
                    if rng.random() >= close_win_keep:
                        continue
                else:
                    if rng.random() >= easy_keep:
                        continue

            if is_ship_miss:
                counters["ship_miss"] += 1
            if is_false_promo:
                counters["false_promo"] += 1
            if is_neural_fix:
                counters["neural_fix"] += 1
            if is_close_win:
                counters["close_win"] += 1
            if not is_ship_miss and not is_neural_fix and not is_close_win:
                counters["easy_win"] += 1
            counters[f"mode_{mode}"] += 1

            if not is_val and not opts.get("natural"):
                # Compact list for training: keep up to 3 candidates on misses/fixes
                # (always preserving tgt + top competitors), and top-2 (or 3 if very tight)
                # on agreements so 7B teacher scoring focuses compute on close decisions.
                if is_ship_miss or is_neural_fix:
                    if base_rank < 3:
                        sel = elig[:3]
                        sel_tgt = base_rank
                    else:
                        sel = elig[:2] + [elig[base_rank]]
                        sel_tgt = 2
                else:
                    if len(elig) >= 3 and (elig[0][1] - elig[2][1]) <= 1.5:
                        sel = elig[:3]
                    else:
                        sel = elig[:2]
                    sel_tgt = 0
            else:
                sel = elig
                sel_tgt = base_rank

            fields = [str(mode), str(sel_tgt), str(base_rank), str(ship_rank)]
            fields.extend(f"{t}|{s:.4f}" for t, s in sel)
            kept_rows.append((tgt, "\t".join(fields)))

    return shard_path.name, is_val, counters, rej, kept_rows


def main():
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument("--shards-dir", type=Path, required=True)
    p.add_argument("--vocab", type=Path, required=True)
    p.add_argument("--model", type=Path, default=ROOT / "Resources/word_model.bin")
    p.add_argument("--extra-exclude", type=Path, action="append", default=[])
    p.add_argument("--per-shard", type=int, default=26000)
    p.add_argument("--val-clauses", type=int, default=16000)
    p.add_argument("--margin", type=float, default=3.2)
    p.add_argument("--max-k", type=int, default=5)
    p.add_argument("--close-win-keep", type=float, default=0.55)
    p.add_argument("--easy-keep", type=float, default=0.25)
    p.add_argument("--jobs", type=int, default=8)
    p.add_argument("--mode-weights", default="", help="toned,partial,toneless input shares (train and val)")
    p.add_argument("--toneless-window", default="", help="K,MARGIN for fully toneless clauses, e.g. 10,6.0")
    p.add_argument("--natural", action="store_true",
                   help="keep every in-gate list with its full window (no subsampling or compaction)")
    p.add_argument("--append-ref", action="store_true",
                   help="also keep lists whose reference is outside the window but in the clean 16-best")
    p.add_argument("--train-shards", type=int, default=0, help="use only the first N training shards")
    p.add_argument("--out-train", type=Path, required=True)
    p.add_argument("--out-val", type=Path, required=True)
    p.add_argument("--out-meta", type=Path, required=True)
    args = p.parse_args()

    t0 = time.time()
    excl_exact, excl_8grams, excl_67, excl_stats = build_exclusions(args.extra_exclude)
    vocab_meta = json.loads(args.vocab.read_text(encoding="utf-8"))
    vocab_chars = set(vocab_meta["chars"])
    shards = sorted(args.shards_dir.glob("t0_*.txt"))
    if len(shards) < 2:
        raise SystemExit(f"Expected >= 2 t0_*.txt shards in {args.shards_dir}")

    train_shards = shards[:-1]
    val_shard = shards[-1]
    if args.train_shards:
        train_shards = train_shards[: args.train_shards]
    opts = {"natural": args.natural, "append_ref": args.append_ref}
    if args.mode_weights:
        opts["mode_weights"] = tuple(float(x) for x in args.mode_weights.split(","))
    if args.toneless_window:
        k, m = args.toneless_window.split(",")
        opts["toneless_window"] = (int(k), float(m))
    print(
        f"Exclusions: exact={excl_stats['excl_exact']:,} 8grams={excl_stats['excl_8grams']:,} "
        f"sub67={excl_stats['excl_67']:,} | sources={excl_stats['sources']}",
        flush=True,
    )
    print(f"Train shards={len(train_shards)} ({train_shards[0].name}..{train_shards[-1].name}), val={val_shard.name}", flush=True)

    tasks = [
        (
            s, args.per_shard, 2026 + i, False,
            excl_exact, excl_8grams, excl_67, vocab_chars,
            args.model, args.margin, args.max_k, args.close_win_keep, args.easy_keep, opts,
        )
        for i, s in enumerate(train_shards)
    ]
    tasks.append((
        val_shard, args.val_clauses, 9999, True,
        excl_exact, excl_8grams, excl_67, vocab_chars,
        args.model, args.margin, args.max_k, 1.0, 1.0, opts,
    ))

    raw_train: list[tuple[str, str]] = []
    raw_val: list[tuple[str, str]] = []
    tot_train = {}
    tot_val = {}
    tot_rej = {"exact": 0, "8gram": 0, "sub67": 0}

    with ProcessPoolExecutor(max_workers=args.jobs) as pool:
        futs = [pool.submit(process_shard_worker, t) for t in tasks]
        for fut in as_completed(futs):
            name, is_val, counters, rej, rows = fut.result()
            for k, v in rej.items():
                tot_rej[k] += v
            tag = "VAL" if is_val else "TRN"
            print(
                f"  [{tag}] {name}: decoded={counters['decoded']:,} in_gate={counters['in_gate']:,} "
                f"kept={len(rows):,} miss={counters['ship_miss']:,} fp={counters['false_promo']:,} "
                f"nfix={counters['neural_fix']:,} modes={counters['mode_0']}/{counters['mode_1']}/{counters['mode_2']}",
                flush=True,
            )
            if is_val:
                raw_val = rows
                tot_val = counters
            else:
                raw_train.extend(rows)
                for k, v in counters.items():
                    tot_train[k] = tot_train.get(k, 0) + v

    # Deduplicate globally and ensure zero exact or 8-char overlap between val and train
    val_seen: set[str] = set()
    val_8grams: set[str] = set()
    val_lines: list[str] = []
    for tgt, line in raw_val:
        if tgt in val_seen:
            continue
        val_seen.add(tgt)
        if len(tgt) >= 8:
            for i in range(len(tgt) - 7):
                val_8grams.add(tgt[i : i + 8])
        val_lines.append(line)

    train_seen: set[str] = set()
    train_lines: list[str] = []
    dup_or_val_overlap = 0
    for tgt, line in raw_train:
        if tgt in train_seen or tgt in val_seen:
            dup_or_val_overlap += 1
            continue
        if len(tgt) >= 8 and any(tgt[i : i + 8] in val_8grams for i in range(len(tgt) - 7)):
            dup_or_val_overlap += 1
            continue
        train_seen.add(tgt)
        train_lines.append(line)

    rng = random.Random(42)
    rng.shuffle(train_lines)
    rng.shuffle(val_lines)

    args.out_train.parent.mkdir(parents=True, exist_ok=True)
    args.out_train.write_text("\n".join(train_lines) + "\n", encoding="utf-8")
    args.out_val.write_text("\n".join(val_lines) + "\n", encoding="utf-8")

    # Compute final exact stats from written rows
    def summarize_lines(lines: list[str]) -> dict:
        m_cnt = [0, 0, 0]
        ship_miss = 0
        false_promo = 0
        neural_fix = 0
        cand_sum = 0
        uniq_cands: set[str] = set()
        for ln in lines:
            parts = ln.split("\t")
            m, b_r, s_r = int(parts[0]), int(parts[2]), int(parts[3])
            m_cnt[m] += 1
            if s_r != 0:
                ship_miss += 1
            if b_r == 0 and s_r != 0:
                false_promo += 1
            if b_r > 0 and s_r == 0:
                neural_fix += 1
            cands = parts[4:]
            cand_sum += len(cands)
            for f in cands:
                uniq_cands.add(f.rsplit("|", 1)[0])
        return {
            "n": len(lines),
            "toned": m_cnt[0],
            "partial": m_cnt[1],
            "toneless": m_cnt[2],
            "toneless_to_toned_ratio": round(m_cnt[2] / max(m_cnt[0], 1), 2),
            "ship_miss": ship_miss,
            "false_promo": false_promo,
            "neural_fix": neural_fix,
            "avg_cands": round(cand_sum / max(len(lines), 1), 2),
            "unique_cands": len(uniq_cands),
        }

    meta = {
        "elapsed_s": round(time.time() - t0, 1),
        "exclusions": excl_stats,
        "rejected_clauses": tot_rej,
        "dedup_or_val_overlap_dropped": dup_or_val_overlap,
        "train_worker_totals": tot_train,
        "val_worker_totals": tot_val,
        "train_final": summarize_lines(train_lines),
        "val_final": summarize_lines(val_lines),
    }
    args.out_meta.write_text(json.dumps(meta, indent=2, ensure_ascii=False) + "\n", encoding="utf-8")
    print(json.dumps(meta, indent=2, ensure_ascii=False), flush=True)


if __name__ == "__main__":
    main()
