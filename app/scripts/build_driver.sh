#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
OUT_DRIVER="${1:-$ROOT_DIR/build/MARCAudio.driver}"

rm -rf "$OUT_DRIVER"
mkdir -p "$OUT_DRIVER/Contents/MacOS"

clang \
  -arch arm64 \
  -bundle \
  -O2 \
  -Wall -Wextra \
  -mmacosx-version-min=14.0 \
  -fvisibility=default \
  -framework CoreFoundation \
  -framework CoreAudio \
  "$ROOT_DIR/app/Driver/MARCAudio/MARCAudioDriver.c" \
  -o "$OUT_DRIVER/Contents/MacOS/MARCAudio"

cp "$ROOT_DIR/app/Driver/MARCAudio/Info.plist" "$OUT_DRIVER/Contents/Info.plist"
printf "BNDL????" > "$OUT_DRIVER/Contents/PkgInfo"

xattr -cr "$OUT_DRIVER"
codesign --force --sign - "$OUT_DRIVER"

echo "Built HAL Driver: $OUT_DRIVER"
