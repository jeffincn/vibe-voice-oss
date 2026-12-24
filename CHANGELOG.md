# Changelog

## Linghan / 灵翰 0.9.5

Dictation build 158 · Pinyin build 82 · macOS 15+ on Apple Silicon

- **Stage 3 async semantic associations & Scheme 2A Core ML LM:** Ships a fixed-shape `VibeTinyAssociationLM` Core ML scorer (`8192` vocab, `541K` parameters) bundled with the input method alongside `CachingAsyncSemanticProvider` (LRU/TTL cache, timeout guard, non-blocking off-keystroke prefetch). Fresh suggestions merge gently only before manual navigation.
- **Neural topic feedback & lightweight association metrics:** Feeds Scheme 2A 64-dim topic vectors into a scene-bucketed EMA centroid with 10-minute idle expiry (`AssociationTopicTracker`), and tracks scene/source impressions, selections, skips, and dismissals (`AssociationMetrics`).
- **New association settings (on by default):** Adds **Auto-focus association bar** (`autoFocusBarDisabledKey`, decoupled from Space-commit so turning it off displays suggestions without pre-selecting item #1 until Tab/arrows are pressed) and **Async semantic associations (Stage 3)** toggles in Settings with `zh-Hans`, `en`, and `ja` copy.

## Linghan / 灵翰 0.9.4

Dictation build 151 · Pinyin build 77 · macOS 15+ on Apple Silicon

- Updates distinguish incomplete downloads, checksum failures, missing signing teams and mismatched signatures. Use the full installer once if your installed copy is ad-hoc signed.
- The candidate bar draws the 灵 mark once over 480 ms. It stays still while typing or paging, follows light and dark appearances, and respects Reduce Motion. Click it for keyboard shortcuts.
- Press Space to accept the first suggestion and continue a phrase. Tab and arrow keys preview alternatives inline. Return still sends or starts a new line until you navigate. Turn off Space selection in Settings.
- Next-word suggestions use an expanded local Chinese corpus and a Core ML ranker that considers the current writing topic.

## Linghan / 灵翰 0.9.2

Dictation build 142 · Pinyin build 68 · macOS 15+ on Apple Silicon

- **Stage 1 L1 association engine (`MmapNgramStore`):** Ships a read-only POSIX `mmap` compressed 2-gram / 3-gram binary (`LHAN` v1, `Resources/InputMethod/Lexicon/associations.ngram.bin`, `1.80 MB`, CRC32-verified) with sub-millisecond lookup and PMI/LLR filtering, demoting legacy `pinyin_simp` prefix slicing to fallback only.
- **Offline association toolchain & benchmark:** Adds `scripts/association/{build_ngram_corpus.py, compile_ngram_bin.py, eval_associations.py}` and a 51-case benchmark fixture (`Tests/Fixtures/association_eval.jsonl`), hitting `MRR@3 0.973`, `Recall@5 1.000`, `0` bad-case regressions, `100%` negative suppression, and `P95 0.325 ms`.
- **Cross-modal anti-pollution personal memory:** Adds `SemanticSourceCleaner` upfront filtering for dictation/LLM output, dual-source confirmation (typed + dictated), impression/skip decay across persisted and bundled candidates, backward-compatible `transitions.v1.json` metadata (`shown`, `skipped`, `appBuckets`), and pure in-memory session working memory separated from 90-day disk history.
- **Dynamic `0 / 3 / 9` confidence gating (`ConfidenceGate`):** Uses temperature-scaled softmax entropy, top-1/top-2 margin, and sentence-ending particle rules so low-confidence contexts stay silent instead of forcing weak guesses.
- **App-scene bucketing & IDE bilingual associations (`AppSceneBucket`):** Routes associations by `bundleIdentifier` (`ideTerminal`, `messaging`, `document`, `general`) and enables Chinese→English technical associations in Cursor, VS Code, Xcode, and terminal apps (on by default, toggleable in Settings, localized in `zh-Hans`, `en`, and `ja`).
- **Dictation & audio stability since 0.9.1:** Stabilizes ASR engine switching, audio device binding, WhisperKit CoreML loading, and HUD model badge reporting (builds 137–141).

## Linghan / 灵翰 0.9.1

Dictation build 129 · Pinyin build 61 · macOS 15+ on Apple Silicon

- **Lightweight default local ASR (SenseVoiceSmall int8):** Integrates `sherpa-onnx` SenseVoiceSmall int8 (~228 MB, fast CPU inference) as the default local engine with a multi-mirror resumable SHA-256 downloader (ModelScope → HF-Mirror → Hugging Face → GitHub Release) and zero-login setup. Qwen3-ASR (with pure-Swift `tokenizer.json` synthesis) and WhisperKit remain available as optional high-accuracy engines.
- **Bundled Silero VAD CoreML:** Ships the parity-verified `silero_vad.mlmodelc` inside the app bundle and caches it across sessions so Voice Pipeline starts quickly without falling back to energy VAD.
- **Real-time progressive live captions:** Voice Pipeline now decodes and revises partial captions continuously while speaking (~220 ms pacing for SenseVoiceSmall, 0.75 s pause lock-in, 12 s auto-commit). Push-to-Talk uses a tighter bounded sliding window with direct PCM → Float inference so long dictation stays responsive.
- **Unified installer:** Builds `Linghan.pkg` bundling both Linghan.app and the Pinyin input source for single-step installation.
- **Menu checkmarks:** Output language and role menus use native toggles so active selections display checkmarks clearly, with a one-click reset to original-only.
- **Automatic paste reliability:** Dispatches paste directly via Accessibility `Edit → Paste` menu action when trusted (including Antigravity and other Electron/Chromium apps), self-verifies direct AX text insertion to fall back automatically without per-app lists, uses clean `CGEvent` `⌘V` flags, and surfaces clear Accessibility permission warnings in the menu bar and result banner.
- **Stability fixes:** Makes `AudioCaptureService.stop()` non-blocking to prevent main-thread deadlocks, skips redundant default-input switches, aligns menu bar / HUD / IMK bridge stop and cancel handling with Voice Pipeline, and auto-dismisses failure HUDs.
- **Build 120:** Check for stable releases from the menu or General settings. Update and restart using the verified Linghan ZIP, refreshing an installed Pinyin input source when necessary. Pause replacement during recording or transcription and roll back if the swap or launch fails.
- **Build 119:** Install the developer build under Linghan.app so Finder and Launchpad can use the English and Chinese names.

## Linghan / 灵翰 0.9.0

Dictation build 118 · Pinyin build 61 · macOS 15+ on Apple Silicon

- The app and input source now display **Linghan** in English and **灵翰** in Simplified Chinese. A 22 × 16 pt template badge follows the system tint. The candidate panel and 中/英 indicator have transparent corners and use macOS colors.
- Pinyin deploys its own Rime schemas and includes the 灵翰 entry. Local Core ML ranks word and sentence candidates, with a bundled model fallback and a working non-model path.
- Pinyin choices and delivered dictation now teach one local vocabulary. Short codes, common typos and adjacent words can recover learned terms. Document context on both sides of the caret helps distinguish competing spellings. Turn off or clear shared learning in General settings.
- Dictation results go back to the initiating input session. Consumed text is cleared from the bridge. Composition diagnostics are off by default.
- Separate dictation ZIP and Pinyin installer with SHA-256 checksums. The Homebrew cask installs dictation only; see [installation and upgrade instructions](README.md#install).

## Vibe Voice OSS 0.8.0

### Build 104

- **Automatic paste:** Claude Desktop (including Code), Codex, Ghostty, Terminal, iTerm2 and other detected Electron editors use ⌘V instead of direct text replacement. The app checks that the target is active before sending ⌘V.
- **Permissions:** The voice app now appears as **Vibe Voice OSS** in System Settings, distinct from the **Vibe Type** input method. If automatic insertion is unavailable, the menu links to Accessibility settings and the transcript remains available to paste manually.
- **Japanese output:** The configured translation model can produce Japanese without a version number in its name. The previous 5.6 minimum no longer blocks connection checks or translation.
- **Bluetooth recording:** Recording recovers when a Bluetooth audio change interrupts microphone input. Live captions retain buffered audio while the connection is being established.
- **Vibe Type (build 49):** Keep the candidate bar and language indicator above floating editor windows.
- **Tests:** Store test data in a temporary directory so timing tests cannot clear the installed app’s history.

**Upgrade note:** If you changed signing certificates and automatic paste stopped working, remove the previous entry in System Settings → Privacy & Security → Accessibility. Add `/Applications/Vibe Voice OSS.app`, enable it, then quit and reopen the app.

### Professional role context

- Add a dedicated **Roles** panel with editable professional background, terminology, and expression rules.
- Ship two editable presets: **程式工程师** for technical dictation and **外贸人员** for customer conversations, quotations, and commercial negotiation.
- Select up to three candidate roles. With multiple candidates, the configured LLM first selects the best fit and locks it until the user changes or clears it.
- Role context is applied to cleanup, translation, Prompt compilation, and Smart Route. Explicit user System Prompts remain higher priority.
- The result banner can switch the locked role and reprocess the saved raw ASR transcript.

## Vibe Voice OSS 0.7.0

Baseline for a fresh Voice Pipeline iteration on `feat/voice-pipeline` (merged with main 0.6.0). Build numbering restarts at 1.

## Vibe Voice OSS 0.6.0

Vibe Voice OSS 0.6.0 focuses on everyday usability: bilingual UI, safer mid-pipeline copy, and making Settings reachable from Command-Tab even though the app remains a menu-bar agent.

Experimental **Voice Pipeline** (optional, integrated ASR only): continuous listen → Apple Voice Processing → Silero VAD segmentation → local ASR raw transcript. Toggle in Settings; existing push-to-talk path unchanged. No LLM rewrite or paste in this path.

## Highlights

### Interface language (简体中文 / English)

- Settings → **General** includes an **Interface language** picker.
- Switching updates menus, HUD status, banners, and common settings labels immediately.
- Recognition language and output language stay independent of the UI language.
- LLM / ASR prompts are not translated.

### Copy live captions during processing

- A secondary Liquid Glass **Copy** control sits beside the recording dock (50pt vs 60pt Stop).
- Available while recording / finalizing / transcribing / formatting so text is not lost if paste fails.
- Clipboard → checkmark spring feedback (~0.25s) with an ~0.8s success chip.

### Command-Tab for Settings and reports

- Opening Settings, Stage Timing, or Token Usage temporarily promotes the app to a regular activation policy so it appears in Dock / ⌘⇥.
- Closing those windows returns to accessory (menu-bar only) mode.

### Build notes

- Vendored `mlx-swift-asr` remains pinned for Swift 6.2 / mlx-swift 0.31.4 compatibility.
- Release version: 0.6.0, build 32.

## Vibe Voice OSS 0.5.0

Vibe Voice OSS 0.5.0 moves the app from an API-dependent dictation client to a local-first voice workflow. It can now transcribe entirely on the Mac while retaining OpenAI-compatible API support for users who prefer an external ASR or LLM service.

## Highlights

### Integrated native ASR

- WhisperKit is the default local transcription engine.
- Qwen3-ASR is available through `mlx-swift-asr`.
- Native transcription runs in Swift without a Python runtime or separate ASR server.
- OpenAI-compatible ASR remains available as an optional API mode.

The new **Prepare Model** action downloads or repairs local model files. WhisperKit accepts model variants such as `tiny`; Qwen3-ASR supports a configurable Hugging Face repository and an existing local MLX model directory. Readiness checks now provide guidance for missing files, gated repositories, authorization failures, and model-loading errors.

### Independent ASR and LLM modes

ASR and LLM processing are now configured separately. ASR can use an integrated engine or an API, while translation, structured cleanup, Prompt compilation, and Smart Route run only when LLM API mode has a valid endpoint and model. If LLM processing is disabled, the app emits the ASR transcript directly and disables unavailable controls.

### New output workflows

Five global shortcuts now select the output pipeline:

| Shortcut | Workflow |
| --- | --- |
| `⌘⇧R` | Conversation or configured output-language workflow |
| `⌘⇧E` | Translate directly to English |
| `⌘⇧F` | Structured formatting |
| `⌘⇧T` | Compile for the selected Prompt target |
| `⌘⇧G` | Smart Route using the custom System Prompt |

Smart Route lets a user-supplied System Prompt control the result, enabling specialized rewriting, extraction, classification, formatting, or routing. The custom System Prompt can also supplement translation, formatting, and Prompt compilation.

### Token usage reporting

A new Token Usage window records usage returned by compatible APIs. It presents cumulative totals and recent requests for transcription, formatting, translation, and Prompt optimization, including input, output, cached, reasoning, and audio tokens as well as reported audio duration. Local inference and APIs that omit `usage` are not estimated.

## Reliability improvements

- Text insertion now uses CGEvent paste with an AppleScript fallback, improving compatibility with web editors and stricter macOS event handling.
- Clipboard contents are restored when possible after insertion.
- Accessibility permission prompts and insertion errors are clearer and less repetitive.
- LLM and formatting requests now allow up to 180 seconds.
- Integrated ASR allows up to 10 minutes for initial model download or loading.
- Streaming API responses can contribute token usage data.
- Pseudo-streaming avoids starting inference for every small audio frame, reducing unnecessary local-ASR workload.
- Errors better distinguish API failures, local runtime failures, model problems, permissions, and text insertion failures.

## Build and compatibility changes

- Minimum supported system: macOS 15, up from macOS 14.
- Swift tools version: 6.2, up from 6.0.
- Added `mlx-swift-asr`, WhisperKit, and Argmax OSS dependencies.
- The packaging process compiles and bundles MLX Metal shaders for native GPU inference.
- Signing now supports the persistent `Vibe Voice OSS Local Code Signing` identity before falling back to an Apple Development identity or ad-hoc signing.
- Both `dist/` and `/Applications` bundles are independently signed and strictly verified.
- Release version: 0.5.0, build 9.

## Privacy

API keys remain in the macOS Keychain. Integrated ASR processes audio locally. Audio or text leaves the Mac only when the corresponding API mode is configured with a remote endpoint. API streaming and WebSocket transcription remain available in ASR API mode.

## Upgrading from 0.4

Version 0.4 required an OpenAI-compatible ASR service. Version 0.5 defaults to integrated WhisperKit transcription, so an external server is no longer required. Existing API users can select API mode and keep their endpoint, model, and Keychain-backed credentials. Because the minimum deployment target is now macOS 15, macOS 14 systems must remain on the 0.4 release line.

## Detailed feature reference

### ASR configuration

The Settings window now separates ASR mode, integrated engine, Qwen model repository and directory, WhisperKit model, API endpoint, API key, model, language, prompt, streaming mode, and WebSocket URL. Integrated mode uses WhisperKit or Qwen3-ASR locally; API mode retains HTTP transcription, SSE, WebSocket streaming, and overlapping-window pseudo-streaming.

The **Prepare Model** action downloads or repairs local model files. A manually selected Qwen directory must contain `config.json`, `model.safetensors`, and tokenizer files. Readiness checks provide targeted guidance for missing files, gated repositories, Hugging Face authorization, and local runtime failures.

### LLM processing and routing

When LLM API mode has a complete endpoint and model, the app supports translation, direct English translation, clean or structured formatting, two-stage Prompt compilation, and Smart Route. Custom System Prompts supplement normal tasks and control Smart Route output, enabling specialized rewriting, extraction, classification, formatting, or routing. LLM controls are disabled when the backend is off or incomplete.

### Processing and errors

The pipeline now distinguishes routing, model preparation, local transcription, API transcription, structuring, translation, and Prompt optimization. Cancellation works across these stages. Errors identify model, authorization, API, runtime, Accessibility, and insertion failures. If insertion fails after processing, the result remains available for copying and is preserved in the clipboard when possible.

### Usage accounting

Usage records are persisted locally with a bounded history and include stage, model, timestamp, and provider-reported usage. The report shows cumulative totals and recent requests for input, output, cached, reasoning, audio, and duration fields. It accepts common Chat/Responses, realtime, and audio-transcription usage shapes without double-counting nested details. Local inference and APIs that omit `usage` are not estimated, and the report can be cleared.

### Packaging and deployment

The release build conditionally compiles MLX Metal sources into `default.metallib`, places it in `mlx-swift_Cmlx.bundle`, installs independently into `dist/` and `/Applications`, and strictly verifies both copies. Signing selects an environment override, the persistent local identity, an Apple Development identity, or ad-hoc signing in that order. Release 0.5.0 used `Vibe Voice OSS Local Code Signing`, so Accessibility grants survive rebuilds.

### Verification

The 0.5.0 release passed 81 Swift tests. The release build completed successfully, the bundle reports version `0.5.0` / build `9`, the MLX Metal library is present in both installed bundles, and both app copies pass `codesign --verify --deep --strict`.
