import AVFoundation
import CoreAudio
import Foundation
import ObjCExceptionCatcher

enum AudioCaptureServiceError: LocalizedError {
    case microphoneDenied
    case invalidInputFormat(device: String)
    case tapInstallFailed(device: String)

    var errorDescription: String? {
        switch self {
        case .microphoneDenied: L10n.t(.errMicrophoneDenied)
        case let .invalidInputFormat(device): L10n.t(.errInvalidInputFormat, device)
        case let .tapInstallFailed(device): L10n.t(.errTapInstallFailed, device)
        }
    }
}

/// Continuous AVAudioEngine capture that streams 16 kHz mono Float frames (no full-session buffer).
final class AudioCaptureService: @unchecked Sendable {
    /// Called off the audio tap thread, in capture order, with 16 kHz mono samples and RMS.
    /// Assign before `start()`; the handlers are snapshotted when a session begins.
    var onSamples: (([Float], Float) -> Void)?
    var onLevel: ((Float) -> Void)?
    var onBands: ((AudioBands) -> Void)?

    private var engine = AVAudioEngine()
    private let sessionLock = NSLock()
    /// Guards cancellation state only — never held across AVAudioEngine or CoreAudio HAL calls.
    private let cancelLock = NSLock()
    private var cancelGeneration: UInt64 = 0
    private let teardownQueue = DispatchQueue(
        label: "app.vibevoice.oss.pipeline-teardown",
        qos: .userInitiated
    )

    /// Owns `converter` and the handler snapshot.
    ///
    /// The tap runs on a real-time audio thread. Taking `sessionLock` there meant the
    /// render thread could block behind `start()` / `stop()`, which hold that lock
    /// across HAL device binds and `engine.start()` — long enough to miss the render
    /// deadline and drop audio. Serial dispatch keeps frame ordering without it.
    private let processingQueue = DispatchQueue(
        label: "app.vibevoice.oss.pipeline-capture",
        qos: .userInitiated
    )
    private var converter = AudioFormatConverter()
    private var activeHandlers = Handlers()
    private var sampleRate: Double = 48_000

    private struct Handlers {
        var samples: (([Float], Float) -> Void)?
        var level: ((Float) -> Void)?
        var bands: ((AudioBands) -> Void)?
    }
    private(set) var activeDeviceName = "系统默认麦克风"
    private(set) var hardwareSampleRate: Double = 48_000
    private let voiceProcessing = AppleVoiceProcessingService()
    private var preferVoiceProcessing = true
    private var isTapInstalled = false
    private weak var tapNode: AVAudioNode?
    private var routeRestoreGeneration = 0
    /// System default input from before this session repointed it.
    private var preservedInputDeviceID: AudioDeviceID?
    /// Selected mic for the active session — re-pinned after every output-route restore.
    private var sessionInputDevice: AudioInputDevice?
    private var engineGeneration = 0
    private var boundDeviceID: AudioDeviceID?

    /// Capture-liveness state, read by the watchdog from its own queue and written by
    /// `process()` on `processingQueue`. Never held while taking `sessionLock`.
    private let flowLock = NSLock()
    private var lastBufferAt: CFAbsoluteTime = 0
    private var lastNonZeroBufferAt: CFAbsoluteTime = 0
    private var captureIsLive = false
    private var isRecovering = false
    private var recoveryCount = 0
    private var zeroStreamRecoveryCount = 0
    private var activeStartToken: UInt64 = 0

    private let watchdogQueue = DispatchQueue(label: "app.vibevoice.oss.pipeline-watchdog")
    private var watchdog: DispatchSourceTimer?
    private var configurationObserver: NSObjectProtocol?

    private static let stallTimeout: CFAbsoluteTime = 0.45
    private static let zeroSignalTimeout: CFAbsoluteTime = 1.5
    private static let watchdogInterval: TimeInterval = 0.15
    private static let maxRecoveries = 12
    private static let maxZeroSignalRecoveries = 2

    init() {
        AudioInputDevices.ensureDeviceChangeSubscription()
        configurationObserver = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange,
            object: nil,
            queue: nil
        ) { [weak self] note in
            guard let self else { return }
            if self.sessionLock.try() {
                let isCurrentEngine = note.object == nil || (note.object as AnyObject?) === self.engine
                self.sessionLock.unlock()
                guard isCurrentEngine else { return }
            }
            SpeechPipelineLog.capture.notice("pipeline engine configuration changed")
            self.checkCaptureFlow()
            self.watchdogQueue.asyncAfter(deadline: .now() + 0.3) { [weak self] in
                self?.checkCaptureFlow()
            }
        }
    }

    deinit {
        if let configurationObserver {
            NotificationCenter.default.removeObserver(configurationObserver)
        }
        watchdog?.cancel()
    }

    var isVoiceProcessingEnabled: Bool { voiceProcessing.isEnabled }
    var voiceProcessingError: String? { voiceProcessing.lastErrorDescription }

    private func isStartActive(_ token: UInt64) -> Bool {
        cancelLock.withLock { cancelGeneration == token }
    }

    func start(
        deviceUID: String = "",
        preferredDeviceName: String = "",
        enableVoiceProcessing: Bool = true
    ) async throws {
        preferVoiceProcessing = enableVoiceProcessing
        AudioInputDevices.ensureDeviceChangeSubscription()
        guard await requestMicrophoneAccess() else {
            throw AudioCaptureServiceError.microphoneDenied
        }

        let startToken = cancelLock.withLock {
            cancelGeneration &+= 1
            return cancelGeneration
        }
        let requestedName = deviceUID.isEmpty
            ? "系统默认麦克风"
            : (preferredDeviceName.isEmpty ? deviceUID : preferredDeviceName)

        // Same stale-HAL defense as AudioRecorder: re-resolve a live AudioDeviceID
        // on each attempt and retry binds that hit a dead handle after USB replug.
        var lastError: Error?
        for attempt in 0..<3 {
            if !isStartActive(startToken) {
                throw CancellationError()
            }
            if attempt > 0 {
                try? await Task.sleep(for: .milliseconds(300))
                if !isStartActive(startToken) {
                    throw CancellationError()
                }
            }
            guard let device = AudioInputDevices.resolveLive(uid: deviceUID, preferredName: preferredDeviceName) else {
                lastError = AudioInputDeviceError.unavailable(requestedName)
                continue
            }
            do {
                try await startSession(device: device, startToken: startToken)
                return
            } catch {
                lastError = error
                sessionLock.withLock { tearDownEngineLocked() }
                if !isStartActive(startToken) || error is CancellationError {
                    break
                }
            }
        }
        restoreSystemInputRoute()
        throw lastError ?? AudioInputDeviceError.unavailable(requestedName)
    }

    /// Put the system default input back where the user had it. Listening in this app
    /// should not decide which microphone every other app records from afterwards.
    private func restoreSystemInputRoute() {
        let preserved: AudioDeviceID? = sessionLock.withLock {
            defer { preservedInputDeviceID = nil }
            return preservedInputDeviceID
        }
        AudioInputDevices.restoreInputRoute(preserved)
    }

    private func startSession(device: AudioInputDevice, startToken: UInt64) async throws {
        guard isStartActive(startToken) else { throw CancellationError() }
        let preservedOutput = AudioInputDevices.captureOutputRoute()
        let currentDefault = AudioInputDevices.defaultInputDeviceID()
        let needsDefaultSwitch = currentDefault != device.id
        flowLock.withLock {
            recoveryCount = 0
            zeroStreamRecoveryCount = 0
            activeStartToken = startToken
        }
        // Only on the first switch of a session — a retry must not record the device we
        // just selected ourselves as the one to put back.
        sessionLock.withLock {
            if needsDefaultSwitch && preservedInputDeviceID == nil {
                preservedInputDeviceID = currentDefault
            }
            sessionInputDevice = device
        }
        if needsDefaultSwitch {
            _ = AudioInputDevices.setDefaultInputDevice(device.id)
            // Restoring headphones can flip a BT mic back to the built-in default — re-pin.
            reassertSessionInput(afterOutputRestore: preservedOutput)
        }

        try await activateEngine(
            device: device,
            preservedOutput: preservedOutput,
            startToken: startToken,
            needsDefaultSwitch: needsDefaultSwitch
        )
    }

    private func activateEngine(
        device: AudioInputDevice,
        preservedOutput: AudioOutputRouteSnapshot,
        startToken: UInt64,
        needsDefaultSwitch: Bool
    ) async throws {
        let generation: Int = try sessionLock.withLock {
            guard isStartActive(startToken) else { throw CancellationError() }
            tearDownEngineLocked()
            try bindInputDeviceLocked(device)
            activeDeviceName = device.name
            return engineGeneration
        }

        let hwFormat = try await waitForValidHardwareFormat(
            deviceName: device.name,
            expectedGeneration: generation
        )
        guard isStartActive(startToken) else { throw CancellationError() }

        try sessionLock.withLock {
            guard isStartActive(startToken) else { throw CancellationError() }
            guard generation == engineGeneration, sessionInputDevice != nil else {
                throw AudioCaptureServiceError.invalidInputFormat(device: device.name)
            }
            try bindInputDeviceLocked(device)

            let input = engine.inputNode
            if preferVoiceProcessing {
                _ = voiceProcessing.enable(on: input)
            }

            let liveHW = input.inputFormat(forBus: 0)
            let hardware = Self.isValidCaptureFormat(liveHW) ? liveHW : hwFormat
            guard Self.isValidCaptureFormat(hardware) else {
                throw AudioCaptureServiceError.invalidInputFormat(device: device.name)
            }

            sampleRate = hardware.sampleRate
            hardwareSampleRate = hardware.sampleRate
            try installCaptureTapLocked(hardware: hardware, deviceName: device.name)

            // After the tap, because it settles on the rate the tap was accepted at.
            // The engine is not running yet, so no buffer can arrive mid-reset.
            let configuredRate = sampleRate
            let handlers = Handlers(samples: onSamples, level: onLevel, bands: onBands)
            processingQueue.sync {
                activeHandlers = handlers
                converter.reset(inputSampleRate: configuredRate)
            }

            do {
                engine.prepare()
                try engine.start()
            } catch {
                tearDownEngineLocked()
                throw error
            }

            guard isStartActive(startToken) else {
                tearDownEngineLocked()
                throw CancellationError()
            }

            beginFlowTrackingLocked(startToken: startToken)

            if needsDefaultSwitch {
                // engine.start() often rebinds the AU to the system default — force the
                // Settings selection again, then put headphones back without losing the mic.
                try bindInputDeviceLocked(device)
                reassertSessionInputLocked(afterOutputRestore: preservedOutput)
                routeRestoreGeneration += 1
                let restoreGeneration = routeRestoreGeneration
                Task { @MainActor in
                    try? await Task.sleep(for: .milliseconds(350))
                    guard restoreGeneration == self.routeRestoreGeneration else { return }
                    self.reassertSessionInput(afterOutputRestore: preservedOutput)
                }
            }

            SpeechPipelineLog.capture.info(
                "capture started device=\(self.activeDeviceName, privacy: .public) rate=\(self.hardwareSampleRate, format: .fixed(precision: 0)) vp=\(self.voiceProcessing.isEnabled)"
            )
        }
    }

    func stop() {
        let stopToken = cancelLock.withLock {
            cancelGeneration &+= 1
            return cancelGeneration
        }
        // Clear handlers without blocking the caller (often @MainActor).
        processingQueue.async { [weak self] in
            self?.activeHandlers = Handlers()
        }
        // Never block the main thread waiting on sessionLock if startSession() is wedged
        // inside CoreAudio HAL calls.
        if sessionLock.try() {
            tearDownEngineLocked()
            sessionInputDevice = nil
            let preserved = preservedInputDeviceID
            preservedInputDeviceID = nil
            sessionLock.unlock()
            if let preserved {
                teardownQueue.async { [weak self] in
                    guard let self, self.isStartActive(stopToken) else { return }
                    let stillStopped = self.sessionLock.withLock { self.sessionInputDevice == nil }
                    guard stillStopped else { return }
                    AudioInputDevices.restoreInputRoute(preserved)
                }
            }
        } else {
            teardownQueue.async { [weak self] in
                guard let self else { return }
                let preserved: AudioDeviceID? = self.sessionLock.withLock {
                    guard self.isStartActive(stopToken) else { return nil }
                    self.tearDownEngineLocked()
                    self.sessionInputDevice = nil
                    defer { self.preservedInputDeviceID = nil }
                    return self.preservedInputDeviceID
                }
                if let preserved, self.isStartActive(stopToken) {
                    AudioInputDevices.restoreInputRoute(preserved)
                }
            }
        }
        SpeechPipelineLog.capture.info("capture stopped")
    }

    /// Restore headphones/speakers, then immediately re-pin the session mic so a
    /// Bluetooth HFP handshake cannot leave us on the built-in default.
    private func reassertSessionInput(afterOutputRestore snapshot: AudioOutputRouteSnapshot) {
        sessionLock.withLock {
            reassertSessionInputLocked(afterOutputRestore: snapshot)
        }
    }

    private func reassertSessionInputLocked(afterOutputRestore snapshot: AudioOutputRouteSnapshot) {
        _ = AudioInputDevices.restoreOutputRoute(snapshot)
        guard let device = sessionInputDevice else { return }
        if AudioInputDevices.defaultInputDeviceID() != device.id {
            _ = AudioInputDevices.setDefaultInputDevice(device.id)
        }
        if let audioUnit = engine.inputNode.audioUnit {
            let current = AudioInputDevices.currentInputDeviceID(of: audioUnit)
            let needsPin = current == nil || (current != device.id && !AudioInputDevices.isAggregate(deviceID: current!))
            if needsPin {
                _ = try? AudioInputDevices.pinInputDevice(device, on: audioUnit)
                boundDeviceID = device.id
            }
        }
    }

    private func bindInputDeviceLocked(_ device: AudioInputDevice) throws {
        let input = engine.inputNode
        guard let audioUnit = input.audioUnit else {
            throw AudioInputDeviceError.cannotSelect(device.name, -1)
        }
        guard AudioInputDevices.currentInputDeviceID(of: audioUnit) != device.id else {
            boundDeviceID = device.id
            return
        }
        _ = try AudioInputDevices.pinInputDevice(device, on: audioUnit)
        boundDeviceID = device.id
    }

    private func installCaptureTapLocked(hardware: AVAudioFormat, deviceName: String) throws {
        let input = engine.inputNode
        let candidates = Self.tapFormatCandidates(hardware: hardware, input: input)

        for format in candidates {
            if performInstallTap(on: input, format: format) {
                sampleRate = format.sampleRate
                return
            }
        }

        let mixer = AVAudioMixerNode()
        engine.attach(mixer)
        engine.connect(input, to: mixer, format: hardware)
        mixer.outputVolume = 0
        engine.connect(mixer, to: engine.mainMixerNode, format: hardware)
        engine.mainMixerNode.outputVolume = 0

        let mixerTap = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: hardware.sampleRate,
            channels: AVAudioChannelCount(max(1, min(2, Int(hardware.channelCount)))),
            interleaved: false
        )
        guard let mixerTap else {
            tearDownEngineLocked()
            throw AudioCaptureServiceError.tapInstallFailed(device: deviceName)
        }
        guard performInstallTap(on: mixer, format: mixerTap) else {
            tearDownEngineLocked()
            throw AudioCaptureServiceError.tapInstallFailed(device: deviceName)
        }
        sampleRate = mixerTap.sampleRate
    }

    private static func tapFormatCandidates(
        hardware: AVAudioFormat,
        input: AVAudioInputNode
    ) -> [AVAudioFormat] {
        var formats: [AVAudioFormat] = [hardware]
        let output = input.outputFormat(forBus: 0)
        if isValidCaptureFormat(output),
           abs(output.sampleRate - hardware.sampleRate) < 0.5,
           output.channelCount == hardware.channelCount,
           output != hardware {
            formats.append(output)
        }
        return formats
    }

    private func performInstallTap(on node: AVAudioNode, format: AVAudioFormat) -> Bool {
        var tapError: NSError?
        let installed = VVPerformThrowingBlock({
            node.installTap(onBus: 0, bufferSize: 1_024, format: format) { [weak self] buffer, _ in
                self?.handleTap(buffer: buffer)
            }
        }, &tapError)
        if installed {
            tapNode = node
            isTapInstalled = true
            return true
        }
        return false
    }

    /// Tap callback on a real-time audio thread. Downmixes out of the buffer — which the
    /// tap reclaims on return — and defers conversion and delivery to `processingQueue`.
    private func handleTap(buffer: AVAudioPCMBuffer) {
        guard let mono = AudioBufferDownmix.mono(from: buffer) else { return }
        let tapRate = buffer.format.sampleRate
        processingQueue.async { [weak self] in
            self?.process(mono: mono, tapRate: tapRate)
        }
    }

    private func process(mono: [Float], tapRate: Double) {
        dispatchPrecondition(condition: .onQueue(processingQueue))
        let (samples, rms) = converter.convert(mono: mono, tapRate: tapRate)
        guard !samples.isEmpty else { return }
        let peak = samples.reduce(Float.zero) { max($0, abs($1)) }
        let now = CFAbsoluteTimeGetCurrent()
        flowLock.withLock {
            lastBufferAt = now
            if peak > 0 {
                lastNonZeroBufferAt = now
            }
        }

        let decibels = 20 * log10(max(rms, 0.000_01))
        let normalizedLevel = max(0, min(1, (decibels + 52) / 44))
        activeHandlers.level?(normalizedLevel)
        if let bands = activeHandlers.bands {
            bands(AudioBandEstimator.estimate(samples: samples))
        }
        activeHandlers.samples?(samples, rms)
    }

    // MARK: - Stall detection

    private func beginFlowTrackingLocked(startToken: UInt64) {
        let now = CFAbsoluteTimeGetCurrent()
        flowLock.withLock {
            lastBufferAt = now
            lastNonZeroBufferAt = now
            captureIsLive = true
            isRecovering = false
            activeStartToken = startToken
        }

        watchdog?.cancel()
        let timer = DispatchSource.makeTimerSource(queue: watchdogQueue)
        timer.schedule(
            deadline: .now() + Self.stallTimeout,
            repeating: Self.watchdogInterval,
            leeway: .milliseconds(50)
        )
        timer.setEventHandler { [weak self] in
            self?.checkCaptureFlow()
        }
        watchdog = timer
        timer.activate()
    }

    private func endFlowTrackingLocked() {
        watchdog?.cancel()
        watchdog = nil
        flowLock.withLock {
            captureIsLive = false
            lastBufferAt = 0
            lastNonZeroBufferAt = 0
        }
    }

    private func checkCaptureFlow() {
        let engineStopped: Bool
        let deviceDrifted: Bool
        if sessionLock.try() {
            engineStopped = !engine.isRunning
            if let expected = sessionInputDevice,
               let audioUnit = engine.inputNode.audioUnit,
               let current = AudioInputDevices.currentInputDeviceID(of: audioUnit) {
                deviceDrifted = (current != expected.id) && !AudioInputDevices.isAggregate(deviceID: current)
            } else {
                deviceDrifted = false
            }
            sessionLock.unlock()
        } else {
            engineStopped = false
            deviceDrifted = false
        }

        let now = CFAbsoluteTimeGetCurrent()
        let trigger: (gap: CFAbsoluteTime, zeroGap: CFAbsoluteTime, startToken: UInt64, engineStopped: Bool, deviceDrifted: Bool)? = flowLock.withLock {
            guard captureIsLive, !isRecovering, lastBufferAt > 0 else { return nil }
            let gap = now - lastBufferAt
            let zeroGap = lastNonZeroBufferAt > 0 ? (now - lastNonZeroBufferAt) : 0
            let stalled = (gap > Self.stallTimeout || engineStopped || deviceDrifted) && recoveryCount < Self.maxRecoveries
            let deadZeroStream = zeroGap > Self.zeroSignalTimeout && zeroStreamRecoveryCount < Self.maxZeroSignalRecoveries
            guard stalled || deadZeroStream else {
                return nil
            }
            isRecovering = true
            recoveryCount += 1
            if deadZeroStream && !stalled {
                zeroStreamRecoveryCount += 1
            }
            return (gap, zeroGap, activeStartToken, engineStopped, deviceDrifted)
        }
        guard let trigger else { return }

        SpeechPipelineLog.capture.error(
            "pipeline capture stalled gap=\(trigger.gap, format: .fixed(precision: 2))s zeroGap=\(trigger.zeroGap, format: .fixed(precision: 2))s engineStopped=\(trigger.engineStopped) deviceDrifted=\(trigger.deviceDrifted) — restarting"
        )
        Task.detached { [weak self] in
            await self?.restartAfterStall(startToken: trigger.startToken)
        }
    }

    private func restartAfterStall(startToken: UInt64) async {
        var restarted = false
        for attempt in 0..<3 {
            guard isStartActive(startToken) else {
                flowLock.withLock { isRecovering = false }
                return
            }
            if attempt > 0 {
                try? await Task.sleep(for: .milliseconds(250))
                guard isStartActive(startToken) else {
                    flowLock.withLock { isRecovering = false }
                    return
                }
            }
            let device: AudioInputDevice? = sessionLock.withLock { sessionInputDevice }
            guard let device else { break }
            let live = AudioInputDevices.resolveLive(uid: device.uid, preferredName: device.name) ?? device

            do {
                try await activateEngine(
                    device: live,
                    preservedOutput: AudioInputDevices.captureOutputRoute(),
                    startToken: startToken,
                    needsDefaultSwitch: false
                )
                restarted = true
                break
            } catch {
                SpeechPipelineLog.capture.error(
                    "pipeline capture restart attempt \(attempt + 1) failed: \(error.localizedDescription, privacy: .public)"
                )
                sessionLock.withLock { tearDownEngineLocked() }
            }
        }

        if restarted {
            let count = flowLock.withLock { recoveryCount }
            SpeechPipelineLog.capture.notice("pipeline capture restarted (recovery #\(count))")
        } else {
            flowLock.withLock { isRecovering = false }
            SpeechPipelineLog.capture.error("pipeline capture restart gave up")
        }
    }

    private func waitForValidHardwareFormat(
        deviceName: String,
        expectedGeneration: Int
    ) async throws -> AVAudioFormat {
        for attempt in 0..<40 {
            let candidate: AVAudioFormat? = sessionLock.withLock {
                guard expectedGeneration == engineGeneration else { return nil }
                let hardware = engine.inputNode.inputFormat(forBus: 0)
                if Self.isValidCaptureFormat(hardware) {
                    return hardware
                }
                if attempt == 8 || attempt == 20 {
                    _ = engine.inputNode.outputFormat(forBus: 0)
                }
                return nil
            }
            if let candidate { return candidate }
            let cancelled = sessionLock.withLock { expectedGeneration != engineGeneration }
            if cancelled {
                throw AudioCaptureServiceError.invalidInputFormat(device: deviceName)
            }
            try await Task.sleep(for: .milliseconds(25))
        }
        throw AudioCaptureServiceError.invalidInputFormat(device: deviceName)
    }

    private func tearDownEngineLocked() {
        routeRestoreGeneration += 1
        engineGeneration += 1
        boundDeviceID = nil
        endFlowTrackingLocked()
        if engine.isRunning {
            engine.stop()
        }
        if isTapInstalled {
            let node = tapNode ?? engine.inputNode
            voiceProcessing.disable(on: engine.inputNode)
            node.removeTap(onBus: 0)
            isTapInstalled = false
        }
        tapNode = nil
        engine = AVAudioEngine()
    }

    private static func isValidCaptureFormat(_ format: AVAudioFormat) -> Bool {
        format.sampleRate >= 8_000 && format.channelCount >= 1
    }

    private func requestMicrophoneAccess() async -> Bool {
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized:
            return true
        case .notDetermined:
            return await withCheckedContinuation { continuation in
                AVCaptureDevice.requestAccess(for: .audio) { granted in
                    continuation.resume(returning: granted)
                }
            }
        default:
            return false
        }
    }
}
