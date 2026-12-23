import Foundation
import Testing
@testable import VibeVoiceShared

struct InputMethodBridgeTests {
    @Test func roundTripsStateWithRestrictedFilePermissions() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("vibevoice-bridge-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = InputMethodBridgeStore(directory: directory)
        let requested = store.request(mode: .conversation)
        let loaded = try #require(store.load())
        #expect(loaded.requestID == requested.requestID)
        #expect(loaded.status == .requested)
        let ready = store.update(.ready, from: loaded, text: "你好")
        #expect(store.load()?.isFresh() == true)
        #expect(ready.text == "你好")
        #expect(ready.canDeliver(to: requested.sessionID))
        #expect(!ready.canDeliver(to: UUID()))
        #expect(!ready.canDeliver(to: requested.sessionID, now: ready.updatedAt.addingTimeInterval(300)))
        store.markConsumed(ready)
        let consumed = try #require(store.load())
        #expect(!consumed.canDeliver(to: requested.sessionID))
        #expect(consumed.text.isEmpty)
        let permissions = try FileManager.default.attributesOfItem(atPath: directory.path)[.posixPermissions] as? NSNumber
        #expect(permissions?.intValue == 0o700)
    }

    @Test func staleWorkIsRecoveredAsFailed() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("vibevoice-bridge-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = InputMethodBridgeStore(directory: directory)
        var state = store.request()
        state.updatedAt = Date(timeIntervalSinceNow: -301)
        _ = store.write(state)
        let recovered = try #require(store.recoverInterruptedWork())
        #expect(recovered.status == .failed)
    }

    @Test func activeSessionRoundTripsAndClearsOnlyMatchingSession() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("vibevoice-bridge-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = InputMethodBridgeStore(directory: directory)
        let firstID = UUID()
        let secondID = UUID()
        let now = Date()

        store.publishActiveSession(sessionID: firstID, clientBundleID: "com.google.antigravity", now: now)
        let loadedFirst = try #require(store.loadActiveSession(now: now))
        #expect(loadedFirst.sessionID == firstID)
        #expect(loadedFirst.clientBundleID == "com.google.antigravity")
        #expect(store.loadActiveSession(maxAge: 60, now: now.addingTimeInterval(61)) == nil)

        store.publishActiveSession(sessionID: secondID, clientBundleID: "com.apple.TextEdit", now: now)
        store.clearActiveSession(sessionID: firstID)
        let stillSecond = try #require(store.loadActiveSession(now: now))
        #expect(stillSecond.sessionID == secondID)

        store.clearActiveSession(sessionID: secondID)
        #expect(store.loadActiveSession(now: now) == nil)
    }

    @Test func directDeliveryCancelsOnlyUnconsumedPendingState() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("vibevoice-bridge-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = InputMethodBridgeStore(directory: directory)
        let sessionID = UUID()

        let pending = store.deliver(text: "直接输入", to: sessionID)
        #expect(pending.canDeliver(to: sessionID))
        store.cancelPendingDelivery(requestID: pending.requestID)
        let cancelled = try #require(store.load())
        #expect(cancelled.status == .failed)
        #expect(cancelled.text.isEmpty)

        let delivered = store.deliver(text: "已消费", to: sessionID)
        store.markConsumed(delivered)
        store.cancelPendingDelivery(requestID: delivered.requestID)
        let consumed = try #require(store.load())
        #expect(consumed.status == .consumed)
        #expect(consumed.text.isEmpty)
    }

    @Test func imkDeliveryVerificationDetectsSilentNoOpAndHandlesUnreadableClients() {
        let zero = IMKDocumentSnapshot(selectedLocation: 0, selectedLength: 0, documentLength: 0)
        let cursorMoved = IMKDocumentSnapshot(selectedLocation: 12, selectedLength: 0, documentLength: 0)
        let lengthChanged = IMKDocumentSnapshot(selectedLocation: 0, selectedLength: 0, documentLength: 12)
        let nonZero = IMKDocumentSnapshot(selectedLocation: 44, selectedLength: 0, documentLength: 0)
        let nonZeroAfter = IMKDocumentSnapshot(selectedLocation: 72, selectedLength: 0, documentLength: 0)
        let unreadable = IMKDocumentSnapshot(selectedLocation: NSNotFound, selectedLength: 0, documentLength: NSNotFound)

        #expect(!zero.hasPositiveMetric)
        #expect(zero.isAllZero)
        #expect(cursorMoved.hasPositiveMetric)
        #expect(!cursorMoved.isAllZero)
        #expect(lengthChanged.hasPositiveMetric)
        #expect(!lengthChanged.isAllZero)
        #expect(!unreadable.hasPositiveMetric)
        #expect(!unreadable.isAllZero)

        #expect(InputMethodDeliveryVerification.didClientMutate(before: zero, after: zero, clientReportsDocumentState: false))
        #expect(!InputMethodDeliveryVerification.didClientMutate(before: zero, after: zero, clientReportsDocumentState: true))
        #expect(!InputMethodDeliveryVerification.didClientMutate(before: nonZero, after: nonZero, clientReportsDocumentState: false))
        #expect(InputMethodDeliveryVerification.didClientMutate(before: nonZero, after: nonZeroAfter, clientReportsDocumentState: false))
        #expect(InputMethodDeliveryVerification.didClientMutate(before: zero, after: cursorMoved, clientReportsDocumentState: true))
        #expect(InputMethodDeliveryVerification.didClientMutate(before: zero, after: lengthChanged, clientReportsDocumentState: true))
        #expect(InputMethodDeliveryVerification.didClientMutate(before: unreadable, after: unreadable))
        #expect(InputMethodDeliveryVerification.compositionPreviewMarker(for: "\n\n你好") == "你")
        #expect(InputMethodDeliveryVerification.compositionPreviewMarker(for: "\n") == " ")
    }

    @Test func imkDeliveryStrategyAvoidsRetryingOpaqueAndUnprovenClients() {
        let zero = IMKDocumentSnapshot(selectedLocation: 0, selectedLength: 0, documentLength: 0)
        let nonZero = IMKDocumentSnapshot(selectedLocation: 12, selectedLength: 0, documentLength: 12)
        let lengthOnly = IMKDocumentSnapshot(selectedLocation: 0, selectedLength: 0, documentLength: 5)
        let unreadable = IMKDocumentSnapshot(selectedLocation: NSNotFound, selectedLength: 0, documentLength: NSNotFound)

        #expect(InputMethodDeliveryVerification.strategy(
            before: nonZero, bundleID: "com.tencent.xinWeChat", clientReportsDocumentState: true
        ) == .singleShotComposed)
        #expect(InputMethodDeliveryVerification.strategy(
            before: zero, bundleID: "com.example.unknown", clientReportsDocumentState: false
        ) == .singleShotComposed)
        #expect(InputMethodDeliveryVerification.strategy(
            before: zero, bundleID: "com.example.proven", clientReportsDocumentState: true
        ) == .verifiedDirectThenComposed)
        #expect(InputMethodDeliveryVerification.strategy(
            before: nonZero, bundleID: "com.example.unknown", clientReportsDocumentState: false
        ) == .verifiedDirectThenComposed)
        #expect(InputMethodDeliveryVerification.strategy(
            before: lengthOnly, bundleID: "com.example.unknown", clientReportsDocumentState: false
        ) == .verifiedDirectThenComposed)
        #expect(InputMethodDeliveryVerification.strategy(
            before: unreadable, bundleID: "com.example.proven", clientReportsDocumentState: true
        ) == .singleShotComposed)
    }
}
