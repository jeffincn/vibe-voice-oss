import AppKit
import Combine
import Foundation
import ServiceManagement
import VibeVoiceShared
import Carbon
import VibeVoicePinyin

@MainActor
final class AppState: ObservableObject {
    enum Phase: Equatable {
        case idle
        case recording
        case finalizing
        case transcribing
        case structuring
        case translating
        case optimizing
        case routing
        case success(String)
        case failed(String)

        var label: String {
            switch self {
            case .idle: L10n.t(.phaseIdle)
            case .recording: L10n.t(.phaseRecording)
            case .finalizing: L10n.t(.phaseFinalizing)
            case .transcribing: L10n.t(.phaseTranscribing)
            case .structuring: L10n.t(.phaseStructuring)
            case .translating: L10n.t(.phaseTranslating)
            case .optimizing: L10n.t(.phaseOptimizing)
            case .routing: L10n.t(.phaseRouting)
            case let .success(text): text
            case let .failed(message): message
            }
        }

        func label(hotKey: RecordingHotKey) -> String {
            switch self {
            case .idle: L10n.t(.phaseIdleHotKey, hotKey.label)
            case .recording: L10n.t(.phaseRecordingHotKey, hotKey.label)
            default: label
            }
        }

        func pipelineLabel(hotKey: RecordingHotKey) -> String {
            switch self {
            case .idle: L10n.t(.phaseIdleHotKey, hotKey.label)
            case .recording: L10n.t(.phaseRecordingHotKey, hotKey.label)
            case .transcribing: L10n.t(.phaseTranscribing)
            case let .success(text): text
            case let .failed(message): message
            default: label
            }
        }

        func label(mode: RecordingOutputMode?) -> String {
            switch self {
            case .idle:
                return RecordingOutputMode.shortcutLegend
            case .recording:
                if let mode {
                    return L10n.t(.phaseRecordingMode, mode.label, mode.chordLabel)
                }
                return L10n.t(.phaseRecording)
            default:
                return label
            }
        }

        var symbol: String {
            switch self {
            case .idle, .success: "waveform"
            case .recording: "record.circle.fill"
            case .finalizing, .transcribing, .structuring, .translating, .optimizing, .routing: "ellipsis.circle"
            case .failed: "exclamationmark.triangle"
            }
        }

        var isBusy: Bool {
            switch self {
            case .recording, .finalizing, .transcribing, .structuring, .translating, .optimizing, .routing: true
            default: false
            }
        }

        /// High-level HUD caption (animation window).
        var hudPrimary: String {
            switch self {
            case .recording: L10n.t(.hudRecording)
            case .finalizing: L10n.t(.hudFinalizing)
            case .transcribing: L10n.t(.hudTranscribing)
            case .structuring: L10n.t(.hudStructuring)
            case .translating: L10n.t(.hudTranslating)
            case .optimizing: L10n.t(.hudOptimizing)
            case .routing: L10n.t(.hudRouting)
            case .success: L10n.t(.success)
            case .failed: L10n.t(.failed)
            case .idle: ""
            }
        }

        /// HUD primary when Voice Pipeline mode is active.
        var pipelineHUDPrimary: String {
            switch self {
            case .recording: L10n.t(.hudListening)
            case .transcribing: L10n.t(.hudTranscribing)
            case .success: L10n.t(.success)
            case .failed: L10n.t(.failed)
            default: hudPrimary
            }
        }

        /// Whether this phase can show a nested engine / target sub-status.
        var showsHUDSecondary: Bool {
            if case .optimizing = self { return true }
            if case .routing = self { return true }
            return false
        }

        var drivesLiveAudioVisual: Bool {
            self == .recording
        }
    }

    /// Nested HUD line for Prompt compile — e.g. Codex / Claude Code.
    var hudSecondary: String? {
        guard phase.showsHUDSecondary else { return nil }
        if case .routing = phase { return L10n.t(.hudCustomSystemPrompt) }
        return settings.promptTarget.label
    }

    enum LocalServiceStatus: Equatable {
        case idle
        case checking(String)
        case downloading(String)
        case installing(String)
        case ready(String)
        case failed(String)

        var isWorking: Bool {
            switch self {
            case .checking, .downloading, .installing: true
            default: false
            }
        }
    }

    @Published private(set) var phase: Phase = .idle
    @Published private(set) var connectionMessage = ""
    @Published private(set) var capabilityMessage = ""
    @Published private(set) var pasteAccess = PasteService.access()
    @Published private(set) var audioLevel: Float = 0
    @Published private(set) var audioBands: AudioBands = .silent
    @Published private(set) var activeInputDeviceName = ""
    @Published private(set) var partialTranscript = ""
    @Published private(set) var stableTranscript = ""
    @Published private(set) var lastTranscript = ""
    /// Untouched final ASR text, retained for role switching and safe reprocessing.
    @Published private(set) var lastRawTranscript = ""
    @Published private(set) var transcriptCopied = false
    @Published private(set) var launchAtLoginEnabled = false
    @Published private(set) var launchAtLoginMessage = ""
    @Published private(set) var lastCapabilities = OMLXCapabilities.unknown
    @Published private(set) var isPreparingLocalASRModel = false
    @Published private(set) var localServiceStatus: LocalServiceStatus = .idle
    @Published private(set) var localServiceProgress: Double?
    let settings = AppSettings()
    let stageTiming = StageTimingStore()
    let tokenUsage = TokenUsageStore()

    var inputDeviceName: String {
        recorder.deviceName(for: settings.inputDeviceUID, preferredName: settings.inputDeviceName)
    }

    var activeASRModelBadge: String {
        settings.activeASRModelBadge
    }

    var activeASRModelExceedsCeiling: Bool {
        settings.activeLocalModelAssessment?.isOversized ?? false
    }

    private let recorder = AudioRecorder()
    private let voicePipeline = SpeechPipelineCoordinator()
    private let client = TranscriptionClient()
    private var pipelineObservation: Set<AnyCancellable> = []
    /// Throttles the "listening · <backend> NN%" status line to once a second.
    private var lastPipelineStatusAt = Date.distantPast
    private let translator = TranslationClient()
    private let formatter = SemanticFormatterClient()
    private let roleResolver = RoleResolver()
    private let hotKey: HotKeyManager
    private var inputTargetPID: pid_t?
    private var lastExternalApp: NSRunningApplication?
    private var activationObserver: AnyCancellable?
    private let inputMethodBridge = InputMethodBridgeStore()
    private var inputMethodRequestID: UUID?
    private var inputMethodMonitorTask: Task<Void, Never>?
    private lazy var recordingHUD = RecordingHUDController(appState: self)
    private lazy var resultBanner = ResultBannerController(appState: self)
    private var transcriptionTask: Task<Void, Never>?
    private var hotKeyIsDown = false
    /// Mode selected by the hotkey that started the current recording (nil = menu/settings).
    private var sessionOutputMode: RecordingOutputMode?
    /// Monotonic token so Latest-only discards superseded audio/LLM snapshots.
    private var processingGeneration = 0
    private var streamingSession: StreamingTranscriptionSession?
    private var lastPartialPublishAt = Date.distantPast
    private let partialPublishInterval: TimeInterval = 1.0 / 20.0
    /// Serializes start paths so overlapping ⌘⇧R / menu / permission probe cannot double-open the engine.
    private var isStartingRecording = false
    private var installingUpdate = false
    private var bootstrapTask: Task<Void, Never>?
    private var asrConfigChangeTask: Task<Void, Never>?
    private var localASRPreparationID = UUID()
    private var localASRPreparationTask: Task<Void, Never>?

    var canInstallUpdate: Bool {
        !phase.isBusy && !isStartingRecording && !isStartingVoicePipeline && !voicePipelineSessionActive
            && !isPreparingLocalASRModel && !installingUpdate && pendingLearning == nil
    }

    func pauseForUpdate() -> Bool {
        guard canInstallUpdate else { return false }
        installingUpdate = true
        hotKey.unregisterAll()
        return true
    }

    func resumeAfterUpdateFailure() {
        installingUpdate = false
        hotKey.registerAll()
    }
    private var isStartingVoicePipeline = false
    /// True while an open Voice Pipeline listen session owns the mic/HUD (independent of the settings toggle).
    private var voicePipelineSessionActive = false
    var isVoicePipelineActive: Bool { voicePipelineSessionActive || isStartingVoicePipeline }

    var phaseLabel: String {
        if settings.effectiveVoicePipelineEnabled {
            return phase.pipelineLabel(hotKey: settings.recordingHotKey)
        }
        return phase.label(mode: sessionOutputMode)
    }

    private struct ProcessingSnapshot {
        let wav: Data?
        let transcript: String?
        let generation: Int
        let configuration: TranscriptionConfiguration
        let targetLanguages: [TargetLanguage]
        /// Normal workflows keep the cleaned source first; direct-English hotkey remains translation-only.
        let includeOriginal: Bool
        let promptOptimizeEnabled: Bool
        let structuredOutputEnabled: Bool
        let structuredEmojiEnabled: Bool
        let structureIntensity: StructureIntensity
        let smartRouteEnabled: Bool
        let translationConfiguration: TranslationConfiguration
        let promptOptimizeConfiguration: TranslationConfiguration
        let smartRouteConfiguration: TranslationConfiguration
        let chatEndpoint: String
        let languageModel: String
        let apiKey: String
        let streamingMode: StreamingMode
        let outputMode: RecordingOutputMode?
        let roleCandidates: [RoleProfile]
        let lockedRole: RoleProfile?
        let inputMethodRequestID: UUID?
    }

    init(autoBootstrap: Bool = true) {
        hotKey = HotKeyManager()
        // Clicking the menu bar can bring our own app forward before Record is pressed.
        rememberExternalApp()
        activationObserver = NSWorkspace.shared.notificationCenter
            .publisher(for: NSWorkspace.didActivateApplicationNotification)
            .sink { [weak self] _ in
                Task { @MainActor in self?.rememberExternalApp() }
            }
        recorder.onLevel = { [weak self] level in
            Task { @MainActor in
                guard let self else { return }
                // Snappier attack so speech spikes show immediately; still damp release a bit.
                let smoothing: Float = level > self.audioLevel ? 0.82 : 0.28
                self.audioLevel += (level - self.audioLevel) * smoothing
            }
        }
        recorder.onBands = { [weak self] bands in
            Task { @MainActor in
                self?.audioBands = bands
            }
        }
        recorder.onPCMFrame = { [weak self] frame in
            Task { @MainActor in
                self?.streamingSession?.appendPCM(frame)
            }
        }
        hotKey.onEvent = { [weak self] mode, event in
            Task { @MainActor in
                switch event {
                case .pressed:
                    guard let self, !self.hotKeyIsDown else { return }
                    self.hotKeyIsDown = true
                    if self.settings.effectiveVoicePipelineEnabled {
                        await self.toggleVoicePipeline(outputMode: mode)
                    } else if self.voicePipelineSessionActive {
                        // Settings toggle was turned off mid-session — tear down pipeline, don't
                        // call finishRecording() on an AudioRecorder that never started.
                        self.stopVoicePipeline()
                    } else if self.phase == .recording {
                        self.finishRecording()
                    } else {
                        await self.beginRecording(outputMode: mode)
                    }
                case .released:
                    self?.hotKeyIsDown = false
                }
            }
        }

        launchAtLoginEnabled = SMAppService.mainApp.status == .enabled
        if settings.launchAtLogin && !launchAtLoginEnabled {
            Task { @MainActor in self.setLaunchAtLogin(true) }
        } else if settings.launchAtLogin && launchAtLoginEnabled {
            // Re-register so Login Items show the current CFBundleDisplayName after renames.
            Task { @MainActor in
                try? SMAppService.mainApp.unregister()
                try? SMAppService.mainApp.register()
                self.launchAtLoginEnabled = SMAppService.mainApp.status == .enabled
            }
        }
        inputMethodMonitorTask = Task { @MainActor [weak self] in
            await self?.monitorInputMethodBridge()
        }
        if autoBootstrap,
           ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] == nil {
            bootstrapTask = Task { @MainActor [weak self] in
                try? await Task.sleep(for: .milliseconds(250))
                guard !Task.isCancelled else { return }
                self?.bootstrapLocalServicesIfNeeded()
            }
        }
    }

    private func rememberExternalApp() {
        if let app = NSWorkspace.shared.frontmostApplication,
           app.processIdentifier != ProcessInfo.processInfo.processIdentifier {
            lastExternalApp = app
        }
    }

    @MainActor
    private func tryDeliverViaActiveInputMethod(_ text: String, targetPID: pid_t?) async -> Bool {
        guard !text.isEmpty, !IsSecureEventInputEnabled() else { return false }
        guard !NSRunningApplication.runningApplications(
            withBundleIdentifier: "app.vibevoice.oss.inputmethod.pinyin"
        ).isEmpty else {
            return false
        }

        let targetApp = targetPID.flatMap { NSRunningApplication(processIdentifier: $0) }
        if let targetApp, !targetApp.isActive {
            targetApp.activate()
            var waited = 0
            while !targetApp.isActive && waited < 350 {
                try? await Task.sleep(for: .milliseconds(25))
                waited += 25
            }
            try? await Task.sleep(for: .milliseconds(50))
        }

        guard let active = inputMethodBridge.loadActiveSession() else { return false }
        if let activeBundleID = active.clientBundleID,
           let targetBundleID = targetApp?.bundleIdentifier,
           activeBundleID != targetBundleID {
            return false
        }

        guard let source = TISCopyCurrentKeyboardInputSource()?.takeRetainedValue(),
              let idRef = TISGetInputSourceProperty(source, kTISPropertyInputSourceID) else {
            return false
        }
        let sourceID = Unmanaged<CFString>.fromOpaque(idRef).takeUnretainedValue() as String
        guard sourceID.hasPrefix("app.vibevoice.oss.inputmethod.pinyin") else { return false }

        let delivery = inputMethodBridge.deliver(text: text, to: active.sessionID)
        var elapsed = 0
        while elapsed < 800 {
            try? await Task.sleep(for: .milliseconds(20))
            elapsed += 20
            if let state = inputMethodBridge.load(), state.requestID == delivery.requestID {
                if state.status == .consumed { return true }
                if state.status == .failed { return false }
            }
        }
        inputMethodBridge.cancelPendingDelivery(requestID: delivery.requestID)
        return false
    }

    private func capturePasteTarget() {
        rememberExternalApp()
        inputTargetPID = lastExternalApp?.isTerminated == false ? lastExternalApp?.processIdentifier : nil
    }

    // Wait for IMK to acknowledge the same delivery. The original ASR text
    // never needs to be added to the on-disk bridge file.
    private var pendingLearning: (id: UUID, heard: String, output: String)?

    private func failPendingInputMethodRequest(message: String) {
        guard let requestID = inputMethodRequestID else { return }
        inputMethodRequestID = nil
        if let state = inputMethodBridge.load(), state.requestID == requestID,
           state.status == .requested || state.status == .recording || state.status == .stopRequested || state.status == .processing {
            _ = inputMethodBridge.update(.failed, from: state, message: message)
        }
    }

    @MainActor
    func handlePrimaryMenuAction() {
        if isStartingVoicePipeline {
            stopVoicePipeline(deliver: false)
            return
        }
        if voicePipelineSessionActive || voicePipeline.isListening {
            stopVoicePipeline(deliver: true)
            return
        }
        switch phase {
        case .finalizing, .transcribing, .structuring, .translating, .optimizing, .routing:
            cancelActiveSession()
        case .recording:
            finishRecording()
        default:
            if settings.effectiveVoicePipelineEnabled {
                Task { await toggleVoicePipeline() }
            } else {
                Task { await beginRecording() }
            }
        }
    }

    private func monitorInputMethodBridge() async {
        while !Task.isCancelled {
            _ = inputMethodBridge.recoverInterruptedWork()
            if let state = inputMethodBridge.load() {
                if let pending = pendingLearning,
                   pending.id != state.requestID || state.status != .ready || state.isExpired() {
                    pendingLearning = nil
                    if pending.id == state.requestID, state.status == .consumed,
                       !state.isExpired(), !IsSecureEventInputEnabled() {
                        PersonalVocabulary.shared.hear(pending.heard, delivered: pending.output)
                    }
                }
                switch state.status {
                case .requested where phase == .idle && !installingUpdate:
                    inputMethodRequestID = state.requestID
                    _ = inputMethodBridge.update(.recording, from: state)
                    let mode = RecordingOutputMode(rawValue: state.mode.rawValue) ?? .smartRoute
                    if settings.effectiveVoicePipelineEnabled {
                        await toggleVoicePipeline(outputMode: mode)
                    } else {
                        await beginRecording(outputMode: mode)
                    }
                case .stopRequested:
                    if voicePipelineSessionActive || voicePipeline.isListening || isStartingVoicePipeline {
                        _ = inputMethodBridge.update(.processing, from: state)
                        await finishVoicePipeline(deliver: true)
                    } else if phase == .recording {
                        finishRecording()
                        _ = inputMethodBridge.update(.processing, from: state)
                    } else if phase == .idle {
                        _ = inputMethodBridge.update(.failed, from: state, message: "没有正在进行的录音")
                    }
                default: break
                }
            }
            try? await Task.sleep(for: .milliseconds(150))
        }
    }

    /// Kept for Settings UI refresh after unrelated preference changes.
    func applyRecordingHotKeyFromSettings() {
        hotKey.registerAll()
        objectWillChange.send()
    }

    /// Chords that another application already owns, so pressing them does nothing.
    var unavailableShortcuts: Set<RecordingOutputMode> {
        hotKey.handlerUnavailable
            ? Set(RecordingOutputMode.allCases)
            : hotKey.unavailableModes
    }

    /// Toggle Voice Pipeline (VAD → local ASR). Ending the session runs the same post rules as
    /// push-to-talk (structure / translate / Prompt / smart route) then pastes the result.
    func toggleVoicePipeline(outputMode: RecordingOutputMode? = nil) async {
        if installingUpdate { return }
        if isStartingVoicePipeline {
            stopVoicePipeline(deliver: false)
            return
        }

        // Stop only when actively listening (not while stuck on a start-failure screen).
        if voicePipeline.isListening {
            await finishVoicePipeline()
            return
        }
        if case .failed = voicePipeline.state {
            stopVoicePipeline(deliver: false)
        }

        isStartingVoicePipeline = true
        defer { isStartingVoicePipeline = false }

        // Remember where to paste when the session ends (before our HUD steals focus).
        capturePasteTarget()

        // Cancel any in-flight PTT work.
        if phase.isBusy {
            processingGeneration += 1
            transcriptionTask?.cancel()
            transcriptionTask = nil
            streamingSession?.cancel()
            streamingSession = nil
            recorder.cancel()
        }

        sessionOutputMode = outputMode
        let plan = OutputModePlan(mode: outputMode, capabilities: settings.outputModeCapabilities)
        stageTiming.beginSession(promptTarget: plan.promptTargetLabel)
        stageTiming.enter(.recording)

        partialTranscript = ""
        stableTranscript = ""
        lastTranscript = ""
        lastRawTranscript = ""
        transcriptCopied = false
        resultBanner.hide()
        phase = .transcribing // "starting" affordance while models/mic prepare
        recordingHUD.show()
        connectionMessage = L10n.t(.phaseTranscribing)

        observeVoicePipeline()

        await voicePipeline.start(
            deviceUID: settings.inputDeviceUID,
            preferredDeviceName: settings.inputDeviceName,
            configuration: settings.configuration
        )
        applyVoicePipelineState(voicePipeline.state)
        if case let .failed(message) = voicePipeline.state {
            voicePipelineSessionActive = false
            activeInputDeviceName = ""
            connectionMessage = message
        } else if voicePipeline.isListening {
            voicePipelineSessionActive = true
            activeInputDeviceName = voicePipeline.activeDeviceName
            connectionMessage = "\(L10n.t(.voicePipeline)) · \(L10n.t(.hudListening))（\(L10n.t(voicePipeline.vadUsesCoreML ? .vadBackendSilero : .vadBackendEnergy))）"
            playStartChimeIfSafe()
        }
    }

    private func playStartChimeIfSafe() {
        let candidateIDs = [
            AudioInputDevices.resolve(uid: settings.inputDeviceUID, preferredName: settings.inputDeviceName)?.id,
            AudioInputDevices.defaultOutputDeviceID(),
            AudioInputDevices.defaultSystemOutputDeviceID(),
        ]
        if candidateIDs.contains(where: { id in id.map(AudioInputDevices.isBluetooth(deviceID:)) == true }) {
            return
        }
        NSSound(named: "Tink")?.play()
    }

    func handleInputDeviceChanged() {
        if voicePipelineSessionActive || voicePipeline.isListening || isStartingVoicePipeline {
            stopVoicePipeline(deliver: false)
        }
        objectWillChange.send()
    }

    /// Mirror the coordinator's published values onto the HUD.
    ///
    /// This used to be a 50 ms poll. It woke the main thread twenty times a second for
    /// a session that is idle most of the time, and still lost values: a `.completed`
    /// that flipped back to `.listening` inside one tick never reached the HUD, which
    /// is why the coordinator sleeps 120 ms between those two assignments. Subscribing
    /// delivers every value exactly once.
    ///
    /// The coordinator publishes from the main queue, so the sinks are already on the
    /// main thread; `receive(on:)` makes that a guarantee rather than an assumption.
    /// `assumeIsolated` keeps delivery synchronous, so `.completed` cannot be reordered
    /// behind the `.listening` that follows it.
    @MainActor
    private func observeVoicePipeline() {
        pipelineObservation.removeAll()
        lastPipelineStatusAt = .distantPast

        // dropFirst everywhere: @Published replays its current value on subscribe, and
        // that value still belongs to the session that just ended.
        voicePipeline.$audioLevel
            .dropFirst()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] level in
                MainActor.assumeIsolated {
                    guard let self, abs(level - self.audioLevel) > 0.01 else { return }
                    self.audioLevel = level
                }
            }
            .store(in: &pipelineObservation)

        voicePipeline.$audioBands
            .dropFirst()
            .removeDuplicates()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] bands in
                MainActor.assumeIsolated { self?.audioBands = bands }
            }
            .store(in: &pipelineObservation)

        // Captions come from lastCompletedText rather than the `.completed` state,
        // because it survives the completed → listening flip.
        voicePipeline.$lastCompletedText
            .dropFirst()
            .removeDuplicates()
            .filter { !$0.isEmpty }
            .receive(on: DispatchQueue.main)
            .sink { [weak self] text in
                MainActor.assumeIsolated { self?.applyVoicePipelineCompletedText(text) }
            }
            .store(in: &pipelineObservation)

        voicePipeline.$livePartialText
            .dropFirst()
            .removeDuplicates()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] text in
                MainActor.assumeIsolated { self?.applyVoicePipelineLivePartial(text) }
            }
            .store(in: &pipelineObservation)

        voicePipeline.$state
            .dropFirst()
            .removeDuplicates()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] state in
                MainActor.assumeIsolated { self?.applyVoicePipelineState(state) }
            }
            .store(in: &pipelineObservation)

        voicePipeline.$lastSpeechProbability
            .dropFirst()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] probability in
                MainActor.assumeIsolated {
                    guard let self, self.voicePipeline.isListening else { return }
                    let now = Date()
                    guard now.timeIntervalSince(self.lastPipelineStatusAt) >= 1 else { return }
                    self.lastPipelineStatusAt = now
                    let percent = Int((probability * 100).rounded())
                    let backend = self.voicePipeline.vadUsesCoreML
                        ? L10n.t(.vadBackendSilero)
                        : L10n.t(.vadBackendEnergy)
                    self.connectionMessage = "\(L10n.t(.hudListening)) · \(backend) \(percent)%"
                }
            }
            .store(in: &pipelineObservation)
    }

    func stopVoicePipeline(deliver: Bool = true) {
        Task { @MainActor in
            await finishVoicePipeline(deliver: deliver)
        }
    }

    /// End listening. When `deliver` is true, prefer a whole-session re-ASR (so mid-pause
    /// cuts don't lose dialogue continuity), then run the same post rules as push-to-talk.
    @MainActor
    func finishVoicePipeline(deliver: Bool = true) async {
        pipelineObservation.removeAll()

        // Copy before stop — segment boundaries encode the user's pauses.
        let segments = voicePipeline.segmentTexts
        let sessionPCM = voicePipeline.takeSessionSamples()
        let polishedSegments = Self.polishVoicePipelineSegments(segments)
        let live = partialTranscript.trimmingCharacters(in: .whitespacesAndNewlines)
        let finished = lastTranscript.trimmingCharacters(in: .whitespacesAndNewlines)
        var text = [polishedSegments, finished, live].first { !$0.isEmpty } ?? ""

        voicePipeline.stop()
        isStartingVoicePipeline = false
        voicePipelineSessionActive = false
        activeInputDeviceName = ""
        audioLevel = 0
        audioBands = .silent
        if deliver {
            capturePasteTarget()
        }

        guard deliver, !text.isEmpty || sessionPCM.count >= 8_000 else {
            lastTranscript = text
            partialTranscript = text
            stableTranscript = text
            sessionOutputMode = nil
            failPendingInputMethodRequest(message: text.isEmpty ? L10n.t(.cancelled) : L10n.t(.done))
            if stageTiming.hasActiveSession {
                stageTiming.finishSession(
                    outcome: .cancelled,
                    message: text.isEmpty ? L10n.t(.cancelled) : L10n.t(.done)
                )
            }
            phase = .idle
            connectionMessage = text.isEmpty ? "" : L10n.t(.done)
            recordingHUD.hide()
            return
        }

        // Multi-segment sessions: keep one line per VAD pause (plus sentence terminators).
        // Full-session re-ASR collapses pauses into one paragraph — only use it when we
        // have a single continuous utterance (0–1 segments).
        let engine = settings.configuration.integratedEngine
        if segments.count <= 1,
           (engine == .senseVoiceOnnx || engine == .qwen3MLX),
           sessionPCM.count >= 8_000 {
            phase = .transcribing
            connectionMessage = L10n.t(.phaseTranscribing)
            recordingHUD.show()
            do {
                let coherent = try await NativeASRClient.shared.transcribe(
                    samples: sessionPCM,
                    configuration: settings.configuration,
                    priorContext: nil
                )
                let coherentText = coherent.text.trimmingCharacters(in: .whitespacesAndNewlines)
                let existingCount = text.count
                if !coherentText.isEmpty && (existingCount == 0 || coherentText.count * 2 >= existingCount) {
                    text = Self.ensureSentenceTerminator(coherentText)
                    SpeechPipelineLog.coordinator.info(
                        "session re-asr ok samples=\(sessionPCM.count) chars=\(text.count)"
                    )
                } else {
                    SpeechPipelineLog.coordinator.notice(
                        "session re-asr discarded (collapsed \(existingCount) -> \(coherentText.count))"
                    )
                }
            } catch {
                SpeechPipelineLog.coordinator.error(
                    "session re-asr failed, using captions: \(error.localizedDescription, privacy: .public)"
                )
                if text.isEmpty { text = polishedSegments }
            }
        } else if segments.isEmpty,
                  text.isEmpty,
                  engine == .whisperMLX,
                  sessionPCM.count >= 8_000 {
            phase = .transcribing
            connectionMessage = L10n.t(.phaseTranscribing)
            recordingHUD.show()
            do {
                let wav = WAVEncoder.encode(samples: sessionPCM, inputSampleRate: 16_000)
                let fallbackText = try await NativeASRClient.shared.transcribe(
                    wav: wav,
                    configuration: settings.configuration
                ).trimmingCharacters(in: .whitespacesAndNewlines)
                if !fallbackText.isEmpty {
                    text = Self.ensureSentenceTerminator(fallbackText)
                    SpeechPipelineLog.coordinator.info(
                        "whisper fallback re-asr ok samples=\(sessionPCM.count) chars=\(text.count)"
                    )
                }
            } catch {
                SpeechPipelineLog.coordinator.error(
                    "whisper fallback re-asr failed: \(error.localizedDescription, privacy: .public)"
                )
            }
        } else if segments.count >= 2 {
            text = polishedSegments
            SpeechPipelineLog.coordinator.info(
                "using \(segments.count) pause-aware segments for post-process chars=\(text.count)"
            )
        }

        guard !text.isEmpty else {
            sessionOutputMode = nil
            failPendingInputMethodRequest(message: L10n.t(.failed))
            phase = .failed(L10n.t(.failed))
            connectionMessage = L10n.t(.failed)
            recordingHUD.show()
            Task { @MainActor [weak self] in
                try? await Task.sleep(for: .milliseconds(1500))
                guard let self, case .failed = self.phase else { return }
                self.phase = .idle
                self.recordingHUD.hide()
            }
            return
        }

        lastTranscript = text
        lastRawTranscript = text
        partialTranscript = text
        stableTranscript = text
        connectionMessage = L10n.t(.phaseStructuring)
        recordingHUD.show()

        processingGeneration += 1
        let outputMode = sessionOutputMode
        let plan = OutputModePlan(mode: outputMode, capabilities: settings.outputModeCapabilities)
        let plannedTargetLanguages = plan.targetLanguages(fallback: settings.effectiveTargetLanguages)
        let snapshot = ProcessingSnapshot(
            wav: nil,
            transcript: text,
            generation: processingGeneration,
            configuration: settings.configuration,
            targetLanguages: plannedTargetLanguages,
            includeOriginal: plan.includeOriginal
                && (settings.includeOriginalOutput || plannedTargetLanguages.isEmpty),
            promptOptimizeEnabled: plan.promptOptimize,
            structuredOutputEnabled: plan.structuredOutput,
            structuredEmojiEnabled: settings.structuredEmojiEnabled,
            structureIntensity: settings.structureIntensity,
            smartRouteEnabled: plan.smartRoute,
            translationConfiguration: settings.translationConfiguration,
            promptOptimizeConfiguration: settings.promptOptimizeConfiguration,
            smartRouteConfiguration: settings.smartRouteConfiguration,
            chatEndpoint: settings.llmEndpoint,
            languageModel: settings.translationModel,
            apiKey: settings.llmApiKey,
            streamingMode: .batch,
            outputMode: outputMode,
            roleCandidates: settings.activeRoleCandidates,
            lockedRole: settings.lockedRole,
            inputMethodRequestID: inputMethodRequestID
        )
        sessionOutputMode = nil
        transcriptionTask?.cancel()
        transcriptionTask = Task {
            defer { transcriptionTask = nil }
            await processRecordingSnapshot(snapshot)
        }
    }

    /// One line per VAD pause; ensure each line ends with a sentence terminator.
    private static func polishVoicePipelineSegments(_ segments: [String]) -> String {
        segments
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
            .map { ensureSentenceTerminator($0) }
            .joined(separator: "\n")
    }

    private static func ensureSentenceTerminator(_ text: String) -> String {
        guard !text.isEmpty else { return text }
        let terminators: Set<Character> = ["。", "！", "？", "…", ".", "!", "?", "；", ";"]
        if let last = text.last, terminators.contains(last) {
            return text
        }
        let questionEnds = ["吗", "么", "呢", "吧", "呀"]
        if questionEnds.contains(where: { text.hasSuffix($0) }) {
            return text + "？"
        }
        return text + "。"
    }

    /// Called when Settings turns Voice Pipeline off (or switches to API mode).
    func handleVoicePipelineSettingChanged(enabled: Bool) {
        if !enabled, voicePipelineSessionActive || isStartingVoicePipeline || voicePipeline.isListening {
            // Settings toggle off: stop without forcing paste into a random focus target.
            stopVoicePipeline(deliver: false)
        }
    }

    private func applyVoicePipelineState(_ state: SpeechPipelineState) {
        switch state {
        case .idle:
            // Don't hide a start-failure message that AppState already pinned.
            if case .failed = phase { return }
            phase = .idle
            recordingHUD.hide()
        case .listening, .speechDetected, .speaking:
            // Stay on recording for the whole open session — avoid success↔recording flicker.
            phase = .recording
            recordingHUD.show()
        case .processing:
            phase = .transcribing
            connectionMessage = L10n.t(.phaseTranscribing)
        case let .completed(text):
            applyVoicePipelineCompletedText(text)
            phase = .recording
            recordingHUD.show()
        case let .failed(message):
            // Segment ASR hiccups stay quiet if we are still listening; only pin hard start failures.
            if voicePipeline.isListening {
                connectionMessage = L10n.t(.asrFailed, message)
                phase = .recording
                recordingHUD.show()
            } else {
                failPendingInputMethodRequest(message: message)
                phase = .failed(message)
                connectionMessage = message
                recordingHUD.show()
                Task { @MainActor [weak self] in
                    try? await Task.sleep(for: .milliseconds(2500))
                    guard let self, case .failed = self.phase else { return }
                    self.phase = .idle
                    self.recordingHUD.hide()
                }
            }
        }
    }

    private func applyVoicePipelineLivePartial(_ text: String) {
        let live = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let committed = lastTranscript.trimmingCharacters(in: .whitespacesAndNewlines)
        stableTranscript = committed
        if live.isEmpty {
            partialTranscript = committed
        } else if committed.isEmpty {
            partialTranscript = live
        } else {
            partialTranscript = committed + "\n" + live
        }
        if !partialTranscript.isEmpty {
            recordingHUD.show()
        }
    }

    private func applyVoicePipelineCompletedText(_ text: String) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        if lastTranscript.isEmpty {
            lastTranscript = trimmed
        } else if !lastTranscript.hasSuffix(trimmed) {
            lastTranscript += "\n" + trimmed
        }
        partialTranscript = lastTranscript
        stableTranscript = lastTranscript
        let n = voicePipeline.segmentTexts.count
        connectionMessage = n > 0
            ? "\(L10n.t(.stageTranscribing)) \(n) · \(L10n.t(.hudListening))"
            : L10n.t(.hudListening)
        recordingHUD.show()
    }

    func beginRecording(outputMode: RecordingOutputMode? = nil) async {
        guard !isStartingRecording, !installingUpdate else { return }
        if case .recording = phase { return }

        isStartingRecording = true
        defer { isStartingRecording = false }

        switch phase {
        case .finalizing, .transcribing, .structuring, .translating, .optimizing, .routing:
            // Latest-only: drop in-flight inference and any expired snapshot.
            processingGeneration += 1
            transcriptionTask?.cancel()
            transcriptionTask = nil
            streamingSession?.cancel()
            streamingSession = nil
            if stageTiming.hasActiveSession {
                stageTiming.finishSession(outcome: .superseded, message: L10n.t(.supersededByNewRecording))
            }
        default:
            break
        }

        sessionOutputMode = outputMode

        capturePasteTarget()
        do {
            try await recorder.start(
                deviceUID: settings.inputDeviceUID,
                preferredDeviceName: settings.inputDeviceName
            )
            let plan = OutputModePlan(mode: outputMode, capabilities: settings.outputModeCapabilities)
            stageTiming.beginSession(promptTarget: plan.promptTargetLabel)
            stageTiming.enter(.recording)
            phase = .recording
            activeInputDeviceName = recorder.activeDeviceName
            audioLevel = 0
            audioBands = .silent
            lastTranscript = ""
            lastRawTranscript = ""
            partialTranscript = ""
            stableTranscript = ""
            transcriptCopied = false
            resultBanner.hide()
            recordingHUD.show()
            playStartChimeIfSafe()

            // Always run live captions while recording (subtitle UX), regardless of finalization mode.
            partialTranscript = ""
            let session = StreamingTranscriptionSession(
                onUpdate: { [weak self] accumulator in
                    self?.publishAccumulator(accumulator)
                },
                onFirstPartial: { [weak self] in
                    self?.stageTiming.markFirstPartial()
                },
                onUsage: { [weak self] usage in
                    guard let self else { return }
                    self.tokenUsage.record(
                        usage,
                        stage: .transcription,
                        model: self.settings.configuration.model
                    )
                }
            )
            streamingSession = session
            if settings.asrBackend == .api {
                let wsURL = settings.streamingMode == .duplexStreaming
                    ? URL(string: settings.streamingWSURL)
                    : nil
                await session.open(
                    configuration: settings.configuration,
                    streamingWSURL: wsURL
                )
            } else {
                await session.openLocal(configuration: settings.configuration)
            }
        } catch {
            recorder.cancel()
            activeInputDeviceName = ""
            sessionOutputMode = nil
            phase = .failed(error.localizedDescription)
            recordingHUD.hide()
        }
    }

    func finishRecording() {
        guard phase == .recording else { return }
        capturePasteTarget()
        do {
            let wav = try recorder.stop()
            activeInputDeviceName = ""
            audioLevel = 0
            audioBands = .silent
            processingGeneration += 1
            let mode = settings.streamingMode
            let outputMode = sessionOutputMode
            let plan = OutputModePlan(mode: outputMode, capabilities: settings.outputModeCapabilities)
            let streamingMode = settings.asrBackend == .api ? mode : .batch
            let plannedTargetLanguages = plan.targetLanguages(fallback: settings.effectiveTargetLanguages)
            let snapshot = ProcessingSnapshot(
                wav: wav,
                transcript: nil,
                generation: processingGeneration,
                configuration: settings.configuration,
                targetLanguages: plannedTargetLanguages,
                includeOriginal: plan.includeOriginal
                    && (settings.includeOriginalOutput || plannedTargetLanguages.isEmpty),
                promptOptimizeEnabled: plan.promptOptimize,
                structuredOutputEnabled: plan.structuredOutput,
                structuredEmojiEnabled: settings.structuredEmojiEnabled,
                structureIntensity: settings.structureIntensity,
                smartRouteEnabled: plan.smartRoute,
                translationConfiguration: settings.translationConfiguration,
                promptOptimizeConfiguration: settings.promptOptimizeConfiguration,
                smartRouteConfiguration: settings.smartRouteConfiguration,
                chatEndpoint: settings.llmEndpoint,
                languageModel: settings.translationModel,
                apiKey: settings.llmApiKey,
                streamingMode: streamingMode,
                outputMode: outputMode,
                roleCandidates: settings.activeRoleCandidates,
                lockedRole: settings.lockedRole,
                inputMethodRequestID: inputMethodRequestID
            )
            transcriptionTask?.cancel()
            transcriptionTask = Task {
                defer { transcriptionTask = nil }
                await processRecordingSnapshot(snapshot)
            }
        } catch {
            streamingSession?.cancel()
            streamingSession = nil
            activeInputDeviceName = ""
            sessionOutputMode = nil
            stageTiming.finishSession(outcome: .failed, message: error.localizedDescription)
            phase = .failed(error.localizedDescription)
            recordingHUD.hide()
        }
    }

    private func processRecordingSnapshot(_ snapshot: ProcessingSnapshot) async {
        // Expired audio snapshots are discarded immediately.
        guard snapshot.generation == processingGeneration else { return }
        do {
            let transcript: String
            if let ready = snapshot.transcript?.trimmingCharacters(in: .whitespacesAndNewlines),
               !ready.isEmpty {
                // Voice Pipeline (or other pre-ASR paths): skip recognition, run post rules only.
                transcript = ready
                publishFinalTranscript(transcript)
            } else {
            switch snapshot.streamingMode {
            case .duplexStreaming:
                stageTiming.enter(.finalizing)
                phase = .finalizing
                if let session = streamingSession {
                    transcript = try await session.finish(finalWAV: snapshot.wav)
                    streamingSession = nil
                } else if let wav = snapshot.wav {
                    // Session failed to open — fall back to batch on the captured WAV.
                    transcript = try await client.transcribe(
                        wav: wav,
                        configuration: snapshot.configuration,
                        onUsage: usageRecorder(stage: .transcription, model: snapshot.configuration.model)
                    )
                } else {
                    throw TranscriptionError.invalidResponse
                }
                publishFinalTranscript(transcript)

            case .sseResult:
                // Live captions already ran during recording; finalize on full WAV (+ SSE if available).
                await streamingSession?.cancelAndWait()
                streamingSession = nil
                stageTiming.enter(.transcribing)
                phase = .transcribing
                guard let wav = snapshot.wav else { throw TranscriptionError.invalidResponse }
                transcript = try await client.transcribe(
                    wav: wav,
                    configuration: snapshot.configuration,
                    streamResults: true,
                    onEvent: { [weak self] event in
                        Task { @MainActor in
                            self?.handleTranscriptionEvent(event, generation: snapshot.generation)
                        }
                    },
                    onUsage: usageRecorder(stage: .transcription, model: snapshot.configuration.model)
                )
                publishFinalTranscript(transcript)

            case .batch:
                await streamingSession?.cancelAndWait()
                streamingSession = nil
                stageTiming.enter(.transcribing)
                phase = .transcribing
                guard let wav = snapshot.wav else { throw TranscriptionError.invalidResponse }
                transcript = try await client.transcribe(
                    wav: wav,
                    configuration: snapshot.configuration,
                    onUsage: usageRecorder(stage: .transcription, model: snapshot.configuration.model)
                )
                publishFinalTranscript(transcript)
            }
            } // end ASR branch

            try Task.checkCancellation()
            guard snapshot.generation == processingGeneration else { return }

            // Pipeline: ASR → smart route | (optional structure) → (prompt optimize XOR translate)
            lastRawTranscript = transcript
            var resolvedRole = snapshot.lockedRole
            if resolvedRole == nil, !snapshot.roleCandidates.isEmpty, settings.llmFeaturesAvailable {
                if snapshot.roleCandidates.count == 1 {
                    resolvedRole = snapshot.roleCandidates[0]
                    settings.lockRole(resolvedRole)
                } else {
                    stageTiming.enter(.structuring, detail: "判定角色")
                    phase = .structuring
                    do {
                        let resolution = try await roleResolver.resolve(
                            text: transcript,
                            candidates: snapshot.roleCandidates,
                            endpoint: snapshot.chatEndpoint,
                            model: snapshot.languageModel,
                            apiKey: snapshot.apiKey
                        )
                        try Task.checkCancellation()
                        guard snapshot.generation == processingGeneration else { return }
                        resolvedRole = snapshot.roleCandidates.first { $0.id == resolution.roleID }
                        if let resolvedRole {
                            // Only lock a role that is still selected in the live settings.
                            if settings.candidateRoleIDs.contains(resolvedRole.id) {
                                settings.lockRole(resolvedRole)
                            }
                            connectionMessage = "角色已判定：\(resolvedRole.name)"
                        }
                    } catch {
                        connectionMessage = "角色判定未完成，已按原工作流处理。"
                    }
                }
            }
            let roleContext = SharedCorrectionLexicon.appendingCorrectionContext(
                to: resolvedRole?.contextPrompt ?? "",
                block: SharedCorrectionLexicon.shared.correctionPromptBlock()
            )
            let translationConfiguration = Self.applyingRole(snapshot.translationConfiguration, context: roleContext)
            let promptOptimizeConfiguration = Self.applyingRole(snapshot.promptOptimizeConfiguration, context: roleContext)
            let smartRouteConfiguration = Self.applyingRole(snapshot.smartRouteConfiguration, context: roleContext)
            var working = transcript
            var output = working

            if snapshot.smartRouteEnabled {
                stageTiming.enter(.optimizing, detail: "智能路由")
                phase = .routing
                output = try await translator.translate(
                    text: transcript,
                    configuration: smartRouteConfiguration,
                    onUsage: usageRecorder(
                        stage: .promptOptimization,
                        model: smartRouteConfiguration.model
                    )
                )
                try Task.checkCancellation()
                guard snapshot.generation == processingGeneration else { return }
            } else {
            // Hotkey modes set structured/prompt flags on the snapshot; when both settings
            // toggles are on without a hotkey, skip structure while compiling (IR owns cleanup).
            let runStructure = snapshot.structuredOutputEnabled
                && !snapshot.promptOptimizeEnabled
            if runStructure {
                stageTiming.enter(.structuring)
                phase = .structuring
                let formatConfig = SemanticFormatterConfiguration(
                    endpoint: snapshot.chatEndpoint,
                    model: snapshot.languageModel,
                    apiKey: snapshot.apiKey,
                    mode: SemanticFormatter.resolveMode(
                        for: transcript,
                        intensity: snapshot.structureIntensity
                    ),
                    customSystemPrompt: translationConfiguration.customSystemPrompt,
                    roleContextPrompt: roleContext,
                    // Keep the cleaned source in its original language. Translations run afterward.
                    outputLanguageDirective: nil,
                    useEmoji: snapshot.structuredEmojiEnabled
                )
                working = try await formatter.format(
                    text: transcript,
                    configuration: formatConfig,
                    onUsage: usageRecorder(stage: .structuring, model: formatConfig.model)
                )
                try Task.checkCancellation()
                guard snapshot.generation == processingGeneration else { return }
            }

            output = working
            if snapshot.promptOptimizeEnabled {
                stageTiming.enter(.optimizing, detail: promptOptimizeConfiguration.promptTarget.label)
                phase = .optimizing
                output = try await translator.translate(
                    text: working,
                    configuration: promptOptimizeConfiguration,
                    onUsage: usageRecorder(
                        stage: .promptOptimization,
                        model: promptOptimizeConfiguration.model
                    )
                )
                try Task.checkCancellation()
                guard snapshot.generation == processingGeneration else { return }
            } else if !snapshot.targetLanguages.isEmpty {
                stageTiming.enter(.translating)
                phase = .translating
                let baseTranslationConfig = translationConfiguration
                var outputSections = snapshot.includeOriginal ? [working] : []
                for language in snapshot.targetLanguages {
                    let activeTranslationConfig = TranslationConfiguration(
                        endpoint: baseTranslationConfig.endpoint,
                        model: baseTranslationConfig.model,
                        targetLanguage: language.promptName,
                        styleHint: language.styleHint,
                            customSystemPrompt: baseTranslationConfig.customSystemPrompt,
                            roleContextPrompt: baseTranslationConfig.roleContextPrompt,
                        apiKey: baseTranslationConfig.apiKey,
                        task: .translate,
                        promptTarget: baseTranslationConfig.promptTarget
                    )
                    var translation = try await translator.translate(
                        text: working,
                        configuration: activeTranslationConfig,
                        onUsage: usageRecorder(
                            stage: .translation, model: activeTranslationConfig.model
                        )
                    )
                    // If the model ignored the target language, force one stricter retry.
                    if !language.outputLooksCompatible(translation) {
                        let retryConfig = TranslationConfiguration(
                            endpoint: activeTranslationConfig.endpoint,
                            model: activeTranslationConfig.model,
                            targetLanguage: activeTranslationConfig.targetLanguage,
                            styleHint: """
                            \(activeTranslationConfig.styleHint)

                            CRITICAL: Write the entire translation in \(language.promptName) only.
                            Do not mention the required language in the output body.
                            """,
                            customSystemPrompt: activeTranslationConfig.customSystemPrompt,
                            roleContextPrompt: activeTranslationConfig.roleContextPrompt,
                            apiKey: activeTranslationConfig.apiKey,
                            task: activeTranslationConfig.task,
                            promptTarget: activeTranslationConfig.promptTarget
                        )
                        translation = try await translator.translate(
                            text: working,
                            configuration: retryConfig,
                            onUsage: usageRecorder(stage: .translation, model: retryConfig.model)
                        )
                    }
                    guard language.outputLooksCompatible(translation) else {
                        throw TranslationError.invalidResponse
                    }
                    try Task.checkCancellation()
                    guard snapshot.generation == processingGeneration else { return }
                    outputSections.append(translation)
                }
                output = outputSections.joined(separator: "\n\n")
            }
            } // end of non-smartRoute else block

            guard snapshot.generation == processingGeneration else { return }
            lastTranscript = output
            // Always stage clipboard so user can paste even if AX/Cmd+V insertion fails.
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(output, forType: .string)
            do {
                stageTiming.enter(.paste)
                if let requestID = snapshot.inputMethodRequestID,
                   let state = inputMethodBridge.load(), state.requestID == requestID {
                    _ = inputMethodBridge.update(.ready, from: state, text: output)
                    if !IsSecureEventInputEnabled(), PersonalVocabulary.shared.enabled {
                        pendingLearning = (requestID, transcript, output)
                    }
                    inputMethodRequestID = nil
                } else if await tryDeliverViaActiveInputMethod(output, targetPID: inputTargetPID) {
                    if !IsSecureEventInputEnabled(), snapshot.generation == processingGeneration {
                        PersonalVocabulary.shared.hear(transcript, delivered: output)
                    }
                } else {
                    _ = try await PasteService.insert(output, into: inputTargetPID)
                    if !IsSecureEventInputEnabled(), snapshot.generation == processingGeneration {
                        PersonalVocabulary.shared.hear(transcript, delivered: output)
                    }
                }
                stageTiming.finishSession(outcome: .success)
                phase = .success(output)
                NSSound(named: "Pop")?.play()
                try? await Task.sleep(for: .milliseconds(450))
            } catch {
                guard snapshot.generation == processingGeneration else { return }
                reportPasteFailure(error, reformat: false)
                try? await Task.sleep(for: .milliseconds(650))
            }
            recordingHUD.hide()
            resultBanner.show(text: output)
            sessionOutputMode = nil
        } catch {
            guard snapshot.generation == processingGeneration else { return }
            streamingSession?.cancel()
            streamingSession = nil
            let cancelled = error is CancellationError
            stageTiming.finishSession(
                outcome: cancelled ? .cancelled : .failed,
                message: cancelled ? L10n.t(.cancelled) : error.localizedDescription
            )
                phase = .failed(cancelled ? L10n.t(.cancelledPeriod) : error.localizedDescription)
            try? await Task.sleep(for: .milliseconds(400))
            recordingHUD.hide()
            sessionOutputMode = nil
        }
    }

    private func usageRecorder(
        stage: UsageStage,
        model: String
    ) -> @Sendable (TokenUsage) -> Void {
        { [weak self] usage in
            Task { @MainActor in
                self?.tokenUsage.record(usage, stage: stage, model: model)
            }
        }
    }

    private func handleTranscriptionEvent(_ event: StreamingASREvent, generation: Int) {
        guard generation == processingGeneration else { return }
        switch event {
        case let .partial(text):
            stageTiming.markFirstPartial()
            publishThrottledPartial(stable: stableTranscript, unstable: text)
        case let .stable(text):
            stageTiming.markFirstPartial()
            stableTranscript = text
            publishThrottledPartial(stable: text, unstable: "")
        case let .final(text):
            publishFinalTranscript(text)
        case .usage, .error, .done:
            break
        }
    }

    private func publishAccumulator(_ accumulator: TranscriptAccumulator) {
        let display = accumulator.displayText
        let now = Date()
        // First glyph always publishes; afterwards ~20 Hz — never wait for big jumps.
        if !partialTranscript.isEmpty,
           now.timeIntervalSince(lastPartialPublishAt) < partialPublishInterval,
           display == partialTranscript {
            return
        }
        lastPartialPublishAt = now
        stableTranscript = accumulator.stablePrefix
        partialTranscript = display
        if accumulator.isFinalized {
            stableTranscript = display
        }
    }

    private func publishThrottledPartial(stable: String, unstable: String) {
        var acc = TranscriptAccumulator()
        if !stable.isEmpty { acc.applyStable(stable) }
        acc.applyPartial(unstable)
        publishAccumulator(acc)
    }

    private func publishFinalTranscript(_ text: String) {
        stableTranscript = text
        partialTranscript = text
    }

    func testConnection() {
        let configuration = settings.configuration
        if configuration.backend == .integrated {
            let modelName = localASRModelDisplayName(configuration)
            connectionMessage = L10n.t(.checkingLocalASR)
            capabilityMessage = L10n.t(.localASRFirstUseHint)
            if !isPreparingLocalASRModel {
                localServiceStatus = .checking(L10n.t(.serviceCheckingModel, modelName))
            }
            Task {
                do {
                    let resolvedPath = try await NativeASRClient.shared.checkRuntime(configuration: configuration)
                    if configuration.integratedEngine == .qwen3MLX,
                       let path = resolvedPath,
                       settings.integratedASRModelPath != path {
                        settings.integratedASRModelPath = path
                    }
                    connectionMessage = L10n.t(.localASRReady)
                    localServiceStatus = .ready(modelName)
                    capabilityMessage = L10n.t(.serviceReadyDetail, modelName)
                } catch {
                    connectionMessage = L10n.t(.localASRCheckFailed, error.localizedDescription)
                    localServiceStatus = .failed(error.localizedDescription)
                    let caps = await OMLXCapabilityProbe.probe(configuration: configuration)
                    lastCapabilities = caps
                    capabilityMessage = caps.summary
                }
            }
            return
        }

        connectionMessage = L10n.t(.connectingASRAPI)
        capabilityMessage = L10n.t(.probingStreaming)
        Task {
            do {
                try await client.checkServer(configuration: configuration)
                connectionMessage = Self.appendingCleartextWarning(
                    to: L10n.t(.asrConnectOK), endpoints: [configuration.endpoint]
                )
            } catch {
                connectionMessage = L10n.t(.asrConnectFailed, error.localizedDescription)
            }
            let caps = await OMLXCapabilityProbe.probe(configuration: configuration)
            lastCapabilities = caps
            capabilityMessage = caps.summary
        }
    }

    /// Surface clear-text transport for endpoints that would carry audio or transcripts
    /// unencrypted. This fires even without an API key, where `EndpointSecurity`
    /// deliberately still allows the request.
    private static func appendingCleartextWarning(
        to message: String,
        endpoints: [String]
    ) -> String {
        let exposed = endpoints.contains { EndpointSecurity.isCleartextRemote(endpoint: $0) }
        guard exposed else { return message }
        return "\(message) · \(L10n.t(.cleartextEndpointWarning))"
    }

    func bootstrapLocalServicesIfNeeded() {
        guard settings.asrBackend == .integrated else {
            localServiceStatus = .idle
            return
        }
        prepareLocalASRModel(automatic: true)
    }

    func handleASRConfigurationChanged() {
        asrConfigChangeTask?.cancel()
        asrConfigChangeTask = nil
        bootstrapTask?.cancel()
        bootstrapTask = nil
        localASRPreparationTask?.cancel()
        localASRPreparationTask = nil
        localASRPreparationID = UUID()
        isPreparingLocalASRModel = false

        if voicePipelineSessionActive || voicePipeline.isListening || isStartingVoicePipeline {
            stopVoicePipeline(deliver: false)
        } else if phase.isBusy {
            cancelActiveSession()
        }

        let targetBackend = settings.asrBackend
        let keepEngine: IntegratedASREngine? = targetBackend == .integrated ? settings.integratedASREngine : nil
        if targetBackend != .integrated {
            localServiceStatus = .idle
        }
        asrConfigChangeTask = Task { @MainActor [weak self] in
            await NativeASRClient.shared.cancelPreparation()
            await NativeASRClient.shared.unloadInactiveModels(keeping: keepEngine)
            guard !Task.isCancelled, let self else { return }
            self.asrConfigChangeTask = nil
            if targetBackend == .integrated {
                self.bootstrapLocalServicesIfNeeded()
            } else {
                self.localServiceStatus = .idle
            }
        }
    }

    func prepareLocalASRModel(automatic: Bool = false) {
        let configuration = settings.configuration
        guard configuration.backend == .integrated else {
            if !automatic {
                connectionMessage = L10n.t(.apiNoLocalModel)
            }
            localServiceStatus = .idle
            return
        }
        guard !isPreparingLocalASRModel else {
            connectionMessage = L10n.t(.preparingLocalASR)
            return
        }
        let modelName = localASRModelDisplayName(configuration)
        let guidance = NativeASRClient.downloadGuidance(configuration: configuration)
        let runID = UUID()
        localASRPreparationID = runID
        isPreparingLocalASRModel = true
        localServiceProgress = nil
        localServiceStatus = .checking(L10n.t(.serviceCheckingModel, modelName))
        connectionMessage = L10n.t(.preparingLocalASR)
        capabilityMessage = L10n.t(.serviceAutoSetupHint, modelName)
        localASRPreparationTask = Task { [weak self] in
            guard let self else { return }
            defer {
                if self.localASRPreparationID == runID {
                    self.isPreparingLocalASRModel = false
                    self.localASRPreparationTask = nil
                }
            }
            do {
                let result = try await NativeASRClient.shared.prepareRuntime(
                    configuration: configuration,
                    onProgressFraction: { [weak self] message, fraction in
                        Task { @MainActor in
                            guard let self, self.localASRPreparationID == runID else { return }
                            self.capabilityMessage = message
                            if let fraction {
                                self.localServiceProgress = fraction
                            }
                            if message.contains("下载") || message.contains("重试") || message.contains("切换") || message.contains("回退") {
                                self.localServiceStatus = .downloading(message)
                            } else if message.contains("加载") || message.contains("预热") || message.contains("分词") || message.contains("校验") || message.contains("解压") {
                                self.localServiceStatus = .installing(message)
                            } else {
                                self.localServiceStatus = .checking(message)
                            }
                        }
                    }
                )
                guard self.localASRPreparationID == runID else { return }
                if let path = result.modelPath,
                   configuration.integratedEngine == .qwen3MLX {
                    self.settings.integratedASRModelPath = path
                }
                self.localServiceProgress = nil
                self.localServiceStatus = .ready(modelName)
                self.connectionMessage = result.message
                self.capabilityMessage = L10n.t(.serviceReadyDetail, modelName)
            } catch is CancellationError {
                guard self.localASRPreparationID == runID else { return }
                self.localServiceProgress = nil
                self.localServiceStatus = .idle
                self.connectionMessage = L10n.t(.cancelled)
            } catch {
                guard self.localASRPreparationID == runID else { return }
                self.localServiceProgress = nil
                self.localServiceStatus = .failed(error.localizedDescription)
                self.connectionMessage = L10n.t(.prepareLocalASRFailed, error.localizedDescription)
                self.capabilityMessage = self.localASRFailureHelp(
                    error: error,
                    guidance: guidance,
                    engine: configuration.integratedEngine
                )
            }
        }
    }

    func cancelLocalASRModelPreparation() {
        guard isPreparingLocalASRModel else { return }
        localASRPreparationID = UUID()
        localASRPreparationTask?.cancel()
        localASRPreparationTask = nil
        isPreparingLocalASRModel = false
        localServiceProgress = nil
        localServiceStatus = .idle
        connectionMessage = L10n.t(.cancel)
        Task {
            await NativeASRClient.shared.cancelPreparation()
        }
    }

    private func localASRModelDisplayName(_ configuration: TranscriptionConfiguration) -> String {
        switch configuration.integratedEngine {
        case .senseVoiceOnnx:
            return SenseVoiceModelManifest.displayName
        case .qwen3MLX:
            let repoID = NativeASRClient.effectiveQwenRepoID(configuration)
            return repoID.components(separatedBy: "/").last ?? "Qwen3-ASR"
        case .whisperMLX:
            let model = AppSettings.normalizeWhisperKitModel(configuration.whisperKitModel)
            return "WhisperKit · \(model.isEmpty ? "tiny" : model)"
        }
    }

    func switchToLightweightSenseVoice() {
        settings.asrBackend = .integrated
        settings.integratedASREngine = .senseVoiceOnnx
        handleASRConfigurationChanged()
    }

    private func localASRFailureHelp(
        error: Error,
        guidance: NativeASRDownloadGuidance,
        engine: IntegratedASREngine
    ) -> String {
        if engine == .senseVoiceOnnx {
            return L10n.t(.senseVoiceFailureHint)
        }
        let text = error.localizedDescription.lowercased()
        var lines: [String] = []
        if text.contains("401") || text.contains("403") || text.contains("unauthorized") || text.contains("forbidden") || text.contains("gated") {
            lines.append("Looks like this optional model requires Hugging Face authorization. You can switch to the default SenseVoiceSmall int8 engine with no login required.")
        }
        if text.contains("model load failed") || text.contains("failed to load") || text.contains("runtime init failed") {
            lines.append("模型文件存在但运行时加载失败。请先点「准备模型」修复缓存，或一键改用默认轻量引擎 SenseVoiceSmall int8。")
        }
        lines.append("无需登录推荐：点击「\(L10n.t(.serviceSwitchToSenseVoice))」即可直接离线使用。")
        lines.append("手动下载参考：\(guidance.manualCommand)")
        return lines.joined(separator: "\n")
    }

    private func hfCLIPath() -> String? {
        let candidates = [
            "\(NSHomeDirectory())/Library/Python/3.9/bin/hf",
            "\(NSHomeDirectory())/.local/bin/hf",
            "/opt/homebrew/bin/hf",
            "/usr/local/bin/hf"
        ]
        return candidates.first { FileManager.default.isExecutableFile(atPath: $0) }
    }

    /// Probe translation / Prompt LLM endpoint and confirm the configured model is listed.
    func testLanguageModelConnection() {
        guard settings.llmBackend == .api else {
            connectionMessage = L10n.t(.llmPostProcessOff)
            return
        }
        guard settings.llmFeaturesAvailable else {
            connectionMessage = L10n.t(.configureLLMFirst)
            return
        }
        let configuration = settings.translationConfiguration
        connectionMessage = L10n.t(.connectingTranslation)
        Task {
            do {
                let detail = try await translator.checkServer(configuration: configuration)
                connectionMessage = Self.appendingCleartextWarning(
                    to: detail, endpoints: [configuration.endpoint]
                )
            } catch {
                connectionMessage = L10n.t(.translationConnectFailed, error.localizedDescription)
            }
        }
    }

    /// Menu-bar probe: ASR + translation model in one pass.
    func testConnections() {
        let asrConfig = settings.configuration
        let llmConfig = settings.translationConfiguration
        connectionMessage = L10n.t(.testingConnections)
        capabilityMessage = asrConfig.backend == .integrated
            ? L10n.t(.checkingNativeASR)
            : L10n.t(.probingStreaming)
        Task {
            var parts: [String] = []
            do {
                try await client.checkServer(configuration: asrConfig)
                parts.append(asrConfig.backend == .integrated ? L10n.t(.localASROK) : L10n.t(.asrAPIOK))
            } catch {
                parts.append(L10n.t(.asrFailed, error.localizedDescription))
            }
            do {
                if settings.llmFeaturesAvailable {
                    let detail = try await translator.checkServer(configuration: llmConfig)
                    parts.append(detail)
                } else {
                    parts.append(L10n.t(.llmNotEnabled))
                }
            } catch {
                parts.append(L10n.t(.translationFailed, error.localizedDescription))
            }
            connectionMessage = Self.appendingCleartextWarning(
                to: parts.joined(separator: " · "),
                endpoints: [
                    asrConfig.backend == .api ? asrConfig.endpoint : "",
                    settings.llmFeaturesAvailable ? llmConfig.endpoint : "",
                ]
            )
            let caps = await OMLXCapabilityProbe.probe(configuration: asrConfig)
            lastCapabilities = caps
            capabilityMessage = caps.summary
        }
    }

    func copyLastTranscript() {
        guard !lastTranscript.isEmpty else { return }
        writeTranscriptToPasteboard(lastTranscript)
    }

    /// Copy whatever the HUD is currently showing (live partial text during
    /// recording / 收敛 / 转写 / 整理). Falls back to the last finished transcript.
    func copyPartialTranscript() {
        let live = partialTranscript.trimmingCharacters(in: .whitespacesAndNewlines)
        let finished = lastTranscript.trimmingCharacters(in: .whitespacesAndNewlines)
        let text = live.isEmpty ? finished : live
        guard !text.isEmpty else { return }
        writeTranscriptToPasteboard(text)
    }

    private func writeTranscriptToPasteboard(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        transcriptCopied = true
        Task {
            try? await Task.sleep(for: .seconds(0.8))
            transcriptCopied = false
        }
    }

    /// Re-run semantic formatter on the latest successful text (no new ASR).
    func reformatLastTranscript() {
        let source = (lastRawTranscript.isEmpty ? lastTranscript : lastRawTranscript)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !source.isEmpty else { return }
        switch phase {
        case .recording, .finalizing, .transcribing, .structuring, .translating, .optimizing, .routing:
            return
        default:
            break
        }
        guard settings.llmFeaturesAvailable else {
            connectionMessage = L10n.t(.enableLLMInSettings)
            return
        }

        processingGeneration += 1
        let generation = processingGeneration
        transcriptionTask?.cancel()
        transcriptionTask = Task {
            defer { transcriptionTask = nil }
            resultBanner.hide()
            stageTiming.beginSession(promptTarget: nil)
            stageTiming.enter(.structuring)
            phase = .structuring
            recordingHUD.show()
            do {
                let formatConfig = settings.semanticFormatterConfiguration(for: source)
                let output = try await formatter.format(text: source, configuration: formatConfig)
                try Task.checkCancellation()
                guard generation == processingGeneration else { return }

                lastTranscript = output
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(output, forType: .string)
                do {
                    stageTiming.enter(.paste)
                    if !(await tryDeliverViaActiveInputMethod(output, targetPID: inputTargetPID)) {
                        _ = try await PasteService.insert(output, into: inputTargetPID)
                    }
                    stageTiming.finishSession(outcome: .success)
                    phase = .success(output)
                    NSSound(named: "Pop")?.play()
                    try? await Task.sleep(for: .milliseconds(450))
                } catch {
                    guard generation == processingGeneration else { return }
                    reportPasteFailure(error, reformat: true)
                    try? await Task.sleep(for: .milliseconds(650))
                }
                recordingHUD.hide()
                resultBanner.show(text: output)
            } catch {
                guard generation == processingGeneration else { return }
                let cancelled = error is CancellationError
                stageTiming.finishSession(
                    outcome: cancelled ? .cancelled : .failed,
                    message: cancelled ? L10n.t(.cancelled) : error.localizedDescription
                )
                phase = .failed(cancelled ? L10n.t(.cancelledPeriod) : error.localizedDescription)
                try? await Task.sleep(for: .milliseconds(400))
                recordingHUD.hide()
            }
        }
    }

    /// Select a role from the result banner, then reprocess the saved raw ASR text.
    func rerunLastTranscript(using role: RoleProfile?) {
        settings.lockRole(role)
        reformatLastTranscript()
    }

    /// Abort recording or any in-flight pipeline stage without producing output.
    func cancelActiveSession() {
        if voicePipelineSessionActive
            || voicePipeline.isListening
            || isStartingVoicePipeline
            || {
                if case .failed = voicePipeline.state { return true }
                return false
            }() {
            stopVoicePipeline(deliver: !isStartingVoicePipeline && voicePipeline.isListening)
            return
        }
        switch phase {
        case .recording:
            processingGeneration += 1
            transcriptionTask?.cancel()
            transcriptionTask = nil
            streamingSession?.cancel()
            streamingSession = nil
            recorder.cancel()
            activeInputDeviceName = ""
            audioLevel = 0
            audioBands = .silent
            partialTranscript = ""
            stableTranscript = ""
            sessionOutputMode = nil
            failPendingInputMethodRequest(message: L10n.t(.cancelled))
            if stageTiming.hasActiveSession {
                stageTiming.finishSession(outcome: .cancelled, message: L10n.t(.cancelled))
            }
            phase = .idle
            recordingHUD.hide()
        case .finalizing, .transcribing, .structuring, .translating, .optimizing, .routing:
            cancelTranscription()
        default:
            failPendingInputMethodRequest(message: L10n.t(.cancelled))
            phase = .idle
            recordingHUD.hide()
        }
    }

    func cancelTranscription() {
        guard phase == .finalizing
            || phase == .transcribing
            || phase == .structuring
            || phase == .translating
            || phase == .optimizing
            || phase == .routing else { return }
        processingGeneration += 1
        transcriptionTask?.cancel()
        transcriptionTask = nil
        streamingSession?.cancel()
        streamingSession = nil
        failPendingInputMethodRequest(message: L10n.t(.cancelled))
        stageTiming.finishSession(outcome: .cancelled, message: L10n.t(.cancelled))
        phase = .failed(L10n.t(.cancelledPeriod))
        recordingHUD.hide()
    }

    func setLaunchAtLogin(_ enabled: Bool) {
        do {
            if enabled {
                if SMAppService.mainApp.status != .enabled {
                    try SMAppService.mainApp.register()
                }
            } else if SMAppService.mainApp.status != .notRegistered {
                try SMAppService.mainApp.unregister()
            }

            settings.launchAtLogin = enabled
            launchAtLoginEnabled = SMAppService.mainApp.status == .enabled
            if enabled && !launchAtLoginEnabled {
                launchAtLoginMessage = L10n.t(.launchAtLoginNeedAllow)
            } else {
                launchAtLoginMessage = enabled ? L10n.t(.launchAtLoginOn) : L10n.t(.launchAtLoginOff)
            }
        } catch {
            launchAtLoginEnabled = SMAppService.mainApp.status == .enabled
            launchAtLoginMessage = L10n.t(.launchAtLoginFailed, error.localizedDescription)
        }
    }

    private func reportPasteFailure(_ error: Error, reformat: Bool) {
        let reason = (error as? PasteError)?.localizedDescription
            ?? L10n.t(reformat ? .reformatPasteFailed : .pasteFailedNoFocus)
        stageTiming.finishSession(outcome: .failed, message: reason)
        refreshPasteAccess()
        phase = .failed(L10n.t(reformat ? .reformatPasteFailedDetail : .pasteFailedDetail, reason))
    }

    func refreshPasteAccess() {
        let current = PasteService.access()
        if current != pasteAccess { pasteAccess = current }
    }

    func requestPermissions() {
        refreshPasteAccess()
        if !pasteAccess.canInsert { PasteService.promptIfNeeded() }
        Task { @MainActor in
            guard !isStartingRecording, phase != .recording else { return }
            isStartingRecording = true
            defer { isStartingRecording = false }
            do {
                try await recorder.start(
                    deviceUID: settings.inputDeviceUID,
                    preferredDeviceName: settings.inputDeviceName
                )
                recorder.cancel()
            } catch {
                recorder.cancel()
                phase = .failed(error.localizedDescription)
            }
        }
    }

    private static func applyingRole(
        _ configuration: TranslationConfiguration,
        context: String
    ) -> TranslationConfiguration {
        var result = configuration
        result.roleContextPrompt = context
        return result
    }
}
