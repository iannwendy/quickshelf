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

DEFAULT_LOCAL_CERT="QuickShelf Local Code Signing"
SIGN_IDENTITY="${QUICKSHELF_SIGN_IDENTITY:-}"

if [[ -z "$SIGN_IDENTITY" ]]; then
  if security find-identity -v -p codesigning 2>/dev/null | grep -F "\"$DEFAULT_LOCAL_CERT\"" >/dev/null 2>&1; then
    SIGN_IDENTITY="$DEFAULT_LOCAL_CERT"
  else
    SIGN_IDENTITY="-"
  fi
fi

if [[ "$SIGN_IDENTITY" == "-" ]]; then
  echo "Ad-hoc signing QuickShelf.app (tip: run ./scripts/setup_local_signing.sh for persistent macOS permissions across rebuilds)..."
  codesign --force --deep --sign - "$APP_BUNDLE"
else
  echo "Signing QuickShelf.app with stable identity: $SIGN_IDENTITY..."
  codesign --force --deep --sign "$SIGN_IDENTITY" "$APP_BUNDLE"
fi

codesign --verify --deep --strict --verbose=2 "$APP_BUNDLE"
codesign -dr - "$APP_BUNDLE"

echo "Built and signed: $APP_BUNDLE"
