# What worked in training

[Run the Mac engine](../README.md#transcribe-a-wav) · [Download the weights](https://huggingface.co/alphaXiv/localflow) · [Repeat on your own recordings](README.md)

Qwen proposes up to four transcripts. Whisper scores them against the audio to help choose the final wording. We adapted both models to one speaker’s English dictation. The recordings and transcripts are private. You can repeat the procedure on your own voice or [evaluate the released models on public recordings](README.md#run-a-public-comparison).

**Measure your starting point.** Set aside complete recording sessions for the final evaluation. Include quiet speech, background noise and silence. Track how often silence produces text separately because those clips have no reference words.

## The released models

The original study used 2,786 training examples including synthetic silence, 142 validation examples and 204 evaluation clips. We reused the evaluation set during development, so the findings below cannot predict accuracy for a new speaker.

[Whisper Turbo](https://huggingface.co/openai/whisper-large-v3-turbo) and [Parakeet](https://huggingface.co/nvidia/parakeet-tdt-0.6b-v3) corrected draft transcripts only where both agreed on an edit. A separate step removed common fillers. If you have human-reviewed transcripts, use them directly.

Both models used rank-32 [low-rank adaptation (LoRA)](https://www.alphaxiv.org/pdf/2106.09685) on attention projections, batches of 16 after gradient accumulation and an exponential moving average of adapter weights with decay 0.985. Training oversampled clips containing words found in at most two examples. It mixed in background sound from recording pauses at a signal-to-noise ratio of 5–15 dB.

| Setting | [Qwen3-ASR-1.7B](https://huggingface.co/Qwen/Qwen3-ASR-1.7B-hf) | Whisper large-v3-turbo |
| --- | --- | --- |
| Peak learning rate | 0.0002 | 0.0003 |
| Training budget per run | 3 epochs of a 4-epoch cosine schedule | 2 epochs with linear decay |
| Chance of adding background sound | 50% | 30% |
| [Weight averaging](https://www.alphaxiv.org/pdf/2203.05482) | Of six runs, we kept four based on validation loss. We averaged runs with random seeds 3 and 4, then 6 and 7, then averaged the two checkpoints. | Seeds 0, 1 and 2 contributed equally. |

Whisper learned to score each clip with one second of trailing padding, capped at 30 seconds. LocalFlow uses this window when Qwen’s candidates differ in wording. It adds the two models’ mean log probabilities per token. A candidate replaces Qwen’s first choice only if its combined score is more than 0.05 log-probability units higher. The app uses 8-bit weights for Qwen’s language model and 16-bit floating point for Whisper.

The historical training jobs ran on an NVIDIA RTX PRO 6000 Blackwell Server Edition with 96 GB of device memory. Training and validation for three seeds took about 25 minutes per Qwen group and 26 minutes for Whisper. These times exclude downloads, label generation and final evaluation. They describe the original jobs. We haven’t measured minimum GPU memory or training time for this packaged recipe.

## Offline comparisons

We report only the direction of changes on private dictation. All error counts below come from public recordings.

### Private dictation from one speaker

**Background sound.** Qwen made fewer word errors when we mixed background sound into half the training examples than when we used no added noise or mixed it into 80%. We saw this on ordinary dictation and in a stress test that simulated whispers, fan noise or both. The stress test reused training noise, and the number of averaged runs varied between settings. Try unfamiliar sounds when checking whether the gain transfers.

**Label quality.** Qwen made fewer errors with edits that Whisper and Parakeet both proposed than with the original draft labels. Check [proposed edits](models/README.md#optional-correction-for-rough-dictation) by ear before using them. Both recognizers can make the same mistake.

**Choosing a transcript.** On our private development set, we compared three ways to choose from the same four Qwen candidates. Qwen with the adapted Whisper model made fewer errors than Qwen alone or Qwen with stock Whisper. A second model can only choose among the candidates it sees. If every candidate misses a name, rescoring cannot recover it.

### Public recordings

Whisper’s effect varied on other voices. We used saved Qwen candidates from [public dictation data](https://huggingface.co/datasets/hey-lemon/streaming-dictation-asr). Compared with Qwen alone, adding the Whisper model trained on private dictation resulted in two more word errors overall. It added two errors on 11 whispered clips and three on nine fan-noise clips, and removed three on 24 quiet clips. The difference is too small to establish an advantage for either method.

On ten public no-speech clips, we counted a failure whenever the selected text contained any normalized word. Stock Whisper failed on nine clips and the adapted scorer on none.

The [public comparison](README.md#run-a-public-comparison) generates fresh candidates for these recordings and reports word errors before and after Whisper checks the alternatives. Fresh candidates can change the outcome. The evaluator uses [Whisper English normalization](https://github.com/openai/whisper/blob/main/whisper/normalizers/english.py).

## Further reading

- [Qwen3-ASR technical report](https://www.alphaxiv.org/pdf/2601.21337) and [the original Whisper paper](https://www.alphaxiv.org/pdf/2212.04356)
- [Beyond Word Error Rate](https://www.alphaxiv.org/pdf/2611.16919), the study accompanying the public dictation data
- Training with [Transformers](https://github.com/huggingface/transformers) and [PEFT](https://github.com/huggingface/peft), inference with [MLX Audio](https://github.com/Neywa-Labs/mlx-audio) and [MLX Whisper](https://github.com/ml-explore/mlx-examples/tree/main/whisper)
