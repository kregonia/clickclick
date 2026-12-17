#!/usr/bin/env bash
set -euo pipefail

VERSION="${1:-0.3.0}"
ROOT_DIR="$(cd "$(dirname "$0")/../.." && pwd)"
OUT_DIR="$ROOT_DIR/dist/v${VERSION}"
STAGE_DIR="$OUT_DIR/macos-stage"
APP_DIR="$STAGE_DIR/ClickClick.app"

GUI_BIN="$ROOT_DIR/gui/target/release/ClickClick"
CKCK_BIN="$OUT_DIR/macos-arm64/bin/ckck"
ICON_ICNS="$ROOT_DIR/gui/icons/icon.icns"

if [[ ! -f "$GUI_BIN" ]]; then
  echo "Error: GUI binary not found at $GUI_BIN" >&2
  exit 1
fi
if [[ ! -f "$CKCK_BIN" ]]; then
  echo "Error: ckck macOS binary not found at $CKCK_BIN" >&2
  exit 1
fi

rm -rf "$STAGE_DIR" "$OUT_DIR/ClickClick-v${VERSION}-macos-arm64.dmg" "$OUT_DIR/ClickClick-v${VERSION}-macos-arm64.pkg"
mkdir -p "$APP_DIR/Contents/MacOS" "$APP_DIR/Contents/Resources" "$STAGE_DIR/pkg-scripts"

cp "$GUI_BIN" "$APP_DIR/Contents/MacOS/ClickClick"
cp "$CKCK_BIN" "$APP_DIR/Contents/MacOS/ckck"
cp "$ICON_ICNS" "$APP_DIR/Contents/Resources/icon.icns"
chmod +x "$APP_DIR/Contents/MacOS/ClickClick" "$APP_DIR/Contents/MacOS/ckck"

cat > "$APP_DIR/Contents/Info.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleDevelopmentRegion</key>
  <string>zh_CN</string>
  <key>CFBundleDisplayName</key>
  <string>ClickClick</string>
  <key>CFBundleExecutable</key>
  <string>ClickClick</string>
  <key>CFBundleIconFile</key>
  <string>icon.icns</string>
  <key>CFBundleIdentifier</key>
  <string>shop.kregonia.clickclick</string>
  <key>CFBundleInfoDictionaryVersion</key>
  <string>6.0</string>
  <key>CFBundleName</key>
  <string>ClickClick</string>
  <key>CFBundlePackageType</key>
  <string>APPL</string>
  <key>CFBundleShortVersionString</key>
  <string>${VERSION}</string>
  <key>CFBundleVersion</key>
  <string>${VERSION}</string>
  <key>LSMinimumSystemVersion</key>
  <string>12.0</string>
  <key>NSHighResolutionCapable</key>
  <true/>
</dict>
</plist>
EOF

# Ad-hoc sign so Apple Silicon macOS runs the bundle cleanly
codesign --force --deep --sign - "$APP_DIR"

# 1. Build drag-and-drop DMG installer
DMG_ROOT="$STAGE_DIR/dmg-root"
mkdir -p "$DMG_ROOT"
cp -R "$APP_DIR" "$DMG_ROOT/ClickClick.app"
ln -s /Applications "$DMG_ROOT/Applications"
hdiutil create \
  -volname "ClickClick v${VERSION}" \
  -srcfolder "$DMG_ROOT" \
  -ov -format UDZO \
  "$OUT_DIR/ClickClick-v${VERSION}-macos-arm64.dmg"

# 2. Build native .pkg wizard installer (installs ClickClick.app + /usr/local/bin/ckck symlink)
cat > "$STAGE_DIR/pkg-scripts/postinstall" <<'POST'
#!/bin/sh
mkdir -p /usr/local/bin
ln -sf /Applications/ClickClick.app/Contents/MacOS/ckck /usr/local/bin/ckck
exit 0
POST
chmod +x "$STAGE_DIR/pkg-scripts/postinstall"

PKG_ROOT="$STAGE_DIR/pkg-root"
mkdir -p "$PKG_ROOT/Applications"
cp -R "$APP_DIR" "$PKG_ROOT/Applications/ClickClick.app"

pkgbuild \
  --root "$PKG_ROOT" \
  --scripts "$STAGE_DIR/pkg-scripts" \
  --identifier "shop.kregonia.clickclick" \
  --version "${VERSION}" \
  --install-location "/" \
  "$STAGE_DIR/ClickClick-component.pkg"

productbuild \
  --package "$STAGE_DIR/ClickClick-component.pkg" \
  "$OUT_DIR/ClickClick-v${VERSION}-macos-arm64.pkg"

rm -rf "$STAGE_DIR"
ls -lh "$OUT_DIR/ClickClick-v${VERSION}-macos-arm64.dmg" "$OUT_DIR/ClickClick-v${VERSION}-macos-arm64.pkg"
