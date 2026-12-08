#!/usr/bin/env bash
set -euo pipefail

# Build MTSDarkMode.dylib on macOS with Xcode Command Line Tools / Xcode.
# Optionally patches an input .ipa if passed as the first argument:
#   ./build.sh
#   ./build.sh path/to/MyMTS-3.6.0.ipa [--team-id XXXXXXXXXX] [--strip-plugins]

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
BUILD_DIR="$SCRIPT_DIR/build"
OUT_DYLIB="$SCRIPT_DIR/MTSDarkMode.dylib"
MIN_IOS="15.0"

mkdir -p "$BUILD_DIR"

SDK_PATH="$(xcrun --sdk iphoneos --show-sdk-path)"
echo "[*] Using iOS SDK: $SDK_PATH"

# 1. Compile Metal shader into binary .metallib (validates shader at compile time)
METALLIB_ARG=""
if xcrun --sdk iphoneos -f metal >/dev/null 2>&1; then
    echo "[*] Compiling MTSDarkMode.metal -> MTSDarkMode.metallib..."
    xcrun --sdk iphoneos metal \
        -mios-version-min="$MIN_IOS" \
        -O2 \
        -c "$SCRIPT_DIR/MTSDarkMode.metal" \
        -o "$BUILD_DIR/MTSDarkMode.air"
    xcrun --sdk iphoneos metallib \
        "$BUILD_DIR/MTSDarkMode.air" \
        -o "$BUILD_DIR/MTSDarkMode.metallib"
    METALLIB_ARG="$BUILD_DIR/MTSDarkMode.metallib"
else
    echo "[!] Xcode Metal compiler not found; embedding MSL source for runtime compilation."
fi

# 2. Generate header embedding compiled metallib + fallback MSL source
python3 "$SCRIPT_DIR/gen_shader_header.py" \
    "$SCRIPT_DIR/MTSDarkMode.metal" \
    "$BUILD_DIR/MTSDarkShaderGen.h" \
    ${METALLIB_ARG:+"$METALLIB_ARG"}

# 3. Compile standalone arm64 iOS .dylib (zero external dependencies)
echo "[*] Compiling MTSDarkMode.dylib (arm64, iOS $MIN_IOS+)..."
xcrun --sdk iphoneos clang \
    -arch arm64 \
    -isysroot "$SDK_PATH" \
    -miphoneos-version-min="$MIN_IOS" \
    -dynamiclib \
    -fobjc-arc \
    -fvisibility=hidden \
    -O2 \
    -Wall -Wextra -Wundeclared-selector \
    -Wno-unused-parameter \
    -I "$BUILD_DIR" \
    -install_name "@rpath/MTSDarkMode.dylib" \
    -current_version 4.2.1 \
    -compatibility_version 1.0.0 \
    -framework Foundation \
    -framework CoreFoundation \
    -framework UIKit \
    -framework Metal \
    -framework WebKit \
    -framework CoreGraphics \
    -framework Security \
    -lobjc \
    "$SCRIPT_DIR/MTSDarkMode.m" \
    -o "$OUT_DYLIB"

# Strip local debug symbols (keep exported/dyld info intact)
strip -x "$OUT_DYLIB" || true

# Ad-hoc sign the dylib
codesign --force --sign - "$OUT_DYLIB"

echo "[✓] Built: $OUT_DYLIB ($(du -h "$OUT_DYLIB" | awk '{print $1}'))"
file "$OUT_DYLIB"

# 4. Optionally patch IPA if path was provided
if [[ $# -ge 1 ]]; then
    IPA_IN="$1"
    shift
    echo "[*] Patching IPA: $IPA_IN"
    python3 "$SCRIPT_DIR/patch_ipa.py" "$IPA_IN" "$OUT_DYLIB" "$@"
fi
