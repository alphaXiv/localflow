# /// script
# requires-python = "==3.12.*"
# dependencies = [
#     "huggingface-hub==2.4.0",
#     "librosa==0.11.0",
#     "numpy==2.5.5",
#     "safetensors==0.8.0",
#     "scipy==1.18.1",
#     "soundfile==0.14.0",
#     "tokenizers==0.23.3",
#     "torch==2.15.0",
#     "transformers==5.22.1",
# ]
# ///
"""Read rough training labels and write train.agreed.jsonl beside train.jsonl. Neither file is overwritten."""

import argparse
import difflib
import json
import os
import re
import tempfile
from pathlib import Path

from checkpoints import BASES

PARAKEET = ("nvidia/parakeet-tdt-0.6b-v3", "541d1f99c6b0c3cd0b11a95167540bb8edefd82b")


def key(word):
    return re.sub("[^a-z0-9']", "", word.lower().replace("’", "'"))


def agreed_text(draft, whisper, parakeet):
    original = draft.split()
    keys = list(map(key, original))

    def edits(proposal):
        words = proposal.split()
        normalized = list(map(key, words))
        matcher = difflib.SequenceMatcher(None, keys, normalized, autojunk=False)
        return {
            (start, end): (normalized[i:j], words[i:j])
            for op, start, end, i, j in matcher.get_opcodes()
            if op != "equal"
        }

    if original:
        first, second = edits(whisper), edits(parakeet)
        for span in sorted(first.keys() & second.keys(), reverse=True):
            if first[span][0] == second[span][0]:
                start, end = span
                original[start:end] = first[span][1]

    if not original:
        return None if key(whisper) or key(parakeet) else ""
    return re.sub(r"\b(um|uh)\b,?\s*", "", " ".join(original), flags=re.IGNORECASE).strip()


def transcribe(clips, checkpoint):
    import torch
    from transformers import AutoModelForTDT, AutoProcessor, WhisperForConditionalGeneration

    from audio import RATE

    name, revision = checkpoint
    whisper = checkpoint == BASES["whisper"]
    model_class = WhisperForConditionalGeneration if whisper else AutoModelForTDT
    processor = AutoProcessor.from_pretrained(name, revision=revision)
    device = "cuda" if torch.cuda.is_available() else "cpu"
    dtype = torch.float32 if whisper else "auto"
    model = model_class.from_pretrained(name, revision=revision, dtype=dtype).to(device).eval()
    texts = []
    with torch.inference_mode():
        for offset in range(0, len(clips), 16):
            batch = clips[offset : offset + 16]
            if whisper:
                features = processor.feature_extractor(
                    batch, sampling_rate=RATE, return_tensors="pt", return_attention_mask=True
                ).to(device)
                use_bf16 = device == "cuda" and torch.cuda.is_bf16_supported()
                with torch.autocast(device, dtype=torch.bfloat16, enabled=use_bf16):
                    ids = model.generate(**features, language="en", task="transcribe")
            else:
                inputs = processor(batch, sampling_rate=RATE, return_tensors="pt").to(
                    device, dtype=model.dtype
                )
                ids = model.generate(**inputs, return_dict_in_generate=True).sequences
            texts.extend(
                t.strip()
                for t in processor.batch_decode(
                    ids, skip_special_tokens=True, clean_up_tokenization_spaces=False
                )
            )
    return texts


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--manifest", type=Path, required=True, help="Training split named train.jsonl")
    args = parser.parse_args()
    if args.manifest.name != "train.jsonl" or args.manifest.resolve().name != "train.jsonl":
        parser.error("Use train.jsonl only. Leave validation and test labels untouched.")
    output = args.manifest.with_name("train.agreed.jsonl")
    if output.exists() or output.is_symlink():
        parser.error("The revised manifest already exists. It will not be overwritten.")

    from audio import load_manifest

    rows = list(load_manifest(args.manifest))
    if not rows:
        parser.error("The training manifest is empty.")
    clips = [samples for _, samples, _ in rows]
    whisper = transcribe(clips, BASES["whisper"])
    parakeet = transcribe(clips, PARAKEET)
    kept = changed = 0

    # Link the completed file exclusively so an interrupted write cannot become a training set.
    with tempfile.NamedTemporaryFile(mode="w", encoding="utf-8", dir=output.parent) as temp:
        for (path, _, draft), first, second in zip(rows, whisper, parakeet, strict=True):
            text = agreed_text(draft, first, second)
            if text is None:
                continue
            kept += 1
            changed += text != draft
            temp.write(json.dumps({"audio": path, "text": text}, ensure_ascii=False) + "\n")
        if not kept:
            parser.error("No training examples remain. Review the rough labels before retrying.")
        temp.flush()
        os.link(temp.name, output)
    print(f"Kept {kept} training examples, revised {changed}, skipped {len(rows) - kept}.")


if __name__ == "__main__":
    main()
