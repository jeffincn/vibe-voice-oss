import CryptoKit
import Foundation
import XCTest
@testable import VibeVoiceOSS

final class ResumableModelDownloaderTests: XCTestCase {
    private final class MockHandlerBox: @unchecked Sendable {
        let lock = NSLock()
        var handler: ((URLRequest) -> (HTTPURLResponse, Data))?
        var rangeHeaders: [String: [String?]] = [:]

        func recordRange(_ value: String?, for url: String) {
            lock.withLock {
                rangeHeaders[url, default: []].append(value)
            }
        }

        func ranges(for url: String) -> [String?] {
            lock.withLock { rangeHeaders[url] ?? [] }
        }
    }

    private static let handlerBox = MockHandlerBox()

    private final class MockURLProtocol: URLProtocol, @unchecked Sendable {
        override class func canInit(with request: URLRequest) -> Bool { true }
        override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

        override func startLoading() {
            guard let url = request.url else {
                client?.urlProtocol(self, didFailWithError: URLError(.badURL))
                return
            }
            ResumableModelDownloaderTests.handlerBox.recordRange(
                request.value(forHTTPHeaderField: "Range"),
                for: url.absoluteString
            )
            let handler = ResumableModelDownloaderTests.handlerBox.lock.withLock {
                ResumableModelDownloaderTests.handlerBox.handler
            }
            guard let (response, data) = handler?(request) else {
                client?.urlProtocol(self, didFailWithError: URLError(.unsupportedURL))
                return
            }
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        }

        override func stopLoading() {}
    }

    private func makeSession() -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [MockURLProtocol.self]
        return URLSession(configuration: config)
    }

    private func makeTempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("ResumableDownloaderTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func sha256(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    private func httpResponse(url: URL, status: Int, headers: [String: String] = [:]) -> HTTPURLResponse {
        HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1", headerFields: headers)!
    }

    func testMultiSourceFallbackAndProgressCallback() async throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let payload = Data(repeating: 0xAB, count: 120_000)
        let url1 = URL(string: "https://mirror1.example/model.bin")!
        let url2 = URL(string: "https://mirror2.example/model.bin")!

        Self.handlerBox.lock.withLock {
            Self.handlerBox.rangeHeaders.removeAll()
            Self.handlerBox.handler = { [weak self] request in
                guard let self, let url = request.url else {
                    return (HTTPURLResponse(), Data())
                }
                if url == url1 {
                    return (self.httpResponse(url: url, status: 503), Data())
                }
                if request.value(forHTTPHeaderField: "Range") == "bytes=0-0" {
                    return (self.httpResponse(url: url, status: 206, headers: ["Content-Range": "bytes 0-0/\(payload.count)"]), Data([payload[0]]))
                }
                return (self.httpResponse(url: url, status: 200, headers: ["Content-Length": "\(payload.count)"]), payload)
            }
        }

        final class Collector: @unchecked Sendable {
            let lock = NSLock()
            var snapshots: [DownloadProgressSnapshot] = []
            func append(_ snapshot: DownloadProgressSnapshot) { lock.withLock { snapshots.append(snapshot) } }
            var all: [DownloadProgressSnapshot] { lock.withLock { snapshots } }
        }
        let collector = Collector()

        let spec = DownloadFileSpec(
            filename: "model.bin",
            expectedSize: Int64(payload.count),
            expectedSHA256: sha256(payload),
            sources: [
                DownloadSource(name: "Mirror1", url: url1),
                DownloadSource(name: "Mirror2", url: url2),
            ]
        )

        let downloader = ResumableModelDownloader(session: makeSession(), probeTimeout: 2, requestTimeout: 10)
        let saved = try await downloader.downloadFile(spec, to: dir, onProgress: { snapshot in
            collector.append(snapshot)
        })

        XCTAssertEqual(try Data(contentsOf: saved), payload)
        XCTAssertEqual(collector.all.last?.fractionCompleted, 1.0)
        XCTAssertEqual(collector.all.last?.sourceName, "Mirror2")
    }

    func testResumesWithHTTPRange206() async throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let payload = Data((0..<80_000).map { UInt8($0 % 251) })
        let split = 30_000
        let partURL = dir.appendingPathComponent("resume.bin.part")
        try payload.prefix(split).write(to: partURL)

        let url = URL(string: "https://mirror.example/resume.bin")!
        Self.handlerBox.lock.withLock {
            Self.handlerBox.rangeHeaders.removeAll()
            Self.handlerBox.handler = { [weak self] request in
                guard let self, let reqURL = request.url else {
                    return (HTTPURLResponse(), Data())
                }
                let range = request.value(forHTTPHeaderField: "Range")
                if range == "bytes=0-0" {
                    return (self.httpResponse(url: reqURL, status: 206), Data([payload[0]]))
                }
                if range == "bytes=\(split)-" {
                    let tail = Data(payload.dropFirst(split))
                    return (
                        self.httpResponse(url: reqURL, status: 206, headers: ["Content-Range": "bytes \(split)-\(payload.count - 1)/\(payload.count)"]),
                        tail
                    )
                }
                return (self.httpResponse(url: reqURL, status: 200), payload)
            }
        }

        let spec = DownloadFileSpec(
            filename: "resume.bin",
            expectedSize: Int64(payload.count),
            expectedSHA256: sha256(payload),
            sources: [DownloadSource(name: "Mirror", url: url)]
        )

        let downloader = ResumableModelDownloader(session: makeSession(), probeTimeout: 2, requestTimeout: 10)
        let saved = try await downloader.downloadFile(spec, to: dir)

        XCTAssertEqual(try Data(contentsOf: saved), payload)
        XCTAssertTrue(Self.handlerBox.ranges(for: url.absoluteString).contains("bytes=\(split)-"))
    }

    func testRestartsCleanlyWhenServerReturns200IgnoringRange() async throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let payload = Data((0..<40_000).map { UInt8(($0 * 7) % 256) })
        let partURL = dir.appendingPathComponent("full.bin.part")
        try Data(repeating: 0x00, count: 10_000).write(to: partURL)

        let url = URL(string: "https://mirror.example/full.bin")!
        Self.handlerBox.lock.withLock {
            Self.handlerBox.rangeHeaders.removeAll()
            Self.handlerBox.handler = { [weak self] request in
                guard let self, let reqURL = request.url else {
                    return (HTTPURLResponse(), Data())
                }
                return (self.httpResponse(url: reqURL, status: 200, headers: ["Content-Length": "\(payload.count)"]), payload)
            }
        }

        let spec = DownloadFileSpec(
            filename: "full.bin",
            expectedSize: Int64(payload.count),
            expectedSHA256: sha256(payload),
            sources: [DownloadSource(name: "Mirror", url: url)]
        )

        let downloader = ResumableModelDownloader(session: makeSession(), probeTimeout: 2, requestTimeout: 10)
        let saved = try await downloader.downloadFile(spec, to: dir)
        XCTAssertEqual(try Data(contentsOf: saved), payload)
    }

    func testSHA256MismatchDeletesCorruptPartAndFallsBackToNextMirror() async throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let payload = Data((0..<20_000).map { UInt8($0 % 200) })
        let corrupted = Data(repeating: 0xFF, count: payload.count)
        let badURL = URL(string: "https://bad.example/model.bin")!
        let goodURL = URL(string: "https://good.example/model.bin")!

        Self.handlerBox.lock.withLock {
            Self.handlerBox.rangeHeaders.removeAll()
            Self.handlerBox.handler = { [weak self] request in
                guard let self, let reqURL = request.url else {
                    return (HTTPURLResponse(), Data())
                }
                let body = reqURL == badURL ? corrupted : payload
                if request.value(forHTTPHeaderField: "Range") == "bytes=0-0" {
                    return (self.httpResponse(url: reqURL, status: 206), Data([body[0]]))
                }
                return (self.httpResponse(url: reqURL, status: 200), body)
            }
        }

        let spec = DownloadFileSpec(
            filename: "model.bin",
            expectedSize: Int64(payload.count),
            expectedSHA256: sha256(payload),
            sources: [
                DownloadSource(name: "BadMirror", url: badURL),
                DownloadSource(name: "GoodMirror", url: goodURL),
            ]
        )

        let downloader = ResumableModelDownloader(session: makeSession(), probeTimeout: 2, requestTimeout: 10)
        let saved = try await downloader.downloadFile(spec, to: dir)
        XCTAssertEqual(try Data(contentsOf: saved), payload)
        XCTAssertFalse(FileManager.default.fileExists(atPath: dir.appendingPathComponent("model.bin.part").path))
    }
}
