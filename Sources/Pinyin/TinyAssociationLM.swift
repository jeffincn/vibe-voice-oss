import Foundation

#if canImport(CoreML)
import CoreML
#endif

/// Fixed-shape contract for the Scheme 2A Core ML Tiny Association LM.
/// Keeping shapes strictly static eliminates Core ML dynamic-shape jitter on ANE/NPU.
public enum TinyAssociationLMContract {
    public static let contextLength = 8
    public static let candidateBatchSize = 16
    public static let topicDimension = 64
    public static let padTokenID: Int32 = 0
    public static let unkTokenID: Int32 = 1
    public static let modelDirectoryName = "TinyAssociationLM"
    public static let compiledModelName = "VibeTinyAssociationLM.mlmodelc"
    public static let vocabFileName = "vocab.json"
}

public enum TinyAssociationLMStatus: Equatable, Sendable {
    case ready(vocabSize: Int)
    case unavailable(String)
}

public struct TinyAssociationLMResult: Equatable, Sendable {
    public let scores: [String: Double]
    public let topicVector: [Float]
}

/// Runtime wrapper for the Scheme 2A fixed-shape Core ML next-word scorer.
/// Never generates free text; scores candidate words and extracts a normalized
/// context topic vector in a single static forward pass.
public final class TinyAssociationLM: @unchecked Sendable {
    public let status: TinyAssociationLMStatus

    public var isAvailable: Bool {
        if case .ready = status { return true }
        return false
    }

    private let vocab: [String: Int32]
    #if canImport(CoreML)
    private let model: MLModel?
    #endif

    public init(directoryURL: URL?) {
        guard let directoryURL else {
            self.vocab = [:]
            #if canImport(CoreML)
            self.model = nil
            #endif
            self.status = .unavailable("No TinyAssociationLM directory configured")
            return
        }
        let modelURL = directoryURL.appendingPathComponent(TinyAssociationLMContract.compiledModelName)
        let vocabURL = directoryURL.appendingPathComponent(TinyAssociationLMContract.vocabFileName)

        guard FileManager.default.fileExists(atPath: modelURL.path),
              FileManager.default.fileExists(atPath: vocabURL.path) else {
            self.vocab = [:]
            #if canImport(CoreML)
            self.model = nil
            #endif
            self.status = .unavailable("TinyAssociationLM artifacts not bundled")
            return
        }

        do {
            let vocabData = try Data(contentsOf: vocabURL)
            let tokens = try JSONDecoder().decode([String].self, from: vocabData)
            var map: [String: Int32] = [:]
            map.reserveCapacity(tokens.count)
            for (idx, token) in tokens.enumerated() {
                map[token] = Int32(idx)
            }

            #if canImport(CoreML)
            let config = MLModelConfiguration()
            config.computeUnits = .all
            let loaded = try MLModel(contentsOf: modelURL, configuration: config)
            self.vocab = map
            self.model = loaded
            self.status = .ready(vocabSize: tokens.count)
            #else
            self.vocab = map
            self.status = .unavailable("CoreML unavailable on this platform")
            #endif
        } catch {
            self.vocab = [:]
            #if canImport(CoreML)
            self.model = nil
            #endif
            self.status = .unavailable("Failed to load TinyAssociationLM: \(error.localizedDescription)")
        }
    }

    public static func bundledDirectoryURL(bundle: Bundle = .main) -> URL? {
        if let url = bundle.resourceURL?.appendingPathComponent(TinyAssociationLMContract.modelDirectoryName),
           FileManager.default.fileExists(atPath: url.appendingPathComponent(TinyAssociationLMContract.compiledModelName).path) {
            return url
        }
        return nil
    }

    /// Encode a context token sequence into a left-padded fixed-length `[1, 8]` Int32 array.
    public func encodeContext(_ tokens: [String]) -> [Int32] {
        var out = Array(repeating: TinyAssociationLMContract.padTokenID, count: TinyAssociationLMContract.contextLength)
        let tail = tokens.suffix(TinyAssociationLMContract.contextLength)
        let start = TinyAssociationLMContract.contextLength - tail.count
        for (offset, token) in tail.enumerated() {
            out[start + offset] = vocab[token] ?? TinyAssociationLMContract.unkTokenID
        }
        return out
    }

    /// Encode candidate tokens into a right-padded fixed-length `[1, 16]` Int32 array.
    public func encodeCandidates(_ candidates: [String]) -> [Int32] {
        var out = Array(repeating: TinyAssociationLMContract.padTokenID, count: TinyAssociationLMContract.candidateBatchSize)
        for (idx, candidate) in candidates.prefix(TinyAssociationLMContract.candidateBatchSize).enumerated() {
            out[idx] = vocab[candidate] ?? TinyAssociationLMContract.unkTokenID
        }
        return out
    }

    public func score(contextTokens: [String], candidates: [String]) -> TinyAssociationLMResult? {
        guard isAvailable, !candidates.isEmpty else { return nil }
        #if canImport(CoreML)
        guard let model else { return nil }
        let limited = Array(candidates.prefix(TinyAssociationLMContract.candidateBatchSize))
        let ctxIDs = encodeContext(contextTokens)
        let candIDs = encodeCandidates(limited)

        do {
            return try autoreleasepool {
                let ctxArray = try MLMultiArray(shape: [1, NSNumber(value: TinyAssociationLMContract.contextLength)], dataType: .int32)
                let candArray = try MLMultiArray(shape: [1, NSNumber(value: TinyAssociationLMContract.candidateBatchSize)], dataType: .int32)

                let ctxPtr = ctxArray.dataPointer.bindMemory(to: Int32.self, capacity: TinyAssociationLMContract.contextLength)
                for i in 0..<TinyAssociationLMContract.contextLength { ctxPtr[i] = ctxIDs[i] }

                let candPtr = candArray.dataPointer.bindMemory(to: Int32.self, capacity: TinyAssociationLMContract.candidateBatchSize)
                for i in 0..<TinyAssociationLMContract.candidateBatchSize { candPtr[i] = candIDs[i] }

                let input = try MLDictionaryFeatureProvider(dictionary: [
                    "context_ids": MLFeatureValue(multiArray: ctxArray),
                    "candidate_ids": MLFeatureValue(multiArray: candArray),
                ])
                let output = try model.prediction(from: input)
                guard let scoresArray = output.featureValue(for: "scores")?.multiArrayValue,
                      let topicArray = output.featureValue(for: "topic_vec")?.multiArrayValue else {
                    return nil
                }

                let scorePtr = scoresArray.dataPointer.bindMemory(to: Float.self, capacity: TinyAssociationLMContract.candidateBatchSize)
                var resultScores: [String: Double] = [:]
                resultScores.reserveCapacity(limited.count)
                for (idx, word) in limited.enumerated() where candIDs[idx] != TinyAssociationLMContract.unkTokenID {
                    let raw = Double(scorePtr[idx])
                    // Map logit to calibrated [0, 1] confidence via sigmoid.
                    let conf = 1.0 / (1.0 + exp(-raw * 0.5))
                    resultScores[word] = min(0.95, max(0.0, conf))
                }

                let topicPtr = topicArray.dataPointer.bindMemory(to: Float.self, capacity: TinyAssociationLMContract.topicDimension)
                let topic = (0..<TinyAssociationLMContract.topicDimension).map { topicPtr[$0] }
                return TinyAssociationLMResult(scores: resultScores, topicVector: topic)
            }
        } catch {
            return nil
        }
        #else
        return nil
        #endif
    }
}

/// Stage 3 `SemanticAssociationBackend` backed by the Scheme 2A fixed-shape Core ML LM.
/// Uses `MmapNgramStore` to recall candidate next words, then scores them in a single
/// static forward pass on ANE/NPU off the IMK keystroke thread.
public final class TinyAssociationLMBackend: SemanticAssociationBackend, @unchecked Sendable {
    public static let sourceTag = "l3_tiny_lm_2a"

    private let lm: TinyAssociationLM
    private let ngramStore: MmapNgramStore

    public var isAvailable: Bool { lm.isAvailable }

    public init(
        lm: TinyAssociationLM = TinyAssociationLM(directoryURL: TinyAssociationLM.bundledDirectoryURL()),
        ngramStore: MmapNgramStore = .shared
    ) {
        self.lm = lm
        self.ngramStore = ngramStore
    }

    public func predict(for request: AsyncSemanticRequest) -> [AsyncSemanticCandidate] {
        predictWithTopic(for: request).candidates
    }

    public func predictWithTopic(for request: AsyncSemanticRequest) -> AsyncSemanticPrediction {
        guard lm.isAvailable, !request.trigger.isEmpty else {
            return AsyncSemanticPrediction(candidates: [], topicVector: nil)
        }
        let pool: [String]
        if ngramStore.isReady {
            pool = ngramStore
                .bigramCandidates(after: request.trigger, limit: TinyAssociationLMContract.candidateBatchSize)
                .map(\.text)
        } else {
            return AsyncSemanticPrediction(candidates: [], topicVector: nil)
        }
        guard !pool.isEmpty else {
            return AsyncSemanticPrediction(candidates: [], topicVector: nil)
        }

        var context: [String] = []
        if !request.previousWord.isEmpty { context.append(request.previousWord) }
        context.append(request.trigger)

        guard let scored = lm.score(contextTokens: context, candidates: pool) else {
            return AsyncSemanticPrediction(candidates: [], topicVector: nil)
        }

        let candidates = scored.scores
            .filter { $0.value >= 0.35 }
            .sorted { lhs, rhs in
                if lhs.value != rhs.value { return lhs.value > rhs.value }
                return lhs.key < rhs.key
            }
            .prefix(6)
            .map { AsyncSemanticCandidate(text: $0.key, confidence: $0.value, source: Self.sourceTag) }
        return AsyncSemanticPrediction(
            candidates: candidates,
            topicVector: scored.topicVector.isEmpty ? nil : scored.topicVector
        )
    }
}

/// Chains multiple Stage 3 backends, returning the first non-empty result.
/// Used to prefer Scheme 2A Core ML LM when bundled while falling back seamlessly
/// to the zero-download `ContextualSemanticAssociationBackend`.
public final class CompositeSemanticAssociationBackend: SemanticAssociationBackend, @unchecked Sendable {
    private let backends: [SemanticAssociationBackend]

    public var isAvailable: Bool { backends.contains(where: \.isAvailable) }

    public init(_ backends: [SemanticAssociationBackend]) {
        self.backends = backends
    }

    public func predict(for request: AsyncSemanticRequest) -> [AsyncSemanticCandidate] {
        predictWithTopic(for: request).candidates
    }

    public func predictWithTopic(for request: AsyncSemanticRequest) -> AsyncSemanticPrediction {
        var fallbackTopic: [Float]?
        for backend in backends where backend.isAvailable {
            let prediction = backend.predictWithTopic(for: request)
            if fallbackTopic == nil, let vec = prediction.topicVector, !vec.isEmpty {
                fallbackTopic = vec
            }
            if !prediction.candidates.isEmpty {
                return AsyncSemanticPrediction(
                    candidates: prediction.candidates,
                    topicVector: prediction.topicVector ?? fallbackTopic
                )
            }
        }
        return AsyncSemanticPrediction(candidates: [], topicVector: fallbackTopic)
    }
}
