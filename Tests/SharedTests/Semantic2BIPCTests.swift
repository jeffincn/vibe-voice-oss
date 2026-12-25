import Foundation
import Testing
@testable import VibeVoiceShared

struct Semantic2BIPCTests {
    private static func makeTempSocketURL() -> URL {
        let dir = URL(fileURLWithPath: "/tmp/vv-2b-test-\(UUID().uuidString.prefix(8))", isDirectory: true)
        return dir.appendingPathComponent("s.sock")
    }

    @Test func roundTripRequestAndResponseWithTopicVector() {
        let socketURL = Self.makeTempSocketURL()
        defer { try? FileManager.default.removeItem(at: socketURL.deletingLastPathComponent()) }

        let server = Semantic2BServer(socketURL: socketURL) { req in
            #expect(req.trigger == "优化")
            #expect(req.sceneRawValue == "ideTerminal")
            #expect(req.allowBilingual == true)
            #expect(req.maxCandidates == 4)
            return Semantic2BResponse(
                requestID: req.requestID,
                modelLoaded: true,
                modelID: "qwen2.5-0.5b-4bit-stub",
                candidates: [
                    Semantic2BCandidateDTO(text: "latency", confidence: 0.91, source: "l3_xpc_2b", isBilingual: true),
                    Semantic2BCandidateDTO(text: "性能", confidence: 0.84, source: "l3_xpc_2b", isBilingual: false),
                ],
                topicVector: [0.6, 0.8, 0.0, 0.0],
                inferenceMs: 12.5
            )
        }
        #expect(server.start())
        defer { server.stop() }

        let client = Semantic2BClient(socketURL: socketURL)
        #expect(client.isServerReachable)

        let req = Semantic2BRequest(
            trigger: "优化",
            previousWord: "系统",
            contextTail: "我们正在优化系统延迟",
            sceneRawValue: "ideTerminal",
            allowBilingual: true,
            maxCandidates: 4,
            timeoutMs: 300
        )
        let resp = client.request(req)
        #expect(resp != nil)
        #expect(resp?.modelLoaded == true)
        #expect(resp?.modelID == "qwen2.5-0.5b-4bit-stub")
        #expect(resp?.candidates.map(\.text) == ["latency", "性能"])
        #expect(resp?.candidates.first?.isBilingual == true)
        #expect(resp?.topicVector == [0.6, 0.8, 0.0, 0.0])
    }

    @Test func missingServerReturnsNilImmediately() {
        let socketURL = Self.makeTempSocketURL()
        let client = Semantic2BClient(socketURL: socketURL)
        #expect(!client.isServerReachable)
        #expect(client.request(Semantic2BRequest(trigger: "开发", timeoutMs: 80)) == nil)
    }

    @Test func slowServerTimesOutAndDegradesGracefully() {
        let socketURL = Self.makeTempSocketURL()
        defer { try? FileManager.default.removeItem(at: socketURL.deletingLastPathComponent()) }

        let server = Semantic2BServer(socketURL: socketURL) { req in
            Thread.sleep(forTimeInterval: 0.25)
            return Semantic2BResponse(
                requestID: req.requestID,
                modelLoaded: true,
                candidates: [Semantic2BCandidateDTO(text: "late", confidence: 0.9)]
            )
        }
        #expect(server.start())
        defer { server.stop() }

        let client = Semantic2BClient(socketURL: socketURL)
        let start = CFAbsoluteTimeGetCurrent()
        let resp = client.request(Semantic2BRequest(trigger: "开发", timeoutMs: 40))
        let elapsedMs = (CFAbsoluteTimeGetCurrent() - start) * 1000.0
        #expect(resp == nil)
        #expect(elapsedMs < 180.0)
    }
}
