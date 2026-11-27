#!/bin/zsh
# Builds ViewfinderSimCamera.dylib, the virtual camera loaded into iOS Simulator apps.
# Usage: scripts/build-simcamera.sh [output-directory]
set -euo pipefail

ROOT="${0:A:h:h}"
OUT="${1:-$ROOT/build}"
mkdir -p "$OUT"
OBJ="$(mktemp -d)"
trap 'rm -rf "$OBJ"' EXIT

SDK="$(xcrun --sdk iphonesimulator --show-sdk-path)"
SOURCES=("$ROOT"/SimCamera/*.m "$ROOT"/Shared/vf_feed.c)
SLICES=()

for ARCH in arm64 x86_64; do
  xcrun --sdk iphonesimulator clang \
    -target "$ARCH-apple-ios15.0-simulator" -isysroot "$SDK" \
    -dynamiclib -fobjc-arc -fmodules -O2 -g \
    -Wall -Wno-unused-variable -Wno-deprecated-declarations -Wno-unguarded-availability-new \
    -I "$ROOT/Shared" \
    -install_name @rpath/ViewfinderSimCamera.dylib \
    -framework Foundation -framework AVFoundation -framework CoreMedia -framework CoreVideo \
    -framework CoreImage -framework QuartzCore -framework UIKit -framework ImageIO \
    -framework CoreText -framework Vision -framework UniformTypeIdentifiers \
    "${SOURCES[@]}" -o "$OBJ/ViewfinderSimCamera-$ARCH.dylib"
  SLICES+=("$OBJ/ViewfinderSimCamera-$ARCH.dylib")
done

lipo -create "${SLICES[@]}" -output "$OUT/ViewfinderSimCamera.dylib"
codesign --force --sign - "$OUT/ViewfinderSimCamera.dylib"
echo "$OUT/ViewfinderSimCamera.dylib"
