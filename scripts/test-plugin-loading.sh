#!/usr/bin/env bash
# Runtime plugin loading on a real build: the bundled AeroSpace plugin loads, and the same plugin
# with a foreign signature is refused by Library Validation. Works on a temporary copy; never
# re-signs build/MercuryControl.app and never touches saved plugin settings.
set -euo pipefail
cd "$(dirname "$0")/.."

scripts/build-app.sh >/dev/null
APP=build/MercuryControl.app
EXE="$APP/Contents/MacOS/MercuryControl"

# nm is captured first so `set -e` catches its failure; grep -c (not -q) counts every match.
symbols="$(nm "$EXE")"
if [[ "$(grep -c AeroSpacePlugin <<<"$symbols" || true)" != 0 ]]; then
  echo "FAIL: the app executable links the AeroSpace plugin"; exit 1
fi

out="$("$EXE" --list-plugins)"
echo "$out"
grep -Eq '^aerospace [^ ]+ loaded$' <<<"$out" || { echo "FAIL: AeroSpace didn't load"; exit 1; }

# Captured first: grep -q exiting early would SIGPIPE codesign and, with pipefail, fail the test.
signed="$(codesign -dv "$APP" 2>&1)"
if grep -q "Signature=adhoc" <<<"$signed"; then
  echo "SKIPPED — refusal not tested (no signing identity)"; exit 77
fi

tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
cp -R "$APP" "$tmp/"
codesign --force --sign - "$tmp/MercuryControl.app/Contents/PlugIns/AeroSpace.mercuryplugin" 2>/dev/null
assert_refused() {
  local out
  out="$("$tmp/MercuryControl.app/Contents/MacOS/MercuryControl" --list-plugins)"
  echo "$out"
  grep -Fq "failed to load: it isn't signed by the same developer as Mercury Control" <<<"$out" ||
    { echo "FAIL: expected signature refusal"; exit 1; }
}
assert_refused
codesign --remove-signature "$tmp/MercuryControl.app/Contents/PlugIns/AeroSpace.mercuryplugin/Contents/MacOS/AeroSpace"
assert_refused
# Each fixture changes one property of a private copy of the built app.
fixture="$tmp/MercuryControl.app"
plugin="$fixture/Contents/PlugIns/AeroSpace.mercuryplugin"
binary="$plugin/Contents/MacOS/AeroSpace"
identity="$(security find-identity -v -p codesigning | awk -F'"' '/Apple Development|Developer ID Application/ {print $2; exit}')"
reset_fixture() {
  rm -rf "$fixture"
  cp -R "$APP" "$fixture"
}
expect_refusal() {
  local report
  report="$("$fixture/Contents/MacOS/MercuryControl" --list-plugins)"
  echo "$report"
  grep -Fq "failed to load: $1" <<<"$report" || exit 1
}

reset_fixture
mv "$binary" "$binary.original"
ln -s AeroSpace.original "$binary"
expect_refusal "the plugin executable must be a regular file"

reset_fixture
codesign --force --sign "$identity" --identifier com.mercurycontrol.plugin.unrelated "$plugin"
expect_refusal "the signed plugin identifier differs from its manifest"

reset_fixture
plutil -replace MercuryPlugin.Summary -string "Fixture summary" "$plugin/Contents/Info.plist"
expect_refusal "the plugin signature or resource seal is broken"

reset_fixture
plutil -replace CFBundleShortVersionString -string 0.9.0 "$fixture/Contents/Resources/PluginManifests/AeroSpace.plist"
expect_refusal "the host signature or resource seal is broken"

echo "PASS"
