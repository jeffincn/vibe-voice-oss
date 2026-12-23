import AVFoundation
import CoreAudio
import Foundation
import ObjCExceptionCatcher
import os

enum AudioRecorderLog {
    static let recorder = Logger(subsystem: "app.vibevoice.oss.macos.audio", category: "recorder")
}

enum AudioRecorderError: LocalizedError {
    case microphoneDenied
    case noSamples
    case noAudibleSignal(device: String)
    case invalidInputFormat(device: String)
    case tapInstallFailed(device: String)

    var errorDescription: String? {
        switch self {
        case .microphoneDenied: L10n.t(.errMicrophoneDenied)
        case .noSamples: L10n.t(.errNoSamples)
        case let .noAudibleSignal(device): L10n.t(.errNoAudibleSignal, device)
        case let .invalidInputFormat(device): L10n.t(.errInvalidInputFormat, device)
        case let .tapInstallFailed(device): L10n.t(.errTapInstallFailed, device)
        }
    }
}

final class AudioRecorder: @unchecked Sendable {
    var onLevel: ((Float) -> Void)?
    var onBands: ((AudioBands) -> Void)?
    /// Int16 little-endian PCM frames at 16 kHz mono (≈20–40 ms).
    var onPCMFrame: ((Data) -> Void)?

    private var engine = AVAudioEngine()
    private let sessionLock = NSLock()

    /// Everything past the raw de-interleave runs here.
    ///
    /// The tap closure is called on a real-time audio thread. It used to take a
    /// mutex that `stop()`, `cancel()` and device switching also take on the main
    /// thread, which is a priority inversion: the render thread waits on a
    /// lower-priority thread, misses its deadline, and the audio unit answers with
    /// a dropout. Serial dispatch keeps the ordering the ring logic depends on
    /// while leaving the render thread free.
    private let processingQueue = DispatchQueue(
        label: "app.vibevoice.oss.audio-processing",
        qos: .userInitiated
    )
    /// Snapshot taken when a session starts, so reading a handler on the processing
    /// queue cannot race a reassignment.
    private var activeHandlers = Handlers()
    /// Fallback rate for buffers that arrive with an implausible format.
    private var processingInputRate: Double = 48_000

    private struct Handlers {
        var level: ((Float) -> Void)?
        var bands: ((AudioBands) -> Void)?
        var pcm: ((Data) -> Void)?
    }

    /// Final capture buffer, already downsampled to 16 kHz mono. Owned by `processingQueue`.
    private var samples: [Float] = []
    /// Safety ceiling (~30 min @ 16 kHz) so a forgotten session cannot exhaust memory.
    private let maxFinalSamples = 16_000 * 60 * 30
    private var sampleRate: Double = 48_000
    private(set) var activeDeviceName = "系统默认麦克风"
    private var resampler = StreamingResampler(inputRate: 48_000)
    private var pcmCarry = Data()
    private var smoothedBands = AudioBands.silent
    /// Target frame size: 40 ms @ 16 kHz → 640 samples → 1280 bytes.
    private let pcmFrameBytes = 640 * 2
    /// `removeTap` / second `installTap` both abort if the tap state is wrong — track it.
    private var isTapInstalled = false
    /// Node that currently owns the tap (`inputNode` or an intermediate mixer).
    private weak var tapNode: AVAudioNode?
    private var routeRestoreGeneration = 0
    /// System default input from before this session repointed it.
    private var preservedInputDeviceID: AudioDeviceID?
    /// Selected mic for the active session — re-pinned after every output-route restore.
    private var sessionInputDevice: AudioInputDevice?
    /// Bumped on every tear-down so a delayed start won't installTap on a replaced engine.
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

    private let watchdogQueue = DispatchQueue(label: "app.vibevoice.oss.audio-watchdog")
    private var watchdog: DispatchSourceTimer?
    private var configurationObserver: NSObjectProtocol?

    /// A buffer every ~20–100 ms is normal, so this only trips on a dead IO thread. Kept
    /// short because every millisecond before the restart is audio nobody gets back.
    private static let stallTimeout: CFAbsoluteTime = 0.45
    private static let zeroSignalTimeout: CFAbsoluteTime = 1.5
    private static let watchdogInterval: TimeInterval = 0.15
    /// Enough to ride out a burst of route changes, few enough to stop a rebuild loop.
    private static let maxRecoveries = 12
    private static let maxZeroSignalRecoveries = 2

    init() {
        AudioInputDevices.ensureDeviceChangeSubscription()
        // Logged, not acted on: a configuration change does not always kill the tap, and
        // the watchdog already restarts capture when buffers actually stop arriving.
        configurationObserver = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange,
            object: nil,
            queue: nil
        ) { _ in
            AudioRecorderLog.recorder.notice("engine configuration changed")
        }
    }

    deinit {
        if let configurationObserver {
            NotificationCenter.default.removeObserver(configurationObserver)
        }
        watchdog?.cancel()
    }

    func deviceName(for uid: String, preferredName: String = "") -> String {
        if let resolved = AudioInputDevices.resolve(uid: uid, preferredName: preferredName) {
            return resolved.name
        }
        let trimmed = preferredName.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? "未连接的麦克风" : "\(trimmed)（未连接）"
    }

    func start(deviceUID: String = "", preferredDeviceName: String = "") async throws {
        guard await requestMicrophoneAccess() else {
            throw AudioRecorderError.microphoneDenied
        }

        let requestedName = deviceUID.isEmpty
            ? "系统默认麦克风"
            : (preferredDeviceName.isEmpty ? deviceUID : preferredDeviceName)

        // A USB device that just reconnected (or woke from sleep) briefly exposes a
        // dead or transitioning HAL object. Re-resolve by UID on every attempt so a
        // fresh AudioDeviceID is used, and retry binds that fail with a stale handle.
        var lastError: Error?
        for attempt in 0..<3 {
            if attempt > 0 {
                try? await Task.sleep(for: .milliseconds(300))
            }
            guard let device = AudioInputDevices.resolveLive(uid: deviceUID, preferredName: preferredDeviceName) else {
                lastError = AudioInputDeviceError.unavailable(requestedName)
                continue
            }
            do {
                try await startSession(device: device)
                return
            } catch {
                lastError = error
                sessionLock.withLock { tearDownEngineLocked() }
            }
        }
        restoreSystemInputRoute()
        throw lastError ?? AudioInputDeviceError.unavailable(requestedName)
    }

    /// Put the system default input back where the user had it. Choosing a mic in this
    /// app should not decide which microphone Zoom or FaceTime picks up afterwards.
    private func restoreSystemInputRoute() {
        let preserved: AudioDeviceID? = sessionLock.withLock {
            defer { preservedInputDeviceID = nil }
            return preservedInputDeviceID
        }
        AudioInputDevices.restoreInputRoute(preserved)
    }

    private func startSession(device: AudioInputDevice) async throws {
        // Bluetooth HFP mics (e.g. DJI Mic Mini) often steal system output when opened.
        // Capture headphones first, then restore after binding input + starting the engine.
        let preservedOutput = AudioInputDevices.captureOutputRoute()
        let currentDefault = AudioInputDevices.defaultInputDeviceID()
        let needsDefaultSwitch = currentDefault != device.id

        flowLock.withLock {
            recoveryCount = 0
            zeroStreamRecoveryCount = 0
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
            // Pin system default *input* before (re)creating the engine so the IO unit
            // wakes up on the selected hardware. Changing the device then immediately
            // calling installTap with a stale/zero format aborts in AVFAudio.
            _ = AudioInputDevices.setDefaultInputDevice(device.id)
            // Restoring headphones can flip a BT mic back to the built-in default — re-pin.
            reassertSessionInput(afterOutputRestore: preservedOutput)
        }

        try await activateEngine(
            device: device,
            preservedOutput: preservedOutput,
            keepCapturedAudio: false,
            needsDefaultSwitch: needsDefaultSwitch
        )
    }

    /// Build a running engine with a tap on `device`.
    ///
    /// `keepCapturedAudio` is what separates a fresh session from a mid-session restart:
    /// a restart must leave `samples` alone, so the recording continues across the gap
    /// instead of starting over from the moment the hardware faltered.
    private func activateEngine(
        device: AudioInputDevice,
        preservedOutput: AudioOutputRouteSnapshot,
        keepCapturedAudio: Bool,
        needsDefaultSwitch: Bool
    ) async throws {
        let generation: Int = try sessionLock.withLock {
            tearDownEngineLocked()
            try bindInputDeviceLocked(device)
            activeDeviceName = device.name
            return engineGeneration
        }

        // USB devices (e.g. AB13X) require tap.sampleRate == hardware input sampleRate.
        // Wait for a valid *hardware* inputFormat before installing.
        let hwFormat = try await waitForValidHardwareFormat(
            deviceName: device.name,
            expectedGeneration: generation
        )

        try sessionLock.withLock {
            // A stop() that landed while the format poll was running must win, or the
            // restart path would leave an engine capturing into a finished session.
            guard generation == engineGeneration, sessionInputDevice != nil else {
                throw AudioRecorderError.invalidInputFormat(device: device.name)
            }
            try bindInputDeviceLocked(device)

            let input = engine.inputNode
            let liveHW = input.inputFormat(forBus: 0)
            let hardware = Self.isValidCaptureFormat(liveHW) ? liveHW : hwFormat
            guard Self.isValidCaptureFormat(hardware) else {
                throw AudioRecorderError.invalidInputFormat(device: device.name)
            }

            sampleRate = hardware.sampleRate
            try installCaptureTapLocked(hardware: hardware, deviceName: device.name)

            // After the tap, because it settles on the rate the tap was accepted at.
            // The engine is not running yet, so no buffer can arrive mid-reset.
            let configuredRate = sampleRate
            let handlers = Handlers(level: onLevel, bands: onBands, pcm: onPCMFrame)
            processingQueue.sync {
                if !keepCapturedAudio {
                    samples.removeAll(keepingCapacity: true)
                }
                pcmCarry.removeAll(keepingCapacity: true)
                smoothedBands = .silent
                processingInputRate = configuredRate
                activeHandlers = handlers
                resampler = StreamingResampler(inputRate: configuredRate)
            }

            do {
                engine.prepare()
                try engine.start()
            } catch {
                tearDownEngineLocked()
                throw error
            }

            beginFlowTrackingLocked()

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
        }
    }

    /// Restore headphones/speakers, then immediately re-pin the session mic so a
    /// Bluetooth HFP handshake cannot leave us on the built-in default.
    private func reassertSessionInput(afterOutputRestore snapshot: AudioOutputRouteSnapshot) {
        sessionLock.withLock {
            reassertSessionInputLocked(afterOutputRestore: snapshot)
        }
    }

    /// Writes only what actually drifted.
    ///
    /// Setting `CurrentDevice` on a live IO unit makes the HAL renegotiate the whole
    /// composition, and with a Bluetooth device in the graph that renegotiation can come
    /// back as a failed restart of our own input stream. Re-pinning a device that is
    /// already pinned bought nothing and paid that risk on every route restore.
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

    /// Prefer hardware `inputFormat` for the tap — USB mics reject taps whose rate
    /// differs from HW (`format.sampleRate == inputHWFormat.sampleRate`).
    /// Fall back to a muted mixer bridge when direct tap still fails.
    private func installCaptureTapLocked(hardware: AVAudioFormat, deviceName: String) throws {
        let input = engine.inputNode
        let candidates = Self.tapFormatCandidates(hardware: hardware, input: input)

        for format in candidates {
            if performInstallTap(on: input, format: format) {
                sampleRate = format.sampleRate
                return
            }
        }

        // Mixer path: connect with HW format, tap float PCM at the same rate.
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
            throw AudioRecorderError.tapInstallFailed(device: deviceName)
        }
        guard performInstallTap(on: mixer, format: mixerTap) else {
            tearDownEngineLocked()
            throw AudioRecorderError.tapInstallFailed(device: deviceName)
        }
        sampleRate = mixerTap.sampleRate
    }

    private static func tapFormatCandidates(
        hardware: AVAudioFormat,
        input: AVAudioInputNode
    ) -> [AVAudioFormat] {
        var formats: [AVAudioFormat] = [hardware]
        let output = input.outputFormat(forBus: 0)
        // outputFormat is only safe when rate + channels match HW exactly.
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
                self?.append(buffer: buffer)
            }
        }, &tapError)
        if installed {
            tapNode = node
            isTapInstalled = true
            return true
        }
        return false
    }

    /// Poll until hardware `inputFormat` is usable after a device switch.
    private func waitForValidHardwareFormat(
        deviceName: String,
        expectedGeneration: Int
    ) async throws -> AVAudioFormat {
        let attempts = 40
        for attempt in 0..<attempts {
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
            if let candidate {
                return candidate
            }
            let cancelled = sessionLock.withLock { expectedGeneration != engineGeneration }
            if cancelled {
                throw AudioRecorderError.invalidInputFormat(device: deviceName)
            }
            try await Task.sleep(for: .milliseconds(25))
        }
        throw AudioRecorderError.invalidInputFormat(device: deviceName)
    }

    private static func isValidCaptureFormat(_ format: AVAudioFormat) -> Bool {
        format.sampleRate >= 8_000 && format.channelCount >= 1
    }

    // MARK: - Stall detection

    /// Watch for a capture that has stopped delivering while still reporting healthy.
    ///
    /// `AVAudioEngine.isRunning` stays true when the HAL fails to restart our input
    /// stream, which is what a Bluetooth route change can provoke: playback ending on a
    /// BT device makes CoreAudio renegotiate the composition, our input IO comes back
    /// with `_StartIO` failing (error 35), and the tap goes silent for the rest of the
    /// session. Nothing else notices — the recording just ends early, mid-sentence,
    /// while the UI still says it is recording.
    private func beginFlowTrackingLocked() {
        let now = CFAbsoluteTimeGetCurrent()
        flowLock.withLock {
            lastBufferAt = now
            lastNonZeroBufferAt = now
            captureIsLive = true
            isRecovering = false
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
        let now = CFAbsoluteTimeGetCurrent()
        let trigger: (gap: CFAbsoluteTime, zeroGap: CFAbsoluteTime)? = flowLock.withLock {
            guard captureIsLive, !isRecovering, lastBufferAt > 0 else { return nil }
            let gap = now - lastBufferAt
            let zeroGap = lastNonZeroBufferAt > 0 ? (now - lastNonZeroBufferAt) : 0
            let stalled = gap > Self.stallTimeout && recoveryCount < Self.maxRecoveries
            let deadZeroStream = zeroGap > Self.zeroSignalTimeout && zeroStreamRecoveryCount < Self.maxZeroSignalRecoveries
            guard stalled || deadZeroStream else { return nil }
            isRecovering = true
            recoveryCount += 1
            if deadZeroStream && !stalled {
                zeroStreamRecoveryCount += 1
            }
            return (gap, zeroGap)
        }
        guard let trigger else { return }

        AudioRecorderLog.recorder.error(
            "capture stalled gap=\(trigger.gap, format: .fixed(precision: 2))s zeroGap=\(trigger.zeroGap, format: .fixed(precision: 2))s — restarting"
        )
        Task.detached { [weak self] in
            await self?.restartAfterStall()
        }
    }

    /// Rebuild the engine around the same device, keeping the audio captured so far.
    private func restartAfterStall() async {
        var restarted = false
        for attempt in 0..<3 {
            if attempt > 0 {
                try? await Task.sleep(for: .milliseconds(250))
            }
            // Re-resolve every attempt: the route change that killed the stream can also
            // have replaced the device's HAL object.
            let device: AudioInputDevice? = sessionLock.withLock { sessionInputDevice }
            guard let device else { break }
            let live = AudioInputDevices.resolveLive(uid: device.uid, preferredName: device.name) ?? device

            do {
                try await activateEngine(
                    device: live,
                    preservedOutput: AudioInputDevices.captureOutputRoute(),
                    keepCapturedAudio: true,
                    needsDefaultSwitch: false
                )
                restarted = true
                break
            } catch {
                AudioRecorderLog.recorder.error(
                    """
                    capture restart attempt \(attempt + 1) failed: \
                    \(error.localizedDescription, privacy: .public)
                    """
                )
                sessionLock.withLock { tearDownEngineLocked() }
            }
        }

        if restarted {
            let count = flowLock.withLock { recoveryCount }
            AudioRecorderLog.recorder.notice("capture restarted (recovery #\(count))")
        } else {
            // Leave `samples` intact: a truncated recording still beats losing all of it.
            flowLock.withLock { isRecovering = false }
            AudioRecorderLog.recorder.error("capture restart gave up")
        }
    }

    func stop() throws -> Data {
        // Clearing the pin under the same lock as the tear-down is what stops an in-flight
        // stall recovery from rebuilding the engine after the session has ended.
        sessionLock.withLock {
            sessionInputDevice = nil
            tearDownEngineLocked()
        }
        restoreSystemInputRoute()
        // Removing the tap first means this sync drains every buffer already handed to
        // the queue. Reading before the tear-down dropped whatever was still in flight,
        // which is the tail of the recording — usually the last word.
        let recorded: [Float] = processingQueue.sync {
            let recorded = samples
            samples.removeAll(keepingCapacity: false)
            pcmCarry.removeAll(keepingCapacity: false)
            smoothedBands = .silent
            return recorded
        }
        let recoveries = flowLock.withLock { recoveryCount }
        AudioRecorderLog.recorder.notice(
            """
            stop captured=\(Double(recorded.count) / 16_000, format: .fixed(precision: 1))s \
            restarts=\(recoveries)
            """
        )
        guard !recorded.isEmpty else { throw AudioRecorderError.noSamples }

        let peak = recorded.reduce(Float.zero) { max($0, abs($1)) }
        guard peak >= 0.001 else {
            throw AudioRecorderError.noAudibleSignal(device: activeDeviceName)
        }

        let meanSquare = recorded.reduce(Float.zero) { $0 + $1 * $1 } / Float(recorded.count)
        let gain = Self.exportGain(rms: sqrt(meanSquare), peak: peak)
        let normalized = recorded.map { max(-1, min(1, $0 * gain)) }
        // `recorded` is already 16 kHz mono, so encoding is a header wrap (no second resample).
        return WAVEncoder.encode(samples: normalized, inputSampleRate: Double(WAVEncoder.outputSampleRate))
    }

    /// Boost a quiet capture toward -20 dBFS for export.
    ///
    /// The RMS target alone is not enough: a recording whose peak sits far above its
    /// average — a quiet voice plus one cough or desk knock — asked for the full 8x and
    /// clipped everything above -18 dBFS into a square wave. Limiting by the headroom
    /// the loudest sample leaves means the boost can never reach the clamp.
    static func exportGain(rms: Float, peak: Float) -> Float {
        let towardTarget = min(8, 0.1 / max(rms, 0.000_01))
        let headroom = 0.98 / max(peak, 0.000_01)
        return max(1, min(towardTarget, headroom))
    }

    /// Discard an in-progress capture without requiring samples (e.g. superseded start).
    func cancel() {
        sessionLock.withLock {
            sessionInputDevice = nil
            tearDownEngineLocked()
        }
        restoreSystemInputRoute()
        processingQueue.sync {
            samples.removeAll(keepingCapacity: false)
            pcmCarry.removeAll(keepingCapacity: false)
            smoothedBands = .silent
        }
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
            (tapNode ?? engine.inputNode).removeTap(onBus: 0)
            isTapInstalled = false
        }
        tapNode = nil
        // Fresh engine avoids AVAudioEngine tap-state desync that aborts on re-install.
        engine = AVAudioEngine()
    }

    /// Tap callback. Runs on a real-time audio thread with a hard deadline, so it does
    /// the one thing that cannot be deferred — copying out of a buffer the tap reclaims
    /// as soon as this returns — and hands the rest to `processingQueue`.
    private func append(buffer: AVAudioPCMBuffer) {
        guard let mono = AudioBufferDownmix.mono(from: buffer) else { return }
        let bufferRate = buffer.format.sampleRate
        processingQueue.async { [weak self] in
            self?.process(mono: mono, tapRate: bufferRate)
        }
    }

    /// Level metering, band smoothing, resampling and PCM framing. Owns every piece of
    /// mutable capture state, so it must only ever run on `processingQueue`.
    private func process(mono: [Float], tapRate: Double) {
        dispatchPrecondition(condition: .onQueue(processingQueue))
        let frameCount = mono.count
        guard frameCount > 0 else { return }
        let peak = mono.reduce(Float.zero) { max($0, abs($1)) }
        let now = CFAbsoluteTimeGetCurrent()
        flowLock.withLock {
            lastBufferAt = now
            if peak > 0 {
                lastNonZeroBufferAt = now
            }
        }

        // Keep the resampler aligned with whatever format the tap actually delivers,
        // which is not always the format the engine reported at install time.
        if tapRate >= 8_000 {
            processingInputRate = tapRate
        }

        let meanSquare = mono.reduce(0) { $0 + $1 * $1 } / Float(frameCount)
        let rms = sqrt(meanSquare)
        // Map typical & quiet speech (-52...-8 dBFS) into a useful, gently compressed 0...1 range.
        let decibels = 20 * log10(max(rms, 0.000_01))
        let normalizedLevel = max(0, min(1, (decibels + 52) / 44))
        activeHandlers.level?(normalizedLevel)

        let rawBands = AudioBandEstimator.estimate(samples: mono)
        smoothedBands = AudioBandEstimator.follow(current: smoothedBands, target: rawBands)
        activeHandlers.bands?(smoothedBands)

        resampler.updateInputRate(processingInputRate)
        let resampled = resampler.push(mono)
        // Store the final audio already downsampled to 16 kHz — keeping the 48 kHz stream
        // for the whole session tripled memory and forced a second full resample at stop().
        // Bounded so a runaway-long session degrades gracefully instead of exhausting memory.
        if samples.count < maxFinalSamples, !resampled.isEmpty {
            let room = maxFinalSamples - samples.count
            samples.append(contentsOf: resampled.count <= room ? resampled : Array(resampled.prefix(room)))
        }
        pcmCarry.append(StreamingResampler.int16LE(from: resampled))
        let wholeFrames = (pcmCarry.count / pcmFrameBytes) * pcmFrameBytes
        guard wholeFrames > 0 else { return }
        // Rebuild both sides so Data.startIndex stays 0 — repeated removeFirst() drifts
        // startIndex and later 0-based slicing traps on long recordings.
        let emitted = Data(pcmCarry.prefix(wholeFrames))
        pcmCarry = Data(pcmCarry.suffix(pcmCarry.count - wholeFrames))

        var offset = 0
        while offset + pcmFrameBytes <= emitted.count {
            activeHandlers.pcm?(emitted.subdata(in: offset..<(offset + pcmFrameBytes)))
            offset += pcmFrameBytes
        }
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
