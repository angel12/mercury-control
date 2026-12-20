#!/usr/bin/env bash
# Called from build-app.sh, with SIGN, BIN_DIR and APP set by the caller.
bundle_llama() (
  # On upgrades run the bundledServer test. Mercury requires /v1/models to enforce API keys.
  local version=b13549 digest=fc2fe255f74a3651fb40bc532cb920d725104e2b8763cdfa894cd3263a1cbfc5
  local cache=.build/llama dest="$APP/Contents/Helpers" file
  local archive="$cache/$version.tar.gz"
  mkdir -p "$cache" "$dest"
  if [[ ! -f "$archive" ]]; then
    curl --fail --location --silent --show-error --retry 2 --proto '=https' \
      "https://github.com/ggml-org/llama.cpp/releases/download/$version/llama-$version-bin-macos-arm64.tar.gz" \
      -o "$archive.part"
    echo "$digest  $archive.part" | shasum -a 256 -c -
    mv "$archive.part" "$archive"
  fi
  echo "$digest  $archive" | shasum -a 256 -c -
  local temp
  temp="$(mktemp -d "$cache/bundle.XXXXXX")"
  trap 'rm -rf "$temp"' EXIT
  tar -xzf "$archive" -C "$temp"
  local src="$temp/llama-$version"
  cp "$src/LICENSE" "$APP/Contents/Resources/llama.cpp-LICENSE.txt"
  cp -L "$src/"*.1.dylib "$src/libllama-server-impl.dylib" "$src/llama-server" "$BIN_DIR/MercuryLlamaGuard" "$dest/"
  for file in "$dest/"*.dylib "$dest/llama-server" "$dest/MercuryLlamaGuard"; do
    codesign "${SIGN[@]}" "$file"
  done
  "$dest/llama-server" --version
)
