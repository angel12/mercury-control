#!/usr/bin/env bash
# Signed IPC smoke test. The test peers have distinct identifiers that the
# shipping app and bridge reject. No GUI, Accessibility or user settings.
set -euo pipefail
cd "$(dirname "$0")/.."
identity="$(security find-identity -v -p codesigning | awk -F'"' '/Apple Development|Developer ID Application/ {print $2; exit}')"
if [[ -z "$identity" ]]; then
  echo "A development signing identity is required for the signed MCP test." >&2
  exit 1
fi
temp="$(mktemp -d)"
trap 'rm -rf "$temp"' EXIT
sed 's/com.mercurycontrol\./com.mercurycontrol.tests./g' Sources/MercuryMCPKit/MCPChannel.swift > "$temp/Channel.swift"
swiftc -swift-version 6 -package-name Fixture -parse-as-library -emit-library -static -emit-module \
  -module-name MercuryMCPKit -emit-module-path "$temp/MercuryMCPKit.swiftmodule" \
  "$temp/Channel.swift" Sources/MercuryMCPKit/MCPProtocol.swift -o "$temp/libMercuryMCPKit.a"
options=(-swift-version 6 -package-name Fixture -I "$temp" -L "$temp" -lMercuryMCPKit)
swiftc "${options[@]}" Sources/MercuryMCP/main.swift -o "$temp/bridge"
swiftc "${options[@]}" scripts/MCPFixture.swift -o "$temp/fixture"
codesign --force --sign "$identity" --options runtime --identifier com.mercurycontrol.tests.MercuryMCP "$temp/bridge"
codesign --force --sign "$identity" --options runtime --identifier com.mercurycontrol.tests.MercuryControl "$temp/fixture"
"$temp/fixture" "$temp/bridge"
# Same team, wrong role in each direction.
for peer in fixture bridge; do
  cp "$temp/$peer" "$temp/wrong-$peer"
  codesign --force --sign "$identity" --options runtime --identifier com.mercurycontrol.tests.Other "$temp/wrong-$peer"
done
"$temp/wrong-fixture" "$temp/bridge" --reject
"$temp/fixture" "$temp/wrong-bridge" --reject
