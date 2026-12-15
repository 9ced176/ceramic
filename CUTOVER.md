# Ceramic 108 local trial

**Staged only.** The two installed applications, their settings, helpers and active sessions are separate from this candidate. This is a local trial build. It is not Developer ID signed or notarized.

## What changed since Ceramic 105

| Area | Expected behavior |
| --- | --- |
| Guide | Hold or lock dictation in the selected text field. Switching Guide during writing keeps the recording. Changing scope, disabling input or changing shortcuts still cancels it. Commands in Guide provide instructions. |
| Music | A complete playback request targets Apple Music in the allowed scope. The Controls menu determines whether the requested state already holds. A press is attempted at most once. An unreadable state is reported as unverified. |
| Unknown focus | A hold can launch an installed app or request playback only when the owner is stable and recognition confidence is at least 0.6. Other speech goes to the recovery card. No planner or outstanding approval receives it. Recognized text fields always take dictation. |
| Corrections | Automatic learning defaults on, can be disabled and applies only to dictation. Installed app names are hints. After verified insertion, the same editor must show a stable one-word spelling edit within 15 seconds. Manual entries win. Forget individual spellings or clear the list. |
| Editing | Native editors use the selected-text API. Recognized web editors use one targeted paste. Up to 1.2 seconds of readback tolerates temporary missing focus. A range-only editor needs matching text and caret. A newer clipboard copy wins. If verification fails after a local dictation attempt, check before pasting. Recovery offers Control + Shift + Command + C only when available. |
| Existing features | The Dia launch paths, typed commands, explicit spoken requests, double-tap conversation, double Escape, locked dictation and T3 and mail review flow remain in place. The standalone input, Accessibility and visual proposal implementations remain separate. |

## Identity and evidence

The main signature must satisfy identifier `local.desktop.voice` and certificate leaf SHA-1 `25D9965739F199DCCAF40EC432DEE159FE97C60D`. The certificate is the existing self-signed one used for 107. Its historical label remains in the signature. The helper and nested runtimes are signed ad hoc. Never distribute this local certificate or its private key. The standalone source uses no hard-coded keychain location. An explicit --identity with --main-keychain selects this main-app-only signing mode.

Build 105 used an ad hoc signature and 107 used another bundle identifier. Neither guarantees permission continuity. Preserve the old permission entries. Never reset the privacy database. The new optional preference keys are compatible with the 105 data structure. No preference domain, clipboard history, vocabulary or service registration is imported from 107. There is no automatic updater.

## Reversible cutover after approval

1. Agree on a trial window. Wait for dictation, app actions, pending reviews, T3 sessions and connected tools to finish. Check the current builds and identities again. Stop if anything has changed since verification.
2. Record login-item state, shortcut bindings, permissions and exact MCP command, arguments and environment in a private rollback record. With both apps quit normally, preserve the exact 105 bundle in a separate backup directory, export its preferences and back up its persistent support files. Do not copy a running socket. Keep 107 installed and preserve its settings. Keep each backup private.
3. Check the staged app signature and compare its executable digest to the verification report. Place 108 at /Applications/Ceramic.app only once the original bundle is safe. Verify it again at the new path. Start only Ceramic to prevent competing shortcuts. Leave existing login items and MCP configuration unchanged during the initial trial.
4. Check permissions under Ceramic and let the user approve any new macOS prompts. Try the practice field, Guide, held and locked dictation, stop, clipboard recovery, a disposable rich text field and a scoped app launch. Verify playback with the user present. Confirm no repeated paste or playback toggle. Check the settings for learned words, voice, scope and custom spellings. Do not run a live send or paid task as a test.
5. Only after acceptance and separate authorization, change login behavior and the MCP registration to /Applications/Ceramic.app/Contents/Helpers/desktop-mcp while clients are idle. Verify desktop_status and a declined synthetic request first. Keep the earlier helper available for rollback. Do not switch an active client in place.
6. To roll back, wait for idle, quit 108, preserve its bundle and any new settings separately, restore the exact 105 app and saved preferences and support files, then restore any changed login items and MCP entry. Start only the previously selected voice app. Check its shortcuts, permission state and helper status. Keep both sets of data until rollback is confirmed.

## Limits

The staging checks never require live input, foreground activation, real clipboard contents or service accounts. Physical hotkey conflicts, editor-specific AX behavior, actual playback, live approvals and privacy prompts require the supervised trial. Playback currently relies on English Music menu labels. Learning skips protected fields, known terminals, large documents and edits it cannot confidently localize.
