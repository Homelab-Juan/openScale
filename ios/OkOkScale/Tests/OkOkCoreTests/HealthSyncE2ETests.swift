import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import XCTest
@testable import OkOkCore

/// M10.8 Slice 12: cross-repository end-to-end harness against a
/// REAL Recuerdos server (pairing + ingestion handlers, temporary
/// SQLite database). Env-gated: skipped unless the harness script
/// (`ios/OkOkScale/Scripts/health-sync-e2e.sh`) provides:
///
/// - `HEALTH_E2E_BASE_URL`     e.g. http://127.0.0.1:18099
/// - `HEALTH_E2E_PAIRING_TOKEN` one-time token minted for the
///   synthetic E2E owner via the session API (script-side)
/// - `HEALTH_E2E_SLOT`          client device-slot UUID
/// - `HEALTH_E2E_EVENT_ID_FILE` path the minted event ID is written
///   to, for the script's server-side exactly-once assertion
///
/// Scenario: real pairing (credential + ownerScope) → finalize a
/// synthetic C0 weigh-in through the real finalizer/history store
/// → durable enqueue → first upload reaches the server and commits
/// but the response is dropped by the wrapping transport → sender
/// restart (new instances, same files) retries the identical bytes
/// → server replay acknowledgement → delivered receipt. The script
/// then asserts the server database lists the event exactly once.
final class HealthSyncE2ETests: XCTestCase {

    private struct Env {
        var baseURL: URL
        var pairingToken: String
        var slot: String
        var eventIdFile: String
    }

    private func envOrSkip() throws -> Env {
        let environment = ProcessInfo.processInfo.environment
        guard let rawBase = environment["HEALTH_E2E_BASE_URL"],
              let base = RecuerdosServerURL.validatedBaseURL(from: rawBase),
              let token = environment["HEALTH_E2E_PAIRING_TOKEN"], !token.isEmpty,
              let slot = environment["HEALTH_E2E_SLOT"],
              let eventIdFile = environment["HEALTH_E2E_EVENT_ID_FILE"]
        else {
            throw XCTSkip("HEALTH_E2E_* env not set — run Scripts/health-sync-e2e.sh for the real-server harness")
        }
        return Env(baseURL: base, pairingToken: token, slot: slot, eventIdFile: eventIdFile)
    }

    /// Forwards to the real server but drops the first response
    /// after the request reached it (lost-response fault).
    private final class ResponseLosingTransport: HTTPTransport, @unchecked Sendable {
        private let inner: HTTPTransport
        private let lock = NSLock()
        private var loseNext = true
        private(set) var forwardedBodies: [String] = []

        init(inner: HTTPTransport) { self.inner = inner }

        func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
            let result = try await inner.send(request) // server commits here
            if noteForwarded(String(decoding: request.httpBody ?? Data(), as: UTF8.self)) {
                throw URLError(.timedOut) // response lost on the wire
            }
            return result
        }

        /// Records the forwarded body; returns true when this
        /// response must be dropped (first forward only).
        private func noteForwarded(_ body: String) -> Bool {
            lock.lock()
            defer { lock.unlock() }
            forwardedBodies.append(body)
            let lose = loseNext
            loseNext = false
            return lose
        }
    }

    private final class MutableClock: @unchecked Sendable {
        private let lock = NSLock()
        var nowMs: Int64
        init(_ nowMs: Int64) { self.nowMs = nowMs }
        func read() -> Int64 { lock.lock(); defer { lock.unlock() }; return nowMs }
        func advance(to ms: Int64) { lock.lock(); nowMs = ms; lock.unlock() }
    }

    func testRealServerResponseLossReplayDeliversExactlyOnce() async throws {
        let env = try envOrSkip()
        let clock = MutableClock(1_700_000_000_000)

        let dir = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("HealthSyncE2E-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }

        // 1. Real pairing exchange over URLSession to localhost.
        let identities = InMemoryPairedIdentityStore()
        let pairing = PairingClient(
            transport: URLSessionTransport(),
            slotStore: InMemoryDeviceSlotStore(stored: env.slot),
            identityStore: identities)
        try await pairing.exchange(baseURL: env.baseURL, pairingToken: env.pairingToken)
        let identity = try XCTUnwrap(identities.loadIdentity(), "real pairing must yield a verified bundle")
        XCTAssertTrue(PairedIdentity.isWellFormedOwnerScope(identity.ownerScope))

        // 2. Finalize a synthetic weigh-in through the real
        // finalizer + history store, scope frozen at capture.
        let historyStore = MeasurementHistoryStore(fileURL: dir.appendingPathComponent("measurements.json"))
        var history: [OkOkMeasurement] = []
        let finalizer = MeasurementFinalizer(
            commit: { measurement in
                var copy = history
                copy.insert(measurement, at: 0)
                try historyStore.save(copy)
                history = copy
            },
            now: { Date(timeIntervalSince1970: 1768479000) },
            timeZone: { TimeZone(identifier: "Europe/Madrid")! }
        )
        let session = finalizer.beginSession()
        let reading = OkOkReading(variant: .c0, companyID: 0x4AC0, weightKg: 70.5,
                                  impedanceOhm: 450, isFinal: true, sourceUnit: .kg)
        let context = CaptureContext(
            profile: ScaleProfile(age: 41, isMale: false, heightCm: 167),
            profileConfigStatus: .userConfigured,
            unitPreferencesReported: nil,
            deviceSlot: env.slot,
            ownerScope: identity.ownerScope)
        guard case .finalized(let measurement) = finalizer.finalize(reading: reading, session: session, context: context) else {
            return XCTFail("synthetic weigh-in must finalize")
        }
        try measurement.id.uuidString.write(toFile: env.eventIdFile, atomically: true, encoding: .utf8)

        // 3. Durable enqueue from the committed history record.
        let outboxFile = dir.appendingPathComponent("health-outbox.json")
        let reconciler = HealthOutboxReconciler(outbox: HealthOutboxStore(fileURL: outboxFile))
        XCTAssertEqual(try reconciler.enqueue(measurement, atMs: clock.read()), .enqueued)
        let persistedBody = try XCTUnwrap(HealthOutboxStore(fileURL: outboxFile).load().entries.first?.payloadJSON)

        // 4. First delivery: server commits, response is lost.
        let losing = ResponseLosingTransport(inner: URLSessionTransport())
        let sender1 = HealthOutboxSender(
            transport: losing,
            outbox: HealthOutboxStore(fileURL: outboxFile),
            identityStore: identities,
            baseURLProvider: { env.baseURL },
            nowMsProvider: { clock.read() },
            jitterProvider: { 0 },
            backoff: HealthBackoffPolicy(baseDelaySeconds: 1, maxDelaySeconds: 60))
        let first = await sender1.deliverEligible()
        XCTAssertEqual(first.deliveredEventIds, [], "lost response must not mark delivered")
        XCTAssertEqual(first.retryScheduledEventIds, [measurement.id.uuidString])

        // 5. Restart (new store/sender instances, same files) and
        // retry the identical persisted bytes at the due time.
        let pending = try XCTUnwrap(HealthOutboxStore(fileURL: outboxFile).load().entry(eventId: measurement.id.uuidString))
        clock.advance(to: pending.nextAttemptAtMs)
        let sender2 = HealthOutboxSender(
            transport: losing,
            outbox: HealthOutboxStore(fileURL: outboxFile),
            identityStore: identities,
            baseURLProvider: { env.baseURL },
            nowMsProvider: { clock.read() },
            jitterProvider: { 0 },
            backoff: HealthBackoffPolicy(baseDelaySeconds: 1, maxDelaySeconds: 60))
        let second = await sender2.deliverEligible()
        XCTAssertEqual(second.deliveredEventIds, [measurement.id.uuidString], "exact server replay must acknowledge")

        XCTAssertEqual(losing.forwardedBodies.count, 2)
        XCTAssertEqual(losing.forwardedBodies[0], persistedBody)
        XCTAssertEqual(losing.forwardedBodies[1], persistedBody, "retry is byte-identical")
        let snapshot = try HealthOutboxStore(fileURL: outboxFile).load()
        XCTAssertTrue(snapshot.entries.isEmpty)
        XCTAssertEqual(snapshot.receipts.first?.terminalState, .delivered)
    }
}
