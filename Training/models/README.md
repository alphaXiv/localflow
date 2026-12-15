# Train the two English dictation models

Qwen proposes transcripts. Whisper scores those candidates against the audio.
You can export both stock models on an Apple silicon Mac before you spend time
training. Fine-tuning needs a Linux machine with one NVIDIA GPU that supports
BF16 (bfloat16). Run the commands from the repository root with
[uv](https://docs.astral.sh/uv/). Each script declares Python 3.12 and its
dependency versions.

## Export an untouched baseline on the Mac

```sh
uv run --no-project Training/models/export.py qwen --base --output base/qwen
uv run --no-project Training/models/export.py whisper --base --output base/whisper
```

Use `base` as the model root for a comparison on your own recordings.
These commands download public checkpoints. Keep each export in a fresh
directory. Custom weights have different checksums from the app's downloads.

## Train on your own examples

Pass a UTF-8 JSONL file with one object per line, for example
`{"audio":"clips/001.wav","text":"Send it tomorrow."}`. The WAV path is
relative to the **manifest's directory**. Use mono 16 kHz PCM16 audio, at most
30 seconds per clip. An empty string means verified silence. Use the words,
spelling and punctuation you want to see at dictation time. The trainer uses
your labels directly. Keep validation and test recordings out of this file.

### Optional correction for rough dictation

Skip this step for reviewed labels. If the training text comes from a rough
dictation system, run this **before training**.

```sh
uv run --no-project Training/models/labels.py --manifest "$HOME/LocalFlowData/train.jsonl"
```

The script downloads stock [Whisper](https://huggingface.co/openai/whisper-large-v3-turbo)
and [Parakeet](https://huggingface.co/nvidia/parakeet-tdt-0.6b-v3), then runs each
locally on the training split, using CUDA when available. It changes a span
only when both models agree on its boundaries and replacement words, ignoring
case and most punctuation. It uses Whisper’s spelling, strips “um” and “uh”,
and drops blank drafts unless both models also hear no words.

Review the new `train.agreed.jsonl` beside the original. Both models can make
the same mistake. To use the revision, substitute that filename in the training
commands below. The script accepts only `train.jsonl` and never replaces an
existing file. Do not use it to generate validation or test references.

### Train the adapters

```sh
uv run --no-project Training/models/train.py qwen --manifest "$HOME/LocalFlowData/train.jsonl" --check
uv run --no-project Training/models/train.py qwen --manifest "$HOME/LocalFlowData/train.jsonl" --output runs/qwen
uv run --no-project Training/models/train.py whisper --manifest "$HOME/LocalFlowData/train.jsonl" --output runs/whisper
```

The check reads the WAVs and counts usable pauses without loading model
weights. Training holds all clips in RAM as 32-bit floats, about 230 MB per
hour. For less GPU memory use `--micro-batch 1`. Gradient accumulation keeps
16 clips per optimizer step. Each seed trains a separate low-rank adapter
(LoRA). For a cheaper first pass, append `--seeds 0` to each training command,
then replace all adapter arguments below with `--adapters runs/qwen/seed-0`
for Qwen or `--adapters runs/whisper/seed-0` for Whisper. Training stops if a
requested seed directory already exists.

## Export the trained pair on the Mac

Copy the two adapter directories under `runs/` from the training machine to the
same relative location on the Mac. You can leave the recordings behind.
For the default seeds, run the following commands.

```sh
uv run --no-project Training/models/export.py qwen \
  --adapters runs/qwen/seed-3 runs/qwen/seed-4 \
  --adapters runs/qwen/seed-6 runs/qwen/seed-7 \
  --output models/qwen
uv run --no-project Training/models/export.py whisper \
  --adapters runs/whisper/seed-0 runs/whisper/seed-1 runs/whisper/seed-2 \
  --output models/whisper
```

The engine can now read `models` as a model root. Compare it with `base` on the
same validation clips. Check false transcriptions of silence as well as word
errors. Reserve the test set for your final choice. Keep adapters and exported
weights private unless you have reviewed them for memorized material.

## What the recipe preserves

| Setting | Qwen | Whisper |
| --- | --- | --- |
| Base | [Qwen3-ASR 1.7B](https://huggingface.co/Qwen/Qwen3-ASR-1.7B-hf) | [Whisper large-v3 turbo](https://huggingface.co/openai/whisper-large-v3-turbo) |
| Training budget | 3 epochs of a 4-epoch cosine schedule | 2 epochs, linear decay |
| Peak learning rate | 0.0002 | 0.0003 |
| Adapter dropout / weight decay | 0.10 / 0.05 | 0.05 / 0.01 |
| Probability of mixing room tone | 50% | 30% |
| Export | [8-bit MLX layout](https://huggingface.co/mlx-community/Qwen3-ASR-1.7B-8bit), audio encoder left in BF16 | [FP16 MLX base](https://huggingface.co/mlx-community/whisper-large-v3-turbo) |

Both models use rank 32, scale factor 2, AdamW, 10% warmup and an exponential
moving average of the trainable parameters starting after the first epoch
(decay 0.985). An epoch budgets one optimizer step per 16 examples, rounded
down with a minimum of one. The sampler adds another copy of half the clips
that contain a word present in at most two clips. This changes the mix within
the fixed step budget.

The trainer adds 12 synthetic silence clips with empty targets. On tiny
datasets these can dominate, so use a small fixture only to check the pipeline.
When available, quiet half-second pauses from training audio supply background
noise at a signal-to-noise ratio of 5–15 dB. The pause detector can miss faint
speech. If it finds no usable pauses, training continues without mixing.

Qwen learns only the transcript and its stop token. Whisper sees the clip
plus one second of padding, capped at 30 seconds, matching the scorer's
window. Longer transcripts contribute more tokens to the Whisper loss.

The default Qwen seeds were selected on an earlier validation set. This
recipe reuses them without repeating that search on your data. The default
training path uses your reviewed labels directly. Each `--adapters` group averages the adapters' weight changes
before adding them to the base. Qwen rounds the two resulting checkpoints
to BF16 before averaging and quantizing. Whisper averages all three changes
together before the FP16 export. These choices are starting points for your
data, with no guarantee that more seeds improve accuracy.

The source license covers the scripts. Check the linked model cards for
terms that apply to downloaded and adapted weights.
