# Publishing Ceramic for macOS

Tag the reviewed source in this repository with the release version. The [MIT license](LICENSE) covers Ceramic’s code. The ZIP, optional delta, release notes and signed XML go to [Ceramic Releases](https://github.com/jdavies69/ceramic-releases). Use the existing signing identity and Sparkle Keychain account for official updates. Keep private keys and encrypted backups off GitHub. A fork must use its own identifiers, keys, feed and distribution repository before publishing updates.

1. Increment CFBundleVersion across both channels and choose a new three-part short version in Resources/Info.plist. Pass the existing signing identity and keychain to Tools/build-mac.py with `--identity` and `--main-keychain`. See [signing history](CUTOVER.md#identity-and-evidence). Put Ceramic.app under Builds.noindex/<build>/. Tools/sparkle.sh checks the pinned Sparkle download during packaging.
2. Run Tools/test and the package checks in [the build instructions](README.md#build-the-app), using an external copy of this exact app for isolation. Save successful outputs as tests.log, launch.log and models.log under that build’s Verification directory.
3. Write public plain-text release notes. Run the commands below from the project root with GitHub CLI authenticated. Add --beta to both commands for a preview. The first command only prepares and verifies local artifacts.

```sh
python3 Tools/release.py --notes notes.txt
python3 Tools/release.py --notes notes.txt --publish
```

The publisher checks the ZIP by extracting it, signs the archive and feed, compares uploaded digests, publishes the release and pushes the feed. Keep the prior published app on disk to generate a delta. If a push fails after publication, inspect .cache/public and retry its push before starting another release. GitHub can cache the previous feed for several minutes. Confirm that the source tag and release notes link to each other.

After publishing, run `python3 Tools/verify-release.py` to check the exact public URL used by Ceramic. It waits for GitHub caching, then verifies the signed feed, build number, public archive size and Sparkle signature without GitHub login.
