# Ceramic

Ceramic is a menu bar app for dictation, hands-free conversation and desktop control on Apple silicon Macs running macOS 14 or later. Speech recognition runs locally. See [Guide.md](Guide.md) for shortcuts, permissions and connected services. Open Ceramic.app and select the celadon and white orb to get started.

## Build a local test copy

Use a Swift 6.2 toolchain, Python 3 and an existing asset directory matching [PROVENANCE.md](PROVENANCE.md). Set VOICE_ASSETS to its absolute path. Assets are external build inputs. The finished app contains the private interpreter, all pinned speech files and a pinned model inventory. Only the optional Dexter probe needs prior setup in Settings → Models on macOS 27 or later. The speech probes deny access to downloaded models. To seed from a pre-111 bundle, run `python3 Tools/model-store.py migrate /path/to/Ceramic.app/Contents/Resources/Assets` before replacing it.

```sh
swift package resolve
python3 Tools/prepare-assets.py
Tools/test
stage=$(mktemp -d)
name=$(plutil -extract CFBundleName raw Resources/Info.plist)
bundle="$stage/$name.app"
python3 Tools/build-mac.py "$bundle"
python3 Tools/verify-mac-launch.py "$bundle" --inventory
python3 Tools/voice-fixtures-mac.py "$stage/speech"
python3 Tools/verify-mac-models.py "$bundle" "$stage/speech"
```

On a new machine only, set VOICE_ASSETS to a fresh directory and run `python3 Tools/prepare-assets.py --fetch` with Git and uv installed to download the pinned inputs. The normal build checks the existing cache offline.

The launch probe disables recording and input. The model probe uses synthetic audio and an offscreen control panel. For longer tests set VOICE_TEST_SYNTHETIC_SPEECH to the generated speech directory, VOICE_TEST_LONG_SPEECH=1 and VOICE_TEST_REVIEW_SWEEP=1 before running Tools/test. The optional T3 fixture uses a disposable server and a deliberately unavailable provider. Run it with `python3 Tools/verify-t3-fixture.py --voice "$stage/speech"` when T3 is installed.

Tools/test-spoken-launch additionally checks synthetic browser requests with Dia installed and VOICE_ASSETS configured. It forces foreground activation off.

## Local builds and migration

The build uses CFBundleName in Resources/Info.plist for Ceramic.app, the main executable, display name and permission descriptions. Development builds default to ad hoc signing. The local 108 candidate uses the existing dedicated signing identity for the main app. It retains the Ceramic 105 preferences domain and private socket under Library/Application Support/DesktopVoice. There is no automatic registration or cross-product import. Build 111 adds Sparkle updates.

See [the build 108 trial plan](CUTOVER.md) for behavior changes, verification limits, installation prerequisites and rollback.

## Publish a release

Publish app source here under the [MIT license](LICENSE). The ZIP, optional delta, release notes and signed XML go to [Ceramic Releases](https://github.com/jdavies69/ceramic-releases). Keep the Sparkle private key in the local.desktop.voice Keychain account and maintain an encrypted offline backup. Never commit it or upload it to GitHub.

1. Increment CFBundleVersion across both channels and choose a new three-part short version in Resources/Info.plist. Build with the existing signing identity and main keychain as in CUTOVER.md. Put Ceramic.app under Builds.noindex/<build>/. Tools/sparkle.sh checks the pinned Sparkle download during packaging.
2. Run Tools/test and both package probes above, using an external copy of this exact app for isolation. Save successful outputs as tests.log, launch.log and models.log under that build’s Verification directory.
3. Write public plain-text release notes. Run the commands below from the project root with GitHub CLI authenticated. Add --beta to both commands for a preview. The first command only prepares and verifies local artifacts.

```sh
python3 Tools/release.py --notes notes.txt
python3 Tools/release.py --notes notes.txt --publish
```

The publisher checks the ZIP by extracting it, signs the archive and feed, compares uploaded digests, publishes the release and pushes the feed. Keep the prior published app on disk to generate a delta. If a push fails after publication, inspect .cache/public and retry its push before starting another release. GitHub can cache the previous feed for several minutes.

After publishing, run `python3 Tools/verify-release.py` to check the exact public URL used by Ceramic. It waits for GitHub caching, then verifies the signed feed, build number, public archive size and Sparkle signature without GitHub login.
