# /// script
# requires-python = "==3.12.*"
# dependencies = ["huggingface-hub==2.4.0", "mlx==0.32.4"]
# ///
"""Export a stock or adapted speech model for the MLX engine on Apple silicon."""

import argparse
import json
import shutil
from pathlib import Path

from checkpoints import BASES

QWEN_METADATA = ("mlx-community/Qwen3-ASR-1.7B-8bit", "a8379a2e2f9e313c9292cdf1af4055ab56d50d55")
WHISPER_MLX = ("mlx-community/whisper-large-v3-turbo", "a4aaeec0636e6fef84abdcbe3544cb2bf7e9f6fb")


def load_adapter(directory, family):
    import mlx.core as mx

    config = json.loads((directory / "adapter_config.json").read_text())
    if (
        (config["base_model_name_or_path"], config["revision"]) != BASES[family]
        or config["peft_type"] != "LORA"
        or config["use_rslora"]
        or config["use_dora"]
    ):
        raise ValueError(f"Expected a {family} adapter from train.py in {directory}.")
    tensors = mx.load(str(directory / "adapter_model.safetensors"))
    return tensors, config["lora_alpha"] / config["r"]


def merge(weights, groups, family):
    import mlx.core as mx

    projections = {"query": "q_proj", "key": "k_proj", "value": "v_proj", "out": "out_proj"}
    for name, weight in weights.items():
        if family == "qwen":
            if ".self_attn." not in name or not name.endswith("_proj.weight"):
                continue
            layer = name.removesuffix(".weight")
        else:
            if not name.endswith(".weight") or (".attn." not in name and ".cross_attn." not in name):
                continue
            stack, _, number, attention, projection, _ = name.split(".")
            block = "self_attn" if attention == "attn" else "encoder_attn"
            layer = f"model.{stack}.layers.{number}.{block}.{projections[projection]}"

        prefix = f"base_model.model.{layer}"
        merged = []
        for group in groups:
            delta = 0
            for tensors, scale in group:
                a = tensors.pop(f"{prefix}.lora_A.weight").astype(mx.float32)
                b = tensors.pop(f"{prefix}.lora_B.weight").astype(mx.float32)
                delta = delta + (b @ a) * scale
            delta = delta / len(group)
            if delta.shape != weight.shape:
                raise ValueError(f"Adapter does not match {name}.")

            # Qwen rounds each group to BF16 before averaging checkpoints.
            if family == "qwen":
                merged.append((weight + delta.astype(weight.dtype)).astype(mx.float32))
            else:
                merged.append(weight.astype(mx.float32) + delta)
        weights[name] = (sum(merged) / len(merged)).astype(weight.dtype)
        mx.eval(weights[name])

    if any(tensors for group in groups for tensors, _ in group):
        raise ValueError("Unexpected adapter tensors remain after merging.")


def convert_qwen(weights, reference):
    import mlx.core as mx

    prefixes = {
        "model.multi_modal_projector.linear_1.": "audio_tower.proj1.",
        "model.multi_modal_projector.linear_2.": "audio_tower.proj2.",
        "model.audio_tower.": "audio_tower.",
        "model.language_model.": "model.",
    }
    expected = json.loads((reference / "model.safetensors.index.json").read_text())["weight_map"]
    quantization = json.loads((reference / "config.json").read_text())["quantization"]
    output = {}
    for name, tensor in weights.items():
        for old, new in prefixes.items():
            if name.startswith(old):
                key = new + name[len(old) :]
                break
        else:
            raise ValueError(f"Unrecognized Qwen tensor {name}.")

        stem = key.removesuffix(".weight")
        if tensor.ndim == 4:
            output[key] = tensor.transpose(0, 2, 3, 1)
        elif key.endswith(".weight") and f"{stem}.scales" in expected:
            packed, scales, biases = mx.quantize(tensor, **quantization)
            mx.eval(packed, scales, biases)
            output[key] = packed
            output[f"{stem}.scales"] = scales
            output[f"{stem}.biases"] = biases
        else:
            output[key] = tensor

    if output.keys() != expected.keys():
        raise ValueError("Converted tensor names differ from the pinned MLX Qwen checkpoint.")
    return output


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("model", choices=BASES)
    source = parser.add_mutually_exclusive_group(required=True)
    source.add_argument("--base", action="store_true", help="Export the unadapted model")
    source.add_argument(
        "--adapters", type=Path, nargs="+", action="append", help="Adapter folders to average together. Repeat for a second Qwen group."
    )
    parser.add_argument("--output", required=True, type=Path, help="New model directory")
    args = parser.parse_args()
    if args.output.exists():
        parser.error("Choose a new output directory.")
    if args.model == "whisper" and args.adapters and len(args.adapters) > 1:
        parser.error("Pass all Whisper seeds together under one --adapters flag.")

    import mlx.core as mx
    from huggingface_hub import snapshot_download

    groups = [[load_adapter(path, args.model) for path in group] for group in args.adapters or []]
    qwen = args.model == "qwen"
    filename = "model.safetensors" if qwen else "weights.safetensors"
    repo, revision = BASES["qwen"] if qwen else WHISPER_MLX
    base = Path(snapshot_download(repo, revision=revision, allow_patterns=[filename, "config.json"]))
    weights = mx.load(str(base / filename))
    if groups:
        merge(weights, groups, args.model)

    if qwen:
        repo, revision = QWEN_METADATA
        reference = Path(snapshot_download(repo, revision=revision, allow_patterns=["*.json", "merges.txt"]))
        weights = convert_qwen(weights, reference)
        metadata = [p for p in reference.glob("*.json") if p.name != "model.safetensors.index.json"]
        metadata.append(reference / "merges.txt")
    else:
        metadata = [base / "config.json"]

    args.output.mkdir(parents=True)
    mx.save_safetensors(str(args.output / filename), weights, metadata={"format": "mlx"})
    for path in metadata:
        shutil.copyfile(path, args.output / path.name)
    print(f"Exported {len(weights)} tensors to {args.output}.")


if __name__ == "__main__":
    main()
