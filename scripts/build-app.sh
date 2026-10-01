#!/usr/bin/env bash
# Builds MercuryControl with SwiftPM and wraps it in build/MercuryControl.app.
# Usage: scripts/build-app.sh [debug|release] [--run]
set -euo pipefail

cd "$(dirname "$0")/.."
CONFIG="${1:-debug}"
APP="build/MercuryControl.app"

swift build -c "$CONFIG"
BIN="$(swift build -c "$CONFIG" --show-bin-path)/MercuryControl"

rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN" "$APP/Contents/MacOS/MercuryControl"
cp Resources/Info.plist "$APP/Contents/Info.plist"

# Sign with a stable identity when available so Accessibility/Microphone grants survive
# rebuilds; ad-hoc signatures change every build and macOS forgets the grant.
IDENTITY="$(security find-identity -v -p codesigning | awk -F'"' '/Apple Development|Developer ID Application/ {print $2; exit}')"
codesign --force --sign "${IDENTITY:--}" "$APP"
echo "Built $APP (signed: ${IDENTITY:-ad-hoc})"

if [[ " $* " == *" --run "* ]]; then
  pkill -x MercuryControl 2>/dev/null || true
  open "$APP"
fi
