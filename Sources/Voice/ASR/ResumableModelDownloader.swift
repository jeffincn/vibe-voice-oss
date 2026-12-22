import CryptoKit
import Foundation

struct DownloadSource: Sendable, Equatable {
    let name: String
    let url: URL
    var isArchive: Bool = false
}

struct DownloadFileSpec: Sendable, Equatable {
    let filename: String
    let expectedSize: Int64
    let expectedSHA256: String
    let sources: [DownloadSource]
}

struct DownloadProgressSnapshot: Sendable, Equatable {
    let sourceName: String
    let filename: String
    let bytesDownloaded: Int64
    let totalBytes: Int64
    let bytesPerSecond: Double

    var fractionCompleted: Double {
        guard totalBytes > 0 else { return 0 }
        return max(0, min(1, Double(bytesDownloaded) / Double(totalBytes)))
    }

    var formattedSpeed: String {
        if bytesPerSecond >= 1_048_576 {
            return String(format: "%.1f MB/s", bytesPerSecond / 1_048_576)
        }
        if bytesPerSecond >= 1_024 {
            return String(format: "%.0f KB/s", bytesPerSecond / 1_024)
        }
        return "计算中…"
    }

    var formattedSummary: String {
        let percent = Int((fractionCompleted * 100).rounded())
        let gotMB = Double(bytesDownloaded) / 1_048_576
        let totalMB = Double(max(totalBytes, 1)) / 1_048_576
        if totalBytes >= 1_048_576 {
            return String(
                format: "正在从 %@ 下载 %@…%d%% · %@（%.1f / %.1f MB）",
                sourceName, filename, percent, formattedSpeed, gotMB, totalMB
            )
        }
        return "正在从 \(sourceName) 下载 \(filename)…\(percent)% · \(formattedSpeed)"
    }
}

/// Multi-source resumable downloader with fast mirror probing, HTTP Range resume,
/// real-time speed/progress callbacks, and streaming SHA-256 integrity checks.
struct ResumableModelDownloader: Sendable {
    let session: URLSession
    let probeTimeout: TimeInterval
    let requestTimeout: TimeInterval

    init(
        session: URLSession = .shared,
        probeTimeout: TimeInterval = 6,
        requestTimeout: TimeInterval = 120
    ) {
        self.session = session
        self.probeTimeout = probeTimeout
        self.requestTimeout = requestTimeout
    }

    static func sha256Hex(of fileURL: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: fileURL)
        defer { try? handle.close() }
        var hasher = SHA256()
        let chunkSize = 1_048_576
        while true {
            let chunk = try handle.read(upToCount: chunkSize) ?? Data()
            if chunk.isEmpty { break }
            hasher.update(data: chunk)
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    static func fileMatches(_ url: URL, expectedSize: Int64, expectedSHA256: String) -> Bool {
        guard fileSize(at: url) == expectedSize else { return false }
        guard let digest = try? sha256Hex(of: url) else { return false }
        return digest.lowercased() == expectedSHA256.lowercased()
    }

    static func fileSize(at url: URL) -> Int64? {
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory),
              !isDirectory.boolValue,
              let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
              let size = attrs[.size] as? NSNumber else {
            return nil
        }
        return size.int64Value
    }

    func downloadFile(
        _ spec: DownloadFileSpec,
        to directory: URL,
        onStatus: (@Sendable (String) -> Void)? = nil,
        onProgress: (@Sendable (DownloadProgressSnapshot) -> Void)? = nil
    ) async throws -> URL {
        let fm = FileManager.default
        try fm.createDirectory(at: directory, withIntermediateDirectories: true)

        let destination = directory.appendingPathComponent(spec.filename)
        if Self.fileMatches(destination, expectedSize: spec.expectedSize, expectedSHA256: spec.expectedSHA256) {
            onProgress?(DownloadProgressSnapshot(
                sourceName: "本地缓存",
                filename: spec.filename,
                bytesDownloaded: spec.expectedSize,
                totalBytes: spec.expectedSize,
                bytesPerSecond: 0
            ))
            return destination
        }

        let partURL = directory.appendingPathComponent("\(spec.filename).part")
        var errors: [String] = []

        for (index, source) in spec.sources.enumerated() {
            try Task.checkCancellation()
            guard Self.isAllowedURL(source.url) else {
                errors.append("\(source.name): 不安全的地址（需 HTTPS）")
                continue
            }

            if index == 0 {
                onStatus?("正在探测 \(source.name) 下载源…")
            } else {
                onStatus?("正在自动切换到 \(source.name) 下载源…")
            }

            let reachable = await probe(url: source.url)
            if !reachable {
                errors.append("\(source.name): 连接超时或不可用")
                continue
            }

            do {
                try await fetchWithResume(
                    source: source,
                    spec: spec,
                    partURL: partURL,
                    destination: destination,
                    onStatus: onStatus,
                    onProgress: onProgress
                )
                return destination
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                errors.append("\(source.name): \(error.localizedDescription)")
            }
        }

        throw TranscriptionError.localRuntime(
            "所有镜像源下载 \(spec.filename) 均失败（\(errors.joined(separator: "；"))）。"
        )
    }

    func downloadAndExtractTarBz2(
        archiveSpec: DownloadFileSpec,
        requiredFiles: [DownloadFileSpec],
        to directory: URL,
        onStatus: (@Sendable (String) -> Void)? = nil,
        onProgress: (@Sendable (DownloadProgressSnapshot) -> Void)? = nil
    ) async throws {
        let fm = FileManager.default
        try fm.createDirectory(at: directory, withIntermediateDirectories: true)

        let staging = directory.appendingPathComponent(".archive-staging", isDirectory: true)
        try fm.createDirectory(at: staging, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: staging) }

        let archiveURL = try await downloadFile(
            archiveSpec,
            to: staging,
            onStatus: onStatus,
            onProgress: onProgress
        )

        onStatus?("正在校验并解压 \(archiveSpec.filename)…")
        try Self.validateTarEntries(archiveURL: archiveURL)

        let unpackDir = staging.appendingPathComponent("unpacked", isDirectory: true)
        try fm.createDirectory(at: unpackDir, withIntermediateDirectories: true)
        try Self.runProcess(
            executable: "/usr/bin/tar",
            arguments: ["-xjf", archiveURL.path, "-C", unpackDir.path]
        )

        for file in requiredFiles {
            guard let found = Self.findFile(named: file.filename, in: unpackDir) else {
                throw TranscriptionError.localRuntime(
                    "压缩包中缺少必要文件：\(file.filename)"
                )
            }
            guard Self.fileMatches(found, expectedSize: file.expectedSize, expectedSHA256: file.expectedSHA256) else {
                throw TranscriptionError.localRuntime(
                    "解压后的文件校验失败：\(file.filename)"
                )
            }
            let target = directory.appendingPathComponent(file.filename)
            if fm.fileExists(atPath: target.path) {
                try fm.removeItem(at: target)
            }
            try fm.moveItem(at: found, to: target)
        }
    }

    private func probe(url: URL) async -> Bool {
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: probeTimeout)
        request.httpMethod = "GET"
        request.setValue("bytes=0-0", forHTTPHeaderField: "Range")
        do {
            let (bytes, response) = try await session.bytes(for: request)
            defer { bytes.task.cancel() }
            guard let http = response as? HTTPURLResponse else { return false }
            return (200..<300).contains(http.statusCode)
        } catch {
            return false
        }
    }

    private func fetchWithResume(
        source: DownloadSource,
        spec: DownloadFileSpec,
        partURL: URL,
        destination: URL,
        onStatus: (@Sendable (String) -> Void)?,
        onProgress: (@Sendable (DownloadProgressSnapshot) -> Void)?
    ) async throws {
        let fm = FileManager.default
        var retriedAfter416 = false

        while true {
            try Task.checkCancellation()

            var existingBytes: Int64 = Self.fileSize(at: partURL) ?? 0
            if spec.expectedSize > 0 && existingBytes > spec.expectedSize {
                try? fm.removeItem(at: partURL)
                existingBytes = 0
            }

            if spec.expectedSize > 0 && existingBytes == spec.expectedSize {
                onStatus?("正在校验 \(spec.filename) 完整性（SHA-256）…")
                if Self.fileMatches(partURL, expectedSize: spec.expectedSize, expectedSHA256: spec.expectedSHA256) {
                    try promote(partURL: partURL, to: destination)
                    onProgress?(DownloadProgressSnapshot(
                        sourceName: source.name,
                        filename: spec.filename,
                        bytesDownloaded: spec.expectedSize,
                        totalBytes: spec.expectedSize,
                        bytesPerSecond: 0
                    ))
                    return
                }
                try? fm.removeItem(at: partURL)
                existingBytes = 0
            }

            var request = URLRequest(url: source.url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: requestTimeout)
            if existingBytes > 0 {
                request.setValue("bytes=\(existingBytes)-", forHTTPHeaderField: "Range")
            }

            let (bytes, response) = try await session.bytes(for: request)
            guard let http = response as? HTTPURLResponse else {
                throw TranscriptionError.localRuntime("无效响应")
            }

            if http.statusCode == 416 && existingBytes > 0 && !retriedAfter416 {
                retriedAfter416 = true
                try? fm.removeItem(at: partURL)
                continue
            }

            guard http.statusCode == 200 || http.statusCode == 206 else {
                throw TranscriptionError.localRuntime("HTTP \(http.statusCode)")
            }

            let isResume = (http.statusCode == 206 && existingBytes > 0)
            if !isResume {
                existingBytes = 0
                if fm.fileExists(atPath: partURL.path) {
                    try? fm.removeItem(at: partURL)
                }
            }
            if !fm.fileExists(atPath: partURL.path) {
                fm.createFile(atPath: partURL.path, contents: nil)
            }

            let handle = try FileHandle(forWritingTo: partURL)
            defer { try? handle.close() }
            if isResume {
                try handle.seekToEnd()
            } else {
                try handle.truncate(atOffset: 0)
            }

            let totalBytes = spec.expectedSize > 0
                ? spec.expectedSize
                : max(existingBytes, http.expectedContentLength > 0 ? existingBytes + http.expectedContentLength : 0)

            var downloaded = existingBytes
            var buffer = Data()
            buffer.reserveCapacity(65_536)

            let startTime = CFAbsoluteTimeGetCurrent()
            var lastEmit = startTime
            var bytesSinceStart: Int64 = 0

            for try await byte in bytes {
                buffer.append(byte)
                if buffer.count >= 65_536 {
                    try Task.checkCancellation()
                    try handle.write(contentsOf: buffer)
                    let count = Int64(buffer.count)
                    downloaded += count
                    bytesSinceStart += count
                    buffer.removeAll(keepingCapacity: true)

                    let now = CFAbsoluteTimeGetCurrent()
                    if now - lastEmit >= 0.25 {
                        let elapsed = max(0.05, now - startTime)
                        onProgress?(DownloadProgressSnapshot(
                            sourceName: source.name,
                            filename: spec.filename,
                            bytesDownloaded: downloaded,
                            totalBytes: totalBytes,
                            bytesPerSecond: Double(bytesSinceStart) / elapsed
                        ))
                        lastEmit = now
                    }
                }
            }

            if !buffer.isEmpty {
                try Task.checkCancellation()
                try handle.write(contentsOf: buffer)
                let count = Int64(buffer.count)
                downloaded += count
                bytesSinceStart += count
            }
            try handle.synchronize()
            try handle.close()

            let elapsed = max(0.05, CFAbsoluteTimeGetCurrent() - startTime)
            onProgress?(DownloadProgressSnapshot(
                sourceName: source.name,
                filename: spec.filename,
                bytesDownloaded: downloaded,
                totalBytes: totalBytes,
                bytesPerSecond: Double(bytesSinceStart) / elapsed
            ))

            onStatus?("正在校验 \(spec.filename) 完整性（SHA-256）…")
            guard Self.fileSize(at: partURL) == spec.expectedSize else {
                let actualSize = Self.fileSize(at: partURL) ?? 0
                try? fm.removeItem(at: partURL)
                throw TranscriptionError.localRuntime(
                    "文件大小不匹配（期望 \(spec.expectedSize) 字节，实际 \(actualSize) 字节）"
                )
            }
            let actualSHA = try Self.sha256Hex(of: partURL)
            guard actualSHA.lowercased() == spec.expectedSHA256.lowercased() else {
                try? fm.removeItem(at: partURL)
                throw TranscriptionError.localRuntime("SHA-256 校验失败，已清理损坏文件")
            }

            try promote(partURL: partURL, to: destination)
            return
        }
    }

    private func promote(partURL: URL, to destination: URL) throws {
        let fm = FileManager.default
        if fm.fileExists(atPath: destination.path) {
            try fm.removeItem(at: destination)
        }
        try fm.moveItem(at: partURL, to: destination)
    }

    private static func isAllowedURL(_ url: URL) -> Bool {
        guard let scheme = url.scheme?.lowercased(), ["https", "http"].contains(scheme),
              url.host != nil else {
            return false
        }
        return !EndpointSecurity.isCleartextRemote(url)
    }

    private static func validateTarEntries(archiveURL: URL) throws {
        let output = try runProcess(
            executable: "/usr/bin/tar",
            arguments: ["-tjf", archiveURL.path]
        )
        let lines = output.split(whereSeparator: \.isNewline)
        guard !lines.isEmpty else {
            throw TranscriptionError.localRuntime("压缩包为空")
        }
        for rawLine in lines {
            let entry = String(rawLine)
            if entry.hasPrefix("/") || entry.split(separator: "/").contains("..") {
                throw TranscriptionError.localRuntime("压缩包包含不安全路径：\(entry)")
            }
        }
    }

    @discardableResult
    private static func runProcess(executable: String, arguments: [String]) throws -> String {
        let process = Process()
        let stdout = Pipe()
        let stderr = Pipe()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        process.standardOutput = stdout
        process.standardError = stderr
        try process.run()
        let outData = stdout.fileHandleForReading.readDataToEndOfFile()
        let errData = stderr.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            let message = String(decoding: errData, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            throw TranscriptionError.localRuntime(
                message.isEmpty ? "解压失败（退出码 \(process.terminationStatus)）" : message
            )
        }
        return String(decoding: outData, as: UTF8.self)
    }

    private static func findFile(named filename: String, in directory: URL) -> URL? {
        guard let enumerator = FileManager.default.enumerator(
            at: directory,
            includingPropertiesForKeys: [.isRegularFileKey],
            options: [.skipsHiddenFiles]
        ) else {
            return nil
        }
        for case let url as URL in enumerator {
            if url.lastPathComponent == filename {
                return url
            }
        }
        return nil
    }
}
