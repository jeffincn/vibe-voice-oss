import Foundation

/// Tiny local logger so mixed-reasoning failures are visible in Console /
/// `~/Library/Application Support/VibeVoiceOSS/Logs/ime-reason.log` without
/// needing a debugger attached to the input method.
enum ReasoningDiagnostics {
    private static let lock = NSLock()
    private static let fileURL: URL = {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("VibeVoiceOSS/Logs", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("ime-reason.log")
    }()

    private static let enabled = ProcessInfo.processInfo.environment["LINGHAN_DEBUG_COMPOSITION"] == "1"
    static func log(_ message: @autoclosure () -> String) {
        // Compositions can contain private text. Do not write them to the
        // system log or a user file unless explicitly debugging a local run.
        guard enabled else { return }
        let content = message()
        let line = "\(ISO8601DateFormatter().string(from: Date()))  \(content)\n"
        NSLog("[VibeReason] %@", content)
        lock.lock(); defer { lock.unlock() }
        if let data = line.data(using: .utf8) {
            if FileManager.default.fileExists(atPath: fileURL.path) {
                if let handle = try? FileHandle(forWritingTo: fileURL) {
                    defer { try? handle.close() }
                    _ = try? handle.seekToEnd()
                    try? handle.write(contentsOf: data)
                }
            } else {
                try? data.write(to: fileURL, options: .atomic)
            }
        }
    }
}
