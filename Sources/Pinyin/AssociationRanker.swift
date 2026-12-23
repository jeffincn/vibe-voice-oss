import Foundation

#if canImport(CoreML)
import CoreML
#endif

/// Fixed 28-dimensional dense feature vector consumed by the batched Stage 2
/// L2 association reranker (`VibeAssociationRanker.mlmodelc`).
public struct AssociationFeatureVector: Sendable {
    public static let featureCount = 28
    public static let maxBatchSize = 48

    public var values: [Float]

    public init(values: [Float] = Array(repeating: 0, count: featureCount)) {
        if values.count == Self.featureCount {
            self.values = values
        } else {
            var padded = Array(repeating: Float(0), count: Self.featureCount)
            let count = min(values.count, Self.featureCount)
            for i in 0..<count {
                padded[i] = values[i]
            }
            self.values = padded
        }
    }

    public subscript(index: Int) -> Float {
        get { values[index] }
        set { values[index] = newValue }
    }
}

public enum AssociationRankerStatus: Equatable, Sendable {
    case disabled
    case ready(version: String)
    case unavailable(String)
}

/// Batched residual scorer for post-commit associations. Returns a bounded
/// score delta in `[-2.5, +2.5]` for each input feature vector.
public protocol AssociationRanker: AnyObject, Sendable {
    var status: AssociationRankerStatus { get }
    var isCoreMLActive: Bool { get }
    func scoreBatch(_ vectors: [AssociationFeatureVector]) -> [Double]
}

/// Deterministic calibrated fallback over the exact same 28-d feature vector
/// used by `VibeAssociationRanker.mlmodelc`.
public final class LinearAssociationRanker: AssociationRanker, Sendable {
    public static let maxDelta: Double = 2.5
    public var status: AssociationRankerStatus { .disabled }
    public var isCoreMLActive: Bool { false }

    public init() {}

    public func scoreBatch(_ vectors: [AssociationFeatureVector]) -> [Double] {
        vectors.map { Self.scoreOne($0) }
    }

    static func scoreOne(_ v: AssociationFeatureVector) -> Double {
        let f = v.values
        var logit = 0.0
        logit += 0.35 * Double(f[0])    // bigramLogProb (negative)
        logit += 0.90 * Double(f[1])    // trigramLogProb (negative)
        logit += 0.55 * Double(f[2])    // hasTrigramMatch
        logit += 0.45 * Double(f[3])    // pmiNorm
        logit -= 0.70 * Double(f[6])    // isFunctionWord penalty
        logit += 0.50 * Double(f[8])    // longTermTransitionNorm
        logit += 0.45 * Double(f[9])    // shortTermSessionNorm
        logit += 0.25 * Double(f[10])   // userUnigramNorm
        logit += 0.40 * Double(f[11])   // isDualSourceConfirmed
        logit += 0.20 * Double(f[12])   // isConfirmedPersonal
        logit -= 1.35 * Double(f[13])   // skipPenaltyNorm
        logit += 0.20 * Double(f[14])   // bayesianPersonalWeight
        logit += 0.35 * Double(f[15])   // inDocumentCooccurrence
        logit += 0.50 * Double(f[21])   // domainTagMatch
        logit += 0.95 * Double(f[22])   // topicCosineMax
        logit += 0.75 * Double(f[23])   // topicCosineEMA
        logit += 0.20 * Double(f[24])   // sourceCountNorm
        logit += 0.15 * Double(f[25])   // isCuratedAnchor
        logit -= 0.45 * Double(f[26])   // isLexiconFallbackOnly
        logit += 0.70 * Double(f[27])   // l3AsyncScoreNorm
        return maxDelta * tanh(logit)
    }
}

/// Core ML batched L2 reranker running `[48, 28] -> [48, 1]` in a single call
/// per keystroke using direct `UnsafeMutablePointer<Float>` buffer copies.
public final class CoreMLAssociationRanker: AssociationRanker, @unchecked Sendable {
    public let status: AssociationRankerStatus
    public var isCoreMLActive: Bool {
        #if canImport(CoreML)
        return model != nil
        #else
        return false
        #endif
    }

    private let fallback: LinearAssociationRanker
    #if canImport(CoreML)
    private let model: MLModel?
    #endif

    public init(
        modelURL: URL?,
        fallback: LinearAssociationRanker = LinearAssociationRanker()
    ) {
        self.fallback = fallback
        #if canImport(CoreML)
        guard let modelURL else {
            self.model = nil
            self.status = .unavailable("No association ranker model installed")
            return
        }
        do {
            let config = MLModelConfiguration()
            config.computeUnits = .all
            let loaded = try MLModel(contentsOf: modelURL, configuration: config)
            let desc = loaded.modelDescription
            guard let inConstraint = desc.inputDescriptionsByName["features"]?.multiArrayConstraint,
                  inConstraint.shape == [
                      NSNumber(value: AssociationFeatureVector.maxBatchSize),
                      NSNumber(value: AssociationFeatureVector.featureCount),
                  ],
                  inConstraint.dataType == .float32,
                  let outConstraint = desc.outputDescriptionsByName["delta"]?.multiArrayConstraint,
                  outConstraint.shape == [
                      NSNumber(value: AssociationFeatureVector.maxBatchSize),
                      NSNumber(value: 1),
                  ],
                  outConstraint.dataType == .float32 else {
                self.model = nil
                self.status = .unavailable("Expected features[48,28] -> delta[48,1] (Float32)")
                return
            }
            self.model = loaded
            self.status = .ready(version: modelURL.deletingPathExtension().lastPathComponent)
        } catch {
            self.model = nil
            self.status = .unavailable(error.localizedDescription)
        }
        #else
        self.status = .unavailable("Core ML is unavailable")
        #endif
    }

    public func scoreBatch(_ vectors: [AssociationFeatureVector]) -> [Double] {
        guard !vectors.isEmpty else { return [] }
        #if canImport(CoreML)
        guard let model else {
            return fallback.scoreBatch(vectors)
        }
        let batch = AssociationFeatureVector.maxBatchSize
        let width = AssociationFeatureVector.featureCount
        let activeCount = min(vectors.count, batch)
        guard let inputArray = try? MLMultiArray(
            shape: [NSNumber(value: batch), NSNumber(value: width)],
            dataType: .float32
        ) else {
            return fallback.scoreBatch(vectors)
        }

        // Zero-initialize then copy active rows directly into the backing buffer.
        let dst = inputArray.dataPointer.assumingMemoryBound(to: Float.self)
        dst.update(repeating: 0, count: batch * width)
        for row in 0..<activeCount {
            let src = vectors[row].values
            let rowPtr = dst.advanced(by: row * width)
            for col in 0..<width {
                rowPtr[col] = src[col]
            }
        }

        guard let provider = try? MLDictionaryFeatureProvider(dictionary: [
            "features": MLFeatureValue(multiArray: inputArray)
        ]),
        let prediction = try? model.prediction(from: provider),
        let outputArray = prediction.featureValue(for: "delta")?.multiArrayValue,
        outputArray.dataType == .float32,
        outputArray.count >= activeCount else {
            return fallback.scoreBatch(vectors)
        }

        let srcOut = outputArray.dataPointer.assumingMemoryBound(to: Float.self)
        var scores = [Double](repeating: 0, count: vectors.count)
        for i in 0..<activeCount {
            let val = Double(srcOut[i])
            if !val.isFinite {
                return fallback.scoreBatch(vectors)
            }
            scores[i] = max(-LinearAssociationRanker.maxDelta, min(LinearAssociationRanker.maxDelta, val))
        }
        if vectors.count > activeCount {
            let tail = fallback.scoreBatch(Array(vectors.dropFirst(activeCount)))
            for (idx, val) in tail.enumerated() {
                scores[activeCount + idx] = val
            }
        }
        return scores
        #else
        return fallback.scoreBatch(vectors)
        #endif
    }
}

public enum AssociationRankerFactory {
    public static let shared: AssociationRanker = make()

    public static func make() -> AssociationRanker {
        make(override: downloadedModelURL, bundled: bundledModelURL())
    }

    static func make(override: URL?, bundled: URL?) -> AssociationRanker {
        for url in [override, bundled].compactMap({ $0 }) {
            let ranker = CoreMLAssociationRanker(modelURL: url)
            if case .ready = ranker.status { return ranker }
        }
        return LinearAssociationRanker()
    }

    private static var downloadedModelURL: URL? {
        let url = FileManager.default
            .urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent(
                "VibeVoiceOSS/Models/AssociationRanker/VibeAssociationRanker.mlmodelc",
                isDirectory: true
            )
        return FileManager.default.fileExists(atPath: url.path) ? url : nil
    }

    public static func bundledModelURL(bundle: Bundle = .main) -> URL? {
        bundle.url(
            forResource: "VibeAssociationRanker",
            withExtension: "mlmodelc",
            subdirectory: "AssociationRanker"
        ) ?? bundle.url(forResource: "VibeAssociationRanker", withExtension: "mlmodelc")
    }
}
