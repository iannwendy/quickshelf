#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT_DIR"

echo "Building QuickShelfApp (release)..."
swift build -c release --product QuickShelfApp

BIN_DIR="$(swift build -c release --show-bin-path)"
BIN_PATH="$BIN_DIR/QuickShelfApp"
if [[ ! -x "$BIN_PATH" ]]; then
  echo "Error: built binary not found at $BIN_PATH" >&2
  exit 1
fi

APP_BUNDLE="$ROOT_DIR/dist/QuickShelf.app"
rm -rf "$APP_BUNDLE"
mkdir -p "$APP_BUNDLE/Contents/MacOS" "$APP_BUNDLE/Contents/Resources"

cp "$BIN_PATH" "$APP_BUNDLE/Contents/MacOS/QuickShelf"
chmod +x "$APP_BUNDLE/Contents/MacOS/QuickShelf"
cp "$ROOT_DIR/Resources/Info.plist" "$APP_BUNDLE/Contents/Info.plist"
if [[ -f "$ROOT_DIR/Resources/AppIcon.icns" ]]; then
  cp "$ROOT_DIR/Resources/AppIcon.icns" "$APP_BUNDLE/Contents/Resources/AppIcon.icns"
fi

echo "Validating Info.plist..."
plutil -lint "$APP_BUNDLE/Contents/Info.plist"

echo "Ad-hoc signing QuickShelf.app..."
codesign --force --deep --sign - "$APP_BUNDLE"
codesign --verify --verbose=2 "$APP_BUNDLE"

echo "Built and signed: $APP_BUNDLE"
