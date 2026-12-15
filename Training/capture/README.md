# LocalFlow Capture

This standalone version of the dictation overlay pairs your voice with text you type and review. It uses the default microphone only when you record. It needs no speech model, network connection or access to other apps.

On macOS 15 or later, install Xcode and check that `swift --version` reports Swift 6. Unzip the [LocalFlow source](https://github.com/alphaXiv/localflow/archive/refs/heads/main.zip) and run this in the folder containing `Package.swift`.

```sh
Training/capture/run.sh
```

1. Click **Record** (⌘R) and allow microphone access. Say something you might actually dictate, such as “Move tomorrow’s meeting to three.” Click **Stop** (⌘R) when you finish. The timer shows elapsed time. Recording stops at 30 seconds.
2. Click **Play** (⌘P). Type exactly what you hear, keeping repetitions and filler words. Discard clips with clipped words, private details or other speakers.
3. Choose **Save clip** (⌘S) to keep the pair or **Discard** to start over. Quitting drops any unsaved clip.
4. Collect at least **three separate sessions** for training, validation and testing. Quit (⌘Q) and run the command again to start each new session. A session can contain any number of clips. The [split tool](../README.md#2-freeze-the-split) keeps each session in one split so clips from a single sitting don’t appear on both sides of a comparison. Vary the phrasing and environment between sessions.

Keep `~/LocalFlowData/` private. Each line of `manifest.jsonl` contains a unique clip `id`, the recording `session`, your reviewed `text` and an `audio` path relative to the manifest. The files in `audio/` are 16 kHz mono WAVs with 16-bit PCM samples.
