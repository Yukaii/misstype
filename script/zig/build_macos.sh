#!/usr/bin/env bash
set -euo pipefail

# Build the Zig C ABI for macOS. By default this produces both slices for
# release packaging. Set MISSTYPE_MACOS_ARCH=native for a local build that
# only targets the architecture running the build (the install and local
# build scripts use this mode on Apple Silicon and Intel Macs). Set
# MISSTYPE_ZIG_OPTIMIZE=Debug for faster local Swift/IME link iteration.
ROOT_DIR="$(cd "$(dirname "$0")/../.." && pwd)"
cd "$ROOT_DIR"
out="${MISSTYPE_ZIG_MACOS_OUT:-$ROOT_DIR/dist/zig/macos-universal}"
requested_arch="${MISSTYPE_MACOS_ARCH:-universal}"
optimize="${MISSTYPE_ZIG_OPTIMIZE:-ReleaseFast}"
mkdir -p "$out"

if [[ "$requested_arch" == native ]]; then
    host_arch="$(uname -m)"
    case "$host_arch" in
        arm64|aarch64) archs=(arm64) ;;
        x86_64|amd64) archs=(x86_64) ;;
        *) echo "Unsupported macOS host architecture: $host_arch" >&2; exit 1 ;;
    esac
elif [[ "$requested_arch" == universal ]]; then
    archs=(x86_64 arm64)
else
    case "$requested_arch" in
        x86_64|arm64) archs=("$requested_arch") ;;
        *) echo "MISSTYPE_MACOS_ARCH must be universal, native, x86_64, or arm64" >&2; exit 1 ;;
    esac
fi

if [[ -n "${MISSTYPE_PREBUILT_MACOS_CAPI_DIR:-}" ]]; then
    for arch in "${archs[@]}"; do
        src="$MISSTYPE_PREBUILT_MACOS_CAPI_DIR/macos-$arch/lib/libMisstypeCAPI.dylib"
        [[ -f "$src" ]] || src="$MISSTYPE_PREBUILT_MACOS_CAPI_DIR/macos-$arch/libMisstypeCAPI.dylib"
        [[ -f "$src" ]] || { echo "build_macos: missing prebuilt $arch dylib under $MISSTYPE_PREBUILT_MACOS_CAPI_DIR" >&2; exit 1; }
        mkdir -p "$ROOT_DIR/dist/zig/macos-$arch/lib"
        cp "$src" "$ROOT_DIR/dist/zig/macos-$arch/lib/libMisstypeCAPI.dylib"
    done
else
    zig="$(script/zig/bootstrap.sh)"
    if (( ${#archs[@]} == 1 )); then
        arch="${archs[0]}"
        case "$arch" in
            x86_64) target=x86_64-macos.13.0; dir="$ROOT_DIR/dist/zig/macos-x86_64" ;;
            arm64) target=aarch64-macos.13.0; dir="$ROOT_DIR/dist/zig/macos-arm64" ;;
        esac
        (cd "$ROOT_DIR/core-zig" && "$zig" build capi -Dtarget="$target" -Doptimize="$optimize" -p "$dir")
    else
        # Build both slices in a single Zig graph so they share core-zig/.zig-cache
        # instead of spawning duplicate build runners and untracked cache dirs.
        (cd "$ROOT_DIR/core-zig" && "$zig" build capi-macos-universal -Doptimize="$optimize" -p "$ROOT_DIR/dist/zig")
    fi
fi

# Update outputs only when bytes actually change so SwiftPM keeps its link cache
# on no-op Zig rebuilds.
tmp_dylib="$out/.libMisstypeCAPI.dylib.$$"
trap 'rm -f "$tmp_dylib"' EXIT
if (( ${#archs[@]} == 1 )); then
    cp "$ROOT_DIR/dist/zig/macos-${archs[0]}/lib/libMisstypeCAPI.dylib" "$tmp_dylib"
else
    lipo -create \
        "$ROOT_DIR/dist/zig/macos-x86_64/lib/libMisstypeCAPI.dylib" \
        "$ROOT_DIR/dist/zig/macos-arm64/lib/libMisstypeCAPI.dylib" \
        -output "$tmp_dylib"
fi
if [[ ! -f "$out/libMisstypeCAPI.dylib" ]] || ! cmp -s "$tmp_dylib" "$out/libMisstypeCAPI.dylib"; then
    mv -f "$tmp_dylib" "$out/libMisstypeCAPI.dylib"
else
    rm -f "$tmp_dylib"
fi
if [[ ! -f "$out/misstype.h" ]] || ! cmp -s Sources/CMisstype/include/misstype.h "$out/misstype.h"; then
    cp Sources/CMisstype/include/misstype.h "$out/misstype.h"
fi
lipo -info "$out/libMisstypeCAPI.dylib"
nm -gU "$out/libMisstypeCAPI.dylib" | grep -q ' _misstype_abi_version'
