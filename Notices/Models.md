---
language: en
base_model:
  - Qwen/Qwen3-ASR-1.7B
  - openai/whisper-large-v3-turbo
license:
  - apache-2.0
  - mit
pipeline_tag: automatic-speech-recognition
tags:
  - mlx
  - dictation
---

# LocalFlow English dictation

LocalFlow is a Mac dictation app with a command-line speech engine. This repository supplies the two fine-tuned models that both use. Qwen generates live text and candidate transcripts. When candidates differ in wording, Whisper scores them against the audio. LocalFlow combines those scores with Qwen’s to choose the final text.

## Try a recording

Download the [LocalFlow source](https://github.com/alphaXiv/localflow) and install [uv](https://docs.astral.sh/uv/). On an Apple silicon Mac with macOS 26.2 or later, open Terminal in the source directory. Replace `sample.wav` with a local speech recording.

```sh
uv run --locked Engine/recognize.py --file sample.wav
```

On the first run, uv installs the Python dependencies. LocalFlow automatically downloads about 4.08 GB from [alphaXiv/localflow on Hugging Face](https://huggingface.co/alphaXiv/localflow/tree/main) and verifies all ten files against [the SHA-256 checksums in the source](https://github.com/alphaXiv/localflow/blob/main/Engine/models.sha256). Inference runs locally and prints the final transcript. The [source repository](https://github.com/alphaXiv/localflow) also contains the Mac app and instructions for building it.

## Training and limitations

Both models were adapted to one member of the development team’s English dictation. We have no accuracy estimate for other speakers. Results can vary with voice, accent, vocabulary and recording conditions. Check names, numbers and negations. A draft can change as more speech arrives.

The release contains model weights, configuration, tokenizer assets, checksums and notices. It contains no recordings or training transcripts. Fine-tuned models may still reproduce details from training data.

## Licenses

- **qwen/** contains a modified, fine-tuned [Qwen3-ASR-1.7B](https://huggingface.co/Qwen/Qwen3-ASR-1.7B) converted to 8-bit MLX. The [Apache License 2.0](Apache-2.0.txt) applies to this model.
- **whisper/** contains a modified, fine-tuned [Whisper large-v3-turbo](https://huggingface.co/openai/whisper-large-v3-turbo) converted to 16-bit MLX. The [MIT license](Whisper-MIT.txt) applies to this model.
