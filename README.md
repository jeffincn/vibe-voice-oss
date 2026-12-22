# Vibe Voice OSS

Local-first macOS menu-bar voice input. Press a hotkey to record, stop to transcribe through an OpenAI-compatible ASR server (for example [oMLX](https://github.com/ml-explore/mlx) / compatible gateways), optionally run local chat completions for translation or cleanup, then insert text at the caret.

Licensed under the [MIT License](LICENSE).

## Requirements

- macOS 15+
- Apple Silicon
- Swift 6.2 or later and the Xcode Metal toolchain
- Optional: a local (or otherwise trusted) OpenAI-compatible ASR / LLM endpoint

## Install

### Option A: Homebrew (recommended)

```bash
brew tap jeffincn/vibe-voice-oss https://github.com/jeffincn/vibe-voice-oss
brew install --cask vibe-voice-oss
```

The app is not notarized by Apple yet. If macOS reports the app is damaged or can't be opened, install with:

```bash
brew install --cask --no-quarantine vibe-voice-oss
```

If an old copy already exists at `/Applications/Vibe Voice OSS.app`, remove it first or force-overwrite:

```bash
rm -rf "/Applications/Vibe Voice OSS.app"
brew install --cask vibe-voice-oss
# or
brew install --cask --force vibe-voice-oss
```

### Option B: Build from source

1. Build and run:

```bash
zsh scripts/build-app.sh
open "/Applications/Vibe Voice OSS.app"
```

By default the app uses **Integrated ASR** with WhisperKit. Use **Prepare Model** in Settings to download or repair the selected local ASR model. Qwen3-ASR is available through `mlx-swift-asr` and defaults to the Hugging Face repo `mlx-community/Qwen3-ASR-0.6B-6bit`; you can also point it at an existing local MLX model directory. You can switch the ASR mode to an OpenAI-compatible API endpoint in Settings.

The build installs **Vibe Voice OSS** (bundle id `app.vibevoice.oss.macos`, version **0.8.0**) into both `dist/` and `/Applications`.
Allow Microphone for recording. For automatic insertion, enable **Vibe Voice OSS** in System Settings → Privacy & Security → Accessibility. If an older entry no longer works, remove it and add `/Applications/Vibe Voice OSS.app`. The separate **Vibe Type** input method does not need this permission.

See the [Changelog](CHANGELOG.md) for upgrade guidance and a complete summary of changes since 0.4.

The build script prefers an Apple Development identity from your keychain so Accessibility grants survive rebuilds; without one it falls back to ad-hoc signing.

## Settings

Open Settings from the menu bar to configure:

- ASR mode: integrated local MLX or OpenAI-compatible API
- Integrated ASR engine: Qwen3-ASR / mlx-swift-asr or Whisper / WhisperKit
- Prepare Model downloads or repairs local WhisperKit / Qwen3-ASR model files before first use (cancellable, resumes on retry)
- Optional Hugging Face mirror endpoint (e.g. `https://hf-mirror.com`) when huggingface.co is unreachable
- API ASR HTTP endpoint, optional API key, model name, language, hotspot prompt
- API streaming mode and WebSocket URL
- LLM API mode, endpoint / key / model for translation, structured cleanup, and prompt compile
- Multi-language output: keep the original alone, or select up to three translations with or without the original (English, Simplified Chinese, written Cantonese, Taiwan Mandarin with Traditional Chinese and Bopomofo, Japanese, Korean, French, Spanish, Hindi, Thai, Italian, Greek, Hebrew, Arabic, or Vietnamese)
- Interface languages: Simplified Chinese, English, and Japanese. Japanese output uses the configured translation model with a prompt for natural, idiomatic Japanese.
- Custom cleanup / output Prompt: define the desired information structure, editing rules, and writing style; spoken self-corrections are resolved to the final stated intent
- Input device, hotkeys, launch-at-login

API keys are stored in the macOS Keychain. See [docs/configuration.md](docs/configuration.md) and [docs/privacy.md](docs/privacy.md).

**Data flow:** integrated ASR runs locally without Python. API modes send audio and/or text only to the URLs you configure. If you enter a remote URL, that host receives the request payloads.

## Workflow

```text
Hotkey → capture microphone → hotkey again → 16 kHz mono WAV
→ integrated MLX ASR or POST /v1/audio/transcriptions
→ optional LLM API post-process
→ insert into the focused app
```

Native text fields use Accessibility when possible. Claude (including Code), Codex, Electron editors and terminals such as Ghostty use ⌘V so the application handles the paste itself. Successful transcripts can always be copied from the menu.

## Development

Monorepo layout: `Sources/Voice` (dictation app), `Sources/InputMethod` (IMK pinyin), `Sources/Pinyin` + `Sources/Shared` (engine / bridge). See [docs/architecture.md](docs/architecture.md).

```bash
swift test
swift build
```

Prefer testing the `.app` from `scripts/build-app.sh` so microphone usage strings are present.

Optional HUD preview:

```bash
cd tools/fluid-voice-oss && pnpm install && pnpm dev
```

More detail: [docs/architecture.md](docs/architecture.md), [CONTRIBUTING.md](CONTRIBUTING.md), [SECURITY.md](SECURITY.md).
