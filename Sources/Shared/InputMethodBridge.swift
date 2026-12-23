import Foundation

public enum InputMethodVoiceStatus: String, Codable, Sendable {
    case idle, requested, recording, stopRequested, processing, ready, consumed, failed
}

public enum InputMethodVoiceMode: String, Codable, Sendable {
    case smartRoute, conversation, english, structured, prompt
}

public struct InputMethodVoiceState: Codable, Equatable, Sendable {
    public var requestID: UUID
    public var sessionID: UUID
    public var status: InputMethodVoiceStatus
    public var mode: InputMethodVoiceMode
    public var text: String
    public var message: String?
    public var updatedAt: Date

    public init(requestID: UUID = UUID(), sessionID: UUID = UUID(), status: InputMethodVoiceStatus,
                mode: InputMethodVoiceMode = .smartRoute, text: String = "", message: String? = nil,
                updatedAt: Date = Date()) {
        self.requestID = requestID; self.sessionID = sessionID; self.status = status
        self.mode = mode; self.text = text; self.message = message; self.updatedAt = updatedAt
    }

    public func isFresh(now: Date = Date()) -> Bool {
        status == .ready && (0..<300).contains(now.timeIntervalSince(updatedAt))
    }

    public func canDeliver(to session: UUID, now: Date = Date()) -> Bool {
        sessionID == session && isFresh(now: now) && !text.isEmpty
    }

    public func isExpired(now: Date = Date()) -> Bool {
        now.timeIntervalSince(updatedAt) >= 300
    }
}

public struct IMKDocumentSnapshot: Equatable, Sendable {
    public let selectedLocation: Int
    public let selectedLength: Int
    public let documentLength: Int

    public init(selectedLocation: Int, selectedLength: Int, documentLength: Int) {
        self.selectedLocation = selectedLocation
        self.selectedLength = selectedLength
        self.documentLength = documentLength
    }

    public var isReadable: Bool {
        selectedLocation != NSNotFound || documentLength != NSNotFound
    }

    public var hasPositiveMetric: Bool {
        (selectedLocation != NSNotFound && selectedLocation > 0)
            || (selectedLength != NSNotFound && selectedLength > 0)
            || (documentLength != NSNotFound && documentLength > 0)
    }

    public var isAllZero: Bool {
        isReadable && !hasPositiveMetric
    }
}

public enum IMKDeliveryStrategy: Equatable, Sendable {
    case verifiedDirectThenComposed
    case singleShotComposed
}

public enum InputMethodDeliveryVerification {
    public static let opaqueSnapshotBundleIDs: Set<String> = [
        "com.tencent.xinWeChat",
        "com.tencent.qq",
        "com.alibaba.DingTalkMac",
        "com.kingsoft.wpsoffice.mac",
        "ru.keepcoder.Telegram",
    ]

    public static func strategy(
        before: IMKDocumentSnapshot,
        bundleID: String?,
        clientReportsDocumentState: Bool
    ) -> IMKDeliveryStrategy {
        if let bundleID, opaqueSnapshotBundleIDs.contains(bundleID) {
            return .singleShotComposed
        }
        guard before.isReadable else {
            return .singleShotComposed
        }
        guard before.hasPositiveMetric || clientReportsDocumentState else {
            return .singleShotComposed
        }
        return .verifiedDirectThenComposed
    }

    public static func didClientMutate(
        before: IMKDocumentSnapshot,
        after: IMKDocumentSnapshot,
        clientReportsDocumentState: Bool = false
    ) -> Bool {
        guard before.isReadable else { return true }
        if after != before { return true }
        if before.isAllZero && !clientReportsDocumentState {
            return true
        }
        return false
    }

    public static func compositionPreviewMarker(for text: String) -> String {
        if let scalar = text.first(where: { !$0.isNewline }) {
            return String(scalar)
        }
        return " "
    }
}

public struct InputMethodActiveSession: Codable, Equatable, Sendable {
    public var sessionID: UUID
    public var clientBundleID: String?
    public var updatedAt: Date

    public init(sessionID: UUID, clientBundleID: String? = nil, updatedAt: Date = Date()) {
        self.sessionID = sessionID
        self.clientBundleID = clientBundleID
        self.updatedAt = updatedAt
    }

    public func isFresh(maxAge: TimeInterval = 3600, now: Date = Date()) -> Bool {
        let age = now.timeIntervalSince(updatedAt)
        return age >= -5 && age < maxAge
    }
}

public final class InputMethodBridgeStore: @unchecked Sendable {
    public static let notificationName = "app.vibevoice.oss.input-method.bridge.changed"
    public let directory: URL
    private let fileURL: URL
    private let activeSessionURL: URL
    private let lock = NSLock()

    public init(directory: URL? = nil) {
        let base = directory ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("VibeVoiceOSS/InputMethod", isDirectory: true)
        self.directory = base
        self.fileURL = base.appendingPathComponent("voice-bridge.v1.json")
        self.activeSessionURL = base.appendingPathComponent("active-session.v1.json")
        ensureDirectory()
    }

    public func load() -> InputMethodVoiceState? {
        lock.lock(); defer { lock.unlock() }
        guard let data = try? Data(contentsOf: fileURL) else { return nil }
        return try? JSONDecoder().decode(InputMethodVoiceState.self, from: data)
    }

    @discardableResult public func write(_ state: InputMethodVoiceState) -> Bool {
        lock.lock(); defer { lock.unlock() }
        ensureDirectory()
        guard let data = try? JSONEncoder().encode(state) else { return false }
            do {
                let tmp = fileURL.appendingPathExtension("tmp")
                try data.write(to: tmp, options: .atomic)
                _ = try FileManager.default.replaceItemAt(fileURL, withItemAt: tmp, backupItemName: nil, options: .usingNewMetadataOnly)
            } catch {
                do { try data.write(to: fileURL, options: .atomic) } catch { return false }
            }
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: fileURL.path)
        postChange()
        return true
    }

    @discardableResult public func request(mode: InputMethodVoiceMode = .smartRoute, sessionID: UUID = UUID()) -> InputMethodVoiceState {
        let state = InputMethodVoiceState(sessionID: sessionID, status: .requested, mode: mode)
        _ = write(state); return state
    }

    @discardableResult public func update(_ status: InputMethodVoiceStatus, from state: InputMethodVoiceState, text: String? = nil, message: String? = nil) -> InputMethodVoiceState {
        var next = state; next.status = status; if let text { next.text = text }; next.message = message; next.updatedAt = Date(); _ = write(next); return next
    }

    public func markConsumed(_ state: InputMethodVoiceState) {
        _ = update(.consumed, from: state, text: "")
    }

    public func publishActiveSession(sessionID: UUID, clientBundleID: String?, now: Date = Date()) {
        lock.lock(); defer { lock.unlock() }
        ensureDirectory()
        let session = InputMethodActiveSession(
            sessionID: sessionID,
            clientBundleID: clientBundleID,
            updatedAt: now
        )
        guard let data = try? JSONEncoder().encode(session) else { return }
        do {
            let tmp = activeSessionURL.appendingPathExtension("tmp")
            try data.write(to: tmp, options: .atomic)
            _ = try FileManager.default.replaceItemAt(
                activeSessionURL,
                withItemAt: tmp,
                backupItemName: nil,
                options: .usingNewMetadataOnly
            )
        } catch {
            try? data.write(to: activeSessionURL, options: .atomic)
        }
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: activeSessionURL.path)
    }

    public func clearActiveSession(sessionID: UUID) {
        lock.lock(); defer { lock.unlock() }
        guard let data = try? Data(contentsOf: activeSessionURL),
              let existing = try? JSONDecoder().decode(InputMethodActiveSession.self, from: data),
              existing.sessionID == sessionID else { return }
        try? FileManager.default.removeItem(at: activeSessionURL)
    }

    public func loadActiveSession(maxAge: TimeInterval = 3600, now: Date = Date()) -> InputMethodActiveSession? {
        lock.lock(); defer { lock.unlock() }
        guard let data = try? Data(contentsOf: activeSessionURL),
              let session = try? JSONDecoder().decode(InputMethodActiveSession.self, from: data),
              session.isFresh(maxAge: maxAge, now: now) else { return nil }
        return session
    }

    @discardableResult
    public func deliver(
        text: String,
        to sessionID: UUID,
        mode: InputMethodVoiceMode = .smartRoute
    ) -> InputMethodVoiceState {
        let state = InputMethodVoiceState(
            sessionID: sessionID,
            status: .ready,
            mode: mode,
            text: text
        )
        _ = write(state)
        return state
    }

    public func cancelPendingDelivery(requestID: UUID) {
        guard let state = load(), state.requestID == requestID, state.status == .ready else { return }
        _ = update(.failed, from: state, text: "", message: "cancelled")
    }

    @discardableResult public func recoverInterruptedWork(now: Date = Date()) -> InputMethodVoiceState? {
        guard let state = load(), state.isExpired(now: now),
              state.status == .requested || state.status == .recording || state.status == .stopRequested || state.status == .processing else { return nil }
        return update(.failed, from: state, message: "输入法语音请求已过期")
    }

    private func ensureDirectory() {
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
        if FileManager.default.fileExists(atPath: fileURL.path) { try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: fileURL.path) }
    }

    private func postChange() {
        Self.notificationName.withCString { name in
            let cfName = CFStringCreateWithCString(nil, name, CFStringBuiltInEncodings.UTF8.rawValue)
            if let cfName { CFNotificationCenterPostNotification(CFNotificationCenterGetDarwinNotifyCenter(), CFNotificationName(rawValue: cfName), nil, nil, true) }
        }
    }
}
