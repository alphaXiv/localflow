"""Compare Qwen’s first choice with LocalFlow’s final text on Apple silicon. Prints aggregate counts only."""

import argparse
import json
import sys
from pathlib import Path


def word_errors(reference, hypothesis):
    previous = list(range(len(hypothesis) + 1))
    for i, word in enumerate(reference, 1):
        current = [i]
        for j, other in enumerate(hypothesis, 1):
            current.append(min(previous[j] + 1, current[-1] + 1, previous[j - 1] + (word != other)))
        previous = current
    return previous[-1]


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--manifest", type=Path, required=True, help="JSONL split from prepare.py or public.py")
    parser.add_argument(
        "--models", type=Path, help="Folder containing qwen/ and whisper/. Omit to fetch the models from Hugging Face."
    )
    args = parser.parse_args()
    if not args.manifest.is_file():
        parser.error("Pass an existing JSONL file from prepare.py or public.py.")

    from huggingface_hub import hf_hub_download
    from transformers.models.whisper.english_normalizer import EnglishTextNormalizer

    from models.audio import load_manifest
    from models.checkpoints import BASES

    sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "Engine"))
    import recognize

    repo, revision = BASES["whisper"]
    mapping = hf_hub_download(repo, "normalizer.json", revision=revision, token=False)
    normalize = EnglishTextNormalizer(json.loads(Path(mapping).read_text()))

    def words_in(text):
        return [token for token in normalize(text).split() if any(c.isalnum() for c in token)]

    models = recognize.load_models(args.models.resolve() if args.models else recognize.released_models())

    clips = words = silent = 0
    scores = {key: {"word_errors": 0, "silence_with_text": 0} for key in ("qwen", "final")}
    for _, audio, text in load_manifest(args.manifest):
        first, final, _ = recognize.recognize(audio, *models)
        clips += 1
        reference = words_in(text)
        words += len(reference)
        silent += not text
        for key, result in (("qwen", first), ("final", final)):
            if text:
                scores[key]["word_errors"] += word_errors(reference, words_in(result))
            else:
                scores[key]["silence_with_text"] += bool(result.strip())

    if not clips:
        parser.error("The manifest is empty.")
    for counts in scores.values():
        counts["word_error_percent"] = round(100 * counts["word_errors"] / words, 3) if words else None

    print(json.dumps({"clips": clips, "reference_words": words, "silence_clips": silent, **scores}, indent=2))


if __name__ == "__main__":
    main()
