#!/bin/bash
# Build Veil and assemble it into a proper .app bundle (needed for LSUIElement,
# Info.plist, microphone/screen-recording TCC permissions, and a stable bundle id).
set -euo pipefail
cd "$(dirname "$0")"

echo "→ Compiling (release)…"
swift build -c release

APP="build/Veil.app"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp .build/release/Veil "$APP/Contents/MacOS/Veil"
cp Info.plist "$APP/Contents/Info.plist"

echo "→ Ad-hoc signing…"
codesign --force --sign - --identifier local.veil.app "$APP" 2>/dev/null || true

# Restart any running instance
pkill -x Veil 2>/dev/null || true
sleep 0.3
open "$APP"
echo "✓ Veil running — press ⌥Space (Option+Space) to summon, Esc to dismiss."