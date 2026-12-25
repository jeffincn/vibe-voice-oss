import Foundation
import VibeVoiceShared

/// Stage 3 `SemanticAssociationBackend` that delegates semantic scoring and
/// constrained candidate decoding to `Linghan.app` over owner-only `AF_UNIX` IPC.
///
/// Guarantees:
/// - **Zero LLM weights in IMK**: `VibeVoiceInputMethod.app` only sends compact
///   JSON envelopes and receives bounded candidates + optional `topicVector`.
/// - **Strict non-blocking degradation**: if `Linghan.app` is not running, has
///   no 2B model loaded, or misses `timeoutMs`, returns empty immediately so
///   `CompositeSemanticAssociationBackend` falls back to 2A → `NLEmbedding` → L1+L2.
public final class Semantic2BAssociationBackend: SemanticAssociationBackend, @unchecked Sendable {
    public static let sourceTag = "l3_xpc_2b"

    private let client: Semantic2BClient

    public var isAvailable: Bool {
        client.isServerReachable
    }

    public init(client: Semantic2BClient = Semantic2BClient()) {
        self.client = client
    }

    public func predict(for request: AsyncSemanticRequest) -> [AsyncSemanticCandidate] {
        predictWithTopic(for: request).candidates
    }

    public func predictWithTopic(for request: AsyncSemanticRequest) -> AsyncSemanticPrediction {
        guard client.isServerReachable, !request.trigger.isEmpty else {
            return AsyncSemanticPrediction(candidates: [], topicVector: nil)
        }
        let ipcReq = Semantic2BRequest(
            trigger: request.trigger,
            previousWord: request.previousWord,
            contextTail: request.contextTail,
            sceneRawValue: request.scene.rawValue,
            allowBilingual: request.allowBilingual,
            maxCandidates: 6,
            timeoutMs: request.timeoutMs
        )
        guard let response = client.request(ipcReq), response.modelLoaded else {
            return AsyncSemanticPrediction(candidates: [], topicVector: nil)
        }
        let candidates = response.candidates.prefix(6).map {
            AsyncSemanticCandidate(
                text: $0.text,
                confidence: $0.confidence,
                source: $0.source.isEmpty ? Self.sourceTag : $0.source,
                isBilingual: $0.isBilingual
            )
        }
        return AsyncSemanticPrediction(
            candidates: candidates,
            topicVector: response.topicVector.flatMap { $0.isEmpty ? nil : $0 }
        )
    }
}
