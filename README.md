# Linghan / 灵翰

Linghan combines menu bar dictation and a macOS Pinyin input source. Dictate at the caret with on-device ASR or a configured endpoint. Type with Rime and local Core ML candidate ranking. The open-source project is **Vibe Voice OSS**.

[Download 0.9.5](https://github.com/jeffincn/vibe-voice-oss/releases/tag/v0.9.5) · [Changelog](CHANGELOG.md) · [1.0.0 开发计划](docs/roadmap-1.0.0.md) · [License](LICENSE)

![Linghan application icon, menu bar input source and candidate panel](docs/linghan-090.png)

## Install

Requires **Apple Silicon and macOS 15 or later**. The 0.9.5 apps use Apple Development signatures. The installer packages themselves are unsigned and the release is not notarized. macOS may block these downloads. The source build below is an alternative.

Download the components you need from the [0.9.5 release](https://github.com/jeffincn/vibe-voice-oss/releases/tag/v0.9.5). Each has a corresponding SHA-256 file.

- **Both:** Quit Linghan and run `Linghan-v0.9.5.pkg`. Use this installer once if you installed the ad-hoc signed 0.9.2 GitHub build, which cannot verify same-team updates.
- **Dictation:** Unzip `Linghan-v0.9.5.zip` and move `Linghan.app` to Applications. Quit old versions before opening Linghan. Allow Microphone to record and Accessibility to insert text automatically. Choose **Prepare Model** in Settings for local WhisperKit or Qwen3-ASR, or configure your own ASR endpoint.
- **Pinyin:** Install `Linghan-InputMethod-v0.9.5.pkg`. Reopen System Settings → Keyboard → Text Input → Edit. Use **+** → Chinese, Simplified → **Linghan** (灵翰) if it is not already listed. Switch to Linghan and type `nihao` then Space to enter 你好. Pinyin alone needs no microphone or Accessibility permission.

If an upgrade leaves a stale name or a blank icon, switch to ABC and remove and re-add just the Linghan entry. If macOS has not discovered the new input source, save your work and log out and back in.

### Homebrew (dictation only)

```zsh
brew tap jeffincn/vibe-voice-oss https://github.com/jeffincn/vibe-voice-oss
brew trust --cask jeffincn/vibe-voice-oss/vibe-voice-oss
brew install --cask jeffincn/vibe-voice-oss/vibe-voice-oss
```

The trust command applies only to this cask. Omit it on older Homebrew versions that do not have a trust command. Install the separate Pinyin package above for the system input source. If Linghan is already installed from source, you do not need to install it again. Do not force Homebrew to replace a newer developer build.

For Homebrew-managed installs:

```zsh
brew update
brew upgrade --cask jeffincn/vibe-voice-oss/vibe-voice-oss
```

### Check for updates

In Linghan’s menu or **Settings → General**, click **Check for Updates**. For a newer stable version, choose **Update to … and Restart**. The app checks GitHub only on request. It compares release versions, not local build numbers. The published 0.9.0 binary (118) predates this control; use Homebrew or install 0.9.1 manually to get it.

Updates require a writable Linghan.app in Applications and a package signed by the same Apple team. The updater verifies the release SHA-256, signatures, IDs and versions before swapping files. It refreshes an existing, writable Pinyin input source when a newer input build is bundled. If the installation requires administrator privileges, use the release page and the macOS installer. It does not change your model or dictionary directories.

### Build from source

Use Swift 6.2 or later with Xcode and its Metal toolchain. SwiftPM builds both executables. Packaging bundles the Rime dependencies and compiles the Core ML model. No Python setup is required to build the apps.

```zsh
brew install librime
zsh scripts/build-app.sh
open "/Applications/Linghan.app"
```

Developer builds install Linghan.app in dist/ and /Applications, with hidden compatibility links for the previous development paths. The bundle ID remains `app.vibevoice.oss.macos`. For a fresh Pinyin install use `dist/VibeVoiceInputMethod.pkg`. The script uses a configured identity, a project signing certificate or Apple Development when available. Ad-hoc signing can require granting Accessibility again after each build.

### Publish a signed release

The GitHub release workflow verifies locally signed assets because hosted runners do not have the developer's signing key. Set the repository Actions variable `LINGHAN_RELEASE_TEAM_ID` to the public Team ID in the signing certificate. Never upload or store the signing certificate's private key in GitHub Actions.

Build, package, and locally verify all six release files on a Mac with that signing identity:

```zsh
zsh scripts/package-release.sh
```

This exports a clean, extended-attribute-free `Linghan-vX.Y.Z.zip`, both `.pkg` installers, and their matching `.sha256` files into `dist/release-vX.Y.Z/`, and runs `scripts/verify-release.sh` before finishing. Create a GitHub draft release targeting the exact pushed commit, upload all six files from `dist/release-vX.Y.Z/`, and push the matching `vX.Y.Z` tag. GitHub verifies the checksums, archive cleanliness, bundle IDs, versions, and Apple signing team before publishing the release and opening a Homebrew cask update pull request.

## Learning across dictation and Pinyin

Selecting fragments and dictating phrases both contribute to a local Chinese vocabulary. After saying “星河引擎”, try `xh` or `xignhe` for 星河. Repeated terms also inform local Qwen and Whisper recognition. In supported editors, nearby paragraphs and text after the caret help distinguish splits such as `fang an` (方案) and `fan gan` (反感). Results depend on available context. See [privacy and learning controls](docs/privacy.md#what-stays-local).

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
