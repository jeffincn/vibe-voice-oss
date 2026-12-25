import Darwin
import Foundation

/// Protocol constants for process-isolated Scheme 2B semantic association IPC
/// between `VibeVoiceInputMethod.app` (thin client, zero LLM weights) and
/// `Linghan.app` (isolated inference host owning MLX/GPU/ANE resources).
///
/// Transport: owner-only `AF_UNIX` stream socket (`0600`) with `getpeereid`
/// same-UID verification and 4-byte big-endian length-prefixed JSON framing.
/// Zero network ports are opened.
public enum Semantic2BIPC {
    public static let protocolVersion = 1
    public static let maxFrameBytes = 64 * 1024
    public static let defaultTimeoutMs = 150

    /// Returns a macOS-safe Unix domain socket path (< 104 bytes `sun_path` limit).
    public static func defaultSocketURL() -> URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support")
        let preferred = base
            .appendingPathComponent("VibeVoiceOSS", isDirectory: true)
            .appendingPathComponent("semantic-2b.sock")
        if preferred.path.utf8.count <= 100 {
            return preferred
        }
        return URL(fileURLWithPath: "/tmp/vibevoice-\(geteuid())/semantic-2b.sock")
    }
}

public struct Semantic2BCandidateDTO: Codable, Equatable, Sendable {
    public let text: String
    public let confidence: Double
    public let source: String
    public let isBilingual: Bool

    public init(
        text: String,
        confidence: Double,
        source: String = "l3_xpc_2b",
        isBilingual: Bool = false
    ) {
        self.text = text
        self.confidence = min(1.0, max(0.0, confidence))
        self.source = source
        self.isBilingual = isBilingual
    }
}

public struct Semantic2BRequest: Codable, Equatable, Sendable {
    public let version: Int
    public let requestID: String
    public let trigger: String
    public let previousWord: String
    public let contextTail: String
    public let sceneRawValue: String
    public let allowBilingual: Bool
    public let maxCandidates: Int
    public let timeoutMs: Int

    public init(
        version: Int = Semantic2BIPC.protocolVersion,
        requestID: String = UUID().uuidString,
        trigger: String,
        previousWord: String = "",
        contextTail: String = "",
        sceneRawValue: String = "general",
        allowBilingual: Bool = false,
        maxCandidates: Int = 6,
        timeoutMs: Int = Semantic2BIPC.defaultTimeoutMs
    ) {
        self.version = version
        self.requestID = requestID
        self.trigger = trigger
        self.previousWord = previousWord
        self.contextTail = String(contextTail.suffix(256))
        self.sceneRawValue = sceneRawValue
        self.allowBilingual = allowBilingual
        self.maxCandidates = max(1, min(16, maxCandidates))
        self.timeoutMs = max(10, min(2000, timeoutMs))
    }
}

public struct Semantic2BResponse: Codable, Equatable, Sendable {
    public let version: Int
    public let requestID: String
    public let modelLoaded: Bool
    public let modelID: String?
    public let candidates: [Semantic2BCandidateDTO]
    public let topicVector: [Float]?
    public let inferenceMs: Double

    public init(
        version: Int = Semantic2BIPC.protocolVersion,
        requestID: String,
        modelLoaded: Bool,
        modelID: String? = nil,
        candidates: [Semantic2BCandidateDTO],
        topicVector: [Float]? = nil,
        inferenceMs: Double = 0
    ) {
        self.version = version
        self.requestID = requestID
        self.modelLoaded = modelLoaded
        self.modelID = modelID
        self.candidates = candidates
        self.topicVector = topicVector
        self.inferenceMs = inferenceMs
    }
}

// MARK: - Low-level AF_UNIX Framing Helpers

private enum UnixSocketFraming {
    static func makeSockAddr(path: String) -> (addr: sockaddr_un, length: socklen_t)? {
        var addr = sockaddr_un()
        let utf8 = Array(path.utf8)
        let maxLen = MemoryLayout.size(ofValue: addr.sun_path)
        guard utf8.count < maxLen else { return nil }
        addr.sun_family = sa_family_t(AF_UNIX)
        withUnsafeMutableBytes(of: &addr.sun_path) { raw in
            raw.initializeMemory(as: UInt8.self, repeating: 0)
            for (i, byte) in utf8.enumerated() {
                raw[i] = byte
            }
        }
        let len = socklen_t(MemoryLayout<sockaddr_un>.offset(of: \sockaddr_un.sun_path)! + utf8.count + 1)
        return (addr, len)
    }

    static func verifyPeerSameUID(_ fd: Int32) -> Bool {
        var euid: uid_t = 0
        var egid: gid_t = 0
        guard getpeereid(fd, &euid, &egid) == 0 else { return false }
        return euid == geteuid()
    }

    static func waitForEvent(fd: Int32, events: Int16, deadline: CFAbsoluteTime) -> Bool {
        while true {
            let remaining = deadline - CFAbsoluteTimeGetCurrent()
            if remaining <= 0 { return false }
            let timeoutMs = max(1, Int32((remaining * 1000.0).rounded(.up)))
            var pfd = pollfd(fd: fd, events: events, revents: 0)
            let ret = poll(&pfd, 1, timeoutMs)
            if ret > 0 { return (pfd.revents & (events | Int16(POLLERR | POLLHUP))) != 0 }
            if ret == 0 { return false }
            if errno == EINTR { continue }
            return false
        }
    }

    static func writeAll(fd: Int32, data: Data, deadline: CFAbsoluteTime) -> Bool {
        var sent = 0
        return data.withUnsafeBytes { raw -> Bool in
            guard let base = raw.baseAddress else { return true }
            while sent < data.count {
                guard waitForEvent(fd: fd, events: Int16(POLLOUT), deadline: deadline) else {
                    return false
                }
                let n = send(fd, base.advanced(by: sent), data.count - sent, MSG_NOSIGNAL_COMPAT)
                if n > 0 {
                    sent += n
                } else if n < 0 && (errno == EAGAIN || errno == EWOULDBLOCK || errno == EINTR) {
                    continue
                } else {
                    return false
                }
            }
            return true
        }
    }

    static func readExact(fd: Int32, count: Int, deadline: CFAbsoluteTime) -> Data? {
        var buffer = Data(count: count)
        var received = 0
        let ok = buffer.withUnsafeMutableBytes { raw -> Bool in
            guard let base = raw.baseAddress else { return count == 0 }
            while received < count {
                guard waitForEvent(fd: fd, events: Int16(POLLIN), deadline: deadline) else {
                    return false
                }
                let n = recv(fd, base.advanced(by: received), count - received, 0)
                if n > 0 {
                    received += n
                } else if n < 0 && (errno == EAGAIN || errno == EWOULDBLOCK || errno == EINTR) {
                    continue
                } else {
                    return false
                }
            }
            return true
        }
        return ok ? buffer : nil
    }

    static func writeFrame(fd: Int32, payload: Data, deadline: CFAbsoluteTime) -> Bool {
        guard payload.count <= Semantic2BIPC.maxFrameBytes else { return false }
        var lenBE = UInt32(payload.count).bigEndian
        let header = Data(bytes: &lenBE, count: 4)
        return writeAll(fd: fd, data: header, deadline: deadline)
            && writeAll(fd: fd, data: payload, deadline: deadline)
    }

    static func readFrame(fd: Int32, deadline: CFAbsoluteTime) -> Data? {
        guard let header = readExact(fd: fd, count: 4, deadline: deadline) else { return nil }
        let length = header.withUnsafeBytes { raw -> Int in
            let be = raw.loadUnaligned(as: UInt32.self)
            return Int(UInt32(bigEndian: be))
        }
        guard length > 0, length <= Semantic2BIPC.maxFrameBytes else { return nil }
        return readExact(fd: fd, count: length, deadline: deadline)
    }

    static let MSG_NOSIGNAL_COMPAT: Int32 = 0

    static func disableSigPipe(fd: Int32) {
        var one: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
    }

    static func setNonBlocking(fd: Int32) {
        let flags = fcntl(fd, F_GETFL, 0)
        if flags >= 0 {
            _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK)
        }
    }
}

// MARK: - Server (hosted inside Linghan.app)

public final class Semantic2BServer: @unchecked Sendable {
    public typealias RequestHandler = @Sendable (Semantic2BRequest) -> Semantic2BResponse

    public let socketURL: URL
    private let handler: RequestHandler
    private let acceptQueue = DispatchQueue(label: "app.vibevoice.oss.semantic2b.accept", qos: .userInitiated)
    private let workQueue = DispatchQueue(label: "app.vibevoice.oss.semantic2b.work", qos: .userInitiated, attributes: .concurrent)

    private let lock = NSLock()
    private var listenFD: Int32 = -1
    private var running = false

    public var isRunning: Bool {
        lock.lock(); defer { lock.unlock() }
        return running
    }

    public init(socketURL: URL = Semantic2BIPC.defaultSocketURL(), handler: @escaping RequestHandler) {
        self.socketURL = socketURL
        self.handler = handler
    }

    deinit {
        stop()
    }

    @discardableResult
    public func start() -> Bool {
        lock.lock()
        if running {
            lock.unlock()
            return true
        }

        let dir = socketURL.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        _ = chmod(dir.path, 0o700)
        unlink(socketURL.path)

        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0, var (addr, addrLen) = UnixSocketFraming.makeSockAddr(path: socketURL.path) else {
            if fd >= 0 { close(fd) }
            lock.unlock()
            return false
        }

        UnixSocketFraming.disableSigPipe(fd: fd)
        let bindRes = withUnsafePointer(to: &addr) { ptr -> Int32 in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(fd, $0, addrLen)
            }
        }
        guard bindRes == 0 else {
            close(fd)
            lock.unlock()
            return false
        }
        _ = chmod(socketURL.path, 0o600)

        guard listen(fd, 8) == 0 else {
            close(fd)
            unlink(socketURL.path)
            lock.unlock()
            return false
        }

        listenFD = fd
        running = true
        lock.unlock()

        acceptQueue.async { [weak self] in
            self?.acceptLoop()
        }
        return true
    }

    public func stop() {
        lock.lock()
        let wasRunning = running
        running = false
        let fd = listenFD
        listenFD = -1
        lock.unlock()

        if fd >= 0 {
            shutdown(fd, SHUT_RDWR)
            close(fd)
        }
        if wasRunning {
            unlink(socketURL.path)
        }
    }

    private func acceptLoop() {
        while true {
            lock.lock()
            let active = running
            let fd = listenFD
            lock.unlock()
            guard active, fd >= 0 else { break }

            var pfd = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            let ready = poll(&pfd, 1, 150)
            if ready == 0 { continue }
            if ready < 0 {
                if errno == EINTR { continue }
                break
            }

            let clientFD = accept(fd, nil, nil)
            if clientFD < 0 {
                if errno == EINTR || errno == EAGAIN || errno == EWOULDBLOCK { continue }
                break
            }

            UnixSocketFraming.disableSigPipe(fd: clientFD)
            guard UnixSocketFraming.verifyPeerSameUID(clientFD) else {
                close(clientFD)
                continue
            }
            UnixSocketFraming.setNonBlocking(fd: clientFD)
            workQueue.async { [weak self] in
                self?.handleConnection(clientFD)
            }
        }
    }

    private func handleConnection(_ clientFD: Int32) {
        defer { close(clientFD) }
        let deadline = CFAbsoluteTimeGetCurrent() + 2.0
        guard let reqData = UnixSocketFraming.readFrame(fd: clientFD, deadline: deadline),
              let request = try? JSONDecoder().decode(Semantic2BRequest.self, from: reqData),
              request.version == Semantic2BIPC.protocolVersion else {
            return
        }

        let start = CFAbsoluteTimeGetCurrent()
        let response = handler(request)
        let elapsedMs = (CFAbsoluteTimeGetCurrent() - start) * 1000.0
        let stamped = Semantic2BResponse(
            version: response.version,
            requestID: request.requestID,
            modelLoaded: response.modelLoaded,
            modelID: response.modelID,
            candidates: response.candidates,
            topicVector: response.topicVector,
            inferenceMs: response.inferenceMs > 0 ? response.inferenceMs : elapsedMs
        )
        guard let payload = try? JSONEncoder().encode(stamped) else { return }
        _ = UnixSocketFraming.writeFrame(fd: clientFD, payload: payload, deadline: deadline)
    }
}

// MARK: - Client (thin client inside VibeVoiceInputMethod.app)

public final class Semantic2BClient: @unchecked Sendable {
    public let socketURL: URL

    public init(socketURL: URL = Semantic2BIPC.defaultSocketURL()) {
        self.socketURL = socketURL
    }

    /// Cheap filesystem probe; never blocks or launches the host app.
    public var isServerReachable: Bool {
        FileManager.default.fileExists(atPath: socketURL.path)
    }

    /// Synchronous framed IPC call with strict deadline. Intended to be invoked
    /// only from `CachingAsyncSemanticProvider`'s background queue, never on the
    /// IMK main keystroke thread.
    public func request(_ req: Semantic2BRequest) -> Semantic2BResponse? {
        guard isServerReachable else { return nil }
        let deadline = CFAbsoluteTimeGetCurrent() + (Double(req.timeoutMs) / 1000.0)
        guard let reqData = try? JSONEncoder().encode(req),
              reqData.count <= Semantic2BIPC.maxFrameBytes,
              var (addr, addrLen) = UnixSocketFraming.makeSockAddr(path: socketURL.path) else {
            return nil
        }

        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return nil }
        defer { close(fd) }

        UnixSocketFraming.disableSigPipe(fd: fd)
        UnixSocketFraming.setNonBlocking(fd: fd)

        let connRes = withUnsafePointer(to: &addr) { ptr -> Int32 in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(fd, $0, addrLen)
            }
        }
        if connRes != 0 {
            if errno != EINPROGRESS && errno != EALREADY { return nil }
            guard UnixSocketFraming.waitForEvent(fd: fd, events: Int16(POLLOUT), deadline: deadline) else {
                return nil
            }
            var soErr: Int32 = 0
            var len = socklen_t(MemoryLayout<Int32>.size)
            guard getsockopt(fd, SOL_SOCKET, SO_ERROR, &soErr, &len) == 0, soErr == 0 else {
                return nil
            }
        }

        guard UnixSocketFraming.verifyPeerSameUID(fd),
              UnixSocketFraming.writeFrame(fd: fd, payload: reqData, deadline: deadline),
              let respData = UnixSocketFraming.readFrame(fd: fd, deadline: deadline),
              let response = try? JSONDecoder().decode(Semantic2BResponse.self, from: respData),
              response.version == Semantic2BIPC.protocolVersion,
              response.requestID == req.requestID else {
            return nil
        }
        return response
    }
}
