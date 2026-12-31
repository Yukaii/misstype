#!/bin/zsh
# Build the release artifacts for one version:
#
#   dist/Misstype-<v>.dmg         DMG holding "Install Misstype.app" (per-user installer)
#   dist/MisstypeIME-<v>.zip      Sparkle update archive (the signed MisstypeIME.app)
#   dist/appcast.xml             Sparkle feed for that archive (needs SPARKLE_ED_KEY_FILE)
#   dist/*.sha256
#
#   ./script/package_release.sh 0.2.0
#
# Environment (all optional; without signing the output is ad-hoc signed and
# Gatekeeper blocks the DMG itself on other machines, though the installed
# copy carries no quarantine flag):
#   SIGN_IDENTITY       codesign identity, e.g. "Developer ID Application: …"
#   BUILD_NUMBER        CFBundleVersion, must increase every release (default 1)
#   NOTARY_KEY_PATH     App Store Connect API key (.p8) for notarytool
#   NOTARY_KEY_ID       its key ID
#   NOTARY_ISSUER_ID    its issuer ID
#   SPARKLE_PUBLIC_KEY  EdDSA public key baked into the app (default: the
#                       contents of Resources/SparklePublicKey.txt). Without
#                       one the IME ships with updates disabled.
#   SPARKLE_ED_KEY_FILE file with the matching private key; enables appcast.xml
set -euo pipefail
ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT_DIR"

VERSION="${1:?usage: package_release.sh <version>}"
VERSION="${VERSION#v}"
IDENTITY="${SIGN_IDENTITY:--}"
BUILD="${BUILD_NUMBER:-1}"
APP_DIR="$ROOT_DIR/dist/MisstypeIME.app"
INSTALLER_DIR="$ROOT_DIR/dist/Install Misstype.app"
DMG="$ROOT_DIR/dist/Misstype-$VERSION.dmg"
ZIP="$ROOT_DIR/dist/MisstypeIME-$VERSION.zip"
ARCHS="--arch arm64 --arch x86_64"

SPARKLE_PUBLIC_KEY="${SPARKLE_PUBLIC_KEY:-$(cat Resources/SparklePublicKey.txt 2>/dev/null || true)}"

set_version() {  # <Info.plist>
  /usr/libexec/PlistBuddy -c "Set :CFBundleShortVersionString $VERSION" "$1"
  /usr/libexec/PlistBuddy -c "Set :CFBundleVersion $BUILD" "$1"
}

notarize() {
  if [[ -z "${NOTARY_KEY_ID:-}" ]]; then
    echo "NOTARY_KEY_ID unset; skipping notarization of $1" >&2
    return
  fi
  xcrun notarytool submit "$1" --wait \
    --key "$NOTARY_KEY_PATH" --key-id "$NOTARY_KEY_ID" --issuer "$NOTARY_ISSUER_ID"
}

# --- The input method -------------------------------------------------------
SWIFT_BUILD_FLAGS="$ARCHS" ./script/build_and_run.sh --build-only
set_version "$APP_DIR/Contents/Info.plist"
# The offline 8-layer reranker and syllable encoder: exact files, staged before signing.
if [[ -n "${MISSTYPE_V82_DIR:-}" && ! -d "$APP_DIR/Contents/Resources/V82" ]]; then
  python3 script/stage_v82.py "$MISSTYPE_V82_DIR" "$APP_DIR/Contents/Resources"
  /usr/bin/plutil -replace MisstypeV82Trial -bool true "$APP_DIR/Contents/Info.plist"
fi
if [[ -n "$SPARKLE_PUBLIC_KEY" ]]; then
  /usr/libexec/PlistBuddy -c "Add :SUPublicEDKey string $SPARKLE_PUBLIC_KEY" "$APP_DIR/Contents/Info.plist"
else
  echo "No Sparkle public key: this build will not check for updates." >&2
fi
./script/sign_bundle.sh "$IDENTITY" "$APP_DIR" Resources/Misstype.entitlements
if [[ -n "${MISSTYPE_V82_DIR:-}" ]]; then
  python3 tests/capi/v82_trial.py "$APP_DIR"
fi

# Notarize and staple the app itself so it passes Gatekeeper offline.
if [[ -n "${NOTARY_KEY_ID:-}" ]]; then
  NOTARIZE_ZIP="$ROOT_DIR/dist/MisstypeIME-notarize.zip"
  /usr/bin/ditto -c -k --keepParent "$APP_DIR" "$NOTARIZE_ZIP"
  notarize "$NOTARIZE_ZIP"
  rm -f "$NOTARIZE_ZIP"
  xcrun stapler staple "$APP_DIR"
fi

# Sparkle update archive: made after stapling so updates carry the ticket.
rm -f "$ZIP"
/usr/bin/ditto -c -k --keepParent "$APP_DIR" "$ZIP"

# --- The installer app ------------------------------------------------------
# build_and_run.sh already runs `swift build -c release` for every product; only
# invoke swift build again if the installer binary is missing.
INSTALLER_BIN="$(swift build -c release $=ARCHS --show-bin-path)/MisstypeInstaller"
if [[ ! -x "$INSTALLER_BIN" ]]; then
  swift build -c release $=ARCHS --product MisstypeInstaller
fi
rm -rf "$INSTALLER_DIR"
mkdir -p "$INSTALLER_DIR/Contents/MacOS" "$INSTALLER_DIR/Contents/Resources"
cp "$INSTALLER_BIN" "$INSTALLER_DIR/Contents/MacOS/MisstypeInstaller"
cp Resources/Installer/Info.plist "$INSTALLER_DIR/Contents/Info.plist"
cp Resources/MisstypeIcon.png "$INSTALLER_DIR/Contents/Resources/"
cp -R Resources/Installer/*.lproj "$INSTALLER_DIR/Contents/Resources/"
/usr/bin/ditto "$APP_DIR" "$INSTALLER_DIR/Contents/Resources/MisstypeIME.app"
set_version "$INSTALLER_DIR/Contents/Info.plist"
./script/sign_bundle.sh "$IDENTITY" "$INSTALLER_DIR"

# --- DMG --------------------------------------------------------------------
STAGING="$(mktemp -d)"
trap 'rm -rf "$STAGING"' EXIT
/usr/bin/ditto "$INSTALLER_DIR" "$STAGING/Install Misstype.app"
rm -f "$DMG"
hdiutil create -volname "Misstype $VERSION" -srcfolder "$STAGING" -format ULFO -ov "$DMG"
if [[ "$IDENTITY" == "-" ]]; then
  /usr/bin/codesign --force --sign - "$DMG"
else
  /usr/bin/codesign --force --sign "$IDENTITY" --timestamp "$DMG"
fi
if [[ -n "${NOTARY_KEY_ID:-}" ]]; then
  notarize "$DMG"
  xcrun stapler staple "$DMG"
fi

# --- Feed and checksums -----------------------------------------------------
if [[ -n "${SPARKLE_ED_KEY_FILE:-}" ]]; then
  ./script/make_appcast.sh "$VERSION" "$BUILD" "$ZIP"
fi
(cd dist && for f in "$(basename "$DMG")" "$(basename "$ZIP")"; do shasum -a 256 "$f" > "$f.sha256"; done)
echo "Packaged $DMG and $ZIP"
