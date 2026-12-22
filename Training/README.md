# Reproduce the experiment with your own dictation

LocalFlow transcribes English speech on a Mac. Qwen proposes up to four transcripts. Whisper listens to the same audio and helps choose between them. Compare the unmodified pair with a pair adapted to your voice, or [try the released pair on public recordings](#run-a-public-comparison).

The [experiment notes](experiments.md) explain which changes helped in the original runs and where they failed. This recipe uses your recordings and your labels. It can reproduce the procedure on a new dataset. The original recordings are private, so your weights and scores will differ.

You need an Apple silicon Mac for export and evaluation, a Linux machine with a BF16-capable NVIDIA GPU for training, and [uv](https://docs.astral.sh/uv/getting-started/installation/) on both. Unzip the same [source archive](https://github.com/alphaXiv/localflow/archive/refs/heads/main.zip) on both machines. Start each command in the repository root. With only a Mac, you can still collect data and compare the two untouched models with the released pair. See the [original hardware and training times](experiments.md#the-released-models) for context.

## 1. Record and review

Run the [capture overlay](capture/README.md) on the Mac with Swift 6 installed.

```sh
Training/capture/run.sh
```

Record one phrase, play it back and type a verbatim transcript. Only **Save clip** keeps a pair. Quit and reopen the overlay between sessions. Record at least three sessions with different phrases. Three short sessions can check the file formats and commands. A few clips cannot establish an accuracy gain, and the 12 silence examples added during training can dominate a tiny dataset. We don’t know the smallest dataset that will improve your own results.

The overlay keeps `~/LocalFlowData/manifest.jsonl` and `audio/` outside the repository. Keep that folder private. To import your own recordings, use one JSON object per line with a unique clip ID and a shared session ID for clips recorded together.

```json
{"id":"clip-01","session":"morning","audio":"audio/clip-01.wav","text":"Is the window open?"}
```

Use mono 16 kHz PCM16 WAV files of up to 30 seconds. Paths are relative to the manifest. For a no-speech control, import a recording of background sound with `"text":""` after verifying that nobody spoke. The overlay requires text. Include controls in the held-out sessions if you want to measure false transcriptions.

### Use dictations you checked

With [**Dataset building mode**](../README.md#distill-your-own-voice) on, the app keeps what you paste in `~/LocalFlowData/dictations`. When you have at least three days of it, list the clips worth training on.

```sh
python3 Training/collect.py
```

This writes `manifest.jsonl` in that folder, with one session per day. Use the folder in place of `~/LocalFlowData` below. The command leaves the capture overlay’s recordings alone.

Each line of `dictations.jsonl` is one recording. If an `id` appears again, the later line replaces the earlier one. `wrote` is LocalFlow’s text, `after` is yours, and `phrases` holds the candidates with their scores. `at` is when the recording started, in your local time, and `build` is the LocalFlow build that wrote the row. `soundAfter` is how many seconds after the key went down the microphone first heard anything, and `textAfter` how many seconds after you stopped the final text was there. A second microphone adds its own entry to `recordings`. Its `startOffsetSeconds` is how long after the first one it came on, and is negative if it was earlier. If it was on but gave nothing to keep, `missingRecording` has its `microphone` and `why`: `silent`, `nothing arrived` or `no shared clock`. `microphone` can be empty if it wasn’t found or couldn’t start. A row with neither had no second microphone of its own, or that one was still finishing, or LocalFlow quit before it was done. LocalFlow scores both versions of each edit against the recording and gives it a `kind`:

- `spelling` changes only capitals, punctuation or spacing.
- `fix` fits the recording better than the old words.
- `reworded` looks like a change of mind.
- `unsure` is spelled like the old words but doesn’t fit the recording better, or wasn’t scored.

After each dictation the listening models also write every phrase by themselves, kept under `heard`. `doubts` holds the places where that or a close candidate differs. `shown` is what LocalFlow wrote there, `readings` lists the other wordings with `who` heard each and the score `gap`, `asked` is the two choices in the order you saw them, and `pasted` is what you sent. `pastedAt` is where that starts in `after`, counted in Unicode code points, and is absent if nothing was pasted there or its words were changed in the middle. The `outcome` says how it got there:

- `arrow` or `click` means you chose it.
- `typed` means you wrote over it.
- `not checked` means you pasted without an answer, so it says nothing about the words.

A row without `doubts` was pasted before any could be shown. `later` marks a row that you pasted with Option-Return. `said` is empty for now. It is meant for every word as spoken, with repeats and “um”s.

Words you left alone may still be wrong, so every row starts as `"review":"unchecked"`. The command takes a row if it has a `fix` and no `reworded` or `unsure` edits, unless you marked it `later` or left a doubt `not checked`. To add another row, listen to it, set `after` to exactly what was said and `review` to `checked`. Rows with only a `fix` can still hold mistakes you missed. The [optional label review](models/README.md#optional-correction-for-rough-dictation) can find some of them.

## 2. Freeze the split

```sh
python3 Training/prepare.py "$HOME/LocalFlowData" --archive
```

Sessions follow their first appearance in the manifest. The last 10% of sessions go to testing, the preceding 10% to validation, with at least one session each. The rest go to training. Identical audio is rejected. A phrase seen in an earlier split is skipped in later ones, ignoring case and punctuation. The command refuses to overwrite an existing split. Use a fresh folder for a new study.

The `--archive` option packs only `train.jsonl` and the WAVs it references. Keep validation and test data on the Mac. Copy `~/LocalFlowData/train.tar` privately to the home folder of your Linux account, then unpack it into a new directory on that machine.

```sh
mkdir "$HOME/LocalFlowData" && tar -xf "$HOME/train.tar" -C "$HOME/LocalFlowData"
```

The Linux training commands now read `$HOME/LocalFlowData/train.jsonl`. Keep the archive, adapters and exported weights private.

## 3. Train and export

Follow the [model commands](models/README.md) in order. On the Mac, export both untouched models into `base/`. On Linux, check the training files, then train Qwen and Whisper separately. Return the seed folders to the Mac and export the adapted pair into `models/`.

Use reviewed labels directly. If you start from rough dictation, the [optional label review](models/README.md#optional-correction-for-rough-dictation) can suggest corrections before training. The original study used two speech recognizers to clean draft labels. This recipe uses the four Qwen and three Whisper seeds that contributed to the release, without repeating the historical search over seed combinations.

## 4. Compare on the Mac

Run the [two evaluator setup commands](#set-up-the-evaluator), then check the released pair on your validation split in the same Terminal session.

```sh
"$python" Training/evaluate.py --manifest "$HOME/LocalFlowData/validation.jsonl"
```

For your own comparison, use the same Terminal session. The `base/` and `models/` folders at the repository root should each contain a `qwen/` and a `whisper/` directory from export.

```sh
"$python" Training/evaluate.py --manifest "$HOME/LocalFlowData/validation.jsonl" --models base
"$python" Training/evaluate.py --manifest "$HOME/LocalFlowData/validation.jsonl" --models models
```

The evaluator decodes each complete clip once. It prints aggregate counts for Qwen’s top candidate (`qwen`) and LocalFlow’s choice after Whisper rescoring (`final`). These use the same candidates, so a difference shows the effect of rescoring. **Word error percent** is the total word substitutions, deletions and insertions divided by reference words, multiplied by 100, after Whisper English normalization. Lower is better. **Silence with text** counts empty-label clips that produced any text, separately from word errors. This evaluates final transcripts. It does not measure live edits or time to first word.

Use validation to choose settings. Once you have chosen, repeat both commands with `test.jsonl` in place of `validation.jsonl`. Keep the test set out of tuning. Report clip and reference word counts with both scores.

## Run a public comparison

Does Whisper’s second opinion help on other voices? Use an Apple silicon Mac with macOS 26.2 or later and [uv](https://docs.astral.sh/uv/getting-started/installation/). You can skip recording and training.

### Set up the evaluator

From the repository root, run these two commands once per Terminal session. They select the same locked Python environment as the [command-line engine](../Engine/recognize.py), which transcribes a file with `uv run --locked Engine/recognize.py --file sample.wav`. The first evaluation downloads Whisper’s English spelling map. Omitting `--models` downloads and checks the [released pair](https://huggingface.co/alphaXiv/localflow) (4.08 GB) if needed.

```sh
uv sync --locked --script Engine/recognize.py
python="$(uv python find --script Engine/recognize.py)"
```

### Evaluate the public clips

Stay in the repository root in the same Terminal session. The commands below use a new folder outside the repository for 54 [Streaming Dictation ASR](https://huggingface.co/datasets/hey-lemon/streaming-dictation-asr) clips of up to 30 seconds each (31 MB).

```sh
python3 Training/public.py "$HOME/LocalFlowPublic"
for group in quiet whisper fan silence; do
  echo "$group"
  "$python" Training/evaluate.py --manifest "$HOME/LocalFlowPublic/$group.jsonl"
done
```

Expect four JSON results in order, with `clips` equal to 24 for quiet speech, 11 for whispered speech, 9 for fan noise and 10 for silence. Each compares Qwen’s first choice (`qwen`) with the result after Whisper checks the alternatives (`final`). A lower `word_error_percent` means fewer errors per 100 reference words. The last result has `"reference_words": 0` and `"word_error_percent": null`. For silence, fewer clips with any transcript (`silence_with_text`) is better. Pass `--models base` or `--models models` to evaluate your exports.

Compare the scores within each group. The [earlier public comparison](experiments.md#public-recordings) used saved candidates. The Mac engine generates fresh candidates, so the counts can differ. Keep the included attribution with any copies of the data. The authors released it under [CC BY 4.0](https://creativecommons.org/licenses/by/4.0/).

## Use your models in the app

Try the exported pair on one WAV before you build. Generate a checksum manifest only for files you trust. The build copies `qwen/` and `whisper/` to a folder of their own in `~/Library/Application Support/LocalFlow/Models` and compares the files with your manifest. The [engine layout](../Engine/models.sha256) lists the ten files the app needs.

```sh
uv run --locked Engine/recognize.py models --file sample.wav
(cd models && export LC_ALL=C && shasum -a 256 qwen/* whisper/* > models.sha256)
LOCALFLOW_MODELS="$PWD/models" Scripts/build.sh
open build/LocalFlow.app
```

Keep that folder private. It contains your adapted weights. The app itself doesn’t, so it works only on a Mac that has the folder.
