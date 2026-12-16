# Ceramic source and binary inventory

Ceramic is a standalone macOS application. Early Mac development took place in a workspace based on [Freefall](https://github.com/walidboulanouar/freefall/tree/2f7aa07bdc65e59bf2c5cd8bcf36132e975fa900). The [MIT license](LICENSE) preserves the Freefall contributors’ notice. The network server, cross-platform clients, original updater, website and shared application control libraries are outside this package.

The MIT license applies to Ceramic’s own code. External software and model weights keep their own licenses. See [model credits](Resources/Attribution.txt), [runtime packages](Dependencies.tsv) and [supplemental notices](Resources/Notices). Sparkle 2.11.0 supplies the updater framework. [The packaging script](Tools/sparkle.sh) pins the archive by SHA-256, and the app includes its license in `Contents/Resources/Assets/Licenses/Sparkle.txt`.

## Origin of implementation

- New SwiftPM manifest, metadata, build test entry point, guide, platform code and regression tests. Accessibility.swift uses AXUIElement attributes and actions. Keyboard.swift registers Carbon hotkeys. LocalInput.swift constructs Core Graphics events and checks foreground ownership. Platform.swift uses AppKit, ServiceManagement and process metadata. MenuControls.swift and the application edit menu use AppKit. These replace the previous shared libraries.
- Tools/point.py is a new local proposal worker. It calls the public Dexter runner with a single image and instruction, projects the proposed point into the source frame, and returns coordinates or a refusal. It has no event posting API. The app separately checks target ownership and screen evidence.
- Project-specific Mac work retained from the local development workspace includes speech, conversation, approvals, settings, orb, practice, permission help, diagnostics, integration clients, private IPC, Mac-only tests, fixture generation and release tooling. These were identified from file history, creation records and review against the ancestor snapshot. Adaptations include the new platform interfaces, packaging layout, process isolation, launch routing, IPC identifiers and synthetic test inputs.
- Both teal icons are local renderer outputs. Controls.png is a project-created synthetic panel. No inherited audio fixtures ship. Test speech is generated with system voices.
- This is a provenance review by a developer with access to prior code. It does not establish clean-room development, ownership of every contribution or legal clearance. Review any disputed origin before distributing.

## Inputs for a separate build

SwiftPM resolves FluidAudio 0.18.7 from Package.resolved. The cache designated by VOICE_ASSETS has these inputs:

1. Speech files under the keys in Tools/speech-assets.json. Each entry records the model origin, revision, size and digest. Tools/setup-parakeet.py --offline validates the cache. Without --offline it fetches missing or invalid files.
2. A checkout of https://github.com/Steelman-Labs/dexter at 959f53a545d23359ad28ee374ba9b7fcd1718692 under dexter. Its server/.venv uses the server uv.lock and CPython 3.13.18 under python/cpython-3.13.18-macos-aarch64-none. For a new cache use uv with UV_PYTHON_INSTALL_DIR set to the absolute python directory and run uv sync --frozen --no-dev --python 3.13.18 from dexter/server. Compare the resulting runtime with Dependencies.tsv before packaging.
3. The unmodified SteelmanLabs/Dexter-1-0.8B checkpoint, card, processor and license from revision 145b45ae6225c1623f0da38c93705b7cb0a6a4c6 under dexter-model. Tools/visual-assets.json records SHA-256 digests of the 15 local snapshot files. Staging and the inventory probe both check them. These hashes detect changes to the reviewed cache and are not independently published signatures.

The build copies selected runtime modules, distribution metadata, Python license, model notices, FluidAudio license and third-party terms. It relocates interpreter configuration and removes build-machine search paths before signing. Dependencies.tsv inventories the Python distributions from the staged build. Its license fields reflect package declarations and may be incomplete. Supplemental notices come from pyserial/pyserial v3.5 LICENSE.txt and huggingface/tokenizers v0.22.2 LICENSE. See Resources/Attribution.txt and the staged Assets/Licenses directory. Keep third-party terms with distributions. Review nested binary dependencies and any future changes separately.

## Build 108

Ceramic 105 was the implementation base. Comparison with the local 107 Mac product was read-only. The new spelling detector checks a reconstructed document against a digest. The playback parser consumes complete word sequences and uses AppKit and Accessibility to observe the Music menu. Paste recovery uses Ceramic’s existing local event sender and pasteboard lease. Regression tests use synthetic audio, isolated pasteboards and simulated desktop services. No legacy shared control libraries, preference importer, test modules, keychain scripts or model copies were added to source. The local signing certificate predates this package and carries an older certificate name. See CUTOVER.md for the trial boundary.
