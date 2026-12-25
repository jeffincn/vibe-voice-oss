import Foundation
import VibeVoicePinyin
import VibeVoiceShared

/// Pluggable engine executed inside `Linghan.app` (never inside IMK) to serve
/// Scheme 2B constrained decoding / semantic association requests.
protocol Semantic2BModelEngine: AnyObject, Sendable {
    var modelID: String? { get }
    var isModelLoaded: Bool { get }
    func predict(for request: Semantic2BRequest) -> Semantic2BResponse
    func releaseMemoryOnPressure()
}

/// Default standby engine used when no 0.5B 4-bit model artifact is installed
/// under `~/Documents/VibeVoiceOSS/Models/`. Reports `modelLoaded: false` so
/// the IMK client transparently degrades to Scheme 2A (`TinyAssociationLM`).
final class StandbySemantic2BEngine: Semantic2BModelEngine, Sendable {
    let modelID: String? = nil
    let isModelLoaded: Bool = false

    func predict(for request: Semantic2BRequest) -> Semantic2BResponse {
        Semantic2BResponse(
            requestID: request.requestID,
            modelLoaded: false,
            modelID: nil,
            candidates: [],
            topicVector: nil,
            inferenceMs: 0
        )
    }

    func releaseMemoryOnPressure() {}
}

/// Process-isolated Scheme 2B IPC host managed by `Linghan.app`.
/// Listens on an owner-only Unix domain socket and handles memory-pressure
/// eviction without affecting the IMK keystroke process.
final class Semantic2BService: @unchecked Sendable {
    static let shared = Semantic2BService()

    private let engine: Semantic2BModelEngine
    private let server: Semantic2BServer
    private var memoryPressureSource: DispatchSourceMemoryPressure?

    var isRunning: Bool { server.isRunning }

    init(
        engine: Semantic2BModelEngine = StandbySemantic2BEngine(),
        socketURL: URL = Semantic2BIPC.defaultSocketURL()
    ) {
        self.engine = engine
        self.server = Semantic2BServer(socketURL: socketURL) { request in
            guard AssociationPreferences.isAsyncSemanticEnabled() else {
                return Semantic2BResponse(
                    requestID: request.requestID,
                    modelLoaded: false,
                    modelID: engine.modelID,
                    candidates: [],
                    topicVector: nil,
                    inferenceMs: 0
                )
            }
            return engine.predict(for: request)
        }
    }

    func start() {
        let started = server.start()
        guard started, memoryPressureSource == nil else { return }
        let source = DispatchSource.makeMemoryPressureSource(
            eventMask: [.warning, .critical],
            queue: DispatchQueue.global(qos: .utility)
        )
        source.setEventHandler { [weak self] in
            self?.engine.releaseMemoryOnPressure()
        }
        source.resume()
        memoryPressureSource = source
    }

    func stop() {
        memoryPressureSource?.cancel()
        memoryPressureSource = nil
        server.stop()
    }
}
