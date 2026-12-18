#!/usr/bin/env bash
# Builds "build/Peek VNC.app" from the SwiftPM executable.
#   CONFIG=debug|release (default release)
#   CODESIGN_IDENTITY="Developer ID Application: …" (default "-" = ad-hoc)
set -euo pipefail
cd "$(dirname "$0")/.."

CONFIG="${CONFIG:-release}"
IDENTITY="${CODESIGN_IDENTITY:--}"
APP="build/Peek VNC.app"

swift build -c "$CONFIG" --product PeekVNC
BIN_DIR="$(swift build -c "$CONFIG" --show-bin-path)"

rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN_DIR/PeekVNC" "$APP/Contents/MacOS/PeekVNC"
cp Support/Info.plist "$APP/Contents/Info.plist"

ICON_CACHE="build/AppIcon.icns"
if [[ ! -f "$ICON_CACHE" || scripts/make-icon.swift -nt "$ICON_CACHE" ]]; then
    swift scripts/make-icon.swift "$ICON_CACHE"
fi
cp "$ICON_CACHE" "$APP/Contents/Resources/AppIcon.icns"

codesign --force --options runtime --sign "$IDENTITY" "$APP"
echo "Built $APP"
