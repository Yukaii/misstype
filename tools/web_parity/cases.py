"""Key sequences for the native/wasm parity check (tools/web_parity/README.md).

Writes JSONL, one case per line: a list of [dom_code, text, modifiers] keys,
taken from the synthetic typing_eval corpus (no personal text) and ending in
Enter. Cases with a Shift tap or full-width punctuation are skipped: they need
key timing the two runners would not share.
"""
import argparse
import json
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
import typing_eval  # noqa: E402

PUNCT = {" ": "Space", ",": "Comma", ".": "Period", "/": "Slash", ";": "Semicolon", "-": "Minus"}


def key(ch: str):
    if ch == "⌫":
        return ["Backspace", "", 0]
    if ch in PUNCT:
        return [PUNCT[ch], ch, 0]
    if ch.isdigit():
        return [f"Digit{ch}", ch, 0]
    if ch.isascii() and ch.isalpha():
        return [f"Key{ch.upper()}", ch, 1 if ch.isupper() else 0]
    return None


def main() -> int:
    ap = argparse.ArgumentParser(description=__doc__)
    ap.add_argument("--out", type=Path, required=True)
    ap.add_argument("--seeds", type=int, default=1)
    args = ap.parse_args()
    cases = typing_eval.build_cases(["dev", "holdout", "mixed-dev", "mixed-holdout"], args.seeds, ["no-switch"])
    n = 0
    with args.out.open("w", encoding="utf-8") as f:
        for case in cases:
            keys = [key(ch) for ch in case.keys]
            if any(k is None for k in keys):
                continue
            f.write(json.dumps({"id": case.id, "keys": keys + [["Enter", "", 0]]}, ensure_ascii=False) + "\n")
            n += 1
    print(f"{n} cases of {len(cases)} -> {args.out}", file=sys.stderr)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
