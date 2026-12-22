# LocalFlow

<p>
<picture>
  <source media="(prefers-color-scheme: dark)" srcset="Docs/dictation-dark.webp">
  <img src="Docs/dictation.webp" width="830" alt="Someone holds Fn and talks. Their words appear in an email as they speak, followed by a red marker that turns into a green check mark.">
</picture>
</p>

Real-time English dictation for macOS, using a custom model that is tuned for whispered audio and a low word error rate.

<p align="center"><a href="https://github.com/alphaXiv/localflow/releases/latest/download/LocalFlow.dmg">Download</a></p>

Requires an Apple silicon Mac with macOS 15 or newer, and uses about 4–6 GB of RAM.

## Usage

Click into any text field and hold **Fn** while you talk. Let go when you’re done. For hands-free dictation, press the microphone button on the F5 key. In settings, you can add your common vocabulary so that terms like `OpenResearch` are capitalized the way they are meant to be.

## Distill your own voice

When you enable "Dataset building mode" in settings, the app no longer writes into fields immediately. Instead, it gives you a live editor so you can fix dictation mistakes before they are submitted. It uses this to build a private dataset in `~/LocalFlowData/dictations` with all your words. LocalFlow highlights autofixes when it is not confident between two readings, but the entire thing is editable in place.

<p>
<picture>
  <source media="(prefers-color-scheme: dark)" srcset="Docs/box-dark.png">
  <img src="Docs/box-light.png" width="830" alt="A box with a dictated sentence. One place shows two readings side by side to choose from. Below the text is a string of beads, one for each word, with amber beads where LocalFlow has doubts.">
</picture>
</p>

In this menu, **⌘R** plays the place you’re at, and **⌘D** adds a spelling you just corrected to your auto-correct dictionary. You can even dictate again while the box is open to add words at the cursor. Everything is logged nicely for training.

Once you have a dataset, have your agent check out the [training walkthrough](Training/README.md) and see if it can make new breakthroughs.

## Build

You’ll need Xcode with Swift 6 and [uv](https://docs.astral.sh/uv/getting-started/installation/).

```sh
Scripts/build.sh && open /Applications/LocalFlow.app
```

This puts LocalFlow into Applications, signed for your Mac only, and replaces the copy that was there. Run `Scripts/build.sh build/LocalFlow.app` to keep it out of Applications. macOS may ask for the permissions again after each build if you do not use a stable signing key.

All builds with the same models share one folder in `~/Library/Application Support/LocalFlow/Models`. If you already have the models, set `LOCALFLOW_MODELS=/path/to/models` and the script fills that folder from there.

## License

LocalFlow is [MIT licensed](LICENSE). The [model notices](Notices/Models.md) describe the licenses of Qwen and Whisper. [`Engine/spellings.json`](Engine/spellings.json) is Whisper’s list of British and American spellings, under the same [MIT license](Notices/Whisper-MIT.txt).
