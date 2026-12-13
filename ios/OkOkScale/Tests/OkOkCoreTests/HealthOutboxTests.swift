import Foundation
import XCTest
@testable import OkOkCore

/// M10.8 Slice D: durable outbox store — enqueue-before-send,
/// immutable payloads, atomic verify-before-commit writes,
/// corruption protection, receipts, state transitions, and
/// re-pair scope enforcement. Synthetic payloads only.
final class HealthOutboxTests: XCTestCase {

    private let scopeA = PairingTests.canonicalScope(0x64)
    private let scopeB = PairingTests.canonicalScope(0x66)
    private let event1 = "00000000-0000-4000-8000-0000000000A1"
    private let event2 = "00000000-0000-4000-8000-0000000000B2"
    private let event3 = "00000000-0000-4000-8000-0000000000C3"
    private let payload1 = "{\"contractVersion\":\"1.0\",\"eventId\":\"00000000-0000-4000-8000-0000000000A1\",\"values\":[]}"
    private let payload2 = "{\"contractVersion\":\"1.0\",\"eventId\":\"00000000-0000-4000-8000-0000000000B2\",\"values\":[]}"
    private let payload3 = "{\"contractVersion\":\"1.0\",\"eventId\":\"00000000-0000-4000-8000-0000000000C3\",\"values\":[]}"

    private func tempDir() throws -> URL {
        let dir = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("HealthOutboxTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        return dir
    }

    private func store(in dir: URL) -> HealthOutboxStore {
        HealthOutboxStore(fileURL: dir.appendingPathComponent("health-outbox.json"))
    }

    // MARK: - SHA-256 vectors

    func testSHA256Vectors() {
        XCTAssertEqual(SHA256.hexDigest(of: ""),
                       "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855")
        XCTAssertEqual(SHA256.hexDigest(of: "abc"),
                       "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad")
        XCTAssertEqual(SHA256.hexDigest(of: "abcdbcdecdefdefgefghfghighijhijkijkljklmklmnlmnomnopnopq"),
                       "248d6a61d20638b8e5c026930c3e6039a33ce45964ff2167f6ecedd419db06c1")
    }

    // MARK: - Enqueue / persistence

    func testEnqueuePersistsAcrossInstancesWithFingerprintAndOrder() throws {
        let dir = try tempDir()
        let first = store(in: dir)
        XCTAssertEqual(try first.enqueue(eventId: event1, ownerScope: scopeA, payloadJSON: payload1, createdAtMs: 1000), .enqueued)
        XCTAssertEqual(try first.enqueue(eventId: event2, ownerScope: scopeA, payloadJSON: payload2, createdAtMs: 1001), .enqueued)

        let reloaded = try store(in: dir).load()
        XCTAssertEqual(reloaded.entries.count, 2)
        XCTAssertEqual(reloaded.entries.map(\.eventId), [event1, event2], "creation order retained")
        XCTAssertEqual(reloaded.entries.map(\.sequence), [1, 2])
        XCTAssertEqual(reloaded.entries[0].payloadJSON, payload1)
        XCTAssertEqual(reloaded.entries[0].payloadFingerprint, SHA256.hexDigest(of: payload1))
        XCTAssertEqual(reloaded.entries[0].state, .pending)
        XCTAssertEqual(reloaded.entries[0].nextAttemptAtMs, 1000)
        XCTAssertEqual(reloaded.entries[0].retryCount, 0)
    }

    func testDuplicateEnqueueSamePayloadIdempotentDifferentPayloadCollision() throws {
        let dir = try tempDir()
        let outbox = store(in: dir)
        _ = try outbox.enqueue(eventId: event1, ownerScope: scopeA, payloadJSON: payload1, createdAtMs: 1000)
        XCTAssertEqual(try outbox.enqueue(eventId: event1, ownerScope: scopeA, payloadJSON: payload1, createdAtMs: 2000),
                       .alreadyQueuedSamePayload)
        // Case-insensitive event identity: same ID lowercase.
        XCTAssertEqual(try outbox.enqueue(eventId: event1.lowercased(), ownerScope: scopeA, payloadJSON: payload1, createdAtMs: 2000),
                       .alreadyQueuedSamePayload)
        XCTAssertEqual(try outbox.enqueue(eventId: event1, ownerScope: scopeA, payloadJSON: payload2, createdAtMs: 3000),
                       .collision)
        let snapshot = try outbox.load()
        XCTAssertEqual(snapshot.entries.count, 1)
        XCTAssertEqual(snapshot.entries[0].payloadJSON, payload1, "collision must never overwrite the queued payload")
    }

    func testEnqueueParkedBuilderFailureHasNoPayload() throws {
        let dir = try tempDir()
        let outbox = store(in: dir)
        XCTAssertEqual(try outbox.enqueueParked(eventId: event3, ownerScope: scopeA,
                                                 category: HealthOutboxErrorCategory.invalidCapture, createdAtMs: 500),
                       .enqueued)
        let snapshot = try outbox.load()
        XCTAssertEqual(snapshot.entries.count, 1)
        XCTAssertEqual(snapshot.entries[0].state, .parked)
        XCTAssertNil(snapshot.entries[0].payloadJSON)
        XCTAssertEqual(snapshot.entries[0].lastErrorCategory, "invalid_capture")
        // A second parked enqueue for the same event is a no-op.
        XCTAssertEqual(try outbox.enqueueParked(eventId: event3, ownerScope: scopeA,
                                                 category: HealthOutboxErrorCategory.invalidCapture, createdAtMs: 600),
                       .alreadyQueuedSamePayload)
    }

    // MARK: - State transitions and receipts

    func testRecordAttemptAndRetrySchedulePersist() throws {
        let dir = try tempDir()
        let outbox = store(in: dir)
        _ = try outbox.enqueue(eventId: event1, ownerScope: scopeA, payloadJSON: payload1, createdAtMs: 1000)
        try outbox.recordAttempt(eventId: event1, atMs: 1500)
        try outbox.markRetryScheduled(eventId: event1, nextAttemptAtMs: 9000, category: "server_error")
        let snapshot = try store(in: dir).load()
        XCTAssertEqual(snapshot.entries[0].retryCount, 1)
        XCTAssertEqual(snapshot.entries[0].lastAttemptAtMs, 1500)
        XCTAssertEqual(snapshot.entries[0].state, .retryScheduled)
        XCTAssertEqual(snapshot.entries[0].nextAttemptAtMs, 9000)
        XCTAssertEqual(snapshot.entries[0].lastErrorCategory, "server_error")
        XCTAssertEqual(snapshot.entries[0].payloadJSON, payload1, "payload immutable across retries")
    }

    func testDeliveredCompactsToReceiptAndBlocksReenqueue() throws {
        let dir = try tempDir()
        let outbox = store(in: dir)
        _ = try outbox.enqueue(eventId: event1, ownerScope: scopeA, payloadJSON: payload1, createdAtMs: 1000)
        try outbox.markDelivered(eventId: event1, atMs: 8000)
        let snapshot = try store(in: dir).load()
        XCTAssertTrue(snapshot.entries.isEmpty)
        XCTAssertEqual(snapshot.receipts.count, 1)
        XCTAssertEqual(snapshot.receipts[0].terminalState, .delivered)
        XCTAssertEqual(snapshot.receipts[0].terminalAtMs, 8000)
        XCTAssertEqual(snapshot.receipts[0].payloadFingerprint, SHA256.hexDigest(of: payload1))
        XCTAssertEqual(snapshot.lastDeliveredAtMs, 8000)
        // Receipt prevents resurrection via enqueue.
        XCTAssertEqual(try outbox.enqueue(eventId: event1, ownerScope: scopeA, payloadJSON: payload1, createdAtMs: 9000),
                       .alreadyReceipted)
        XCTAssertEqual(try outbox.load().entries.count, 0)
    }

    func testDiscardCompactsToReceiptAndBlocksReenqueue() throws {
        let dir = try tempDir()
        let outbox = store(in: dir)
        _ = try outbox.enqueue(eventId: event1, ownerScope: scopeA, payloadJSON: payload1, createdAtMs: 1000)
        try outbox.markParked(eventId: event1, category: "validation_failed")
        XCTAssertTrue(try outbox.discard(eventId: event1, atMs: 7000))
        let snapshot = try outbox.load()
        XCTAssertTrue(snapshot.entries.isEmpty)
        XCTAssertEqual(snapshot.receipts.first?.terminalState, .discarded)
        XCTAssertEqual(try outbox.enqueue(eventId: event1, ownerScope: scopeA, payloadJSON: payload1, createdAtMs: 9000),
                       .alreadyReceipted)
    }

    func testSequenceNeverReusedAfterCompaction() throws {
        let dir = try tempDir()
        let outbox = store(in: dir)
        _ = try outbox.enqueue(eventId: event1, ownerScope: scopeA, payloadJSON: payload1, createdAtMs: 1000)
        try outbox.markDelivered(eventId: event1, atMs: 2000)
        _ = try outbox.enqueue(eventId: event2, ownerScope: scopeA, payloadJSON: payload2, createdAtMs: 3000)
        let snapshot = try outbox.load()
        XCTAssertEqual(snapshot.entries.first?.sequence, 2, "sequence counter survives receipt compaction")
    }

    // MARK: - Authentication pause and re-pair enforcement

    func testPauseAuthenticationIsPersistedGlobally() throws {
        let dir = try tempDir()
        let outbox = store(in: dir)
        _ = try outbox.enqueue(eventId: event1, ownerScope: scopeA, payloadJSON: payload1, createdAtMs: 1000)
        _ = try outbox.enqueue(eventId: event2, ownerScope: scopeA, payloadJSON: payload2, createdAtMs: 1001)
        try outbox.pauseAuthentication(eventId: event1)
        let snapshot = try store(in: dir).load()
        XCTAssertTrue(snapshot.authenticationPaused)
        XCTAssertEqual(snapshot.entry(eventId: event1)?.state, .pausedAuthentication)
        XCTAssertEqual(snapshot.entry(eventId: event2)?.state, .pending, "other entries retained untouched")
    }

    func testSameScopeRepairResumesPausedEntries() throws {
        let dir = try tempDir()
        let outbox = store(in: dir)
        _ = try outbox.enqueue(eventId: event1, ownerScope: scopeA, payloadJSON: payload1, createdAtMs: 1000)
        try outbox.pauseAuthentication(eventId: event1)
        try outbox.applyVerifiedIdentity(ownerScope: scopeA, atMs: 5000, clearAuthenticationPause: true)
        let snapshot = try outbox.load()
        XCTAssertFalse(snapshot.authenticationPaused)
        XCTAssertEqual(snapshot.entry(eventId: event1)?.state, .pending)
        XCTAssertEqual(snapshot.entry(eventId: event1)?.nextAttemptAtMs, 5000)
        XCTAssertNil(snapshot.entry(eventId: event1)?.lastErrorCategory)
    }

    func testDifferentScopeRepairParksOldQueueAndKeepsNewDeliveryPossible() throws {
        let dir = try tempDir()
        let outbox = store(in: dir)
        _ = try outbox.enqueue(eventId: event1, ownerScope: scopeA, payloadJSON: payload1, createdAtMs: 1000)
        _ = try outbox.enqueue(eventId: event2, ownerScope: scopeA, payloadJSON: payload2, createdAtMs: 1001)
        try outbox.pauseAuthentication(eventId: event1)
        // Re-pair to a DIFFERENT owner: A's queue parks (mismatch),
        // B's new capture queues normally beside it.
        try outbox.applyVerifiedIdentity(ownerScope: scopeB, atMs: 5000, clearAuthenticationPause: true)
        _ = try outbox.enqueue(eventId: event3, ownerScope: scopeB, payloadJSON: payload3, createdAtMs: 6000)
        let snapshot = try outbox.load()
        XCTAssertFalse(snapshot.authenticationPaused)
        XCTAssertEqual(snapshot.entry(eventId: event1)?.state, .parked)
        XCTAssertEqual(snapshot.entry(eventId: event1)?.lastErrorCategory, "owner_scope_mismatch")
        XCTAssertEqual(snapshot.entry(eventId: event2)?.state, .parked)
        XCTAssertEqual(snapshot.entry(eventId: event2)?.lastErrorCategory, "owner_scope_mismatch")
        XCTAssertEqual(snapshot.entry(eventId: event3)?.state, .pending)
        XCTAssertTrue(snapshot.hasOwnerScopeMismatch)
        // Only B's entry is eligible under B; nothing under A is.
        XCTAssertEqual(snapshot.eligibleEntries(ownerScope: scopeB, atMs: 7000).map(\.eventId), [event3])
        XCTAssertTrue(snapshot.eligibleEntries(ownerScope: scopeA, atMs: 7000).isEmpty)
    }

    func testStartupEnforcementParksMismatchesWithoutClearingPause() throws {
        let dir = try tempDir()
        let outbox = store(in: dir)
        _ = try outbox.enqueue(eventId: event1, ownerScope: scopeA, payloadJSON: payload1, createdAtMs: 1000)
        try outbox.pauseAuthentication(eventId: event1)
        // Crash window: identity already replaced by B, pause not yet
        // cleared. Enforcement parks A's entry but keeps the pause.
        try outbox.applyVerifiedIdentity(ownerScope: scopeB, atMs: 5000, clearAuthenticationPause: false)
        let snapshot = try outbox.load()
        XCTAssertTrue(snapshot.authenticationPaused, "startup enforcement must not clear the pause")
        XCTAssertEqual(snapshot.entry(eventId: event1)?.state, .parked)
    }

    func testParkedServerRejectionSurvivesRepairToSameOwner() throws {
        let dir = try tempDir()
        let outbox = store(in: dir)
        _ = try outbox.enqueue(eventId: event1, ownerScope: scopeA, payloadJSON: payload1, createdAtMs: 1000)
        try outbox.markParked(eventId: event1, category: "validation_failed")
        try outbox.applyVerifiedIdentity(ownerScope: scopeA, atMs: 5000, clearAuthenticationPause: true)
        let snapshot = try outbox.load()
        XCTAssertEqual(snapshot.entry(eventId: event1)?.state, .parked, "server-parked entries never auto-resume")
        XCTAssertEqual(snapshot.entry(eventId: event1)?.lastErrorCategory, "validation_failed")
    }

    // MARK: - Corruption / failure injection

    func testCorruptOutboxThrowsAndIsLeftUntouched() throws {
        let dir = try tempDir()
        let file = dir.appendingPathComponent("health-outbox.json")
        let garbage = Data("{\"schemaVersion\":1,\"entries\":[broken".utf8)
        try garbage.write(to: file)
        let outbox = HealthOutboxStore(fileURL: file)
        XCTAssertThrowsError(try outbox.load()) { error in
            guard case HealthOutboxStoreError.corrupted = error else { return XCTFail("expected corrupted, got \(error)") }
        }
        // Mutations refuse over corruption and never empty the queue.
        XCTAssertThrowsError(try outbox.enqueue(eventId: event1, ownerScope: scopeA, payloadJSON: payload1, createdAtMs: 1))
        XCTAssertEqual(try Data(contentsOf: file), garbage, "corrupt file byte-for-byte unchanged")
    }

    func testUnsupportedVersionThrowsAndIsLeftUntouched() throws {
        let dir = try tempDir()
        let file = dir.appendingPathComponent("health-outbox.json")
        let future = Data("{\"schemaVersion\":99,\"nextSequence\":1,\"authenticationPaused\":false,\"entries\":[],\"receipts\":[]}".utf8)
        try future.write(to: file)
        let outbox = HealthOutboxStore(fileURL: file)
        XCTAssertThrowsError(try outbox.load()) { error in
            guard case HealthOutboxStoreError.unsupportedVersion = error else { return XCTFail("expected unsupported, got \(error)") }
        }
        XCTAssertThrowsError(try outbox.enqueue(eventId: event1, ownerScope: scopeA, payloadJSON: payload1, createdAtMs: 1))
        XCTAssertEqual(try Data(contentsOf: file), future)
    }

    func testGarbageTemporaryWriterNeverTouchesPrimary() throws {
        let dir = try tempDir()
        let file = dir.appendingPathComponent("health-outbox.json")
        let good = HealthOutboxStore(fileURL: file)
        _ = try good.enqueue(eventId: event1, ownerScope: scopeA, payloadJSON: payload1, createdAtMs: 1000)
        let before = try Data(contentsOf: file)
        let sabotaged = HealthOutboxStore(fileURL: file) { data, url in
            try Data("garbage".utf8).write(to: url)
        }
        XCTAssertThrowsError(try sabotaged.enqueue(eventId: event2, ownerScope: scopeA, payloadJSON: payload2, createdAtMs: 2000))
        XCTAssertEqual(try Data(contentsOf: file), before)
        XCTAssertEqual(try good.load().entries.count, 1)
    }

    func testThrowingWriterNeverTouchesPrimary() throws {
        let dir = try tempDir()
        let file = dir.appendingPathComponent("health-outbox.json")
        let good = HealthOutboxStore(fileURL: file)
        _ = try good.enqueue(eventId: event1, ownerScope: scopeA, payloadJSON: payload1, createdAtMs: 1000)
        let before = try Data(contentsOf: file)
        struct Boom: Error {}
        let sabotaged = HealthOutboxStore(fileURL: file) { _, _ in throw Boom() }
        XCTAssertThrowsError(try sabotaged.enqueue(eventId: event2, ownerScope: scopeA, payloadJSON: payload2, createdAtMs: 2000))
        XCTAssertEqual(try Data(contentsOf: file), before)
    }

    func testBackupRetainsPreviousPrimary() throws {
        let dir = try tempDir()
        let outbox = store(in: dir)
        _ = try outbox.enqueue(eventId: event1, ownerScope: scopeA, payloadJSON: payload1, createdAtMs: 1000)
        _ = try outbox.enqueue(eventId: event2, ownerScope: scopeA, payloadJSON: payload2, createdAtMs: 1001)
        let backup = try Data(contentsOf: dir.appendingPathComponent("health-outbox.json.bak"))
        let decoded = try JSONDecoder().decode(HealthOutboxEnvelope.self, from: backup)
        XCTAssertEqual(decoded.entries.count, 1, "rolling backup holds the previous primary")
    }

    func testNoCredentialOrSecretsInOutboxFile() throws {
        let dir = try tempDir()
        let outbox = store(in: dir)
        _ = try outbox.enqueue(eventId: event1, ownerScope: scopeA, payloadJSON: payload1, createdAtMs: 1000)
        let text = String(decoding: try Data(contentsOf: dir.appendingPathComponent("health-outbox.json")), as: UTF8.self)
        XCTAssertFalse(text.contains("hdev_"), "credential must never be in the outbox")
        XCTAssertFalse(text.contains("Authorization"))
        XCTAssertTrue(text.contains(scopeA), "owner scope is the entry binding key")
    }

    // MARK: - Recovery (review H1) and structural invariants (M1)

    func testRestoreFromBackupRecoversPreviousQueueAndQuarantinesCorruptPrimary() throws {
        let dir = try tempDir()
        let file = dir.appendingPathComponent("health-outbox.json")
        let outbox = HealthOutboxStore(fileURL: file)
        _ = try outbox.enqueue(eventId: event1, ownerScope: scopeA, payloadJSON: payload1, createdAtMs: 1000)
        _ = try outbox.enqueue(eventId: event2, ownerScope: scopeA, payloadJSON: payload2, createdAtMs: 1001)
        // Rolling backup now holds the 1-entry primary.
        guard case .valid(let queued, _) = outbox.inspectBackup() else { return XCTFail("backup must be valid") }
        XCTAssertEqual(queued, 1)

        let garbage = Data("{\"schemaVersion\":1,\"entries\":[truncated".utf8)
        try garbage.write(to: file)
        XCTAssertThrowsError(try outbox.load())
        let restored = try outbox.restoreFromBackup()
        XCTAssertEqual(restored.entries.map(\.eventId), [event1], "backup queue recovered")
        XCTAssertEqual(try outbox.load().entries.count, 1)
        // Corrupt primary quarantined byte-for-byte; backup intact.
        let quarantine = try Data(contentsOf: dir.appendingPathComponent("health-outbox.json.quarantine"))
        XCTAssertEqual(quarantine, garbage)
        guard case .valid = outbox.inspectBackup() else { return XCTFail("backup must survive restore") }
        // And the recovered queue accepts new work.
        XCTAssertEqual(try outbox.enqueue(eventId: event2, ownerScope: scopeA, payloadJSON: payload2, createdAtMs: 2000), .enqueued)
    }

    func testRestoreAndDiscardRefuseOverValidPrimary() throws {
        let dir = try tempDir()
        let outbox = store(in: dir)
        _ = try outbox.enqueue(eventId: event1, ownerScope: scopeA, payloadJSON: payload1, createdAtMs: 1000)
        XCTAssertThrowsError(try outbox.restoreFromBackup()) { error in
            guard case HealthOutboxStoreError.refusingRestoreOverValidPrimary = error else { return XCTFail("wrong error \(error)") }
        }
        XCTAssertThrowsError(try outbox.quarantineCorruptPrimaryAndRemove()) { error in
            guard case HealthOutboxStoreError.refusingDiscardOfValidPrimary = error else { return XCTFail("wrong error \(error)") }
        }
        XCTAssertEqual(try outbox.load().entries.count, 1, "valid queue untouched by refused recovery")
    }

    func testRestoreWithoutBackupThrowsBackupMissing() throws {
        let dir = try tempDir()
        let file = dir.appendingPathComponent("health-outbox.json")
        try Data("garbage".utf8).write(to: file)
        let outbox = HealthOutboxStore(fileURL: file)
        XCTAssertThrowsError(try outbox.restoreFromBackup()) { error in
            guard case HealthOutboxStoreError.backupMissing = error else { return XCTFail("wrong error \(error)") }
        }
    }

    func testQuarantineAndRemoveUnblocksQueue() throws {
        let dir = try tempDir()
        let file = dir.appendingPathComponent("health-outbox.json")
        let garbage = Data("garbage".utf8)
        try garbage.write(to: file)
        let outbox = HealthOutboxStore(fileURL: file)
        try outbox.quarantineCorruptPrimaryAndRemove()
        XCTAssertEqual(try Data(contentsOf: dir.appendingPathComponent("health-outbox.json.quarantine")), garbage)
        XCTAssertTrue(try outbox.load().entries.isEmpty, "next load is a writable empty queue")
        XCTAssertEqual(try outbox.enqueue(eventId: event1, ownerScope: scopeA, payloadJSON: payload1, createdAtMs: 1000), .enqueued)
    }

    private func writeEnvelope(_ envelope: HealthOutboxEnvelope, to dir: URL) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        try encoder.encode(envelope).write(to: dir.appendingPathComponent("health-outbox.json"))
    }

    private func entry(eventId: String, payload: String, fingerprint: String?) -> HealthOutboxEntry {
        HealthOutboxEntry(
            eventId: eventId, ownerScope: scopeA, payloadJSON: payload,
            payloadFingerprint: fingerprint, sequence: 1, createdAtMs: 1000,
            retryCount: 0, nextAttemptAtMs: 1000, state: .pending)
    }

    func testTamperedPayloadFingerprintMismatchIsCorrupt() throws {
        let dir = try tempDir()
        // Valid JSON payload, fingerprint of the ORIGINAL bytes.
        let tampered = payload1.replacingOccurrences(of: "\"1.0\"", with: "\"9.9\"")
        let envelope = HealthOutboxEnvelope(
            nextSequence: 2,
            entries: [entry(eventId: event1, payload: tampered, fingerprint: SHA256.hexDigest(of: payload1))])
        try writeEnvelope(envelope, to: dir)
        XCTAssertThrowsError(try store(in: dir).load()) { error in
            guard case HealthOutboxStoreError.corrupted = error else { return XCTFail("expected corrupted, got \(error)") }
        }
    }

    func testDuplicateEventIdsAndStaleSequenceAreCorrupt() throws {
        let dir = try tempDir()
        let good = entry(eventId: event1, payload: payload1, fingerprint: SHA256.hexDigest(of: payload1))
        var dupe = good
        dupe.sequence = 2
        try writeEnvelope(HealthOutboxEnvelope(nextSequence: 3, entries: [good, dupe]), to: dir)
        XCTAssertThrowsError(try store(in: dir).load())

        // nextSequence behind an issued sequence.
        try writeEnvelope(HealthOutboxEnvelope(nextSequence: 1, entries: [good]), to: dir)
        XCTAssertThrowsError(try store(in: dir).load())

        // Payload-internal eventId differs from entry eventId
        // (fingerprint correct for the foreign payload).
        try writeEnvelope(HealthOutboxEnvelope(
            nextSequence: 2,
            entries: [entry(eventId: event1, payload: payload2, fingerprint: SHA256.hexDigest(of: payload2))]), to: dir)
        XCTAssertThrowsError(try store(in: dir).load())
    }

    func testEnqueueDifferentScopeSamePayloadIsCollision() throws {
        let dir = try tempDir()
        let outbox = store(in: dir)
        _ = try outbox.enqueue(eventId: event1, ownerScope: scopeA, payloadJSON: payload1, createdAtMs: 1000)
        XCTAssertEqual(try outbox.enqueue(eventId: event1, ownerScope: scopeB, payloadJSON: payload1, createdAtMs: 2000), .collision)
        XCTAssertEqual(try outbox.load().entries.first?.ownerScope, scopeA)
    }

    func testConcurrentEnqueuesAreSerialized() throws {
        let dir = try tempDir()
        let outbox = store(in: dir)
        let ids = (0..<16).map { String(format: "00000000-0000-4000-8000-%012d", $0) }
        let scope = scopeA
        let store = outbox
        DispatchQueue.concurrentPerform(iterations: ids.count) { i in
            let payload = "{\"eventId\":\"" + ids[i] + "\"}"
            _ = try? store.enqueue(eventId: ids[i], ownerScope: scope, payloadJSON: payload, createdAtMs: Int64(i))
        }
        let snapshot = try outbox.load()
        XCTAssertEqual(snapshot.entries.count, ids.count)
        XCTAssertEqual(Set(snapshot.entries.map(\.sequence)).count, ids.count, "sequences unique under concurrency")
    }
}
