#!/usr/bin/env bash
# Builds MercuryControl with SwiftPM and wraps it in build/MercuryControl.app.
# Usage: scripts/build-app.sh [debug|release] [--run]
set -euo pipefail

cd "$(dirname "$0")/.."
CONFIG="${1:-debug}"
APP="build/MercuryControl.app"

swift build -c "$CONFIG"
BIN_DIR="$(swift build -c "$CONFIG" --show-bin-path)"

rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN_DIR/MercuryControl" "$APP/Contents/MacOS/MercuryControl"
# SwiftPM resource bundles (e.g. FluidAudio's) are looked up in Contents/Resources.
for bundle in "$BIN_DIR"/*.bundle; do
  [[ -e "$bundle" ]] && cp -R "$bundle" "$APP/Contents/Resources/"
done
cp Resources/Info.plist "$APP/Contents/Info.plist"
cp Resources/AppIcon.icns Resources/MercuryMenuBar.svg "$APP/Contents/Resources/"

# Installed into Hermes Desktop only when the user chooses Install in Settings.
cp -R helpers/hermes-desktop "$APP/Contents/Resources/HermesDesktop"

# The plugin SDK is one shared library: the app and every plugin link this copy.
mkdir -p "$APP/Contents/Frameworks"
cp "$BIN_DIR/libMercuryPluginKit.dylib" "$APP/Contents/Frameworks/"

# Each plugin library becomes Contents/PlugIns/<Name>.mercuryplugin, with its manifest.
# Format: <bundle name>:<SwiftPM product>:<manifest>
PLUGINS=("AeroSpace:AeroSpacePlugin:Sources/Plugins/AeroSpace/Info.plist")
# Packaging guard for the product list above. PluginRosterTests cover duplicate IDs at runtime.
ids=()
for plugin in "${PLUGINS[@]}"; do
  IFS=: read -r name product manifest <<<"$plugin"
  id="$(plutil -extract MercuryPlugin.ID raw "$manifest")"
  for existing in ${ids[@]+"${ids[@]}"}; do
    if [[ "$id" == "$existing" ]]; then echo "Duplicate plugin ID: $id" >&2; exit 1; fi
  done
  ids+=("$id")
done
mkdir -p "$APP/Contents/PlugIns"
for plugin in "${PLUGINS[@]}"; do
  IFS=: read -r name product manifest <<<"$plugin"
  contents="$APP/Contents/PlugIns/$name.mercuryplugin/Contents"
  mkdir -p "$contents/MacOS"
  cp "$BIN_DIR/lib$product.dylib" "$contents/MacOS/$name"
  cp "$manifest" "$contents/Info.plist"
  mkdir -p "$APP/Contents/Resources/PluginManifests"
  cp "$manifest" "$APP/Contents/Resources/PluginManifests/$name.plist"
done

# SwiftPM leaves absolute rpaths into this machine's build and toolchain folders; a library
# dropped there could be loaded instead of the bundled SDK. Keep only relative and /usr/lib ones.
strip_rpaths() {
  local rpath
  while IFS= read -r rpath; do
    install_name_tool -delete_rpath "$rpath" "$1"
  done < <(otool -l "$1" | awk '$1 == "path" && $2 ~ /^\// && $2 !~ /^\/usr\/lib\// {print $2}' |
           sort -u)
}
strip_rpaths "$APP/Contents/MacOS/MercuryControl"
strip_rpaths "$APP/Contents/Frameworks/libMercuryPluginKit.dylib"
for binary in "$APP"/Contents/PlugIns/*.mercuryplugin/Contents/MacOS/*; do
  strip_rpaths "$binary"
done

# Sign with a stable identity when available so Accessibility/Microphone grants survive
# rebuilds; ad-hoc signatures change every build and macOS forgets the grant.
IDENTITY="$(security find-identity -v -p codesigning | awk -F'"' '/Apple Development|Developer ID Application/ {print $2; exit}')"
if [[ -n "$IDENTITY" ]]; then
  # Hardened runtime, as a release will have: Library Validation then loads only plugins
  # signed by this same team.
  SIGN=(--force --sign "$IDENTITY" --options runtime)
  ENTITLEMENTS=(--entitlements Resources/MercuryControl.entitlements)
else
  echo "Ad-hoc build: plugin signatures are not enforced." >&2
  SIGN=(--force --sign - --options runtime)
  ENTITLEMENTS=(--entitlements Resources/MercuryControl-development.entitlements)
fi
# Inside out: nested code first, the app last.
mkdir -p "$APP/Contents/Helpers"
cp "$BIN_DIR/MercuryMCP" "$APP/Contents/Helpers/MercuryMCP"
strip_rpaths "$APP/Contents/Helpers/MercuryMCP"
codesign "${SIGN[@]}" --identifier com.mercurycontrol.MercuryMCP "$APP/Contents/Helpers/MercuryMCP"
if [[ "$(uname -m)" == arm64 && "${MERCURY_BUNDLE_LLAMA:-1}" == 1 ]]; then
  source scripts/bundle-llama.sh
  bundle_llama
fi
codesign "${SIGN[@]}" "$APP/Contents/Frameworks/libMercuryPluginKit.dylib"
for bundle in "$APP"/Contents/PlugIns/*.mercuryplugin; do
  codesign "${SIGN[@]}" "$bundle"
done
# (The odd expansion keeps an empty array legal under `set -u` in macOS's bash 3.2.)
codesign "${SIGN[@]}" ${ENTITLEMENTS[@]+"${ENTITLEMENTS[@]}"} "$APP"
echo "Built $APP (signed: ${IDENTITY:-ad-hoc})"

if [[ " $* " == *" --run "* ]]; then
  pkill -x MercuryControl 2>/dev/null || true
  for _ in {1..30}; do pgrep -x MercuryControl >/dev/null || break; sleep 0.1; done
  open "$APP"
fi
