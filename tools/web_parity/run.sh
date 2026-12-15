#!/usr/bin/env bash
# Native/browser decoding parity (README.md): types the typing_eval corpus
# into the native C ABI and into misstype.wasm and compares every view.
#   tools/web_parity/run.sh            all cases
#   tools/web_parity/run.sh 300        the first 300 cases
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
cd "$ROOT"
OUT=.cache/web-parity
RES=$OUT/res
zig=$(script/zig/bootstrap.sh)
(cd core-zig && "$zig" build -Doptimize=ReleaseFast && "$zig" build wasm)
[ -f .cache/mcbopomofo/lexicon.tsv ] || python3 script/prepare_lexicon.py
[ "$(head -c 4 Resources/word_model.bin)" = MSTL ] || { echo "Resources/word_model.bin is not the model (git lfs pull)" >&2; exit 1; }
(cd packages/misstype-wasm && [ -d node_modules ] || npm ci --silent)
rm -rf "$RES" && mkdir -p "$RES"
cp .cache/mcbopomofo/lexicon.tsv .cache/mcbopomofo/toneless.tsv .cache/frequencywords/english.tsv \
  Resources/local_phrases.tsv Resources/place_names.tsv Resources/homophone.bin Resources/word_model.bin \
  core-zig/zig-out/wasm/misstype.wasm "$RES/"
python3 tools/web_parity/cases.py --out "$OUT/cases.jsonl"
if [ -n "${1:-}" ]; then
  head -n "$1" "$OUT/cases.jsonl" > "$OUT/cases.part" && mv "$OUT/cases.part" "$OUT/cases.jsonl"
fi
lib=core-zig/zig-out/lib/libMisstypeCAPI.dylib
[ -f "$lib" ] || lib=core-zig/zig-out/lib/libMisstypeCAPI.so
python3 tools/web_parity/native.py --lib "$lib" --resources "$RES" --cases "$OUT/cases.jsonl" > "$OUT/native.jsonl" &
node tools/web_parity/wasm.mjs "$RES" "$OUT/cases.jsonl" > "$OUT/wasm.jsonl" &
wait
python3 tools/web_parity/compare.py "$OUT/native.jsonl" "$OUT/wasm.jsonl"
