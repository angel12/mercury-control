#!/usr/bin/env bash
# Installs the optional Cua S1 tie-breaker: a Python 3.12 venv with cua-s1, the Qwen3.5-4B base
# model and the cua-s1-4b-0.2 adapter (~10 GB), plus Mercury's local server.
# Everything lives under ~/Library/Application Support/MercuryControl/s1; delete it to uninstall.
set -euo pipefail

cd "$(dirname "$0")/.."
ROOT="$HOME/Library/Application Support/MercuryControl/s1"
MODELS="$ROOT/models"
# Pinned so the server's use of cua_s1 internals doesn't break under us.
CUA_REV="2b314a1c97c6017d0676c9ee64254e8dfddb477a"
BASE_REV="851bf6e806efd8d0a36b00ddf55e13ccb7b8cd0a"
ADAPTER_REV="16818868b0cc7813808aae4e87b417657046ab79"

mkdir -p "$ROOT" "$MODELS"

# uv, without touching the system Python or Homebrew.
if [[ ! -x "$ROOT/bootstrap/bin/uv" ]]; then
  python3 -m venv "$ROOT/bootstrap"
  "$ROOT/bootstrap/bin/pip" install --quiet uv
fi
UV="$ROOT/bootstrap/bin/uv"

if [[ ! -x "$ROOT/venv/bin/python" ]]; then
  "$UV" venv --python 3.12 "$ROOT/venv"
fi
"$UV" pip install --python "$ROOT/venv/bin/python" \
  "cua-s1[four-b] @ git+https://github.com/trycua/cua.git@${CUA_REV}#subdirectory=libs/cua-s1/python" \
  "huggingface_hub[cli]"

HF="$ROOT/venv/bin/hf"
"$HF" download Qwen/Qwen3.5-4B --revision "$BASE_REV" --local-dir "$MODELS/Qwen3.5-4B"
"$HF" download cua-ai/cua-s1-4b-0.2 --revision "$ADAPTER_REV" --local-dir "$MODELS/cua-s1-4b-0.2"

cp helpers/s1/server.py "$ROOT/server.py"
echo "Installed Cua S1 in $ROOT"
