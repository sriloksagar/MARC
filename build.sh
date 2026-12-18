#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")" && pwd)"
cd "$ROOT_DIR"

export DEVELOPER_DIR="/Applications/Xcode.app/Contents/Developer"

echo "==> Building MARCAudio.driver (HAL loopback plug-in)..."
chmod +x "$ROOT_DIR/app/scripts/build_driver.sh"
"$ROOT_DIR/app/scripts/build_driver.sh" "/tmp/MARCAudio.driver"

echo "==> Building MARC (release)..."
TMPDIR=/tmp HOME=/tmp CLANG_MODULE_CACHE_PATH=/tmp/mc \
  swift build -c release --disable-sandbox -Xswiftc -module-cache-path -Xswiftc /tmp/mc

BIN_DIR="$ROOT_DIR/.build/release"
if [ ! -d "$BIN_DIR" ]; then
  BIN_DIR="$(TMPDIR=/tmp HOME=/tmp swift build -c release --disable-sandbox --show-bin-path)"
fi

STAGE_APP="/tmp/MARC.app"
APP_OUT="$ROOT_DIR/build/MARC.app"
rm -rf "$STAGE_APP" "$APP_OUT"
mkdir -p "$STAGE_APP/Contents/MacOS" "$STAGE_APP/Contents/Resources/Fonts" "$ROOT_DIR/build"

cp "$BIN_DIR/MARCApp" "$STAGE_APP/Contents/MacOS/MARCApp"
cp "$BIN_DIR/marc" "$STAGE_APP/Contents/MacOS/marc"
cp "$ROOT_DIR/assets/Resources/Info.plist" "$STAGE_APP/Contents/Info.plist"
cp -R "/tmp/MARCAudio.driver" "$STAGE_APP/Contents/Resources/MARCAudio.driver"
rm -rf "$ROOT_DIR/build/MARCAudio.driver"
cp -R "/tmp/MARCAudio.driver" "$ROOT_DIR/build/MARCAudio.driver"
rm -rf "/tmp/MARCAudio.driver"
if [ -d "$ROOT_DIR/assets/Resources/Fonts" ]; then
  cp -R "$ROOT_DIR/assets/Resources/Fonts/"* "$STAGE_APP/Contents/Resources/Fonts/"
fi
if [ -d "$ROOT_DIR/assets/Resources/AppIcon.iconset" ]; then
  rm -rf /tmp/AppIcon.iconset /tmp/AppIcon.icns
  cp -R "$ROOT_DIR/assets/Resources/AppIcon.iconset" /tmp/AppIcon.iconset
  iconutil -c icns /tmp/AppIcon.iconset -o /tmp/AppIcon.icns
  cp /tmp/AppIcon.icns "$ROOT_DIR/assets/Resources/AppIcon.icns"
  rm -rf /tmp/AppIcon.iconset /tmp/AppIcon.icns
fi
if [ -f "$ROOT_DIR/assets/Resources/AppIcon.icns" ]; then
  cp "$ROOT_DIR/assets/Resources/AppIcon.icns" "$STAGE_APP/Contents/Resources/AppIcon.icns"
fi
for icon_res in MARC-MenuBar.png MARC-MenuBar@2x.png MARC-MenuBar-Muted.png MARC-MenuBar-Muted@2x.png; do
  if [ -f "$ROOT_DIR/assets/Resources/IconAssets/$icon_res" ]; then
    cp "$ROOT_DIR/assets/Resources/IconAssets/$icon_res" "$STAGE_APP/Contents/Resources/$icon_res"
  fi
done
printf "APPL????" > "$STAGE_APP/Contents/PkgInfo"

echo "==> Code-signing MARC.app (ad-hoc)..."
xattr -cr "$STAGE_APP"
codesign --force --deep --sign - "$STAGE_APP"
cp -R "$STAGE_APP" "$APP_OUT"

echo "==> Installing CLI to ~/.local/bin/marc..."
mkdir -p "$HOME/.local/bin"
cp "$BIN_DIR/marc" "$HOME/.local/bin/marc"
chmod +x "$HOME/.local/bin/marc"
xattr -cr "$HOME/.local/bin/marc"
codesign --force --sign - "$HOME/.local/bin/marc"

echo "==> Installing MARC.app to ~/Applications/MARC.app..."
mkdir -p "$HOME/Applications"
rm -rf "$HOME/Applications/MARC.app"
cp -R "$STAGE_APP" "$HOME/Applications/MARC.app"
rm -rf "$STAGE_APP"

echo "==> Generating 3 Apple Shortcuts in $ROOT_DIR/assets/Shortcuts..."
python3 "$ROOT_DIR/app/scripts/generate_shortcuts.py" "$ROOT_DIR/assets/Shortcuts" --sign

echo "==> Done!"
echo "App:       $HOME/Applications/MARC.app (and $APP_OUT)"
echo "CLI:       $HOME/.local/bin/marc"
echo "Shortcuts: $ROOT_DIR/assets/Shortcuts/"
