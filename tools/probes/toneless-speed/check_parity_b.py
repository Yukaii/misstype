"""Once-only Parity Gate B on sealed v6 (frozen c47e312 vs locked 07131cb, cross-checked vs e463141).

Uses the exact eval_v6.py settings from Part 11 (N = 2,048, seed 801223, 36,864 decodes across
all 18 conditions, 4,096 mixed-enabled sessions), without creating a v6.started lock file.
Reports ONLY:
  - differing decode rows (rank + exact body SHA) and differing session rows
  - locked bare/clean @1/@4/@16 cross-check (expected 1449 / 1675 / 1774)
  - base e463141 bare/clean @1 cross-check (expected 1391)
"""
import argparse
import json
from pathlib import Path
import sys

sys.path.insert(0, str(Path("tools/probes/toneless-order").resolve()))
from eval_v6 import EDITS, MODES, V6_PATH, V6_SHA, eval_binary, load_v6_cases, sha  # noqa: E402


def main():
    ap = argparse.ArgumentParser(description=__doc__)
    ap.add_argument("--base-bin", type=Path, default=Path(".cache/base-dev"))
    ap.add_argument("--locked-bin", type=Path, default=Path(".cache/locked-dev"))
    ap.add_argument("--frozen-bin", type=Path, default=Path(".cache/frozen-dev"))
    ap.add_argument("--out-dir", type=Path, default=Path(".cache/rebuilt/ranking-v6"))
    args = ap.parse_args()

    actual_sha = sha(V6_PATH.read_bytes())
    assert actual_sha == V6_SHA, f"v6 SHA mismatch: {actual_sha} != {V6_SHA}"
    print(f"v6 verified: {V6_PATH} sha256={actual_sha}", flush=True)

    cases, ndocs = load_v6_cases()
    print(f"Loaded v6: {ndocs} docs, {len(cases)} decodes, 4096 sessions", flush=True)

    # Cross-check base e463141 on bare/clean only (expected @1 = 1391).
    bare_clean_cases = [c for c in cases if c[0] == "bare/clean"]
    base_bc, _ = eval_binary(args.base_bin, bare_clean_cases, sessions=False)
    base_bc_at1 = sum(r[0] == 1 for r in base_bc["bare/clean"])

    locked_modes, locked_sess = eval_binary(args.locked_bin, cases, sessions=True)
    frozen_modes, frozen_sess = eval_binary(args.frozen_bin, cases, sessions=True)

    args.out_dir.mkdir(parents=True, exist_ok=True)
    (args.out_dir / "v6_locked.json").write_text(
        json.dumps([locked_modes, locked_sess], ensure_ascii=False), encoding="utf-8"
    )
    (args.out_dir / "v6_frozen.json").write_text(
        json.dumps([frozen_modes, frozen_sess], ensure_ascii=False), encoding="utf-8"
    )

    diff_decode_exact = 0
    diff_decode_rank = 0
    total_decodes = 0
    for mode in MODES:
        for edit in EDITS:
            key = f"{mode}/{edit}"
            lr = locked_modes[key]
            fr = frozen_modes[key]
            assert len(lr) == len(fr) == ndocs
            for a, b in zip(lr, fr, strict=True):
                total_decodes += 1
                if a != b:
                    diff_decode_exact += 1
                if a[0] != b[0]:
                    diff_decode_rank += 1

    assert len(locked_sess) == len(frozen_sess) == 4096
    diff_sessions = sum(a != b for a, b in zip(locked_sess, frozen_sess, strict=True))

    lbc = locked_modes["bare/clean"]
    l1 = sum(0 < r[0] <= 1 for r in lbc)
    l4 = sum(0 < r[0] <= 4 for r in lbc)
    l16 = sum(0 < r[0] <= 16 for r in lbc)

    print(f"CROSS-CHECK base(e463141) bare/clean @1 = {base_bc_at1} (expected 1391)", flush=True)
    print(f"CROSS-CHECK locked(07131cb) bare/clean @1/@4/@16 = {l1} / {l4} / {l16} (expected 1449 / 1675 / 1774)", flush=True)
    print(
        f"PARITY GATE B (frozen c47e312 vs locked 07131cb): "
        f"decode_exact_diffs={diff_decode_exact}/{total_decodes} "
        f"decode_rank_diffs={diff_decode_rank}/{total_decodes} "
        f"session_diffs={diff_sessions}/{len(locked_sess)}",
        flush=True,
    )

    if base_bc_at1 != 1391 or (l1, l4, l16) != (1449, 1675, 1774):
        print("STOP: cross-check mismatch!", flush=True)
        sys.exit(2)
    if diff_decode_exact != 0 or diff_decode_rank != 0 or diff_sessions != 0:
        print("REJECT: differing rows on v6!", flush=True)
        sys.exit(1)
    print("PARITY GATE B: PASS (0 differing rows)", flush=True)


if __name__ == "__main__":
    main()
