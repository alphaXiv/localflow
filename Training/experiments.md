# What worked in training

[Run the Mac engine](../README.md#transcribe-a-wav) · [Download the weights](https://huggingface.co/alphaXiv/localflow) · [Repeat on your own recordings](README.md)

**What helped.** Adding background sound during training improved Qwen on a simulated noise test for this speaker. A second model helped on the same speaker but sometimes hurt on public speech. These findings guided the LocalFlow Mac app. They don’t establish an accuracy gain for a new speaker. The private recordings and transcripts are excluded, so the exact historical scores cannot be rerun from this release.

**Measure your starting point.** Set aside complete recording sessions for the final evaluation. Include quiet speech, background noise and silence. Track how often silence produces text separately because those clips have no reference words.

## The released models

Qwen proposes up to four transcripts and Whisper scores them against the audio. Both learned from one speaker’s English dictation in clips up to 30 seconds long. Of 2,786 training examples, 87 had empty targets, including 12 generated clips of all-zero samples. Another 142 examples served as validation data.

[Whisper Turbo](https://huggingface.co/openai/whisper-large-v3-turbo) and [Parakeet](https://huggingface.co/nvidia/parakeet-tdt-0.6b-v3) corrected draft transcripts only where both agreed on an edit. A separate step removed common fillers. If you have human-reviewed transcripts, use them directly.

Both models used rank-32 [low-rank adaptation (LoRA)](https://www.alphaxiv.org/pdf/2106.09685) on attention projections, batches of 16 after gradient accumulation and an exponential moving average of adapter weights with decay 0.985. Training oversampled clips containing words found in at most two examples. It mixed in background sound from recording pauses at a signal-to-noise ratio of 5–15 dB.

| Setting | [Qwen3-ASR-1.7B](https://huggingface.co/Qwen/Qwen3-ASR-1.7B-hf) | Whisper large-v3-turbo |
| --- | --- | --- |
| Peak learning rate | 0.0002 | 0.0003 |
| Optimizer updates per independent training run | 522 of a 696-step cosine schedule | 348 with linear decay |
| Chance of adding background sound | 50% | 30% |
| [Weight averaging](https://www.alphaxiv.org/pdf/2203.05482) | We used validation loss to select four of six training runs. We averaged each pair (3, 4) and (6, 7), then averaged the two checkpoints. | Seeds 0, 1 and 2 contributed equally. |

Whisper learned to score each clip with one second of trailing padding, capped at 30 seconds. LocalFlow uses this window when Qwen’s candidates differ in wording. It adds the two models’ mean log probabilities per token. A candidate replaces Qwen’s first choice only if its combined score is more than 0.05 log-probability units higher. The app uses 8-bit weights for Qwen’s language model and 16-bit floating point for Whisper.

The historical training jobs ran on an NVIDIA RTX PRO 6000 Blackwell Server Edition with 96 GB of device memory. Training and validation for three seeds took about 25 minutes per Qwen group and 26 minutes for Whisper. These times exclude downloads, label generation and final evaluation. They describe the original jobs. We haven’t measured minimum GPU memory or training time for this packaged recipe.

## Offline comparisons

The evaluation set had 204 reviewed clips from the training speaker, with 5,545 reference words. We deliberately included 59 hard clips and 11 editing cases alongside 134 random clips. We reused it throughout tuning. Treat the numbers as development measurements. The streaming app uses different numerical precision and additional silence checks. These point estimates do not include uncertainty intervals. Small changes can be a few words.

Word error rate (WER) counts substitutions, deletions and insertions per 100 reference words after [Whisper English normalization](https://github.com/openai/whisper/blob/main/whisper/normalizers/english.py). Lower is better. Greedy decoding takes the highest-scoring token at each step. Beam search keeps several candidate sequences open.

| Qwen alone, greedy decoding | Dictation WER | Synthetic stress test WER |
| --- | ---: | ---: |
| Original model | 3.55% | 49.44% |
| Fine-tuned without added noise | 2.36% | 43.47% |
| Fine-tuned with noise 50% of the time | 2.20% | 30.56% |
| Fine-tuned with noise 80% of the time | 2.33% | 30.80% |

The fine-tuning trials used seeds 0–2. Validation loss selected two runs without noise and all three with noise for averaging, so this comparison also varies the number of runs. The stress test made three versions of each of 201 speech clips by simulating whispering, adding fan noise, or doing both. The test reused training noise samples, which may overstate the benefit on unfamiliar sounds. The 80% setting scored slightly worse than 50% on both tests.

**Label quality.** In a separate four-beam comparison with seeds 6–8, Qwen trained on draft labels scored 2.49% WER. Training with the agreed edits gave 2.29%.

**Rescoring.** We compared ways of choosing between the same four Qwen candidates on the 195 clips with saved candidate lists. This subset contains 4,662 reference words. Here Qwen’s first choice means the top result of four-beam search on the averaged checkpoint. This differs from greedy decoding above, and the two sets have different denominators.

| Choice on the same 195 clips | Word errors | WER |
| --- | ---: | ---: |
| First choice of the averaged Qwen model | 102 | 2.19% |
| With stock Whisper Turbo | 96 | 2.06% |
| With adapted Whisper Turbo | 85 | 1.82% |
| Two repeats with other Whisper seeds | 88 each | 1.89% each |

Results were mixed on [public dictation data](https://huggingface.co/datasets/hey-lemon/streaming-dictation-asr). Compared with Qwen alone, the adapted scorer added two errors on 11 whispered clips and three on nine fan-noise clips, and removed three on 24 quiet clips. On ten no-speech clips, we counted a failure whenever the selected text contained any normalized word. Stock Whisper failed on nine clips and the adapted scorer on none. The [public comparison](README.md#run-a-public-comparison) runs the Mac engine on these clips and reports Qwen and final results from the same candidate lists.

## Further reading

- [Qwen3-ASR technical report](https://www.alphaxiv.org/pdf/2601.21337) and [the original Whisper paper](https://www.alphaxiv.org/pdf/2212.04356)
- [Beyond Word Error Rate](https://www.alphaxiv.org/pdf/2611.16919), the study accompanying the public dictation data
- Training with [Transformers](https://github.com/huggingface/transformers) and [PEFT](https://github.com/huggingface/peft), inference with [MLX Audio](https://github.com/Neywa-Labs/mlx-audio) and [MLX Whisper](https://github.com/ml-explore/mlx-examples/tree/main/whisper)
