# /// script
# requires-python = "==3.12.*"
# dependencies = [
#     "accelerate==1.16.0",
#     "huggingface-hub==2.4.0",
#     "jinja2==3.1.6",
#     "numpy==2.5.5",
#     "openai-whisper==20250625",
#     "peft==0.21.2",
#     "safetensors==0.8.0",
#     "scipy==1.18.1",
#     "tokenizers==0.23.3",
#     "torch==2.15.0",
#     "transformers==5.22.1",
# ]
# ///
"""Train English speech recognition adapters on one BF16-capable CUDA GPU."""

import argparse
import math
import random
from collections import Counter
from pathlib import Path

from checkpoints import BASES


def qwen_loss(model, processor, audio, texts):
    conversations = [
        [
            {"role": "user", "content": [{"type": "audio", "audio": samples}]},
            {"role": "assistant", "content": [{"type": "text", "text": f"language English<asr_text>{text}"}]},
        ]
        for samples, text in zip(audio, texts)
    ]
    batch = processor.apply_chat_template(
        conversations,
        tokenize=True,
        return_dict=True,
        return_tensors="pt",
        processor_kwargs={"padding": True},
    )
    start, stop = processor.tokenizer.convert_tokens_to_ids(["<asr_text>", "<|im_end|>"])
    labels = batch.input_ids.clone()
    for row, ids in zip(labels, batch.input_ids.tolist()):
        first = ids.index(start) + 1
        last = ids.index(stop, first)
        row[:first] = -100
        row[last + 1 :] = -100
    batch["labels"] = labels
    return model(**batch.to(model.device, dtype=model.dtype), use_cache=False).loss


def whisper_loss(model, processor, audio, texts):
    import torch
    from torch.nn.functional import gelu

    tokenizer = processor.tokenizer
    prefix = tokenizer.convert_tokens_to_ids(["<|en|>", "<|transcribe|>", "<|notimestamps|>"])
    extractor = processor.feature_extractor
    features = extractor(audio, sampling_rate=extractor.sampling_rate, return_tensors="pt").input_features
    encoder = model.get_base_model().model.encoder
    losses = []
    token_count = 0
    for samples, mel, text in zip(audio, features, texts):
        ids = tokenizer.encode(" " + text if text else "", add_special_tokens=False)
        labels = torch.tensor([prefix + ids + [tokenizer.eos_token_id]], device=model.device)
        if labels.shape[1] > model.config.max_target_positions:
            raise ValueError(
                "A transcript exceeds the Whisper token limit. Split the clip and its transcript."
            )

        # The stock encoder enforces a full 30 s window. Keep one extra second in pairs of mel frames.
        frames = 2 * math.ceil((len(samples) + extractor.sampling_rate) / (2 * extractor.hop_length))
        x = mel[None, :, :frames].to(model.device)
        x = gelu(encoder.conv2(gelu(encoder.conv1(x)))).transpose(1, 2)
        x = x + encoder.embed_positions.weight[: x.shape[1]]
        for layer in encoder.layers:
            x = layer(x, None)
        states = encoder.layer_norm(x)
        loss = model(encoder_outputs=(states,), labels=labels, use_cache=False).loss
        losses.append(loss * labels.numel())
        token_count += labels.numel()
    return torch.stack(losses).sum() / token_count


def main():
    parser = argparse.ArgumentParser(
        description=__doc__, epilog="See Training/README.md for the data format and how to export the adapters on a Mac."
    )
    parser.add_argument("model", choices=BASES)
    parser.add_argument("--manifest", required=True, type=Path)
    parser.add_argument("--output", type=Path, help="Required for training. Saves one seed-N folder per independent run.")
    parser.add_argument("--seeds", nargs="+", type=int, help="Override the default adapter seeds")
    parser.add_argument(
        "--micro-batch", type=int, choices=(1, 2, 4, 8), help="Keep 16 clips per optimizer step"
    )
    parser.add_argument(
        "--check", action="store_true", help="Check training WAVs and count quiet pauses for background mixing"
    )
    args = parser.parse_args()
    if not args.check and args.output is None:
        parser.error("--output is required for training")

    import numpy as np

    from audio import RATE, load_manifest, mix, room_tones

    examples = [(samples, text) for _, samples, text in load_manifest(args.manifest)]
    if not examples:
        parser.error("The training manifest is empty.")
    bank = room_tones(examples)
    print(f"Training clips  {len(examples)}    Quiet pauses  {len(bank)}", flush=True)
    if not bank:
        print("No steady pauses found. Room-tone mixing is disabled.")
    if args.check:
        return

    import torch
    from peft import LoraConfig, get_peft_model
    from transformers import (
        AutoProcessor,
        Qwen3ASRForConditionalGeneration,
        WhisperForConditionalGeneration,
        WhisperProcessor,
        get_cosine_schedule_with_warmup,
        get_linear_schedule_with_warmup,
    )
    from whisper.normalizers import EnglishTextNormalizer

    if not torch.cuda.is_available() or not torch.cuda.is_bf16_supported(including_emulation=False):
        parser.error("Training needs a CUDA GPU with native BF16 support.")

    qwen = args.model == "qwen"
    seeds = args.seeds or ([3, 4, 6, 7] if qwen else [0, 1, 2])
    if len(set(seeds)) != len(seeds) or min(seeds) < 0:
        parser.error("Pass distinct nonnegative seeds.")
    for seed in seeds:
        if (args.output / f"seed-{seed}").exists():
            parser.error(f"seed-{seed} already exists. Choose a different output or seed.")

    durations = (1, 2, 3, 4, 5, 7, 10, 12, 15, 20, 25, 30)
    examples.extend((np.zeros(seconds * RATE, dtype=np.float32), "") for seconds in durations)
    normalize = EnglishTextNormalizer()
    words = [{w for w in normalize(text).split() if any(c.isalnum() for c in w)} for _, text in examples]
    counts = Counter(w for clip in words for w in clip)
    rare = [i for i, clip in enumerate(words) if any(counts[w] <= 2 for w in clip)]

    name, revision = BASES[args.model]
    processor_class = AutoProcessor if qwen else WhisperProcessor
    model_class = Qwen3ASRForConditionalGeneration if qwen else WhisperForConditionalGeneration
    processor = processor_class.from_pretrained(name, revision=revision)
    processor.tokenizer.padding_side = "right"
    base = model_class.from_pretrained(
        name, revision=revision, dtype=torch.bfloat16 if qwen else torch.float32
    ).cuda()
    loss_fn = qwen_loss if qwen else whisper_loss

    batch_size = args.micro_batch or (4 if qwen else 8)
    accumulation = 16 // batch_size
    room_probability = 0.5 if qwen else 0.3
    per_epoch = max(1, len(examples) // 16)
    steps = per_epoch * (3 if qwen else 2)
    horizon = per_epoch * (4 if qwen else 2)
    schedule = get_cosine_schedule_with_warmup if qwen else get_linear_schedule_with_warmup
    targets = ["q_proj", "k_proj", "v_proj", "out_proj"]
    if qwen:
        targets.append("o_proj")

    for seed in seeds:
        torch.manual_seed(seed)
        rng = random.Random(seed)
        noise_rng = np.random.default_rng(seed)
        config = LoraConfig(r=32, lora_alpha=64, lora_dropout=0.1 if qwen else 0.05, target_modules=targets)
        model = get_peft_model(base, config, revision=revision).train()
        params = [p for p in model.parameters() if p.requires_grad]
        optimizer = torch.optim.AdamW(params, lr=2e-4 if qwen else 3e-4, weight_decay=0.05 if qwen else 0.01)
        scheduler = schedule(optimizer, max(1, horizon // 10), horizon)
        ema = None
        order = []

        for step in range(1, steps + 1):
            total = 0.0
            for _ in range(accumulation):
                if len(order) < batch_size:
                    order = list(range(len(examples))) + rng.sample(rare, round(len(rare) / 2))
                    rng.shuffle(order)
                group = [examples[i] for i in order[:batch_size]]
                del order[:batch_size]
                audio = [
                    mix(x, bank, noise_rng) if bank and noise_rng.random() < room_probability else x
                    for x, _ in group
                ]
                with torch.autocast("cuda", dtype=torch.bfloat16):
                    loss = loss_fn(model, processor, audio, [text for _, text in group]) / accumulation
                loss.backward()
                total += loss.item()

            torch.nn.utils.clip_grad_norm_(params, 1.0, error_if_nonfinite=True)
            optimizer.step()
            scheduler.step()
            optimizer.zero_grad(set_to_none=True)
            if step == per_epoch:
                ema = [p.detach().float().clone() for p in params]
            elif step > per_epoch:
                for average, p in zip(ema, params):
                    average.mul_(0.985).add_(p.detach().float(), alpha=0.015)
            if step == 1 or step % 10 == 0 or step == steps:
                print(f"seed {seed}  step {step}/{steps}  loss {total:.4f}", flush=True)

        with torch.no_grad():
            for p, average in zip(params, ema):
                p.copy_(average)
        path = args.output / f"seed-{seed}"
        path.mkdir(parents=True)
        model.save_pretrained(path, save_embedding_layers=False)
        print(f"Saved {path}", flush=True)
        base = model.unload()
        del model, optimizer, scheduler, params, ema


if __name__ == "__main__":
    main()
