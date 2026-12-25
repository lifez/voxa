# Voxa

Voice dictation for **Omarchy and macOS**, powered by a native **C daemon and CLI**. Start recording with a shortcut, speak, then stop to insert text into the focused app.

Requires an internet connection and an API key for one of two speech providers: **ElevenLabs** (Scribe v2 Realtime, needs Speech to Text access) or **Google Gemini** (Gemini Transcribe 1). ElevenLabs receives audio as you speak. With Gemini, Voxa holds audio in memory and uploads it once when recording stops. Cancelling before that discards the audio without uploading it. No Node.js or npm is required.

| Platform | Hold to record | Toggle recording | Cancel recording | Text insertion |
|---|---|---|---|---|
| Omarchy | F10 | F11 | Esc | Direct typing; clipboard untouched |
| macOS (experimental) | Command+Shift+R | Command+Shift+U | Esc | Paste, then best-effort clipboard restoration |

## Quick start: Omarchy

Requires Hyprland, PipeWire, Wayland, libxkbcommon, a C11 compiler, make, pkg-config, json-c and **libcurl with WebSocket (`wss`) support**.

```sh
# Arch: install missing packages
sudo pacman -S base-devel curl json-c pipewire wayland libxkbcommon

# Run from this repository
bash scripts/install.sh
voxa setup
voxa doctor
```

`voxa setup` runs in a terminal: choose a provider and enter its API key, choose language/microphone/punctuation and shortcuts, then enable the user service. Keys are hidden during input and saved with mode `600`. Existing config and keys are preserved. Shortcut changes back up `bindings.lua` and reject conflicting custom bindings.

To try it, focus a **disposable text editor**, hold F10, speak, then release. Keep the editor focused until text appears. F11 starts/stops the same recording; Esc cancels it without committing or inserting text. On Linux, Escape is also forwarded to the focused app (even while recording), so normal Escape actions still work when idle. Use one mode at a time. For existing installations, reinstall with `bash scripts/install.sh`, then choose **5) Shortcuts** in `voxa settings` to add the cancel binding (default Escape, customizable). **Newlines may act as Enter**, including submitting a chat or terminal command.

The installer installs C directly, optionally enables the Omarchy OSD plugin, and upgrades an existing installation only while idle. [Migration and backups](docs/migration.md).

## Quick start: macOS (experimental)

Requires macOS 13+, Xcode Command Line Tools, json-c and a WebSocket-enabled libcurl. With Homebrew:

```sh
brew install curl json-c pkg-config
bash scripts/install-macos.sh
```

The installer builds `~/Applications/Voxa.app`. Its Swift shell captures audio in the app process, owns shortcuts and displays the OSD; the C daemon handles transcription and the CLI. No JavaScript runtime is bundled or launched.

1. In the Voxa menu bar, pick ElevenLabs or Gemini under **Speech Provider**, then choose **Set API Key…**.
2. Grant **Microphone** and **Accessibility** to Voxa.app in System Settings → Privacy & Security. Allow Automation for System Events when prompted for paste.
3. Choose **Enable / Retry Shortcuts**, then **Test microphone (speak for 2 seconds)**. Expect `mic OK (peak N)` with `N > 0`.
4. Focus a disposable editor and try Command+Shift+R.

Only the system default microphone is supported. Use **Record Hold Shortcut…** or **Record Toggle Shortcut…** in the Voxa menu bar to press and save a shortcut (F-key or a key with modifiers). Changes apply immediately and persist across restarts; `voxa settings` provides other terminal settings. The app registers itself as a login item. Logs: `~/Library/Logs/voxa.log`.

**The C/macOS path compiles on Apple silicon, but its system integrations have not been validated end to end.** See [macOS notes](docs/macos.md) before relying on it.

## iPhone keyboard (experimental)

A custom keyboard with a microphone button: tap it, speak, tap ✓, and the text is inserted into the current field without leaving the app. Build and setup: [iOS notes](ios/README.md).

## Commands

```sh
voxa settings                    # terminal settings menu
voxa status                      # idle / recording / committing
voxa start                       # opens mic and connects to the speech provider
voxa stop                        # finishes transcription and inserts text
voxa toggle                      # start or stop
voxa cancel                      # discard the current recording; no commit/insertion
voxa doctor                      # local dependency/config/service checks
voxa test-mic                    # records 2 seconds; prints byte count and peak
voxa test-scribe                 # records 3 seconds; prints transcript, no insertion
voxa test-paste 'hello สวัสดี'     # inserts into focused app — use a disposable field
voxa test-osd                    # display-only preview; no mic/API/insertion
```

`test-scribe` sends audio to the selected provider and uses quota. `test-paste` does not wait for you to focus another app. `test-osd` shares the real overlay; do not run during dictation. Empty transcripts are not inserted. Toggles and cancellation during transcription are ignored. On macOS, press **Esc while recording** to cancel (hold or toggle); Escape is unchanged when idle. Audio already streamed to the provider cannot be recalled; cancellation stops the session without committing a transcript or inserting text.

## Configuration

Use `voxa settings` or edit `${XDG_CONFIG_HOME:-~/.config}/voxa/config.json` ([example](config.example.json)). Changes apply on the next recording.

| Setting | Default | Meaning |
|---|---|---|
| `provider` | `"elevenlabs"` | Speech provider: `"elevenlabs"` (Scribe v2 Realtime) or `"gemini"` (`gemini-transcribe-1`). Switch with **1) Provider and API key** in `voxa settings` or **Speech Provider** in the macOS menu |
| `language` | `"th"` | Primary language; `null` for automatic detection |
| `secondaryLanguages` | `["en"]` | Additional languages; use `[]` with auto detection |
| `audioDevice` | `"default"` | PipeWire source name/ID from `wpctl status`; macOS supports only `default` |
| `keyterms` | `[]` | Custom vocabulary hints for the selected provider: up to 50 words/phrases, at most 20 Unicode characters each |
| `stopPunctuation` | `false` | Remove a final `.` or `。`; `true` keeps it |
| `removeFillers` | `true` | Remove filler words: sends `no_verbatim=true` to Scribe, or uses Gemini's `SMART` mode (which also drops self-corrections and applies spoken edits like "scratch that"), then drops standalone hesitations Voxa recognizes (`อ่า`, `อ้า`, `เอ่อ`, `อืม`, `อื้ม`, `อึม`, `อึ้ม`, `เอิ่ม`, `um`, `uh`, `uhm`, `erm`, `hm`, including stretched forms like `อ่าาา`, `ummm`). It only matches whole space-separated words, so `อ่าน` and `เอ่อล้น` stay. Words that carry meaning (`เออ`, `อ๋อ`, `อ่ะ`, `ah`) are kept. Toggle with **7) Filler words** in `voxa settings` |
| `debug` | `false` | Accepted for compatibility; C never logs transcript text |
| `pasteCommand` | `"wtype"` | Legacy compatibility field; must remain `wtype`. Linux now uses native virtual-keyboard typing; macOS uses its paste helper |

### Custom vocabulary

**macOS:** choose **Custom Vocabulary…** in the Voxa menu bar. Enter one word or phrase per line, then click **Save**. Delete a line to remove a term; clear all lines to remove all terms. Blank lines are ignored, and **Cancel** discards edits. Invalid entries show an error without losing your edits. If another tool changes the config while the dialog is open, cancel and reopen it before saving.

**Terminal, either platform:** choose **6) Custom vocabulary** in `voxa settings`. Use **a** to add a word or phrase, **r** then its list number to remove it, and **b** to return. Entries are saved immediately and persist across restarts; changes apply to the next recording, not one already in flight. Remove and re-add an entry to correct it.

Leading/trailing whitespace is trimmed when adding. Empty/whitespace-only entries, exact duplicates, control characters, more than 50 entries, and entries longer than 20 Unicode code points are rejected. Unicode terms (including Thai) and phrases are supported; combining marks count separately. Manually edited invalid vocabulary causes config loading to fail rather than silently dropping hints. An absent or empty `keyterms` list sends no vocabulary parameter.

These are **vocabulary hints, not guaranteed replacements**. Saved terms are sent to **the selected provider with transcription**; on ElevenLabs, keyterm prompting has an **additional provider cost**. Gemini receives them as `customVocabulary`; the 50-term limit is ElevenLabs' and applies to both. Avoid sensitive terms you do not want to share. See the official [keyterm prompting guide](https://elevenlabs.io/docs/eleven-api/guides/how-to/speech-to-text/batch/keyterm-prompting) and [realtime API reference](https://elevenlabs.io/docs/api-reference/speech-to-text/v-1-speech-to-text-realtime). Voxa uses `scribe_v2_realtime`, not batch Scribe v2: the larger batch vocabulary limits do not apply.

**API keys:** enter 1–5 comma-separated keys in settings. Voxa rotates sequentially, one key per recording. This does not increase quota for keys sharing an account. Keys are read from `voxa/env` each recording, which keeps one line per provider (`ELEVENLABS_API_KEY=`, `GEMINI_API_KEY=`), so switching providers keeps the other provider's keys. A nonempty `ELEVENLABS_API_KEY` or `GEMINI_API_KEY` environment variable overrides that file. Gemini keys come from Google AI Studio and are sent in the `x-goog-api-key` header, never in the URL. Never put credentials in `config.json`, shell history or the repository.

## Compare providers (macOS and iPhone)

Turn on **Compare Providers** in the Mac menu bar, or **เปรียบเทียบสองเจ้า** in the iPhone app. Recordings then alternate between ElevenLabs and Gemini; both need an API key. The results screen shows the median connection time, the median wait from the end of the recording to the transcript, and accuracy. Accuracy needs a review: mark a transcript correct or fix it, and Voxa counts the characters that changed. The provider stays hidden until then. Unreviewed transcripts count toward the times only; failed recordings are not counted.

Transcripts and corrections stay on the device: `comparisons.jsonl` and `comparison-reviews.json` in `~/.config/voxa` on the Mac, the app group container on the iPhone. The two devices do not sync. Clear them from the results screen.

## Privacy and limits

- Microphone capture only while recording; no saved audio. Transcripts are saved only while comparing providers.
- Logs contain state/errors/timings, not keys or transcript text. `test-scribe` explicitly prints its transcript.
- Data retention depends on your ElevenLabs account policy or Gemini API terms (on Gemini's free tier, Google may use inputs to improve its products).
- Omarchy uses a native Wayland virtual keyboard without reading/writing the clipboard. Each transcript gets one keymap using only physical writing-key codes, avoiding modifier/function-key collisions. Up to 384 distinct characters per transcript; larger alphabets are rejected before typing.
- macOS snapshots readable clipboard types, pastes, then restores after 250 ms unless another copy changed it. Restoration is best-effort; slow apps may miss the paste. The temporary transcript carries the nspasteboard.org transient and concealed markers; clipboard history tools that ignore them may still retain it.
- Recordings are limited to **nine and a half minutes**. At the limit, recording stops and is transcribed. Only ElevenLabs can return partial text if the connection fails. Linux insertion allows two seconds plus 6 ms per character, capped at 122 seconds; macOS allows five seconds. Focus is not restored automatically.
- Offline integration tests use mocks. They do not prove real ElevenLabs or Gemini transcription quality or compatibility with every target app.

## Troubleshooting

**Omarchy:**

- Service/logs: `systemctl --user status voxa`, `journalctl --user -u voxa -f`.
- Microphone: `voxa test-mic`, `wpctl status`, `systemctl --user status pipewire wireplumber`.
- Insertion: check `WAYLAND_DISPLAY`. The compositor must support `zwp_virtual_keyboard_manager_v1` (Hyprland does). The service needs the graphical session environment; inspect `systemctl --user show-environment`.
- Shortcuts: `hyprctl binds -j`; change them with `voxa settings`. Standalone modifier keys are not supported as hold shortcuts.
- OSD: check `omarchy-shell shell listPlugins` for `voxa.osd`. Display failure does not stop dictation.
- `libcurl requires WSS support`: install a libcurl build with WebSocket support and rebuild.

**macOS:** use the app's microphone test, not a permission previously granted to Terminal. See [macOS diagnostics](docs/macos.md).

## Uninstall

Omarchy (adjust `~/.config` if you use `XDG_CONFIG_HOME`):

```sh
systemctl --user disable --now voxa
rm -f ~/.config/systemd/user/voxa.service
rm -f ~/.config/systemd/user/voxa.service.d/{80-config,90-native}.conf
rm -f ~/.local/bin/voxa
rm -rf ~/.local/share/voxa
systemctl --user daemon-reload
# Remove the managed Voxa block from ~/.config/hypr/bindings.lua; hyprctl reload
# Optional: omarchy plugin disable voxa.osd
# Optional: remove ~/.config/omarchy/plugins/voxa.osd, then rescan plugins
# Optional: remove ~/.config/voxa (includes API keys) and ~/.local/share/voxa-backups
```

macOS: quit Voxa, disable its login item, remove `~/Applications/Voxa.app` and `~/.local/bin/voxa`. Optionally remove `~/.config/voxa` (includes keys).

## Development

```sh
make                             # C daemon + CLI → native/voxa
make test                        # offline tests; Python 3 standard library; Linux integration mocks skip on macOS
python3 native/test_keyboard_desktop.py  # opt-in Ghostty/Hyprland real-key test; briefly changes focus
make sanitize                    # AddressSanitizer + UndefinedBehaviorSanitizer tests
make clean all                   # restore release build
python3 native/bench-daemon.py    # isolated status-only benchmark; no mic/API
```

[C architecture and standalone usage](native/README.md). Python is only needed for tests/benchmarks, not installation or normal use. macOS UI and paste helper remain Swift; all former Node responsibilities are in C. Terminal settings replace the old GUI settings/shortcut recorder.
