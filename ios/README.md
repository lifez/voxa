# Voxa for iPhone (experimental)

An app that holds the settings, and a custom keyboard that records and inserts the transcript. ElevenLabs streams during recording. Gemini Transcribe 1 receives one WAV upload when you confirm or reach the recording limit. Requires iOS 18, Xcode and XcodeGen (`brew install xcodegen`).

## Install on an iPhone

1. Sign in under Xcode → Settings → Accounts and note your Team ID.
2. Generate and open the project:

   ```sh
   cd ios
   VOXA_TEAM_ID=YOURTEAMID xcodegen generate
   open Voxa.xcodeproj
   ```

3. Select the iPhone and run the `Voxa` scheme.
4. In Voxa, allow the microphone and enter an API key.
5. In Settings → General → Keyboard → Keyboards, add **Voxa**, then open it and turn on **Allow Full Access**.
6. In any text field, hold the globe key and pick Voxa.

Typing works without Full Access; dictation does not. Recordings stop and transcribe automatically after nine and a half minutes. Hiding the keyboard cancels the recording.

## How recording works

iOS refuses `AVAudioEngine` in keyboard extensions. `Keyboard/WebAudioCapture.swift` records with `getUserMedia` in a hidden `WKWebView` instead, under the app's microphone permission. Apple does not document this for keyboards: an iOS update or App Review may stop it. It does not work in Lockdown Mode.

`Shared/TranscriptionSession.swift` speaks the same protocol as `native/session.c`, and `Shared/TranscriptCleanup.swift` follows the cleanup rules in `native/config.c`. Change them together. API keys are stored in the Keychain and shared with the keyboard through the app group.

## Test

```sh
VOXA_TEAM_ID= xcodegen generate
xcodebuild test -project Voxa.xcodeproj -scheme Voxa -destination 'platform=iOS Simulator,name=iPhone 17'
```

In Debug builds, a `testEndpoint` string in the app group's defaults (for example `ws://127.0.0.1:8765`) replaces the provider's host.
