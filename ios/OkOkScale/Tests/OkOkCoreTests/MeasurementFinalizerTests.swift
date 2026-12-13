import Foundation
import XCTest
@testable import OkOkCore

/// M10.7 Slice A: exactly-once finalization latch. Synthetic
/// readings/contexts only; the real store backs one test.
final class MeasurementFinalizerTests: XCTestCase {

    private let slot = "3f2a1b0c-9d8e-4f5a-9b8c-7d6e5f4a3b2c"
    private var fixedDate: Date {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        var components = DateComponents()
        components.year = 2026
        components.month = 1
        components.day = 15
        components.hour = 7
        components.minute = 30
        components.second = 0
        components.nanosecond = 123_000_000
        return calendar.date(from: components)!
    }

    private func context(
        age: Int = 41,
        isMale: Bool = false,
        heightCm: Float = 167,
        status: ProfileConfigStatus = .userConfigured,
        ownerScope: String? = nil
    ) -> CaptureContext {
        CaptureContext(
            profile: ScaleProfile(age: age, isMale: isMale, heightCm: heightCm),
            profileConfigStatus: status,
            unitPreferencesReported: nil,
            deviceSlot: slot,
            ownerScope: ownerScope
        )
    }

    private func finalReading(weight: Float = 70.5, impedance: Float? = 450, sourceUnit: SourceWeightUnit? = .kg) -> OkOkReading {
        OkOkReading(variant: .c0, companyID: 0x4AC0, weightKg: weight, impedanceOhm: impedance, isFinal: true, sourceUnit: sourceUnit)
    }

    /// Thread-safe commit recorder with injectable failures.
    private final class CommitRecorder: @unchecked Sendable {
        private let lock = NSLock()
        private(set) var attempts = 0
        private(set) var stored: [OkOkMeasurement] = []
        var failuresRemaining = 0

        func commit(_ measurement: OkOkMeasurement) throws {
            lock.lock()
            defer { lock.unlock() }
            attempts += 1
            if failuresRemaining > 0 {
                failuresRemaining -= 1
                throw NSError(domain: "CommitRecorder", code: 7, userInfo: nil)
            }
            stored.append(measurement)
        }
    }

    private func makeFinalizer(recorder: CommitRecorder) -> MeasurementFinalizer {
        MeasurementFinalizer(
            commit: recorder.commit,
            now: { [fixedDate] in fixedDate },
            timeZone: { TimeZone(identifier: "Europe/Madrid")! }
        )
    }

    // MARK: - Exactly once per session

    func testMultipleFinalCallbacksFinalizeExactlyOnce() {
        let recorder = CommitRecorder()
        let finalizer = makeFinalizer(recorder: recorder)
        let session = finalizer.beginSession()

        let first = finalizer.finalize(reading: finalReading(), session: session, context: context())
        guard case .finalized(let measurement) = first else { return XCTFail("expected finalized, got \(first)") }
        for _ in 0..<5 {
            let again = finalizer.finalize(reading: finalReading(weight: 71), session: session, context: context())
            XCTAssertEqual(again, .alreadyFinalized(measurementID: measurement.id))
        }
        XCTAssertEqual(recorder.attempts, 1)
        XCTAssertEqual(recorder.stored, [measurement])
    }

    func testRapidStopStartBeginsFreshSession() {
        let recorder = CommitRecorder()
        let finalizer = makeFinalizer(recorder: recorder)

        let sessionA = finalizer.beginSession()
        guard case .finalized(let a) = finalizer.finalize(reading: finalReading(), session: sessionA, context: context()) else {
            return XCTFail("session A must finalize")
        }
        let sessionB = finalizer.beginSession()
        guard case .finalized(let b) = finalizer.finalize(reading: finalReading(), session: sessionB, context: context()) else {
            return XCTFail("session B must finalize")
        }
        XCTAssertNotEqual(a.id, b.id)
        XCTAssertEqual(recorder.stored.map(\.id), [a.id, b.id])
    }

    func testDelayedCallbackFromPreviousSessionIsIgnored() {
        let recorder = CommitRecorder()
        let finalizer = makeFinalizer(recorder: recorder)

        let sessionA = finalizer.beginSession()
        let sessionB = finalizer.beginSession() // user restarted the scan
        // A queued callback from session A arrives after the restart.
        XCTAssertEqual(
            finalizer.finalize(reading: finalReading(), session: sessionA, context: context()),
            .ignoredStaleSession
        )
        XCTAssertEqual(recorder.attempts, 0)

        guard case .finalized = finalizer.finalize(reading: finalReading(), session: sessionB, context: context()) else {
            return XCTFail("current session must finalize")
        }
        // Even after B latched, stale A callbacks stay ignored.
        XCTAssertEqual(
            finalizer.finalize(reading: finalReading(), session: sessionA, context: context()),
            .ignoredStaleSession
        )
        XCTAssertEqual(recorder.stored.count, 1)
    }

    func testFinalizeWithoutSessionIsIgnored() {
        let recorder = CommitRecorder()
        let finalizer = makeFinalizer(recorder: recorder)
        XCTAssertEqual(
            finalizer.finalize(reading: finalReading(), session: UUID(), context: context()),
            .ignoredStaleSession
        )
        XCTAssertEqual(recorder.attempts, 0)
    }

    func testConcurrentFinalCallbacksCommitExactlyOnce() {
        let recorder = CommitRecorder()
        let finalizer = makeFinalizer(recorder: recorder)
        let session = finalizer.beginSession()
        let reading = finalReading()
        let ctx = context()

        let collector = OutcomeCollector()
        DispatchQueue.concurrentPerform(iterations: 32) { _ in
            collector.add(finalizer.finalize(reading: reading, session: session, context: ctx))
        }
        let outcomes = collector.outcomes
        XCTAssertEqual(outcomes.count, 32)
        XCTAssertEqual(outcomes.filter { if case .finalized = $0 { return true }; return false }.count, 1)
        XCTAssertEqual(recorder.attempts, 1)
        XCTAssertEqual(recorder.stored.count, 1)
    }

    // MARK: - Persistence failure semantics

    func testPersistenceFailureRetriesSameUUIDAndPublishesOnlyOnSuccess() {
        let recorder = CommitRecorder()
        recorder.failuresRemaining = 1
        let finalizer = makeFinalizer(recorder: recorder)
        let session = finalizer.beginSession()

        let first = finalizer.finalize(reading: finalReading(), session: session, context: context())
        guard case .persistenceFailed(let pending) = first else {
            return XCTFail("expected persistenceFailed, got \(first)")
        }
        XCTAssertTrue(recorder.stored.isEmpty, "failed commit must not publish as saved")

        // Later final frame (even with different reading/context)
        // retries the SAME pending measurement.
        let retryContext = context(age: 99, isMale: true, heightCm: 200)
        let retry = finalizer.finalize(reading: finalReading(weight: 88), session: session, context: retryContext)
        guard case .finalized(let measurement) = retry else {
            return XCTFail("expected finalized on retry, got \(retry)")
        }
        XCTAssertEqual(measurement.id, pending.id, "retry must never mint a second UUID")
        XCTAssertEqual(measurement.weightKg, 70.5, "first settled frame stays authoritative")
        XCTAssertEqual(measurement.capture?.profileSnapshot?.ageYears, 41, "capture context frozen at first final")
        XCTAssertEqual(recorder.stored, [measurement])

        let after = finalizer.finalize(reading: finalReading(), session: session, context: context())
        XCTAssertEqual(after, .alreadyFinalized(measurementID: measurement.id))
        XCTAssertEqual(recorder.attempts, 2, "one failed attempt + one successful retry")
    }

    func testPersistenceFailureAbandonedByNewSessionStoresNothingOrphaned() {
        let recorder = CommitRecorder()
        recorder.failuresRemaining = 1
        let finalizer = makeFinalizer(recorder: recorder)

        let sessionA = finalizer.beginSession()
        guard case .persistenceFailed(let pending) = finalizer.finalize(reading: finalReading(), session: sessionA, context: context()) else {
            return XCTFail("expected persistenceFailed")
        }
        // New explicit session: the never-persisted pending attempt is
        // abandoned (no identity was ever published), fresh weigh-in wins.
        let sessionB = finalizer.beginSession()
        guard case .finalized(let measurement) = finalizer.finalize(reading: finalReading(weight: 71), session: sessionB, context: context()) else {
            return XCTFail("new session must finalize")
        }
        XCTAssertNotEqual(measurement.id, pending.id)
        XCTAssertEqual(recorder.stored, [measurement])
    }

    func testExactlyOneStoredMeasurementPerSessionThroughRealStore() throws {
        let tempDir = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("OkOkFinalizerTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let fileURL = tempDir.appendingPathComponent("measurements.json")
        let store = MeasurementHistoryStore(fileURL: fileURL)

        var history: [OkOkMeasurement] = []
        let finalizer = MeasurementFinalizer(
            commit: { measurement in
                var copy = history
                copy.insert(measurement, at: 0)
                try store.save(copy)
                history = copy
            },
            now: { [fixedDate] in fixedDate },
            timeZone: { TimeZone(identifier: "Europe/Madrid")! }
        )
        let session = finalizer.beginSession()
        for _ in 0..<4 {
            _ = finalizer.finalize(reading: finalReading(), session: session, context: context())
        }
        let loaded = try MeasurementHistoryStore(fileURL: fileURL).load()
        XCTAssertEqual(loaded.measurements.count, 1)
        XCTAssertEqual(loaded.measurements.first?.capture?.deviceSlot, slot)
        XCTAssertEqual(loaded.measurements.first?.capture?.measuredLocal, "2026-01-15T08:30:00.123")
    }

    // MARK: - Gates and capture contents

    func testNonFinalAndOutOfRangeDoNotClaimLatch() {
        let recorder = CommitRecorder()
        let finalizer = makeFinalizer(recorder: recorder)
        let session = finalizer.beginSession()

        let preview = OkOkReading(variant: .c0, companyID: 0x4AC0, weightKg: 70.5, impedanceOhm: 450, isFinal: false)
        XCTAssertEqual(finalizer.finalize(reading: preview, session: session, context: context()), .ignoredNotFinal)

        XCTAssertEqual(
            finalizer.finalize(reading: finalReading(weight: 4.9), session: session, context: context()),
            .ignoredOutOfRangeWeight
        )
        XCTAssertEqual(
            finalizer.finalize(reading: finalReading(weight: 400.1), session: session, context: context()),
            .ignoredOutOfRangeWeight
        )
        XCTAssertEqual(recorder.attempts, 0)

        // A later in-range final in the same session still lands.
        guard case .finalized = finalizer.finalize(reading: finalReading(), session: session, context: context()) else {
            return XCTFail("in-range final after rejected weights must finalize")
        }
        XCTAssertEqual(recorder.stored.count, 1)
    }

    func testCaptureMetadataFrozenAtFinalization() {
        let recorder = CommitRecorder()
        let finalizer = makeFinalizer(recorder: recorder)
        let session = finalizer.beginSession()

        guard case .finalized(let measurement) = finalizer.finalize(
            reading: finalReading(sourceUnit: .lb),
            session: session,
            context: context(ownerScope: "hscope_frozenatscope00000000000000000000000000001")
        ) else { return XCTFail("must finalize") }

        let capture = measurement.capture
        XCTAssertEqual(measurement.date, fixedDate)
        XCTAssertEqual(capture?.sourceWeightUnit, .lb)
        XCTAssertEqual(capture?.deviceSlot, slot)
        XCTAssertEqual(capture?.ownerScope, "hscope_frozenatscope00000000000000000000000000001",
                       "owner scope frozen at finalization")
        // A later session captured unpaired stays unscoped forever.
        let session2 = finalizer.beginSession()
        guard case .finalized(let unscoped) = finalizer.finalize(
            reading: finalReading(),
            session: session2,
            context: context()
        ) else { return XCTFail("must finalize") }
        XCTAssertNil(unscoped.capture?.ownerScope, "unpaired capture carries no scope and is never adopted later")
        XCTAssertEqual(capture?.measuredInstant, "2026-01-15T07:30:00.123Z")
        XCTAssertEqual(capture?.measuredLocal, "2026-01-15T08:30:00.123")
        XCTAssertEqual(capture?.measuredTimezone, "Europe/Madrid")
        XCTAssertEqual(capture?.measuredOffsetSeconds, 3600)
        XCTAssertEqual(capture?.profileSnapshot?.ageYears, 41)
        XCTAssertEqual(capture?.profileSnapshot?.sexCategory, "female")
        XCTAssertEqual(capture?.profileSnapshot?.profileConfigStatus, .userConfigured)
        XCTAssertNotNil(measurement.composition, "C0 reading + adult profile computes composition")
    }

    func testLaterSessionWithChangedProfileDoesNotRewriteEarlierCapture() {
        let recorder = CommitRecorder()
        let finalizer = makeFinalizer(recorder: recorder)

        let sessionA = finalizer.beginSession()
        guard case .finalized(let first) = finalizer.finalize(reading: finalReading(), session: sessionA, context: context()) else {
            return XCTFail("must finalize")
        }
        let sessionB = finalizer.beginSession()
        _ = finalizer.finalize(
            reading: finalReading(),
            session: sessionB,
            context: context(age: 30, isMale: true, heightCm: 175, status: .appDefaultFabricated)
        )
        XCTAssertEqual(recorder.stored.first { $0.id == first.id }?.capture?.profileSnapshot?.ageYears, 41)
        XCTAssertEqual(recorder.stored.last?.capture?.profileSnapshot?.ageYears, 30)
        XCTAssertEqual(recorder.stored.last?.capture?.profileSnapshot?.profileConfigStatus, .appDefaultFabricated)
    }
}

private final class OutcomeCollector: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [FinalizeOutcome] = []
    var outcomes: [FinalizeOutcome] {
        lock.lock()
        defer { lock.unlock() }
        return storage
    }
    func add(_ outcome: FinalizeOutcome) {
        lock.lock()
        defer { lock.unlock() }
        storage.append(outcome)
    }
}
