#!/usr/bin/env bash
# Installs the optional Cua S1 tie-breaker: a Python 3.12 venv with cua-s1 and mlx-vlm, the
# Qwen3.5-4B base model and the cua-s1-4b-0.2 adapter (~10 GB download), an 8-bit MLX conversion
# with the text LoRA merged in (~5 GB, vision tower kept), and Mercury's local server.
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
  "huggingface_hub" mlx-vlm

HF="$ROOT/venv/bin/hf"
"$HF" download Qwen/Qwen3.5-4B --revision "$BASE_REV" --local-dir "$MODELS/Qwen3.5-4B"
"$HF" download cua-ai/cua-s1-4b-0.2 --revision "$ADAPTER_REV" --local-dir "$MODELS/cua-s1-4b-0.2"

# MLX: fold the text LoRA into the base weights, then convert (8-bit: same picks as bf16 on our
# checks, half the memory). The merged float checkpoint is only an intermediate.
MLX_OUT="$MODELS/cua-s1-4b-0.2-mlx-8bit"
if [[ ! -f "$MLX_OUT/config.json" ]]; then
  MERGED="$MODELS/cua-s1-4b-0.2-merged"
  "$ROOT/venv/bin/python" helpers/s1/merge_lora.py "$MODELS/Qwen3.5-4B" "$MODELS/cua-s1-4b-0.2/text" "$MERGED"
  "$ROOT/venv/bin/python" -m mlx_vlm convert --hf-path "$MERGED" --mlx-path "$MLX_OUT" -q --q-bits 8 --dtype bfloat16
  rm -rf "$MERGED"
fi

cp helpers/s1/server.py helpers/s1/merge_lora.py "$ROOT/"
echo "Installed Cua S1 in $ROOT"
