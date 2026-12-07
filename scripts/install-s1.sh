#!/usr/bin/env bash
# Installs the optional Cua S1 tie-breaker: a Python 3.12 venv with cua-s1 and mlx-vlm, the
# Qwen3.5-4B base model and the cua-s1-4b-0.2 adapter (~10 GB download), an 8-bit MLX conversion
# with the text LoRA merged in (~5 GB, vision tower kept), and Mercury's S1 helper.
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
# Another conversion may own a staging directory. shlock recovers stale PID locks.
if ! /usr/bin/shlock -p "$$" -f "$ROOT/install.lock"; then
  echo "Another S1 installation is running (lock: $ROOT/install.lock)" >&2
  exit 1
fi
staging=""
cleanup() {
  if [[ -n "$staging" ]]; then rm -rf "$staging"; fi
  rm -f "$ROOT/install.lock"
}
trap cleanup EXIT
rm -rf "$MODELS/cua-s1-4b-0.2-merged" "$MODELS"/.conversion.*

# uv, without touching the system Python or Homebrew.
# Rebuild the bootstrap venv when uv is missing or its Python is gone (e.g. after Homebrew
# upgrades python@3.x and removes the version the venv was created with).
if [[ ! -x "$ROOT/bootstrap/bin/uv" ]] || ! "$ROOT/bootstrap/bin/python" -c '' 2>/dev/null; then
  rm -rf "$ROOT/bootstrap"
  python3 -m venv "$ROOT/bootstrap"
fi
"$ROOT/bootstrap/bin/pip" install --quiet --only-binary=:all: --require-hashes -r helpers/s1/bootstrap.lock
UV="$ROOT/bootstrap/bin/uv"

if [[ ! -x "$ROOT/venv/bin/python" ]]; then
  "$UV" venv --python 3.12 "$ROOT/venv"
fi
# PyPI artifacts are locked against the working Python 3.12 Apple Silicon environment.
"$UV" pip sync --python "$ROOT/venv/bin/python" --require-hashes --only-binary=:all: helpers/s1/requirements.lock
"$UV" pip install --python "$ROOT/venv/bin/python" --no-deps --no-build-isolation \
  "cua-s1 @ git+https://github.com/trycua/cua.git@${CUA_REV}#subdirectory=libs/cua-s1/python"

HF="$ROOT/venv/bin/hf"
"$HF" download Qwen/Qwen3.5-4B --revision "$BASE_REV" --local-dir "$MODELS/Qwen3.5-4B"
"$HF" download cua-ai/cua-s1-4b-0.2 --revision "$ADAPTER_REV" --local-dir "$MODELS/cua-s1-4b-0.2"

# MLX: fold the text LoRA into the base weights, then convert (8-bit: same picks as bf16 on our
# checks, half the memory). The merged float checkpoint is only an intermediate.
MLX_OUT="$MODELS/cua-s1-4b-0.2-mlx-8bit"
valid_model() {
  "$ROOT/venv/bin/python" - "$1" <<'PYTHON'
import json
import sys
from pathlib import Path
from safetensors import safe_open

root = Path(sys.argv[1])
try:
    json.loads((root / "config.json").read_text())
    weights = json.loads((root / "model.safetensors.index.json").read_text())["weight_map"]
    if not weights:
        sys.exit(1)
    for shard in set(weights.values()):
        with safe_open(root / shard, framework="numpy") as f:
            if not {key for key, value in weights.items() if value == shard}.issubset(f.keys()):
                sys.exit(1)
except (OSError, ValueError, KeyError, RuntimeError):
    sys.exit(1)
PYTHON
}
if ! valid_model "$MLX_OUT"; then
  staging="$(mktemp -d "$MODELS/.conversion.XXXXXX")"
  "$ROOT/venv/bin/python" helpers/s1/merge_lora.py "$MODELS/Qwen3.5-4B" "$MODELS/cua-s1-4b-0.2/text" "$staging/merged"
  "$ROOT/venv/bin/python" -m mlx_vlm convert --hf-path "$staging/merged" --mlx-path "$staging/output" -q --q-bits 8 --dtype bfloat16
  valid_model "$staging/output"
  if [[ -e "$MLX_OUT" ]]; then mv "$MLX_OUT" "$staging/incomplete"; fi
  mv "$staging/output" "$MLX_OUT"
fi

cp helpers/s1/server.py helpers/s1/merge_lora.py "$ROOT/"
echo "Installed Cua S1 in $ROOT"
