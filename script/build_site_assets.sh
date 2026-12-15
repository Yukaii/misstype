#!/usr/bin/env bash
# Generates the files the site's live demo downloads into site/public/
# (gitignored): the same resources the native IMEs load (lexicon.tsv,
# local_phrases.tsv, place_names.tsv, toneless.tsv, english.tsv,
# word_model.bin, homophone.bin) and misstype.wasm.
# Used by .github/workflows/pages.yml; also runs locally.
#
#   script/build_site_assets.sh            lexicon + English list + wasm
#   script/build_site_assets.sh --data     lexicon + English list only
#
# The wasm step builds core-zig for wasm32-wasi with the pinned Zig toolchain
# (script/zig/bootstrap.sh). Only pinned public sources are downloaded.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
OUT="$ROOT/site/public"

mkdir -p "$OUT"
python3 "$ROOT/script/prepare_lexicon.py"
# Kept as separate files, as in the app bundle (script/build_and_run.sh):
# the browser builds its engine from them exactly as misstype_engine_new does.
cp "$ROOT/.cache/mcbopomofo/lexicon.tsv" "$ROOT/.cache/mcbopomofo/toneless.tsv" \
  "$ROOT/.cache/frequencywords/english.tsv" "$ROOT/Resources/local_phrases.tsv" \
  "$ROOT/Resources/place_names.tsv" "$ROOT/Resources/homophone.bin" "$OUT/"
# word_model.bin is in Git LFS: a checkout without LFS has a pointer file.
# Without the model the browser falls back to homophone.bin, as the native
# engine does, so warn rather than fail (CI checks it in pages.yml).
rm -f "$OUT/word_model.bin"
if [ "$(head -c 4 "$ROOT/Resources/word_model.bin")" = "MSTL" ]; then
  cp "$ROOT/Resources/word_model.bin" "$OUT/"
else
  echo "warning: Resources/word_model.bin is not the model (Git LFS pointer?); the site will run without it" >&2
fi

[ "${1:-}" = "--data" ] && exit 0

zig=$("$ROOT/script/zig/bootstrap.sh")
(cd "$ROOT/core-zig" && "$zig" build wasm)
cp "$ROOT/core-zig/zig-out/wasm/misstype.wasm" "$OUT/misstype.wasm"
