# Privacy

## What leaves the device

When you choose **Check for Updates**, Linghan requests the latest public release metadata from GitHub. Choosing **Update and Restart** downloads the release archive. These requests do not include transcripts, vocabulary, API keys, or recordings.

Linghan sends audio and text only to the HTTP/WebSocket endpoints configured in Settings. The default endpoints are on `127.0.0.1`. If you point Settings at a remote service, that service receives the payloads you send (audio for ASR; text for translation / structure / prompt compile).

When Professional Roles are enabled, the configured LLM also receives the selected candidate role descriptions (professional background, terminology, and writing boundaries) together with the transcript. Role profiles themselves are stored locally in the app's SQLite database.

The app does not ship a mandatory cloud backend and does not upload recordings to a fixed third-party URL hard-coded in the source.

## What stays local

- Pinyin reads at most 2,048 UTF-16 units before and 512 after the current selection when supported. It compares local topic words with alternative spellings and cuts. Core ML uses up to 512 preceding characters. This document window is in memory only. Setting `LINGHAN_DEBUG_COMPOSITION=1` explicitly enables diagnostics that can include typed text in Console and the local `ime-reason.log`.
- Shared learning is on by default. Selected fragments and delivered speech contribute 2–6 character Chinese words and adjacent phrases to `~/Library/Application Support/VibeVoiceOSS/PersonalVocabulary/terms.v1.json` (owner only). This is readable text with spelling, counts and recency, capped at 768 entries; entries older than 90 days are ignored and pruned on update. Exact selection preferences use the shared defaults suite (Base64 keys, not encrypted). Rime has its own dictionary.
- Repeated terms can bias local Qwen and Whisper recognition. Automatically learned terms are never added to API prompts or the project correction list. If you use a remote formatter it will still receive the transcript you choose to process. Disable shared learning or clear its vocabulary and selection counts under Settings → General. This leaves Rime and manually maintained dictionaries intact.
- Input source dictation exchanges its state and result in `~/Library/Application Support/VibeVoiceOSS/InputMethod/voice-bridge.v1.json`. Only the initiating session can accept a ready result within five minutes. Consumption clears the text. Unconsumed text can remain on disk until replaced.

- Audio for the API and streaming paths stays in memory for the active session and is never written to disk.
- The on-device ASR path is the exception: it writes the recording to `~/Library/Application Support/VibeVoiceOSS/NativeASR/jobs/<uuid>/recording.wav` and deletes it once transcription finishes. A crash or force-quit mid-transcription leaves the file behind; the directory is swept on the next launch.
- API keys are stored in the macOS Keychain (service `app.vibevoice.oss.macos`) when the app carries a certificate-backed code signature — as in the 0.9.0 release and local builds signed with Apple Development.
- Ad-hoc-signed developer builds cannot use the Keychain, because an ad-hoc signature changes on every rebuild and would trigger a password prompt each launch. They store keys in clear text at `~/Library/Application Support/VibeVoiceOSS/credentials.json` (mode 0600, in a mode 0700 directory, excluded from backups), and Settings says so. Values migrate into the Keychain on the first launch of a signed build, and the clear-text copy is deleted.
- Non-secret preferences (endpoints, model names, hotkeys, feature toggles) use UserDefaults. Earlier versions also kept API keys there; those entries are removed on upgrade.

## What is refused

- Sending an API key to a remote `http://` or `ws://` endpoint. Loopback stays allowed so local model servers work over plain HTTP.
- Settings flags any endpoint that would carry audio or transcripts unencrypted, whether or not a key is set.
- HTTP error text shown in the UI has credentials masked and is truncated, so error toasts and bug reports cannot leak a key.

## Permissions

- Microphone: capture audio for transcription.
- Accessibility: insert text into the focused field (with clipboard paste as a fallback for some editors).

Review macOS System Settings if you rebuild with a different bundle identifier; permissions are tied to the app identity.
