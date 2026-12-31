#!/bin/zsh
set -euo pipefail
ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT_DIR"
APP_NAME="MisstypeIME"
APP_DIR="$ROOT_DIR/dist/$APP_NAME.app"
if [[ "${1:-}" != "--build-only" ]] && pgrep -x "$APP_NAME" >/dev/null 2>&1; then killall "$APP_NAME" || true; fi
python3 script/prepare_lexicon.py
# The IMK target links the Zig C ABI; build its universal dylib before SwiftPM
# resolves the macOS bridge target (skip when caller already staged it).
if [[ "${MISSTYPE_SKIP_ZIG_BUILD:-0}" != "1" || ! -f dist/zig/macos-universal/libMisstypeCAPI.dylib ]]; then
  # Local builds without explicit --arch flags only compile Swift for the host
  # architecture, so avoid compiling an unused second Zig slice unless requested
  # (package_release.sh passes SWIFT_BUILD_FLAGS="--arch arm64 --arch x86_64").
  if [[ -z "${MISSTYPE_MACOS_ARCH:-}" && "${SWIFT_BUILD_FLAGS:-}" != *--arch* ]]; then
    MISSTYPE_MACOS_ARCH=native script/zig/build_macos.sh
  else
    script/zig/build_macos.sh
  fi
fi
# SWIFT_BUILD_FLAGS lets release packaging add e.g. "--arch arm64 --arch x86_64".
BUILD_FLAGS=(-c release ${=SWIFT_BUILD_FLAGS:-})
swift build "${BUILD_FLAGS[@]}"
BIN_DIR="$(swift build "${BUILD_FLAGS[@]}" --show-bin-path)"
# Keep the complete Sparkle notices (including its bundled components) in
# sync with the resolved binary artifact before packaging anything.
cmp third_party/Sparkle/LICENSE .build/artifacts/sparkle/Sparkle/LICENSE
rm -rf "$APP_DIR"
mkdir -p "$APP_DIR/Contents/MacOS" "$APP_DIR/Contents/Resources"
cp "$BIN_DIR/$APP_NAME" "$APP_DIR/Contents/MacOS/$APP_NAME"
cp Resources/Info.plist "$APP_DIR/Contents/Info.plist"
cp Resources/MisstypeIcon.png "$APP_DIR/Contents/Resources/MisstypeIcon.png"
cp Resources/MisstypeLogo.png "$APP_DIR/Contents/Resources/MisstypeLogo.png"
cp Resources/MisstypeMenuIcon.tiff "$APP_DIR/Contents/Resources/MisstypeMenuIcon.tiff"
cp -R Resources/*.lproj "$APP_DIR/Contents/Resources/"
cp .cache/mcbopomofo/lexicon.tsv "$APP_DIR/Contents/Resources/lexicon.tsv"
cp .cache/mcbopomofo/toneless.tsv "$APP_DIR/Contents/Resources/toneless.tsv"
cp Resources/local_phrases.tsv "$APP_DIR/Contents/Resources/local_phrases.tsv"
# Optional homophone word-bigram table (experimental). MISSTYPE_SKIP_HOMOPHONE=1
# builds without it for an A/B comparison; decoding is then unchanged.
if [[ "${MISSTYPE_SKIP_HOMOPHONE:-0}" != "1" ]]; then
  cp Resources/homophone.bin "$APP_DIR/Contents/Resources/homophone.bin"
fi
cp .cache/frequencywords/english.tsv "$APP_DIR/Contents/Resources/english.tsv"
# Word-pair model and the place names it was trained with (HPLT CC0 /
# Taiwan open data; third_party/HPLT, third_party/TaiwanOpenData). The core
# loads place_names.tsv only together with the model. MISSTYPE_SKIP_WORD_MODEL=1
# leaves both out (decoding as before, with homophone.bin); a local
# .cache/wordlm/word_model.bin overrides the shipped model for experiments.
if [[ "${MISSTYPE_SKIP_WORD_MODEL:-0}" != "1" ]]; then
  model=Resources/word_model.bin
  [[ -f .cache/wordlm/word_model.bin ]] && model=.cache/wordlm/word_model.bin
  [[ $model == Resources/word_model.bin ]] && script/require_lfs.sh "$model"
  cp "$model" "$APP_DIR/Contents/Resources/word_model.bin"
  cp Resources/place_names.tsv "$APP_DIR/Contents/Resources/place_names.tsv"
  v82_dir="${MISSTYPE_V82_DIR:-}"
  if [[ -z "$v82_dir" && "${MISSTYPE_SKIP_V82:-0}" != "1" && -f models/v82/t83v3.msed ]] && \
     [[ "$(head -c 4 models/v82/t83v3.msed 2>/dev/null)" == "MSED" ]]; then
    v82_dir=models/v82
  fi
  if [[ -n "$v82_dir" && "${MISSTYPE_SKIP_V82:-0}" != "1" ]]; then
    python3 script/stage_v82.py "$v82_dir" "$APP_DIR/Contents/Resources"
    /usr/bin/plutil -replace MisstypeV82Trial -bool true "$APP_DIR/Contents/Info.plist"
  fi
fi
cp -R third_party "$APP_DIR/Contents/Resources/third_party"
cp LICENSE THIRD_PARTY_NOTICES.md "$APP_DIR/Contents/Resources/"
mkdir -p "$APP_DIR/Contents/Frameworks"
cp dist/zig/macos-universal/libMisstypeCAPI.dylib "$APP_DIR/Contents/Frameworks/"

# Sparkle.framework: SwiftPM drops it next to the products; the artifact
# bundle is the fallback. The app is sandboxed (Resources/Misstype.entitlements),
# so Installer.xpc stays; Downloader.xpc is dropped because the app already
# holds the network.client entitlement.
SPARKLE_FW="$BIN_DIR/Sparkle.framework"
if [[ ! -d "$SPARKLE_FW" ]]; then
  SPARKLE_FW="$(find .build/artifacts -type d -name Sparkle.framework -path '*macos*' | head -1)"
fi
[[ -d "$SPARKLE_FW" ]] || { echo "Sparkle.framework not found; did swift build resolve packages?" >&2; exit 1; }
/usr/bin/ditto "$SPARKLE_FW" "$APP_DIR/Contents/Frameworks/Sparkle.framework"
rm -rf "$APP_DIR"/Contents/Frameworks/Sparkle.framework/Versions/*/XPCServices/Downloader.xpc

./script/sign_bundle.sh - "$APP_DIR" Resources/Misstype.entitlements
if [[ "${1:-}" == "--build-only" ]]; then exit 0; fi
if [[ "${1:-}" == "--verify" ]]; then
  /usr/bin/open -n "$APP_DIR"
  sleep 3
  pgrep -x "$APP_NAME" >/dev/null
else
  /usr/bin/open -n "$APP_DIR"
fi
