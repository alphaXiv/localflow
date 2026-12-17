# LocalFlow for Mac

English dictation on Apple silicon. LocalFlow types a draft as you speak and corrects it when you stop. The same fine-tuned Qwen3-ASR model generates the draft and the final candidates. Whisper Turbo helps choose between different wordings. Recognition runs on your Mac. The fine-tunes used one speaker’s English dictation. Accuracy on other speakers is unknown.

[Try the models](https://huggingface.co/alphaXiv/localflow) · [Try public audio](Training/README.md#run-a-public-comparison) · [Train on your own voice](Training/README.md) · [What worked in training](Training/experiments.md)

## Transcribe a WAV

Use an Apple silicon Mac with macOS 15 or later and [uv](https://docs.astral.sh/uv/getting-started/installation/). [Download the source](https://github.com/alphaXiv/localflow/archive/refs/heads/main.zip), unzip it and open Terminal in the folder containing this README. Replace `sample.wav` with a path to an English speech recording. For a first check, use a short mono WAV with 16-bit PCM samples at 16 kHz.

```sh
uv run --locked Engine/recognize.py --file sample.wav
```

The first run installs dependencies, downloads **4.08 GB** of [model files](https://huggingface.co/alphaXiv/localflow/tree/main) and verifies their [checksums](Engine/models.sha256). When it finishes, the last line in Terminal should contain the words you spoke. Only the final transcript goes to standard output. The audio stays on your Mac. Set `HF_HUB_OFFLINE=1` on subsequent runs to use only the cached models.

To use a local pair instead, pass the folder containing `qwen/` and `whisper/` before `--file`.

```sh
uv run --locked Engine/recognize.py /path/to/models --file sample.wav
```

## Build the menu bar app

Use the same unzipped folder as above. Install Xcode with Swift 6, then check `xcodebuild -version` and `swift --version`. We tested Xcode 27.0 and Swift 6.4. The build script signs the app locally for your Mac. The app and its bundled MLX runtime require macOS 15 or newer. We haven’t tested older Xcode versions.

**If you already ran the WAV command**, you can reuse its verified cache. This makes a larger app and avoids another 4.08 GB download.

```sh
models="$(uv run --locked Engine/recognize.py --download-models)" && LOCALFLOW_MODELS="$models" Scripts/build.sh
open build/LocalFlow.app
```

**For a smaller app**, run the following instead. It will ask before downloading its own copy of the models.

```sh
Scripts/build.sh
open build/LocalFlow.app
```

1. Choose **Download Models** if prompted and allow **Microphone**. Once the models are installed you can dictate offline.
2. Click the waveform in the menu bar, choose **Start Dictation**, say a sentence and choose **Finish Dictation**. With only microphone access, the transcript appears on a card. Choose **Copy** and paste it into your document.
3. For automatic insertion, allow **Automatic paste** in LocalFlow settings. For keyboard or mouse shortcuts, allow **Input Monitoring**. Both are optional. Choose **Open Settings** beside a permission, drag LocalFlow into the macOS list if needed, and turn on its switch. Reopen the app if macOS asks. Rebuilding with a local signature can require granting access again.

To bundle models you already have, run `LOCALFLOW_MODELS=/path/to/models Scripts/build.sh`. This skips the app download. The script verifies the released pair against the source checksums. See [using your own weights](Training/README.md#use-your-models-in-the-app) for custom models.

## Dictate into a field

Click in an empty TextEdit document. Tap **F5 · Dictation**, the microphone key, to start and tap it again to finish, or hold **Fn** while speaking. Both keys need Input Monitoring, and you can change them in LocalFlow settings. While Fn is a LocalFlow key, LocalFlow pauses the Mac’s system-wide Fn action and restores it when you unassign Fn or quit normally. A quick tap of Fn still opens Emoji & Symbols if that was your Fn action. After a force quit, reopen LocalFlow and quit normally.

- **Words in the field** are real edits. The receiving app can save them or send them if you press Return. Wait until the red marker after your words turns into a green check mark, then check names, numbers and negations before sending. Leave the cursor in place so LocalFlow can correct the draft.
- **Words on a card** at the bottom of the screen are a read-only preview. This happens when no field is focused, text is selected or the editor can’t be updated safely. When you finish, LocalFlow checks the selection before pasting. If it can’t paste, the card stays so you can copy the transcript.
- **Moving the cursor, switching fields or editing a draft** can leave partial text in place. Check the original field before pasting. To replace the draft, copy the final transcript from the card, select the draft and paste over it.
- **Esc** cancels dictation. LocalFlow removes its draft only if it can still verify the field, cursor and draft.

The app keeps no recording or transcript history. A one-time paste can temporarily use the clipboard. LocalFlow restores the previous contents unless something else was copied. Clipboard managers may retain text.

## Adapt to your own voice

The [training walkthrough](Training/README.md) starts with a standalone Mac overlay for recording and reviewing phrases. It holds out whole sessions, trains on a Linux NVIDIA GPU and exports the models back to the Mac. Three sessions suffice for a smoke test. We haven’t established a minimum useful dataset size.

The [research notes](Training/experiments.md) explain why we added background sound during training, how we checked draft labels and when Whisper helped choose a transcript. They separate lessons from one speaker’s private dictation from results on public recordings.

## Test and license

Run `swift test` for the Mac tests and `python3 -m unittest discover -s Training` for data preparation. The packaged recognizer test needs `LOCALFLOW_TEST_APP` set to the absolute app path and `LOCALFLOW_TEST_AUDIO` set to a spoken clip in little-endian 16 kHz mono Float32 PCM. Set `LOCALFLOW_TEST_TEXT` to check the exact final transcript.

The [source is MIT licensed](LICENSE). The [model notices](Notices/Models.md) describe the separate Qwen and Whisper licenses.
