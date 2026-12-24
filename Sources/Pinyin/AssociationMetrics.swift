import Foundation

/// Lightweight, thread-safe end-side telemetry for post-commit association
/// impressions, selections, skips (continue typing), and explicit dismissals.
///
/// Tracks metrics segmented by `AppSceneBucket` and candidate source
/// (`l1_l2` vs `l3_2a`) to calibrate confidence-gate thresholds and compare
/// L1+L2 against Stage 3 async semantic merges.
public final class AssociationMetrics: @unchecked Sendable {
    public static let shared = AssociationMetrics()

    public enum Source: String, Codable, Sendable, CaseIterable {
        case l1L2 = "l1_l2"
        case l32A = "l3_2a"
    }

    public struct BucketStats: Codable, Equatable, Sendable {
        public var impressions: Int = 0
        public var selected: Int = 0
        public var skippedAndContinued: Int = 0
        public var dismissed: Int = 0

        public init(
            impressions: Int = 0,
            selected: Int = 0,
            skippedAndContinued: Int = 0,
            dismissed: Int = 0
        ) {
            self.impressions = impressions
            self.selected = selected
            self.skippedAndContinued = skippedAndContinued
            self.dismissed = dismissed
        }

        /// Ratio of impressions where the user ignored the bar and continued
        /// typing pinyin letters (`skippedAndContinued / impressions`).
        public var invalidAnnoyanceRate: Double {
            guard impressions > 0 else { return 0 }
            return Double(skippedAndContinued) / Double(impressions)
        }

        public var acceptanceRate: Double {
            guard impressions > 0 else { return 0 }
            return Double(selected) / Double(impressions)
        }
    }

    private struct Snapshot: Codable {
        var buckets: [String: BucketStats]
    }

    private let lock = NSLock()
    private let storageURL: URL?
    private var buckets: [String: BucketStats] = [:]
    private var pendingWrites = 0
    private let persistEveryEvents = 25

    public init(storageURL: URL? = nil) {
        self.storageURL = storageURL
        if let storageURL, let data = try? Data(contentsOf: storageURL),
           let decoded = try? JSONDecoder().decode(Snapshot.self, from: data) {
            self.buckets = decoded.buckets
        }
    }

    public static func defaultStorageURL() -> URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support")
        return base
            .appendingPathComponent("VibeVoiceOSS", isDirectory: true)
            .appendingPathComponent("association_metrics.json")
    }

    private static func bucketKey(scene: AppSceneBucket, source: Source) -> String {
        "\(scene.rawValue)|\(source.rawValue)"
    }

    public func recordImpression(scene: AppSceneBucket, source: Source) {
        lock.lock()
        let key = Self.bucketKey(scene: scene, source: source)
        buckets[key, default: BucketStats()].impressions += 1
        let shouldFlush = bumpWriteCounterLocked()
        let snapshot = shouldFlush ? Snapshot(buckets: buckets) : nil
        lock.unlock()
        if let snapshot { persistAsync(snapshot) }
    }

    /// Re-attributes an already-counted impression when Stage 3 async results
    /// merge into the active candidate bar before the user navigates.
    public func promoteImpressionSource(scene: AppSceneBucket, from: Source, to: Source) {
        guard from != to else { return }
        lock.lock()
        let oldKey = Self.bucketKey(scene: scene, source: from)
        let newKey = Self.bucketKey(scene: scene, source: to)
        if var oldStats = buckets[oldKey], oldStats.impressions > 0 {
            oldStats.impressions -= 1
            buckets[oldKey] = oldStats
        }
        buckets[newKey, default: BucketStats()].impressions += 1
        let shouldFlush = bumpWriteCounterLocked()
        let snapshot = shouldFlush ? Snapshot(buckets: buckets) : nil
        lock.unlock()
        if let snapshot { persistAsync(snapshot) }
    }

    public func recordSelection(scene: AppSceneBucket, source: Source) {
        lock.lock()
        let key = Self.bucketKey(scene: scene, source: source)
        buckets[key, default: BucketStats()].selected += 1
        let shouldFlush = bumpWriteCounterLocked()
        let snapshot = shouldFlush ? Snapshot(buckets: buckets) : nil
        lock.unlock()
        if let snapshot { persistAsync(snapshot) }
    }

    public func recordSkipAndContinue(scene: AppSceneBucket, source: Source) {
        lock.lock()
        let key = Self.bucketKey(scene: scene, source: source)
        buckets[key, default: BucketStats()].skippedAndContinued += 1
        let shouldFlush = bumpWriteCounterLocked()
        let snapshot = shouldFlush ? Snapshot(buckets: buckets) : nil
        lock.unlock()
        if let snapshot { persistAsync(snapshot) }
    }

    public func recordDismiss(scene: AppSceneBucket, source: Source) {
        lock.lock()
        let key = Self.bucketKey(scene: scene, source: source)
        buckets[key, default: BucketStats()].dismissed += 1
        let shouldFlush = bumpWriteCounterLocked()
        let snapshot = shouldFlush ? Snapshot(buckets: buckets) : nil
        lock.unlock()
        if let snapshot { persistAsync(snapshot) }
    }

    public func stats(scene: AppSceneBucket, source: Source) -> BucketStats {
        lock.lock(); defer { lock.unlock() }
        return buckets[Self.bucketKey(scene: scene, source: source)] ?? BucketStats()
    }

    public func overallStats() -> BucketStats {
        lock.lock(); defer { lock.unlock() }
        var total = BucketStats()
        for b in buckets.values {
            total.impressions += b.impressions
            total.selected += b.selected
            total.skippedAndContinued += b.skippedAndContinued
            total.dismissed += b.dismissed
        }
        return total
    }

    public func allBuckets() -> [String: BucketStats] {
        lock.lock(); defer { lock.unlock() }
        return buckets
    }

    public func reset() {
        lock.lock()
        buckets.removeAll(keepingCapacity: false)
        pendingWrites = 0
        lock.unlock()
        if let storageURL {
            try? FileManager.default.removeItem(at: storageURL)
        }
    }

    public func flush() {
        guard storageURL != nil else { return }
        lock.lock()
        let snapshot = Snapshot(buckets: buckets)
        pendingWrites = 0
        lock.unlock()
        persistSynchronously(snapshot)
    }

    private func bumpWriteCounterLocked() -> Bool {
        guard storageURL != nil else { return false }
        pendingWrites += 1
        if pendingWrites >= persistEveryEvents {
            pendingWrites = 0
            return true
        }
        return false
    }

    private func persistAsync(_ snapshot: Snapshot) {
        DispatchQueue.global(qos: .utility).async { [weak self] in
            self?.persistSynchronously(snapshot)
        }
    }

    private func persistSynchronously(_ snapshot: Snapshot) {
        guard let storageURL else { return }
        let dir = storageURL.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        guard let data = try? JSONEncoder().encode(snapshot) else { return }
        try? data.write(to: storageURL, options: .atomic)
    }
}
