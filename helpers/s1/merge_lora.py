"""Folds the cua-s1-4b text LoRA into Qwen3.5-4B, producing a plain checkpoint mlx-lm can convert.

  W' = W + (B @ A) * (lora_alpha / r)     (computed in float32, stored in the base dtype)

The adapter was trained against the text-only layout (`model.layers.N…`); the base checkpoint is
the vision-language layout (`model.language_model.layers.N…`). Everything else — vision tower,
MTP head, config, tokenizer — is copied unchanged, so the output has the base's exact layout.

  venv/bin/python merge_lora.py <base dir> <adapter text dir> <output dir>
"""

from __future__ import annotations

import json
import shutil
import sys
from pathlib import Path

import torch
from safetensors import safe_open
from safetensors.torch import save_file


def main(base: Path, adapter: Path, out: Path) -> None:
    config = json.loads((adapter / "adapter_config.json").read_text())
    assert config["peft_type"] == "LORA" and not config.get("use_dora") and not config.get("use_rslora")
    scale = config["lora_alpha"] / config["r"]

    lora: dict[str, dict[str, torch.Tensor]] = {}
    with safe_open(adapter / "adapter_model.safetensors", "pt") as f:
        for key in f.keys():
            # base_model.model.model.layers.3.mlp.up_proj.lora_A.weight
            #   -> model.language_model.layers.3.mlp.up_proj.weight
            stem, part = key.rsplit(".lora_", 1)
            target = stem.replace("base_model.model.model.", "model.language_model.", 1) + ".weight"
            lora.setdefault(target, {})[part.split(".")[0]] = f.get_tensor(key)
    print(f"{len(lora)} LoRA targets, scale {scale}")

    out.mkdir(parents=True, exist_ok=True)
    for item in base.iterdir():
        if item.name.endswith(".safetensors") or item.name.startswith("."):
            continue
        if item.is_file():
            shutil.copy2(item, out / item.name)

    index = json.loads((base / "model.safetensors.index.json").read_text())
    merged = 0
    for shard in sorted(set(index["weight_map"].values())):
        tensors = {}
        with safe_open(base / shard, "pt") as f:
            for key in f.keys():
                weight = f.get_tensor(key)
                if key in lora:
                    a, b = lora[key]["A"].float(), lora[key]["B"].float()
                    weight = (weight.float() + (b @ a) * scale).to(weight.dtype)
                    merged += 1
                tensors[key] = weight.contiguous()
            metadata = f.metadata()
        save_file(tensors, out / shard, metadata=metadata)
        print(f"wrote {shard} ({len(tensors)} tensors)")

    missing = set(lora) - set(index["weight_map"])
    assert not missing, f"LoRA targets not in base: {sorted(missing)[:5]}"
    assert merged == len(lora), f"merged {merged} of {len(lora)}"
    print(f"merged {merged} weights into {out}")


if __name__ == "__main__":
    main(Path(sys.argv[1]), Path(sys.argv[2]), Path(sys.argv[3]))
