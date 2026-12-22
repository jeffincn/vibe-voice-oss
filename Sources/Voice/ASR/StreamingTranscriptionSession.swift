import Foundation

/// Orchestrates a live Streaming ASR session: PCM in, accumulator events out.
@MainActor
final class StreamingTranscriptionSession {
    enum Backend: String {
        case webSocket
        case overlappingWindow
    }

    private(set) var accumulator = TranscriptAccumulator()
    private(set) var backend: Backend?
    private(set) var isOpen = false

    private var client: (any StreamingASRClient)?
    private var webSocketClient: WebSocketStreamingASRClient?
    private var windowClient: OverlappingWindowStreamingASRClient?
    private let onUpdate: (TranscriptAccumulator) -> Void
    private let onFirstPartial: () -> Void
    private let onUsage: (TokenUsage) -> Void
    private var sawPartial = false
    private var pendingPCM: [Data] = []
    private var pcmDrainTask: Task<Void, Never>?
    private var sessionGeneration = 0
    private var receivedFrames = 0
    private var droppedFrames = 0

    init(
        onUpdate: @escaping (TranscriptAccumulator) -> Void,
        onFirstPartial: @escaping () -> Void = {},
        onUsage: @escaping (TokenUsage) -> Void = { _ in }
    ) {
        self.onUpdate = onUpdate
        self.onFirstPartial = onFirstPartial
        self.onUsage = onUsage
    }

    func open(
        configuration: TranscriptionConfiguration,
        streamingWSURL: URL?
    ) async {
        closeClients()
        sessionGeneration += 1
        accumulator.reset()
        sawPartial = false
        pendingPCM.removeAll(keepingCapacity: false)
        receivedFrames = 0
        droppedFrames = 0
        isOpen = true
        onUpdate(accumulator)
        StreamingASRLog.session.notice("open api backend=\(configuration.model, privacy: .public)")

        let handler: StreamingASRPartialHandler = { [weak self] event in
            Task { @MainActor in
                self?.handle(event)
            }
        }

        if let streamingWSURL {
            let ws = WebSocketStreamingASRClient(
                url: streamingWSURL,
                apiKey: configuration.apiKey,
                onEvent: handler
            )
            do {
                try await withThrowingTaskGroup(of: Void.self) { group in
                    group.addTask { try await ws.connect() }
                    group.addTask {
                        try await Task.sleep(for: .milliseconds(1_200))
                        throw TranscriptionError.timedOut
                    }
                    _ = try await group.next()
                    group.cancelAll()
                }
                webSocketClient = ws
                client = ws
                backend = .webSocket
                startDrainIfNeeded()
                return
            } catch {
                StreamingASRLog.session.info(
                    "WebSocket unavailable, using overlapping-window captions: \(error.localizedDescription, privacy: .public)"
                )
                await ws.cancel()
            }
        }

        let window = OverlappingWindowStreamingASRClient(
            configuration: configuration,
            onEvent: handler
        )
        await window.start()
        windowClient = window
        client = window
        backend = .overlappingWindow
        startDrainIfNeeded()
    }

    /// The fast model used for live streaming captions during recording.
    /// The full-quality model is only used for the final transcription after recording stops.
    nonisolated static let streamingModel = "base"

    /// Open a local-only streaming session for integrated ASR (no WebSocket).
    /// Uses a lightweight model (base) for fast live captions. The configured
    /// full-quality model is used for the final batch transcription after
    /// recording stops — the dual-model approach gives responsive partials
    /// without sacrificing final accuracy.
    func openLocal(configuration: TranscriptionConfiguration) async {
        closeClients()
        sessionGeneration += 1
        accumulator.reset()
        sawPartial = false
        pendingPCM.removeAll(keepingCapacity: false)
        receivedFrames = 0
        droppedFrames = 0
        isOpen = true
        onUpdate(accumulator)

        let handler: StreamingASRPartialHandler = { [weak self] event in
            Task { @MainActor in
                self?.handle(event)
            }
        }

        // Use a fast model for live streaming (base/tiny), regardless of
        // the configured production model. Qwen3 uses its own model directly.
        let streamConfig: TranscriptionConfiguration
        if configuration.integratedEngine == .whisperMLX {
            streamConfig = Self.streamingConfiguration(from: configuration)
        } else {
            streamConfig = configuration
        }

        let params = Self.localStreamingParams(for: streamConfig)
        let window = OverlappingWindowStreamingASRClient(
            configuration: streamConfig,
            maxOpenSeconds: params.maxOpen,
            keepSeconds: params.keep,
            minIntervalMs: params.minInterval,
            onEvent: handler
        )
        await window.start()
        windowClient = window
        client = window
        backend = .overlappingWindow
        StreamingASRLog.session.notice(
            """
            open local engine=\(streamConfig.integratedEngine.rawValue, privacy: .public) \
            maxOpen=\(params.maxOpen, format: .fixed(precision: 0))s minInterval=\(params.minInterval)ms
            """
        )
        startDrainIfNeeded()
    }

    /// Build a lighter config for streaming by substituting a fast model.
    private static func streamingConfiguration(
        from config: TranscriptionConfiguration
    ) -> TranscriptionConfiguration {
        let target = config.whisperKitModel.lowercased()
        // If the user already configured a lightweight model, keep it.
        if target.contains("tiny") || target.contains("base") {
            return config
        }
        return TranscriptionConfiguration(
            backend: config.backend,
            integratedEngine: config.integratedEngine,
            integratedModelPath: config.integratedModelPath,
            qwenModelRepo: config.qwenModelRepo,
            whisperKitModel: streamingModel,
            endpoint: config.endpoint,
            model: config.model,
            language: config.language,
            prompt: config.prompt,
            apiKey: config.apiKey,
            hfEndpoint: config.hfEndpoint
        )
    }

    private struct LocalStreamingParams {
        /// Open audio a pass re-decodes before part of it is committed.
        let maxOpen: Double
        /// Audio left open after a commit.
        let keep: Double
        /// Floor on the gap between refreshes; the client raises it to match the
        /// measured decode time.
        let minInterval: UInt64
    }

    /// A pass re-decodes the whole open region, so the ceiling is set by how much audio
    /// the engine can transcribe well inside a caption refresh — not by a window size.
    private static func localStreamingParams(for config: TranscriptionConfiguration) -> LocalStreamingParams {
        let model = config.whisperKitModel.lowercased()
        if config.integratedEngine == .senseVoiceOnnx {
            return LocalStreamingParams(maxOpen: 10, keep: 2.5, minInterval: 220)
        }
        if config.integratedEngine == .qwen3MLX {
            return LocalStreamingParams(maxOpen: 12, keep: 3.0, minInterval: 400)
        }
        if model.contains("tiny") {
            return LocalStreamingParams(maxOpen: 14, keep: 3.0, minInterval: 280)
        }
        // base (default streaming model) or small
        return LocalStreamingParams(maxOpen: 14, keep: 3.5, minInterval: 360)
    }

    /// Frames that arrive before the backend finishes opening are held, not dropped:
    /// opening probes a WebSocket first, and the words spoken during that probe used to
    /// be missing from every caption.
    private static let maxPendingFrames = 25 * 30

    func appendPCM(_ frame: Data) {
        guard isOpen else {
            droppedFrames += 1
            return
        }
        receivedFrames += 1
        pendingPCM.append(frame)
        if pendingPCM.count > Self.maxPendingFrames {
            pendingPCM.removeFirst(pendingPCM.count - Self.maxPendingFrames)
        }
        // Once a second, so a stalled capture or a stalled drain is visible in the log.
        if receivedFrames % 25 == 0 {
            StreamingASRLog.session.notice(
                """
                pcm in=\(self.receivedFrames) queued=\(self.pendingPCM.count) \
                dropped=\(self.droppedFrames) client=\(self.client == nil ? "none" : "ready") \
                draining=\(self.pcmDrainTask == nil ? "no" : "yes")
                """
            )
        }
        startDrainIfNeeded()
    }

    private func startDrainIfNeeded() {
        guard isOpen, client != nil, pcmDrainTask == nil, !pendingPCM.isEmpty else { return }
        let generation = sessionGeneration
        pcmDrainTask = Task { [weak self] in
            await self?.drainPendingPCM(generation: generation)
        }
    }

    func finish(finalWAV: Data? = nil) async throws -> String {
        guard isOpen, let client else {
            throw TranscriptionError.invalidResponse
        }
        if let pcmDrainTask {
            await pcmDrainTask.value
        }
        let leftover = pendingPCM
        pendingPCM.removeAll(keepingCapacity: false)
        for frame in leftover {
            try? await client.appendPCM(frame)
        }
        isOpen = false
        let text = try await client.finish(finalWAV: finalWAV)
        let finalized = accumulator.isFinalized ? accumulator.displayText : accumulator.applyFinal(text)
        onUpdate(accumulator)
        await client.cancel()
        clearClientRefs()
        return finalized
    }

    /// Cancel, then wait for in-flight decode work to unwind. Callers that immediately
    /// run the final transcription must use this: leaving a caption pass decoding
    /// alongside it wastes a GPU on text nobody will read, and a local MLX model asked
    /// for two transcriptions at once serves neither.
    func cancelAndWait() async {
        sessionGeneration += 1
        isOpen = false
        let clientToCancel = client
        let drain = pcmDrainTask
        drain?.cancel()
        clearClientRefs()
        await drain?.value
        await clientToCancel?.cancel()
    }

    func cancel() {
        sessionGeneration += 1
        isOpen = false
        pendingPCM.removeAll(keepingCapacity: false)
        pcmDrainTask?.cancel()
        pcmDrainTask = nil
        let clientToCancel = client
        // Clear references before starting asynchronous cancellation. An old
        // cancellation must never clear a client opened by a newer session.
        clearClientRefs()
        Task {
            await clientToCancel?.cancel()
        }
    }

    private func drainPendingPCM(generation: Int) async {
        while isOpen, generation == sessionGeneration, let client {
            let batch = pendingPCM
            pendingPCM.removeAll(keepingCapacity: true)
            if batch.isEmpty { break }
            for frame in batch {
                if Task.isCancelled || !isOpen { break }
                try? await client.appendPCM(frame)
            }
        }
        guard generation == sessionGeneration else { return }
        pcmDrainTask = nil
        // Frames may have arrived after the empty check but before clearing the task ref.
        if isOpen, client != nil, !pendingPCM.isEmpty, pcmDrainTask == nil {
            let currentGeneration = sessionGeneration
            pcmDrainTask = Task { [weak self] in
                await self?.drainPendingPCM(generation: currentGeneration)
            }
        }
    }

    private func handle(_ event: StreamingASREvent) {
        switch event {
        case let .partial(text):
            accumulator.applyPartial(text)
            logEvent("partial", text)
            notePartial()
        case let .stable(text):
            accumulator.applyStable(text)
            logEvent("stable", text)
            notePartial()
        case let .final(text):
            accumulator.applyFinal(text)
            logEvent("final", text)
            notePartial()
        case let .error(message):
            if accumulator.displayText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                accumulator.applyPartial(message)
            }
        case let .usage(usage):
            onUsage(usage)
        case .done:
            break
        }
        onUpdate(accumulator)
    }

    private func logEvent(_ kind: String, _ text: String) {
        StreamingASRLog.session.notice(
            """
            \(kind) in=\(text.count) display=\(self.accumulator.displayText.count) \
            finalized=\(self.accumulator.isFinalized ? "yes" : "no")
            """
        )
    }

    private func notePartial() {
        guard !sawPartial, accumulator.hasContent else { return }
        sawPartial = true
        onFirstPartial()
    }

    private func closeClients() {
        cancel()
    }

    private func clearClientRefs() {
        client = nil
        webSocketClient = nil
        windowClient = nil
        backend = nil
        pendingPCM.removeAll(keepingCapacity: false)
        pcmDrainTask = nil
    }
}
