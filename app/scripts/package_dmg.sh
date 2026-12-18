#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/../.." && pwd)"
cd "$ROOT_DIR"

APP_BUNDLE="$ROOT_DIR/build/MARC.app"
if [ ! -d "$APP_BUNDLE" ]; then
  echo "Error: $APP_BUNDLE not found. Run ./build.sh first." >&2
  exit 1
fi

mkdir -p "$ROOT_DIR/dist"
DMG_OUT="$ROOT_DIR/dist/MARC.dmg"
STAGE_DIR="/tmp/marc_dmg_stage"

rm -rf "$STAGE_DIR" "$DMG_OUT"
mkdir -p "$STAGE_DIR"

cp -R "$APP_BUNDLE" "$STAGE_DIR/MARC.app"
ln -s /Applications "$STAGE_DIR/Applications"

if [ -f "$ROOT_DIR/.build/release/marc" ]; then
  cp "$ROOT_DIR/.build/release/marc" "$STAGE_DIR/marc"
  chmod +x "$STAGE_DIR/marc"
fi

if [ -d "$ROOT_DIR/assets/Shortcuts" ]; then
  cp -R "$ROOT_DIR/assets/Shortcuts" "$STAGE_DIR/Shortcuts"
fi

hdiutil create \
  -volname "MARC" \
  -srcfolder "$STAGE_DIR" \
  -ov \
  -format UDZO \
  "$DMG_OUT"

rm -rf "$STAGE_DIR"
echo "Created DMG: $DMG_OUT"
