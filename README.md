<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="docs/ceramic-dark.png">
    <img src="docs/ceramic-light.png" width="350" alt="Ceramic">
  </picture>
</p>

<p align="center"><strong>Dictate text and control your Mac by voice.</strong></p>
<p align="center">
  <a href="https://github.com/jdavies69/ceramic-releases/releases/latest">Download for Mac</a> ·
  <a href="Guide.md">User guide</a> ·
  <a href="#build-the-app">Build from source</a> ·
  <a href="LICENSE">MIT license</a>
</p>

Ceramic lives in the menu bar on Apple silicon Macs running macOS 14 or later. Click in a note, hold **Control + Option**, speak, then release to insert your text. Hold **Control + Option + C** to give a command such as “Open Safari in full screen.” Double-tap **Control + Option** to keep talking. Press **Escape** twice to stop.

The [installation guide](https://github.com/jdavies69/ceramic-releases#install-it-yourself) covers permissions and updates. The prebuilt app is locally signed and has not been notarized by Apple. Each release has a matching source tag here.

## What stays on your Mac

* **Dictation** runs locally with Parakeet Ultra and Silero VAD. The app ships with the speech models. Direct commands work without an AI account. [Speech recognition](Sources/VoiceApp/LocalSpeech.swift) · [Text insertion](Sources/VoiceApp/Focus.swift)
* **Mac control** uses Accessibility and local commands. Optional visual targeting uses Dexter-1 0.8B on macOS 27 or later. Screen assistance needs Screen Recording permission. Captions and review cards can appear in screen shares. [Desktop actions](Sources/VoiceApp/Desktop.swift) · [Review checks](Sources/VoiceApp/Approval.swift)
* **Connected features** can send data off your Mac. With a signed-in Codex installation, planning is enabled by default and may send a request and recent context to ChatGPT. Turn it off in **Settings → Connections**. Cloud vision is off by default and asks before sharing an image. Mail, coding and sports requests can contact their respective services. [Planner](Sources/VoiceApp/Planning.swift) · [Codex connection](Sources/VoiceApp/Codex.swift) · [User guide](Guide.md)
* **Updates** check GitHub daily by default. Optional model downloads come from Hugging Face. [Update helper](Updater/main.m) · [Model inventory](Resources/Models.json)

## Run the tests

Use an Apple silicon Mac with Swift 6.2 or later, the macOS SDK, Git and Python 3.9 or later. For a quick check without model weights, run the first block.

```sh
git clone https://github.com/jdavies69/ceramic.git
cd ceramic
swift package resolve
Tools/test --filter 'PlatformTests|MirroredLabelTests|MailboxTests|ConversationTests|UpdateTests/modelIntegrity'
```

For the default suite, download the pinned speech files into a local cache. Tests that need additional fixtures, desktop apps or connected services are conditional.

```sh
export VOICE_ASSETS="$PWD/.cache/voice-assets"
python3 Tools/setup-parakeet.py
Tools/test
```

## Measure visual targeting

Check whether a change or a new model helps Ceramic find named controls. This uses public screenshots, never your screen, and clicks nothing. The quick set downloads about 75 MB. It needs an installed Ceramic with Dexter downloaded.

```sh
python3 Tools/benchmark-pointing.py --save before
# Make a change, then:
python3 Tools/benchmark-pointing.py --compare before
```

Use `--no-model` to check label reading alone and `--full` for every case, which takes longer and downloads about 500 MB. Dexter rests between cases to limit GPU load. Change that with `--pause`.

To try another model, write the cases with `--export cases.jsonl`. Save its answers as one `{"id": "…", "x": 12, "y": 34}` or `{"id": "…", "none": true}` per line, then score them with `--points answers.jsonl`. Use the same `--full` setting for both. Results and images stay in `.cache`.

## Build the app

Start in the repository after running `swift package resolve`. Install [uv](https://docs.astral.sh/uv/) and allow several gigabytes of free space. The build tools fetch and check both speech and vision inputs, including the Dexter checkpoint. The app bundles speech and downloads the optional visual checkpoint separately when requested.

```sh
export VOICE_ASSETS="$PWD/.cache/voice-assets"
python3 Tools/prepare-assets.py --fetch
stage="$(mktemp -d)"
bundle="$stage/Ceramic.app"
python3 Tools/build-mac.py "$bundle"
python3 Tools/verify-mac-launch.py "$bundle" --inventory
```

The build signs the app ad hoc and leaves it in the temporary folder. The isolated launch check disables recording and desktop actions. Quit any other copy before opening your own build. A different signature may require fresh macOS permissions.

For the optional offline model check, first download Dexter in **Settings → Models** on macOS 27 or later. Run these commands in the same shell. They generate synthetic speech and use a test image.

```sh
python3 Tools/voice-fixtures-mac.py "$stage/speech"
python3 Tools/verify-mac-models.py "$bundle" "$stage/speech"
```

See [release instructions](RELEASING.md) for the signed distribution process. Please use synthetic examples in bug reports. Leave out recordings, screenshots of private windows, tokens and personal messages.

## License and credits

Ceramic’s source is available under the [MIT license](LICENSE). Early Mac development began in the [Freefall](https://github.com/walidboulanouar/freefall) project. Third-party models and libraries keep their own licenses. See [provenance](PROVENANCE.md), [model credits](Resources/Attribution.txt) and the [dependency inventory](Dependencies.tsv).
