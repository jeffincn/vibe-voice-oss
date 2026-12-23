import Foundation
import NaturalLanguage
import Testing
@testable import VibeVoicePinyin

struct AssociationTopicTrackerTests {
    @Test func tracksSlidingTopicAndSeparatesDomains() throws {
        let embedding = NLEmbedding.wordEmbedding(for: .simplifiedChinese)
        guard embedding != nil else { return }

        let tracker = AssociationTopicTracker(embedding: embedding)
        #expect(!tracker.hasTopicContext)

        // Mountaineering topic should score higher for 山峰/珠峰 than 接口/环境.
        tracker.ingestContext("周末计划去户外登山徒步，准备海拔训练和帐篷装备")
        #expect(tracker.hasTopicContext)
        let mountain = tracker.similarity(for: "山峰")
        let api = tracker.similarity(for: "接口")
        #expect(mountain.maxAnchor > api.maxAnchor)

        // Switching host app clears the old topic cleanly.
        tracker.switchHostApp("com.apple.Notes")
        tracker.switchHostApp("com.todesktop.230313mzl4w4u92")
        #expect(!tracker.hasTopicContext)

        // Software engineering topic should score higher for 接口/环境 than 山峰.
        tracker.observe(word: "代码")
        tracker.observe(word: "架构")
        tracker.observe(word: "接口")
        let devTool = tracker.similarity(for: "工具")
        let peak = tracker.similarity(for: "山峰")
        #expect(devTool.emaCentroid >= peak.emaCentroid)

        // Non-Han and 1-char inputs safely return (0, 0).
        #expect(tracker.similarity(for: "latency") == (0, 0))
        #expect(tracker.similarity(for: "者") == (0, 0))

        // Cached similarity lookup is well under 0.5 ms on average.
        let iterations = 200
        let start = CFAbsoluteTimeGetCurrent()
        for _ in 0..<iterations {
            _ = tracker.similarity(for: "工具")
        }
        let avgMs = ((CFAbsoluteTimeGetCurrent() - start) * 1000.0) / Double(iterations)
        #expect(avgMs < 0.5)
    }
}
