#!/bin/bash
# Build NoForcedAds as an arm64 iOS dylib for TrollFools injection.
# Works on Linux (clang + ld64.lld + stub .tbd files) and macOS (Xcode clang).
set -euo pipefail
cd "$(dirname "$0")"
VERSION="0.2.0"
OUT="dist/NoForcedAds_${VERSION}.dylib"
EMPTY_OUT="dist/NoForcedAdsEmpty_${VERSION}.dylib"
mkdir -p dist

if [ "$(uname)" = "Darwin" ]; then
  SDK="$(xcrun --sdk iphoneos --show-sdk-path)"
  clang -target arm64-apple-ios14.0 -isysroot "$SDK" \
    -dynamiclib -fblocks -fno-stack-protector -O2 -Wall -Wextra \
    -Wno-cast-function-type-mismatch \
    -install_name "@rpath/NoForcedAds_${VERSION}.dylib" \
    -framework Foundation -framework UIKit \
    -o "$OUT" src/NoForcedAds.m
  clang -target arm64-apple-ios14.0 -isysroot "$SDK" \
    -dynamiclib -O2 \
    -install_name "@rpath/NoForcedAdsEmpty_${VERSION}.dylib" \
    -o "$EMPTY_OUT" src/NoForcedAdsEmpty.c
else
  # Link against stub .tbd files so the dylib carries the usual
  # LC_LOAD_DYLIB entries (libSystem / libobjc / Foundation / UIKit)
  # instead of flat-namespace dynamic lookup.
  clang -target arm64-apple-ios14.0 \
    -dynamiclib -fblocks -fno-stack-protector -O2 -Wall -Wextra \
    -Wno-cast-function-type-mismatch \
    -nostdlib -fuse-ld=lld \
    -Wl,-no_fixup_chains \
    -Wl,-install_name,"@rpath/NoForcedAds_${VERSION}.dylib" \
    -Lstubs -Fstubs \
    -Wl,-needed_framework,Foundation \
    -Wl,-needed_framework,UIKit \
    -o "$OUT" -x c src/NoForcedAds.m -x none \
    stubs/libSystem.B.tbd stubs/libobjc.A.tbd
  clang -target arm64-apple-ios14.0 \
    -dynamiclib -fno-stack-protector -O2 \
    -nostdlib -fuse-ld=lld \
    -Wl,-no_fixup_chains \
    -Wl,-install_name,"@rpath/NoForcedAdsEmpty_${VERSION}.dylib" \
    -Lstubs -Fstubs \
    -Wl,-needed_framework,Foundation \
    -Wl,-needed_framework,UIKit \
    -o "$EMPTY_OUT" src/NoForcedAdsEmpty.c \
    stubs/libSystem.B.tbd stubs/libobjc.A.tbd
fi

echo "built: $OUT"
file "$OUT" || true
echo "built: $EMPTY_OUT"
file "$EMPTY_OUT" || true
ls -l "$OUT" "$EMPTY_OUT"
