import Foundation

/// Result-only Streaming adapter: PCM appends are ignored; `finish` is unused.
/// Used when AppState already holds the WAV and calls TranscriptionClient directly.
struct NullPCMStreamingClient: StreamingASRClient {
    func appendPCM(_ frame: Data) async throws {}
    func finish(finalWAV: Data?) async throws -> String {
        throw TranscriptionError.invalidResponse
    }
    func cancel() async {}
}

/// Duplex WebSocket client. Protocol (JSON text frames):
/// Client → `{ "type":"audio","pcm16_b64":"..." }` / `{ "type":"commit" }` / `{ "type":"end" }`
/// Server → `{ "type":"partial"|"stable"|"final","text":"..." }` / `{ "type":"error","message":"..." }`
actor WebSocketStreamingASRClient: StreamingASRClient {
    private let url: URL
    private let apiKey: String
    private let onEvent: StreamingASRPartialHandler
    private var task: URLSessionWebSocketTask?
    private var finalContinuation: CheckedContinuation<String, Error>?
    private var finalText: String?
    private var closed = false
    private let session: URLSession
    private var keepAlive: Task<Void, Never>?

    /// How long to wait for the server's `final` after `end`. Without a bound the
    /// UI sits on "finalizing" for the rest of the app's life if it never arrives.
    private static let finalResponseTimeout: Duration = .seconds(30)
    /// A frame larger than this is not a transcript, and buffering it would let the
    /// far end decide how much memory the app allocates.
    private static let maximumMessageBytes = 4 * 1024 * 1024
    /// Proxies and load balancers close idle sockets, and a pause in speech is idle.
    private static let keepAliveInterval: Duration = .seconds(15)

    init(url: URL, apiKey: String, onEvent: @escaping StreamingASRPartialHandler) {
        self.url = url
        self.apiKey = apiKey
        self.onEvent = onEvent
        let config = URLSessionConfiguration.default
        config.timeoutIntervalForRequest = 30
        self.session = URLSession(configuration: config)
    }

    func connect() async throws {
        guard EndpointSecurity.allowsCredentialTransmission(to: url, apiKey: apiKey) else {
            throw TranscriptionError.insecureEndpoint
        }
        var request = URLRequest(url: url)
        request.timeoutInterval = 15
        if let authorization = EndpointSecurity.bearerHeader(apiKey: apiKey) {
            request.setValue(authorization, forHTTPHeaderField: "Authorization")
        }
        let socket = session.webSocketTask(with: request)
        socket.maximumMessageSize = Self.maximumMessageBytes
        task = socket
        socket.resume()
        try await sendJSON(["type": "session.start"])
        receiveLoop()
        startKeepAlive()
    }

    func appendPCM(_ frame: Data) async throws {
        guard !closed, task != nil else { return }
        let b64 = frame.base64EncodedString()
        try await sendJSON(["type": "audio", "pcm16_b64": b64])
    }

    /// The server owns the transcript here, so `finalWAV` has nowhere to go.
    func finish(finalWAV: Data?) async throws -> String {
        if let finalText { return finalText }
        // Storing a second continuation would strand the first one, leaving that
        // caller suspended forever.
        guard finalContinuation == nil else {
            throw TranscriptionError.invalidResponse
        }
        try await sendJSON(["type": "commit"])
        try await sendJSON(["type": "end"])

        let deadline = Task { [weak self] in
            try? await Task.sleep(for: Self.finalResponseTimeout)
            guard !Task.isCancelled else { return }
            await self?.failPendingFinal(with: TranscriptionError.timedOut)
        }
        defer { deadline.cancel() }

        return try await withCheckedThrowingContinuation { continuation in
            if let finalText {
                continuation.resume(returning: finalText)
                return
            }
            finalContinuation = continuation
        }
    }

    func cancel() async {
        teardown()
        if let continuation = finalContinuation {
            finalContinuation = nil
            continuation.resume(throwing: CancellationError())
        }
    }

    private func failPendingFinal(with error: Error) {
        guard let continuation = finalContinuation else { return }
        finalContinuation = nil
        teardown()
        continuation.resume(throwing: error)
    }

    private func teardown() {
        closed = true
        keepAlive?.cancel()
        keepAlive = nil
        task?.cancel(with: .goingAway, reason: nil)
        task = nil
    }

    private func startKeepAlive() {
        keepAlive?.cancel()
        keepAlive = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: Self.keepAliveInterval)
                guard !Task.isCancelled, let self, await self.sendPing() else { return }
            }
        }
    }

    private func sendPing() -> Bool {
        guard !closed, let task else { return false }
        task.sendPing { _ in }
        return true
    }

    private func sendJSON(_ object: [String: Any]) async throws {
        guard let task,
              let data = try? JSONSerialization.data(withJSONObject: object),
              let text = String(data: data, encoding: .utf8) else {
            throw TranscriptionError.invalidResponse
        }
        try await task.send(.string(text))
    }

    private func receiveLoop() {
        guard let task else { return }
        task.receive { [weak self] result in
            Task { await self?.handleReceive(result) }
        }
    }

    private func handleReceive(_ result: Result<URLSessionWebSocketTask.Message, Error>) async {
        switch result {
        case .failure(let error):
            if !closed {
                onEvent(.error(error.localizedDescription))
                if let continuation = finalContinuation {
                    finalContinuation = nil
                    continuation.resume(throwing: error)
                }
            }
        case .success(let message):
            let text: String?
            switch message {
            case .string(let string): text = string
            case .data(let data): text = String(data: data, encoding: .utf8)
            @unknown default: text = nil
            }
            if let text { parseServerMessage(text) }
            if !closed { receiveLoop() }
        }
    }

    private func parseServerMessage(_ text: String) {
        guard let data = text.data(using: .utf8),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let type = json["type"] as? String else {
            return
        }
        if let usage = TokenUsage.parse(json["usage"]) { onEvent(.usage(usage)) }
        let payload = (json["text"] as? String) ?? ""
        switch type {
        case "partial":
            onEvent(.partial(payload))
        case "stable":
            onEvent(.stable(payload))
        case "final":
            finalText = payload
            onEvent(.final(payload))
            onEvent(.done)
            if let continuation = finalContinuation {
                finalContinuation = nil
                continuation.resume(returning: payload)
            }
        case "error":
            let message = (json["message"] as? String) ?? "Streaming ASR 错误"
            onEvent(.error(message))
            if let continuation = finalContinuation {
                finalContinuation = nil
                continuation.resume(throwing: TranscriptionError.server(status: 500, message: message))
            }
        default:
            break
        }
    }
}

/// Pseudo-Streaming for models that only transcribe a finished clip.
///
/// Every pass re-decodes the whole open region — all audio since the last commit — so a
/// caption is always one self-consistent hypothesis of everything said so far. The
/// earlier design decoded only the trailing 2.8 s and committed 2 s slices as it went,
/// which fed sentence-level models fragments they cannot punctuate or spell in context:
/// captions came out chopped and duplicated ("心正好奇怪，我。的语音输入现在正在。"),
/// and one commit returning empty text pinned `committedBytes`, so the caption stopped
/// growing while the recording kept running.
///
/// Commits still exist, but only to keep the decode from growing without bound on a long
/// dictation, and they cut at the quietest point available so a word is not split.
actor OverlappingWindowStreamingASRClient: StreamingASRClient {
    private let client: TranscriptionClient
    private let configuration: TranscriptionConfiguration
    private let onEvent: StreamingASRPartialHandler

    private let bytesPerSecond = 16_000 * 2
    /// Shortest gap between caption refreshes.
    private let minInterval: Duration
    /// Commit the head once the open region grows past this.
    private let maxOpenBytes: Int
    /// Audio left open after a commit, so the live hypothesis keeps some context.
    private let keepBytes: Int
    /// Shortest clip worth decoding: anything less rarely yields a usable word.
    private var minPassBytes: Int { bytesPerSecond * 40 / 100 }
    /// Hard memory ceiling (~10 min); the final transcript uses the recorder's WAV.
    private var maxBufferBytes: Int { bytesPerSecond * 600 }
    /// Upper bound on the pacing gap, so a long decode still refreshes regularly.
    private static let maxInterval: Duration = .seconds(2)

    private var pcm16 = Data()
    private var committedBytes = 0
    private var lastDecodedBytes = 0
    private var loopTask: Task<Void, Never>?
    private var stopped = false
    private var appendedFrames = 0
    private var framesAtLastPass = 0
    private var passIndex = 0

    init(
        client: TranscriptionClient = TranscriptionClient(),
        configuration: TranscriptionConfiguration,
        maxOpenSeconds: Double = 45,
        keepSeconds: Double = 8,
        minIntervalMs: UInt64 = 250,
        onEvent: @escaping StreamingASRPartialHandler
    ) {
        self.client = client
        self.configuration = configuration
        self.maxOpenBytes = Int(maxOpenSeconds * Double(16_000 * 2))
        self.keepBytes = Int(keepSeconds * Double(16_000 * 2))
        self.minInterval = .milliseconds(minIntervalMs)
        self.onEvent = onEvent
    }

    func start() {
        stopped = false
        committedBytes = 0
        lastDecodedBytes = 0
        pcm16.removeAll(keepingCapacity: true)
        loopTask?.cancel()
        loopTask = Task { await self.captionLoop() }
    }

    func appendPCM(_ frame: Data) async throws {
        guard !stopped else { return }
        appendedFrames += 1
        pcm16.append(frame)
        // Important: do NOT use removeFirst(_:) here — it leaves Data.startIndex ≠ 0,
        // and later 0-based subdata(in:) traps (SIGTRAP) once the buffer has wrapped.
        if pcm16.count > maxBufferBytes {
            let drop = pcm16.count - maxBufferBytes
            pcm16 = Data(pcm16.suffix(maxBufferBytes))
            committedBytes = max(0, committedBytes - drop)
        }
    }

    func finish(finalWAV: Data?) async throws -> String {
        // Let the in-flight caption pass unwind before the final decode. A local MLX
        // model asked to run two transcriptions at once stalls both of them.
        let loop = loopTask
        loopTask = nil
        loop?.cancel()
        await loop?.value

        // Prefer the recorder's own WAV: it covers the whole session at export gain,
        // while this buffer starts when the backend finished opening and is capped.
        let wav = finalWAV ?? wavFromPCM16(pcm16)
        let text = try await client.transcribe(
            wav: wav,
            configuration: configuration,
            streamResults: false,
            onEvent: nil,
            onUsage: { [onEvent] usage in onEvent(.usage(usage)) }
        )
        let scrubbed = NativeASRClient.scrubPromptEcho(text, prompt: configuration.prompt)
        onEvent(.final(scrubbed))
        onEvent(.done)
        return scrubbed
    }

    func cancel() async {
        stopped = true
        let loop = loopTask
        loopTask = nil
        loop?.cancel()
        // Wait it out: the caller usually cancels in order to start the final
        // transcription, and a local MLX model cannot serve both at once.
        await loop?.value
    }

    /// Pace refreshes off the measured decode time: a slow model then captions less
    /// often instead of queueing work it can never catch up with.
    private func captionLoop() async {
        while !Task.isCancelled, !stopped {
            let started = ContinuousClock.now
            await pass()
            let elapsed = ContinuousClock.now - started
            let gap = min(Self.maxInterval, max(minInterval, elapsed / 2))
            try? await Task.sleep(for: gap)
        }
    }

    private func pass() async {
        passIndex += 1
        let index = passIndex
        let newFrames = appendedFrames - framesAtLastPass
        framesAtLastPass = appendedFrames
        let buffered = Double(pcm16.count) / 32_000
        let committed = Double(committedBytes) / 32_000
        StreamingASRLog.window.notice(
            """
            pass #\(index) buf=\(buffered, format: .fixed(precision: 1))s \
            committed=\(committed, format: .fixed(precision: 1))s frames=+\(newFrames)
            """
        )
        guard !stopped, pcm16.count - committedBytes >= minPassBytes else { return }
        guard pcm16.count != lastDecodedBytes else { return }

        if pcm16.count - committedBytes > maxOpenBytes {
            await commitHead()
        }
        // Safety cap so a failed/empty commit can never let decode latency grow unboundedly.
        if pcm16.count - committedBytes > maxOpenBytes * 2 {
            committedBytes = max(committedBytes, pcm16.count - keepBytes)
        }

        let openFrom = min(committedBytes, pcm16.count)
        guard let open = copyPCM(from: openFrom, to: pcm16.count),
              open.count >= minPassBytes else { return }

        lastDecodedBytes = pcm16.count
        let started = ContinuousClock.now
        do {
            let text = try await transcribePCM(open)
            let took = ContinuousClock.now - started
            guard !stopped, !text.isEmpty else {
                StreamingASRLog.window.notice("pass #\(index) empty after \(took, privacy: .public)")
                return
            }
            StreamingASRLog.window.notice(
                """
                pass #\(index) ok open=\(Double(open.count) / 32_000, format: .fixed(precision: 1))s \
                took=\(took, privacy: .public) chars=\(text.count)
                """
            )
            onEvent(.partial(text))
        } catch is CancellationError {
            return
        } catch let error as TranscriptionError {
            switch error {
            case .emptyText:
                return
            case let .server(status, _) where status == 401 || status == 403:
                onEvent(.error("转写需要 API Key：请在设置 → 语音识别中填写后重试"))
            case let .localRuntime(message):
                StreamingASRLog.window.error("caption runtime failure: \(message, privacy: .public)")
                onEvent(.error("流式字幕：\(message)"))
            default:
                StreamingASRLog.window.error(
                    "caption failed: \(error.localizedDescription, privacy: .public)"
                )
                onEvent(.error("流式转写失败：\(error.localizedDescription)"))
            }
        } catch {
            onEvent(.error("流式字幕：\(error.localizedDescription)"))
        }
    }

    /// Freeze the head of the open region so the next decodes stay affordable. A failure
    /// here only leaves the region open — the next pass decodes it again and retries.
    private func commitHead() async {
        let target = pcm16.count - keepBytes
        guard target > committedBytes + minPassBytes else { return }
        let cut = quietestCut(from: committedBytes, to: target) ?? target
        // Copy before any await so actor reentrancy (appendPCM truncating pcm16) cannot
        // invalidate indices mid-flight.
        guard let head = copyPCM(from: committedBytes, to: cut) else { return }
        do {
            let text = try await transcribePCM(head)
            guard !stopped, !text.isEmpty else { return }
            StreamingASRLog.window.info(
                "commit head=\(Double(head.count) / 32_000, format: .fixed(precision: 1))s chars=\(text.count)"
            )
            onEvent(.stable(text))
            committedBytes = cut
            onEvent(.partial(""))
        } catch {
            StreamingASRLog.window.info(
                "commit skipped: \(error.localizedDescription, privacy: .public)"
            )
        }
    }

    /// Byte offset of the quietest 100 ms in the last third of the range — the least bad
    /// place to end a committed segment when no real pause is available.
    private func quietestCut(from: Int, to: Int) -> Int? {
        let frameBytes = bytesPerSecond / 10
        guard to - from > frameBytes * 6 else { return nil }
        let searchFrom = max(from + frameBytes, to - (to - from) / 3)
        guard let region = copyPCM(from: searchFrom, to: to), region.count > frameBytes else {
            return nil
        }

        let frameSamples = frameBytes / 2
        let totalSamples = region.count / 2
        var bestOffset: Int?
        var bestEnergy = Double.greatestFiniteMagnitude
        region.withUnsafeBytes { raw in
            var start = 0
            while start + frameSamples <= totalSamples {
                var sum = 0.0
                for index in start..<(start + frameSamples) {
                    let sample = raw.loadUnaligned(fromByteOffset: index * 2, as: Int16.self)
                    let value = Double(Int16(littleEndian: sample))
                    sum += value * value
                }
                if sum < bestEnergy {
                    bestEnergy = sum
                    bestOffset = searchFrom + (start + frameSamples / 2) * 2
                }
                start += frameSamples / 2
            }
        }
        return bestOffset
    }

    /// 0-based offsets into the logical PCM buffer, safe even if Data.startIndex ≠ 0.
    private func copyPCM(from: Int, to: Int) -> Data? {
        guard from >= 0, to > from, to <= pcm16.count else { return nil }
        let start = pcm16.index(pcm16.startIndex, offsetBy: from)
        let end = pcm16.index(pcm16.startIndex, offsetBy: to)
        return Data(pcm16[start..<end])
    }

    private func transcribePCM(_ pcm: Data) async throws -> String {
        let text: String
        if configuration.backend == .integrated,
           configuration.integratedEngine == .senseVoiceOnnx || configuration.integratedEngine == .qwen3MLX {
            let samples = samplesFromPCM16(pcm)
            text = try await NativeASRClient.shared.transcribe(
                samples: samples,
                configuration: configuration,
                priorContext: nil,
                isLivePartial: true
            ).text
        } else {
            let wav = wavFromPCM16(pcm)
            text = try await client.transcribe(
                wav: wav,
                configuration: configuration,
                streamResults: false,
                onEvent: nil,
                onUsage: { [onEvent] usage in onEvent(.usage(usage)) }
            )
        }
        let scrubbed = NativeASRClient.scrubPromptEcho(text, prompt: configuration.prompt)
        if Self.looksLikePromptHallucination(scrubbed, prompt: configuration.prompt) {
            return ""
        }
        return scrubbed
    }

    /// ASR models often echo the hotspot `prompt` during silence / noise.
    private static func looksLikePromptHallucination(_ text: String, prompt: String) -> Bool {
        let compactText = compactASRToken(text)
        guard !compactText.isEmpty else { return true }
        let compactPrompt = compactASRToken(prompt)
        if !compactPrompt.isEmpty {
            let stripped = compactText.replacingOccurrences(of: compactPrompt, with: "")
            if stripped.isEmpty { return true }
        }
        // Known placeholder echoes even when the stored prompt was already cleared.
        let junkRoots = ["localasrmacos", "asrmacos", "qwen3asromlxswiftmacos"]
        for root in junkRoots {
            let stripped = compactText.replacingOccurrences(of: root, with: "")
            if stripped.isEmpty { return true }
        }
        return false
    }

    private static func compactASRToken(_ raw: String) -> String {
        raw.lowercased()
            .replacingOccurrences(of: "，", with: ",")
            .unicodeScalars
            .filter { CharacterSet.alphanumerics.contains($0) }
            .map(String.init)
            .joined()
    }

    private func samplesFromPCM16(_ pcm: Data) -> [Float] {
        var samples = [Float](repeating: 0, count: pcm.count / 2)
        pcm.withUnsafeBytes { raw in
            let ints = raw.bindMemory(to: Int16.self)
            for index in 0..<samples.count {
                samples[index] = Float(Int16(littleEndian: ints[index])) / Float(Int16.max)
            }
        }
        return samples
    }

    private func wavFromPCM16(_ pcm: Data) -> Data {
        let samples = samplesFromPCM16(pcm)
        return WAVEncoder.encode(samples: samples, inputSampleRate: Double(WAVEncoder.outputSampleRate))
    }
}
