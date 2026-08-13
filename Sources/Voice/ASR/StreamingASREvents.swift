import Foundation
import os

/// Live-caption diagnostics. Read with:
/// `log stream --predicate 'subsystem == "app.vibevoice.oss.macos.streaming"'`
enum StreamingASRLog {
    static let subsystem = "app.vibevoice.oss.macos.streaming"
    static let session = Logger(subsystem: subsystem, category: "session")
    static let window = Logger(subsystem: subsystem, category: "window")
}

enum StreamingASREvent: Equatable, Sendable {
    case partial(String)
    case stable(String)
    case final(String)
    case error(String)
    case usage(TokenUsage)
    case done
}

protocol StreamingASRClient: Sendable {
    /// Push Int16 LE PCM @ 16 kHz mono. No-op for result-only clients.
    func appendPCM(_ frame: Data) async throws
    /// Signal end of utterance / session and await final transcript. `finalWAV` is the
    /// recorder's own capture, which backends that re-decode locally should prefer over
    /// their streaming buffer — it covers the whole session at export gain.
    func finish(finalWAV: Data?) async throws -> String
    /// Cancel in-flight work.
    func cancel() async
}

/// Callback sink used by clients that emit interim text while working.
typealias StreamingASRPartialHandler = @Sendable (StreamingASREvent) -> Void
