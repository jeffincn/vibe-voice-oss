import Foundation

/// Coordinates capture → VP → VAD → segmentation → local ASR.
/// UI should observe only `state` / level callbacks. Segment ASR failures recover to listening;
/// start failures stay in `.failed` until the user stops or retries.
final class SpeechPipelineCoordinator: ObservableObject, @unchecked Sendable {
    @Published private(set) var state: SpeechPipelineState = .idle
    @Published private(set) var audioLevel: Float = 0
    @Published private(set) var audioBands: AudioBands = .silent
    @Published private(set) var lastSpeechProbability: Float = 0
    @Published private(set) var voiceProcessingEnabled = false
    @Published private(set) var vadUsesCoreML = false
    @Published private(set) var lastCompletedText = ""
    @Published private(set) var livePartialText = ""
    /// All segment texts in this listen session (one entry per VAD cut).
    @Published private(set) var segmentTexts: [String] = []

    private let capture = AudioCaptureService()
    private let vad = VADService()
    private let segmenter = SpeechSegmenter()
    private let asr = PipelineASRService()
    private let processQueue = DispatchQueue(label: "app.vibevoice.oss.pipeline.process")
    private let stateLock = NSLock()
    private var latestProbability: Float = 0
    private var _isRunning = false
    private var configuration: TranscriptionConfiguration?
    private var sessionStartedAt: CFAbsoluteTime = 0
    /// Single consumer that transcribes segments one at a time, in capture order.
    private var asrTask: Task<Void, Never>?
    private var partialTask: Task<Void, Never>?
    private var _isTranscribingSegment = false
    private var _segmentSink: AsyncStream<SpeechSegment>.Continuation?
    /// Invalidates callbacks from ASR work belonging to a previous session.
    private var sessionGeneration = 0
    /// Slow AGC so quiet mics still reach VAD/ASR (mirrors AudioRecorder export gain).
    private var agcGain: Float = 1
    /// Periodic capture telemetry state (owned by `processQueue`).
    private var lastTelemetryAt: CFAbsoluteTime = 0
    private var telemetryBuffers = 0
    private var telemetryMaxRMS: Float = 0
    private var telemetryPeak: Float = 0
    private var telemetryMaxVAD: Float = 0
    /// Running transcript for ASR context across VAD cuts.
    private var accumulatedTranscript = ""
    /// Full session PCM (16 kHz) for a coherent re-ASR on stop. Capped ~3 minutes.
    ///
    /// A ring, not an Array trimmed with `removeFirst`: once the cap was reached that
    /// shifted the whole 11 MB buffer down on every capture callback, roughly fifty
    /// times a second, for the rest of the session.
    private var sessionSamples = AudioRingBuffer(capacity: 16_000 * 180)

    private var isRunningFlag: Bool {
        get { stateLock.withLock { _isRunning } }
        set { stateLock.withLock { _isRunning = newValue } }
    }

    private var isTranscribingSegment: Bool {
        get { stateLock.withLock { _isTranscribingSegment } }
        set { stateLock.withLock { _isTranscribingSegment = newValue } }
    }

    /// Written from the main actor on start/stop, read from the capture queue.
    private var segmentSink: AsyncStream<SpeechSegment>.Continuation? {
        get { stateLock.withLock { _segmentSink } }
        set { stateLock.withLock { _segmentSink = newValue } }
    }

    /// Joined caption text from live segments (may be choppier than full-session re-ASR).
    var joinedSegmentTranscript: String {
        segmentTexts.joined(separator: "\n")
    }

    /// Snapshot session audio for a final whole-utterance transcription.
    func takeSessionSamples() -> [Float] {
        stateLock.withLock { sessionSamples.snapshot() }
    }

    var activeDeviceName: String { capture.activeDeviceName }

    var isListening: Bool {
        switch state {
        case .listening, .speechDetected, .speaking, .processing:
            return true
        default:
            return false
        }
    }

    @MainActor
    func start(
        deviceUID: String,
        preferredDeviceName: String = "",
        configuration: TranscriptionConfiguration
    ) async {
        guard !isRunningFlag else { return }
        sessionGeneration += 1
        let generation = sessionGeneration
        self.configuration = configuration
        state = .listening // optimistic UI while preparing; rolled back on failure

        startSegmentConsumer(generation: generation)

        do {
            try vad.load()
            vadUsesCoreML = vad.usesCoreML
            try await asr.prepare(configuration: configuration)
            guard generation == sessionGeneration else {
                capture.stop()
                return
            }

            vad.reset()
            segmenter.reset()
            latestProbability = 0
            agcGain = 1
            accumulatedTranscript = ""
            segmentTexts = []
            // Cleared so a new session that produces the same text as the last one is
            // still seen as a change by subscribers.
            lastCompletedText = ""
            livePartialText = ""
            stateLock.withLock { sessionSamples.reset() }
            processQueue.sync {
                lastTelemetryAt = 0
                telemetryBuffers = 0
                telemetryMaxRMS = 0
                telemetryPeak = 0
                telemetryMaxVAD = 0
            }

            // Levels/bands are derived from gain-normalized samples inside handleSamples
            // so the HUD matches what VAD actually hears.
            capture.onLevel = nil
            capture.onBands = nil
            capture.onSamples = { [weak self] samples, rms in
                guard let self else { return }
                self.processQueue.async {
                    self.handleSamples(samples, rms: rms)
                }
            }

            // Apple Voice Processing runs a duplex VPIO unit that only pulls mic input when the
            // engine also renders an output chain. Our capture taps the input node directly with
            // no output graph, so VPIO would start "successfully" yet deliver silence (flat level,
            // no segments). Use the plain input tap (same proven path as push-to-talk) here.
            try await capture.start(
                deviceUID: deviceUID,
                preferredDeviceName: preferredDeviceName,
                enableVoiceProcessing: false
            )
            guard generation == sessionGeneration else {
                capture.stop()
                return
            }
            voiceProcessingEnabled = capture.isVoiceProcessingEnabled
            sessionStartedAt = CFAbsoluteTimeGetCurrent()
            isRunningFlag = true
            state = .listening
            startLivePartialLoop(generation: generation)
            SpeechPipelineLog.coordinator.info(
                "pipeline listening device=\(self.capture.activeDeviceName, privacy: .public) vp=\(self.voiceProcessingEnabled) vadCoreML=\(self.vadUsesCoreML)"
            )
        } catch {
            capture.stop()
            stopSegmentConsumer()
            isRunningFlag = false
            guard generation == sessionGeneration else { return }
            state = .failed(error.localizedDescription)
            SpeechPipelineLog.coordinator.error(
                "pipeline start failed: \(error.localizedDescription, privacy: .public)"
            )
            // Keep `.failed` visible — AppState shows the message until the user retries.
        }
    }

    @MainActor
    func stop() {
        sessionGeneration += 1
        stopSegmentConsumer()
        capture.stop()
        isRunningFlag = false
        state = .idle
        livePartialText = ""
        audioLevel = 0
        audioBands = .silent
        SpeechPipelineLog.coordinator.info(
            "pipeline stopped segments=\(self.segmentTexts.count) sessionSamples=\(self.sessionSamples.sampleCount)"
        )
    }

    /// Noise-gated AGC so silence/Bluetooth HFP hiss is never amplified into VAD/ASR.
    static func nextAGCGain(current: Float, rms: Float) -> Float {
        let noiseGateRMS: Float = 0.000_8
        let targetRMS: Float = 0.12
        let maxGain: Float = 10.0
        if rms >= noiseGateRMS {
            let instantGain = max(1, min(maxGain, targetRMS / max(rms, 0.000_05)))
            return current * 0.88 + instantGain * 0.12
        }
        return max(1, current * 0.92 + 1.0 * 0.08)
    }

    private func handleSamples(_ samples: [Float], rms: Float) {
        guard isRunningFlag else { return }

        // Bring quiet speech toward ~-18 dBFS without pumping room/Bluetooth hiss.
        agcGain = Self.nextAGCGain(current: agcGain, rms: rms)
        // Never amplify past the headroom this block leaves. The smoothed gain is driven
        // by RMS, so a block whose peak is far above its average — a plosive, a chair
        // scrape — was multiplied straight into the clamp below, and VAD then had to
        // judge a square wave.
        let peak = samples.reduce(Float.zero) { max($0, abs($1)) }
        let appliedGain = peak > 0 ? min(agcGain, 0.98 / peak) : agcGain
        let gained: [Float]
        if appliedGain <= 1.05 {
            gained = samples
        } else {
            gained = samples.map { max(-1, min(1, $0 * appliedGain)) }
        }
        let gainedRMS = min(1, rms * appliedGain)
        let decibels = 20 * log10(max(gainedRMS, 0.000_01))
        let normalizedLevel = max(0, min(1, (decibels + 52) / 44))
        let bands = AudioBandEstimator.estimate(samples: gained)

        SpeechPipelineLog.capture.debug(
            "rms=\(rms, format: .fixed(precision: 4)) gain=\(self.agcGain, format: .fixed(precision: 2)) n=\(samples.count)"
        )

        DispatchQueue.main.async { [weak self] in
            self?.audioLevel = normalizedLevel
            self?.audioBands = bands
        }

        stateLock.withLock { sessionSamples.append(gained) }

        if let vadResult = vad.push(gained) {
            latestProbability = vadResult.speechProbability
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.lastSpeechProbability = vadResult.speechProbability
                self.mapVADEventToState(vadResult.event)
            }
        }

        telemetryBuffers += 1
        telemetryMaxRMS = max(telemetryMaxRMS, rms)
        telemetryPeak = max(telemetryPeak, peak)
        telemetryMaxVAD = max(telemetryMaxVAD, latestProbability)
        let now = CFAbsoluteTimeGetCurrent()
        if lastTelemetryAt == 0 || (now - lastTelemetryAt) >= 2.0 {
            SpeechPipelineLog.capture.info(
                "capture pulse device=\(self.capture.activeDeviceName, privacy: .public) bufs=\(self.telemetryBuffers) maxRMS=\(self.telemetryMaxRMS, format: .fixed(precision: 4)) peak=\(self.telemetryPeak, format: .fixed(precision: 4)) gain=\(self.agcGain, format: .fixed(precision: 2)) level=\(normalizedLevel, format: .fixed(precision: 2)) maxVAD=\(self.telemetryMaxVAD, format: .fixed(precision: 2))"
            )
            lastTelemetryAt = now
            telemetryBuffers = 0
            telemetryMaxRMS = 0
            telemetryPeak = 0
            telemetryMaxVAD = 0
        }

        if let segment = segmenter.push(samples: gained, speechProbability: latestProbability) {
            // Yielded straight from the capture queue so segments reach the consumer in
            // the order they were spoken; a hop through the main queue would still be
            // ordered, but this keeps the main thread out of the hot path.
            segmentSink?.yield(segment)
        }
    }

    @MainActor
    private func mapVADEventToState(_ event: VADEvent) {
        guard isRunningFlag else { return }
        switch state {
        case .processing, .failed, .idle, .completed:
            return
        default:
            break
        }
        switch event {
        case .speechStarted:
            state = .speechDetected
        case .speechActive:
            if state == .listening || state == .speechDetected {
                state = .speaking
            }
        case .speechEnded, .silence:
            break
        }
    }

    /// Start the one task that drains segments.
    ///
    /// Each segment used to get its own `Task`, and `asrTask` only ever held the newest
    /// one, so several ran concurrently. Two things went wrong with that: results were
    /// appended in completion order, which put a fast short segment ahead of the slower
    /// one spoken before it, and every task captured `priorContext` at enqueue time, so
    /// overlapping segments fed the model a transcript that was already stale.
    @MainActor
    private func startSegmentConsumer(generation: Int) {
        stopSegmentConsumer()
        let (stream, continuation) = AsyncStream<SpeechSegment>.makeStream(
            // Bounded so a machine that cannot keep up sheds audio instead of memory.
            // Sixteen queued segments is already far past the point where captions are
            // useful; keeping the newest means the HUD still tracks what is being said.
            bufferingPolicy: .bufferingNewest(16)
        )
        segmentSink = continuation
        asrTask = Task { [weak self] in
            for await segment in stream {
                guard !Task.isCancelled, let self else { return }
                await self.transcribe(segment: segment, generation: generation)
            }
        }
    }

    @MainActor
    private func stopSegmentConsumer() {
        partialTask?.cancel()
        partialTask = nil
        segmentSink?.finish()
        segmentSink = nil
        asrTask?.cancel()
        asrTask = nil
    }

    @MainActor
    private func startLivePartialLoop(generation: Int) {
        partialTask?.cancel()
        guard let config = configuration else { return }
        let baseMinIntervalMs: UInt64
        let minGrowthSamples: Int
        let maxWindowSamples: Int
        switch config.integratedEngine {
        case .senseVoiceOnnx:
            baseMinIntervalMs = 220
            minGrowthSamples = 2_400
            maxWindowSamples = 16_000 * 10
        case .qwen3MLX:
            baseMinIntervalMs = 450
            minGrowthSamples = 4_800
            maxWindowSamples = 16_000 * 10
        case .whisperMLX:
            baseMinIntervalMs = 450
            minGrowthSamples = 4_000
            maxWindowSamples = 16_000 * 12
        }

        partialTask = Task { [weak self] in
            var partialConfig = config
            var minIntervalMs = baseMinIntervalMs
            if config.integratedEngine == .whisperMLX {
                let modelName = AppSettings.normalizeWhisperKitModel(config.whisperKitModel).lowercased()
                let isFast = modelName.contains("tiny")
                    || modelName.contains("base")
                    || modelName.contains("small")
                    || modelName.contains("turbo")
                if isFast {
                    partialConfig = config
                    minIntervalMs = 600
                } else if await NativeASRClient.shared.hasLocalWhisperKitModel(StreamingTranscriptionSession.streamingModel) {
                    partialConfig = StreamingTranscriptionSession.streamingConfiguration(from: config)
                    minIntervalMs = 700
                } else {
                    partialConfig = config
                    minIntervalMs = 1_200
                }
            }
            var lastUtteranceStart: Int?
            var lastEndIndex = 0
            while !Task.isCancelled {
                guard let self, self.isRunningFlag else { return }
                if self.isTranscribingSegment {
                    try? await Task.sleep(for: .milliseconds(100))
                    continue
                }
                guard let snapshot = self.segmenter.activeSpeechSnapshot(
                    minSamples: 6_400,
                    maxSamples: maxWindowSamples
                ) else {
                    try? await Task.sleep(for: .milliseconds(100))
                    continue
                }
                if snapshot.utteranceStartIndex == lastUtteranceStart,
                   (snapshot.endSampleIndex - lastEndIndex) < minGrowthSamples {
                    try? await Task.sleep(for: .milliseconds(90))
                    continue
                }

                let started = ContinuousClock.now
                do {
                    let result = try await self.asr.transcribe(
                        samples: snapshot.samples,
                        configuration: partialConfig,
                        priorContext: nil,
                        isLivePartial: true
                    )
                    guard !Task.isCancelled else { return }
                    lastUtteranceStart = snapshot.utteranceStartIndex
                    lastEndIndex = snapshot.endSampleIndex
                    await MainActor.run {
                        guard self.sessionGeneration == generation,
                              self.isRunningFlag,
                              !self.isTranscribingSegment else { return }
                        self.livePartialText = result.text
                    }
                } catch is CancellationError {
                    return
                } catch PipelineASRServiceError.emptyText, TranscriptionError.emptyText {
                    lastUtteranceStart = snapshot.utteranceStartIndex
                    lastEndIndex = snapshot.endSampleIndex
                } catch {
                    SpeechPipelineLog.coordinator.debug(
                        "live partial skipped: \(error.localizedDescription, privacy: .public)"
                    )
                }

                let elapsed = ContinuousClock.now - started
                let gap = min(
                    Duration.milliseconds(1_000),
                    max(Duration.milliseconds(minIntervalMs), elapsed / 2)
                )
                try? await Task.sleep(for: gap)
            }
        }
    }

    private func transcribe(segment: SpeechSegment, generation: Int) async {
        isTranscribingSegment = true
        defer { isTranscribingSegment = false }

        let context: (configuration: TranscriptionConfiguration, prior: String, index: Int)?
        context = await MainActor.run {
            guard self.sessionGeneration == generation, self.isRunningFlag,
                  let configuration = self.configuration else { return nil }
            self.state = .processing
            return (configuration, self.accumulatedTranscript, self.segmentTexts.count + 1)
        }
        guard let context else { return }
        let endToEndStart = sessionStartedAt

        do {
            let result = try await asr.transcribe(
                samples: segment.samples,
                configuration: context.configuration,
                priorContext: context.prior
            )
            guard !Task.isCancelled else { return }
            let e2e = CFAbsoluteTimeGetCurrent() - endToEndStart
            SpeechPipelineLog.coordinator.info(
                "segment#\(context.index) asr ok e2e=\(e2e, format: .fixed(precision: 2))s asr=\(result.inferenceLatency, format: .fixed(precision: 2))s chars=\(result.text.count) priorChars=\(context.prior.count) text=\(result.text, privacy: .private)"
            )
            await MainActor.run {
                guard self.sessionGeneration == generation, self.isRunningFlag else { return }
                self.segmentTexts.append(result.text)
                if self.accumulatedTranscript.isEmpty {
                    self.accumulatedTranscript = result.text
                } else {
                    self.accumulatedTranscript += "\n" + result.text
                }
                self.livePartialText = ""
                self.lastCompletedText = result.text
                self.state = .completed(result.text)
            }
            // Yield so subscribers observe `.completed` before we flip back to listening.
            // Without this, both assignments happen in one turn and the transcript never
            // reaches the HUD.
            try? await Task.sleep(for: .milliseconds(120))
            await MainActor.run {
                if self.sessionGeneration == generation, self.isRunningFlag {
                    self.state = .listening
                }
            }
        } catch {
            guard !Task.isCancelled else { return }
            SpeechPipelineLog.coordinator.error(
                "segment#\(context.index) asr skipped: \(error.localizedDescription, privacy: .public)"
            )
            await MainActor.run {
                // Empty / noise segments: stay listening without publishing .failed (avoids UI thrash).
                if self.sessionGeneration == generation, self.isRunningFlag {
                    self.state = .listening
                }
            }
        }
    }
}
