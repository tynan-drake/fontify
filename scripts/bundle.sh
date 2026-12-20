#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
CONFIG="${1:-release}"
APP_DIR="$ROOT_DIR/build/Fontify.app"
CONTENTS_DIR="$APP_DIR/Contents"
MACOS_DIR="$CONTENTS_DIR/MacOS"
RESOURCES_DIR="$CONTENTS_DIR/Resources"

cd "$ROOT_DIR"

echo "Building Fontify ($CONFIG)..."
if [[ "$CONFIG" == "release" ]]; then
    swift build -c release
    BIN_PATH="$ROOT_DIR/.build/release/Fontify"
else
    swift build
    BIN_PATH="$ROOT_DIR/.build/debug/Fontify"
fi

rm -rf "$APP_DIR"
mkdir -p "$MACOS_DIR" "$RESOURCES_DIR"

cp "$BIN_PATH" "$MACOS_DIR/Fontify"
cp "$ROOT_DIR/Resources/Info.plist" "$CONTENTS_DIR/Info.plist"
chmod +x "$MACOS_DIR/Fontify"

# Prefer the stable local "Fontify Dev" certificate so macOS TCC permissions
# (Accessibility & Screen Recording) persist across rebuilds.
SIGN_IDENTITY="-"
if security find-identity -p codesigning "$HOME/Library/Keychains/login.keychain-db" 2>/dev/null | grep -q '"Fontify Dev"'; then
    SIGN_IDENTITY="Fontify Dev"
fi

echo "Signing with identity: $SIGN_IDENTITY"
codesign --force --deep --sign "$SIGN_IDENTITY" --identifier "com.fontify.inspector" "$APP_DIR"

echo "Packaged: $APP_DIR"
echo "Launch with: open \"$APP_DIR\""
