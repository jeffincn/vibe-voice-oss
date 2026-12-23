import Foundation

/// A candidate produced asynchronously off the IMK keystroke thread (Stage 3:
/// e.g. a compact distilled Core ML LM or an XPC/app-side 0.5B 4-bit model).
public struct AsyncSemanticCandidate: Equatable, Sendable {
    public let text: String
    /// Normalized confidence in [0, 1].
    public let confidence: Double
    public let source: String
    public let isBilingual: Bool

    public init(
        text: String,
        confidence: Double,
        source: String = "async_semantic",
        isBilingual: Bool = false
    ) {
        self.text = text
        self.confidence = min(1.0, max(0.0, confidence))
        self.source = source
        self.isBilingual = isBilingual
    }
}

/// Request envelope passed to an out-of-process or background semantic
/// association provider. Implementations must respect `timeoutMs` and never
/// block the IMK synchronous fast path.
public struct AsyncSemanticRequest: Equatable, Sendable {
    public let trigger: String
    public let previousWord: String
    public let contextTail: String
    public let scene: AppSceneBucket
    public let allowBilingual: Bool
    public let timeoutMs: Int

    public init(
        trigger: String,
        previousWord: String = "",
        contextTail: String = "",
        scene: AppSceneBucket = .general,
        allowBilingual: Bool = false,
        timeoutMs: Int = 180
    ) {
        self.trigger = trigger
        self.previousWord = previousWord
        self.contextTail = String(contextTail.suffix(256))
        self.scene = scene
        self.allowBilingual = allowBilingual
        self.timeoutMs = max(10, timeoutMs)
    }
}

/// Stage 3 protocol reserving a zero-blocking seam for asynchronous semantic
/// slow-path providers (Scheme 2A distilled Core ML LM or Scheme 2B XPC 0.5B).
/// When unavailable or timed out, IMK falls back seamlessly to L1 + L2.
public protocol AsyncSemanticAssociationProvider: AnyObject, Sendable {
    var isAvailable: Bool { get }
    func cachedCandidates(for request: AsyncSemanticRequest) -> [AsyncSemanticCandidate]
    func prefetch(
        request: AsyncSemanticRequest,
        completion: @escaping @Sendable ([AsyncSemanticCandidate]) -> Void
    )
}

/// Default zero-overhead implementation used when no L3 provider is active.
public final class NoOpAsyncSemanticProvider: AsyncSemanticAssociationProvider, Sendable {
    public static let shared = NoOpAsyncSemanticProvider()
    public var isAvailable: Bool { false }

    public init() {}

    public func cachedCandidates(for request: AsyncSemanticRequest) -> [AsyncSemanticCandidate] {
        []
    }

    public func prefetch(
        request: AsyncSemanticRequest,
        completion: @escaping @Sendable ([AsyncSemanticCandidate]) -> Void
    ) {
        completion([])
    }
}
