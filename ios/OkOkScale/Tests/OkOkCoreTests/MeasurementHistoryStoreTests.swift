import Foundation
import XCTest
@testable import OkOkCore

/// Persistence-hardening tests for `MeasurementHistoryStore`.
///
/// Synthetic measurements only, in a fresh temp directory per test. Dates
/// are whole seconds and floats are exact binary fractions so synthesized
/// `Equatable` equality is valid across the `.iso8601` JSON round-trip
/// (fractional-second truncation has its own dedicated test).
final class MeasurementHistoryStoreTests: XCTestCase {

    // MARK: - Fixtures (synthetic)

    private let id1 = UUID(uuidString: "00000000-0000-4000-8000-000000000001")!
    private let id2 = UUID(uuidString: "00000000-0000-4000-8000-000000000002")!
    private let id3 = UUID(uuidString: "00000000-0000-4000-8000-000000000003")!
    private let d1 = Date(timeIntervalSince1970: 1_700_000_000) // 2023-11-14T22:13:20Z
    private let d2 = Date(timeIntervalSince1970: 1_700_003_600) // +1h
    private let d3 = Date(timeIntervalSince1970: 1_700_086_400) // +1d

    private var m1: OkOkMeasurement {
        OkOkMeasurement(
            id: id1, date: d1,
            reading: OkOkReading(variant: .c0, companyID: 0x4AC0, weightKg: 70.5, impedanceOhm: 450, isFinal: true),
            composition: OkOkComposition(
                bodyFatPercent: 17.5, waterPercent: 56.5, musclePercent: 44.5,
                visceralFat: 6.5, lbmKg: 57.5, boneKg: 2.5, bmrKcal: 1696,
                proteinPercent: 21.5, metabolicAge: 23))
    }

    /// Weight-only V11-style record: no impedance, no composition.
    private var m2: OkOkMeasurement {
        OkOkMeasurement(
            id: id2, date: d2,
            reading: OkOkReading(variant: .v11, companyID: 0x11CA, weightKg: 75, impedanceOhm: nil, isFinal: true),
            composition: nil)
    }

    private var m3: OkOkMeasurement {
        OkOkMeasurement(
            id: id3, date: d3,
            reading: OkOkReading(variant: .v20, companyID: 0x20CA, weightKg: 68.25, impedanceOhm: 512.5, isFinal: true),
            composition: nil)
    }

    // Hand-written legacy wire format. Key order deliberately shuffled (the
    // legacy encoder did not sort keys); m2 omits the optional keys entirely.
    private let m1ObjectJSON = """
        {"variant":"OKOK C0","weightKg":70.5,"companyID":19136,"id":"00000000-0000-4000-8000-000000000001","date":"2023-11-14T22:13:20Z","impedanceOhm":450,"composition":{"metabolicAge":23,"bodyFatPercent":17.5,"waterPercent":56.5,"musclePercent":44.5,"visceralFat":6.5,"lbmKg":57.5,"boneKg":2.5,"bmrKcal":1696,"proteinPercent":21.5}}
        """
    private let m2ObjectJSON = """
        {"id":"00000000-0000-4000-8000-000000000002","date":"2023-11-14T23:13:20Z","variant":"OKOK V11","companyID":4554,"weightKg":75}
        """
    private var legacyFixtureJSON: String { "[\(m1ObjectJSON),\(m2ObjectJSON)]" }
    private var legacyFixtureData: Data { Data(legacyFixtureJSON.utf8) }

    // MARK: - Setup

    private var tempDir: URL!
    private var fileURL: URL!

    override func setUpWithError() throws {
        tempDir = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("OkOkStoreTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        fileURL = tempDir.appendingPathComponent("measurements.json")
    }

    override func tearDownWithError() throws {
        if let tempDir { try? FileManager.default.removeItem(at: tempDir) }
        tempDir = nil
        fileURL = nil
    }

    private func makeStore(
        writeTemporary: ((Data, URL) throws -> Void)? = nil
    ) -> MeasurementHistoryStore {
        MeasurementHistoryStore(fileURL: fileURL, writeTemporary: writeTemporary)
    }

    private func writeFile(_ data: Data) throws {
        try data.write(to: fileURL)
    }

    private func fileBytes() throws -> Data {
        try Data(contentsOf: fileURL)
    }

    /// Writer that fails the primary temp write (backup/quarantine
    /// publications bypass the writer closure and still succeed).
    private func failingTempWriter() -> (Data, URL) throws -> Void {
        { _, url in
            if url.path.contains(".tmp-") {
                throw NSError(domain: "TestWriter", code: 42, userInfo: nil)
            }
        }
    }

    // MARK: - 1. Legacy loads; load has no side effects

    func testLegacyBareArrayLoads() throws {
        try writeFile(legacyFixtureData)
        let store = makeStore()

        let result = try store.load()

        XCTAssertEqual(result, .legacy([m1, m2]))
        XCTAssertEqual(result.measurements.map(\.id), [id1, id2])
        XCTAssertTrue(store.isWritable)
        // load() alone must never rewrite/migrate the file.
        XCTAssertEqual(try fileBytes(), legacyFixtureData)
    }

    // MARK: - 2/3. Migration preserves every value and every UUID

    func testLegacyMigrationPreservesAllValues() throws {
        try writeFile(legacyFixtureData)
        let store = makeStore()
        _ = try store.load()

        let outcome = try store.migrateIfNeeded()

        XCTAssertEqual(outcome, .migrated(recordCount: 2))
        // Fresh instance: no in-memory tautology.
        XCTAssertEqual(try makeStore().load(), .current([m1, m2]))
        // On disk it is now the versioned envelope.
        let raw = try JSONSerialization.jsonObject(with: fileBytes())
        let object = try XCTUnwrap(raw as? [String: Any])
        XCTAssertEqual(object["schemaVersion"] as? Int, MeasurementHistoryEnvelope.currentSchemaVersion)
        XCTAssertEqual((object["measurements"] as? [Any])?.count, 2)
        // The one-time legacy backup is the byte-exact original file, and the
        // rolling backup holds it too (refreshed from the legacy primary).
        XCTAssertEqual(try Data(contentsOf: store.legacyBackupURL), legacyFixtureData)
        XCTAssertEqual(try Data(contentsOf: store.backupURL), legacyFixtureData)
        // Idempotent: a second migration changes nothing on disk.
        let migratedBytes = try fileBytes()
        XCTAssertEqual(try store.migrateIfNeeded(), .alreadyCurrent(recordCount: 2))
        XCTAssertEqual(try fileBytes(), migratedBytes)
        XCTAssertEqual(try Data(contentsOf: store.legacyBackupURL), legacyFixtureData)
    }

    func testLegacyMigrationPreservesUUIDs() throws {
        try writeFile(legacyFixtureData)
        let store = makeStore()

        _ = try store.migrateIfNeeded()
        let loaded = try makeStore().load().measurements

        XCTAssertEqual(loaded.map(\.id), [id1, id2])
        XCTAssertEqual(Set(loaded.map(\.id)).count, 2)
    }

    // MARK: - 4/11. Current versioned format round-trips; write reopens

    func testCurrentVersionedFormatRoundTrips() throws {
        let store = makeStore()
        XCTAssertEqual(try store.load(), .notFound)
        XCTAssertTrue(store.isWritable)

        try store.save([m1, m2, m3])

        XCTAssertEqual(try makeStore().load(), .current([m1, m2, m3]))
        let raw = try JSONSerialization.jsonObject(with: fileBytes())
        let object = try XCTUnwrap(raw as? [String: Any])
        XCTAssertEqual(object["schemaVersion"] as? Int, MeasurementHistoryEnvelope.currentSchemaVersion)
        XCTAssertEqual((object["measurements"] as? [Any])?.count, 3)

        // Empty versioned history is distinct from missing and from corrupt.
        try store.save([])
        XCTAssertEqual(try makeStore().load(), .current([]))
    }

    func testSuccessfulWriteCanBeReopenedAndDecoded() throws {
        let store = makeStore()
        try store.save([m1, m2])
        let bytes = try fileBytes()
        XCTAssertFalse(bytes.isEmpty)

        // Independent decode (not through the store's classification path).
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let envelope = try decoder.decode(MeasurementHistoryEnvelope.self, from: bytes)
        XCTAssertEqual(envelope.schemaVersion, MeasurementHistoryEnvelope.currentSchemaVersion)
        XCTAssertEqual(envelope.measurements, [m1, m2])
        XCTAssertEqual(try makeStore().load(), .current([m1, m2]))
    }

    // MARK: - 5. Missing optional fields in legacy records

    func testLegacyMissingOptionalFieldsRemainCompatible() throws {
        // (a) No impedanceOhm/composition keys at all -> nil/nil (also in main fixture).
        // (b) Empty composition object -> non-nil composition, all fields nil.
        // (c) Partial composition -> present field decoded, rest nil.
        // (d) Explicit nulls -> nil/nil.
        let emptyComposition = OkOkMeasurement(
            id: id1, date: d1,
            reading: OkOkReading(variant: .c0, companyID: 0x4AC0, weightKg: 70.5, impedanceOhm: 450, isFinal: true),
            composition: OkOkComposition())
        let partialComposition = OkOkMeasurement(
            id: id1, date: d1,
            reading: OkOkReading(variant: .c0, companyID: 0x4AC0, weightKg: 70.5, impedanceOhm: 450, isFinal: true),
            composition: OkOkComposition(bodyFatPercent: 17.5))
        let base = "\"id\":\"00000000-0000-4000-8000-000000000001\",\"date\":\"2023-11-14T22:13:20Z\",\"variant\":\"OKOK C0\",\"companyID\":19136,\"weightKg\":70.5"
        let fixtures: [(String, OkOkMeasurement)] = [
            ("[{\(base),\"impedanceOhm\":450,\"composition\":{}}]", emptyComposition),
            ("[{\(base),\"impedanceOhm\":450,\"composition\":{\"bodyFatPercent\":17.5}}]", partialComposition),
            ("[{\"id\":\"00000000-0000-4000-8000-000000000002\",\"date\":\"2023-11-14T23:13:20Z\",\"variant\":\"OKOK V11\",\"companyID\":4554,\"weightKg\":75,\"impedanceOhm\":null,\"composition\":null}]", m2),
        ]
        for (json, expected) in fixtures {
            try writeFile(Data(json.utf8))
            let store = makeStore()
            XCTAssertEqual(try store.load(), .legacy([expected]), json)
            _ = try store.migrateIfNeeded()
            XCTAssertEqual(try makeStore().load(), .current([expected]), json)
        }
    }

    // MARK: - 6. Malformed JSON never becomes an empty writable history

    func testMalformedJSONDoesNotBecomeEmptyWritableHistory() throws {
        let fixtures = [
            Data("not json at all".utf8),
            Data("{}".utf8),
            Data("[] trailing".utf8),
            // Valid shape but a required key (weightKg) is missing.
            Data("[{\"id\":\"00000000-0000-4000-8000-000000000001\",\"date\":\"2023-11-14T22:13:20Z\",\"variant\":\"OKOK C0\",\"companyID\":19136}]".utf8),
            Data(), // zero-byte file is corruption, not empty history
        ]
        for fixture in fixtures {
            try writeFile(fixture)
            let store = makeStore()

            do {
                _ = try store.load()
                XCTFail("malformed fixture must throw: \(String(decoding: fixture, as: UTF8.self))")
            } catch let error as MeasurementHistoryStoreError {
                guard case .corrupted = error else { return XCTFail("expected .corrupted, got \(error)") }
            } catch {
                XCTFail("unexpected error type: \(error)")
            }
            XCTAssertFalse(store.isWritable)
            // Even a direct save (no prior load state relied upon) is refused.
            XCTAssertThrowsError(try store.save([m1]))
            XCTAssertEqual(try fileBytes(), fixture, "original bytes must be preserved")
        }
    }

    func testSaveRefusesCorruptPrimaryWithoutPriorLoad() throws {
        try writeFile(Data("garbage".utf8))
        let store = makeStore()

        XCTAssertThrowsError(try store.save([m1])) { error in
            guard let storeError = error as? MeasurementHistoryStoreError, case .corrupted = storeError else {
                return XCTFail("expected .corrupted, got \(error)")
            }
        }
        XCTAssertEqual(try fileBytes(), Data("garbage".utf8))
    }

    // MARK: - 7. Truncated JSON preserves the original

    func testTruncatedJSONPreservesOriginalBytes() throws {
        let valid = legacyFixtureData
        let truncations = [Data(valid.prefix(valid.count / 2)), Data(valid.dropLast())]
        for truncated in truncations {
            try writeFile(truncated)
            let store = makeStore()

            XCTAssertThrowsError(try store.load()) { error in
                guard let storeError = error as? MeasurementHistoryStoreError, case .corrupted = storeError else {
                    return XCTFail("expected .corrupted, got \(error)")
                }
            }
            XCTAssertFalse(store.isWritable)
            XCTAssertThrowsError(try store.save([m1]))
            XCTAssertEqual(try fileBytes(), truncated)
        }
    }

    // MARK: - 8. Unsupported future schema cannot be overwritten

    func testUnsupportedFutureSchemaVersionCannotBeOverwritten() throws {
        for version in [999, 2, 0] {
            let json = "{\"schemaVersion\":\(version),\"measurements\":[\(m1ObjectJSON)],\"futureField\":true}"
            try writeFile(Data(json.utf8))
            let store = makeStore()

            do {
                _ = try store.load()
                XCTFail("version \(version) must throw")
            } catch let error as MeasurementHistoryStoreError {
                XCTAssertEqual(error, .unsupportedVersion(found: version, supported: 1))
            } catch {
                XCTFail("unexpected error type: \(error)")
            }
            XCTAssertFalse(store.isWritable)
            XCTAssertThrowsError(try store.save([m1])) { error in
                XCTAssertEqual(error as? MeasurementHistoryStoreError,
                               .unsupportedVersion(found: version, supported: 1))
            }
            XCTAssertEqual(try fileBytes(), Data(json.utf8))
        }
    }

    // MARK: - 9. Failed migration preserves original + recovery backup

    func testFailedMigrationPreservesOriginalAndLegacyBackup() throws {
        try writeFile(legacyFixtureData)
        let store = makeStore(writeTemporary: failingTempWriter())
        XCTAssertEqual(try store.load(), .legacy([m1, m2]))

        XCTAssertThrowsError(try store.migrateIfNeeded()) { error in
            XCTAssertEqual(error as? MeasurementHistoryStoreError,
                           .ioFailed(stage: .writeTemporary, domain: "TestWriter", code: 42))
        }
        XCTAssertEqual(try fileBytes(), legacyFixtureData)
        XCTAssertEqual(try Data(contentsOf: store.legacyBackupURL), legacyFixtureData)

        // Recovery: with a working writer a fresh store migrates successfully.
        let recovered = makeStore()
        XCTAssertEqual(try recovered.migrateIfNeeded(), .migrated(recordCount: 2))
        XCTAssertEqual(try makeStore().load(), .current([m1, m2]))
    }

    func testFailedLegacyBackupAbortsMigrationBeforeTouchingPrimary() throws {
        try writeFile(legacyFixtureData)
        let store = makeStore()
        // Backup path pre-seeded as a directory: publishing must fail.
        try FileManager.default.createDirectory(at: store.legacyBackupURL, withIntermediateDirectories: true)

        XCTAssertThrowsError(try store.migrateIfNeeded()) { error in
            guard let storeError = error as? MeasurementHistoryStoreError,
                  case .ioFailed(let stage, _, _) = storeError, stage == .backupPrimary
            else { return XCTFail("expected ioFailed(.backupPrimary), got \(error)") }
        }
        XCTAssertEqual(try fileBytes(), legacyFixtureData)
    }

    // MARK: - 10. Failed save preserves the previous valid file

    func testFailedSavePreservesPreviousValidFile() throws {
        let store = makeStore()
        try store.save([m1])
        let validBytes = try fileBytes()

        // (a) Writer throws.
        let failingStore = makeStore(writeTemporary: { _, _ in
            throw NSError(domain: "TestWriter", code: 42, userInfo: nil)
        })
        XCTAssertThrowsError(try failingStore.save([m1, m2])) { error in
            XCTAssertEqual(error as? MeasurementHistoryStoreError,
                           .ioFailed(stage: .writeTemporary, domain: "TestWriter", code: 42))
        }
        XCTAssertEqual(try fileBytes(), validBytes)
        XCTAssertEqual(try makeStore().load(), .current([m1]))

        // (b) Writer writes garbage to the temp: verification must reject it.
        let garbageStore = makeStore(writeTemporary: { _, url in
            try Data("not the envelope".utf8).write(to: url)
        })
        XCTAssertThrowsError(try garbageStore.save([m1, m2])) { error in
            XCTAssertEqual(error as? MeasurementHistoryStoreError,
                           .verificationFailed(stage: .verifyTemporary))
        }
        XCTAssertEqual(try fileBytes(), validBytes)

        // (c) Encode-stage failure (NaN is not JSON-encodable): untouched.
        let nan = OkOkMeasurement(
            id: id3, date: d3,
            reading: OkOkReading(variant: .v20, companyID: 0x20CA, weightKg: .nan, impedanceOhm: nil, isFinal: true),
            composition: nil)
        XCTAssertThrowsError(try store.save([nan])) { error in
            guard let storeError = error as? MeasurementHistoryStoreError,
                  case .ioFailed(let stage, _, _) = storeError, stage == .encode
            else { return XCTFail("expected ioFailed(.encode), got \(error)") }
        }
        XCTAssertEqual(try fileBytes(), validBytes)
        XCTAssertEqual(try makeStore().load(), .current([m1]))
    }

    // MARK: - 12. Multiple consecutive saves preserve the complete history

    func testMultipleConsecutiveSavesPreserveCompleteHistory() throws {
        let store = makeStore()
        var history = try store.load().measurements
        XCTAssertTrue(history.isEmpty)

        history.insert(m1, at: 0)
        try store.save(history)
        history = try makeStore().load().measurements
        XCTAssertEqual(history, [m1])

        history.insert(m2, at: 0)
        try store.save(history)
        history.insert(m3, at: 0)
        try store.save(history)
        XCTAssertEqual(try makeStore().load(), .current([m3, m2, m1]))

        // Back-to-back saves without reloads (the didSet-era pattern).
        try store.save([m1])
        try store.save([m2, m1])
        try store.save([m3, m2, m1])
        let final = try makeStore().load()
        XCTAssertEqual(final, .current([m3, m2, m1]))
        XCTAssertEqual(final.measurements.map(\.id), [id3, id2, id1])
    }

    // MARK: - Fractional-second dates (real Date() values from the app)

    func testFractionalSecondDateSavesAndReloadsStably() throws {
        let fractional = OkOkMeasurement(
            id: id3, date: Date(timeIntervalSince1970: 1_700_086_400.5),
            reading: OkOkReading(variant: .v20, companyID: 0x20CA, weightKg: 68.25, impedanceOhm: 512.5, isFinal: true),
            composition: nil)
        let store = makeStore()

        // Verification must compare round-trip-normalized records, not fail.
        try store.save([fractional])

        let loaded = try makeStore().load()
        XCTAssertEqual(loaded, .current([m3])) // date truncated to whole seconds by .iso8601
        // And a second cycle is stable (idempotent).
        try store.save(loaded.measurements)
        XCTAssertEqual(try makeStore().load(), .current([m3]))
    }

    // MARK: - Backup, restore, quarantine (deliberate recovery paths)

    func testRestoreFromBackupAfterCorruptionQuarantinesOriginal() throws {
        let store = makeStore()
        try store.save([m1])
        try store.save([m1, m2]) // rolling backup now holds [m1]
        let corruptBytes = Data("corrupted_bytes".utf8)
        try writeFile(corruptBytes)

        let corruptStore = makeStore()
        XCTAssertThrowsError(try corruptStore.load())
        guard case .valid(let count, _, let isLegacy) = corruptStore.inspectBackup(),
              count == 1, isLegacy == false
        else { return XCTFail("expected valid backup with 1 record") }

        let restored = try corruptStore.restoreFromBackup()

        XCTAssertEqual(restored, [m1])
        XCTAssertEqual(try makeStore().load(), .current([m1]))
        XCTAssertTrue(corruptStore.isWritable)
        // Corrupt original preserved byte-for-byte as quarantine.
        let quarantineURL = URL(fileURLWithPath: fileURL.path + ".quarantine")
        XCTAssertEqual(try Data(contentsOf: quarantineURL), corruptBytes)
        // A second restore refuses: primary is valid now, backup must not
        // silently overwrite a newer valid file.
        XCTAssertThrowsError(try corruptStore.restoreFromBackup()) { error in
            XCTAssertEqual(error as? MeasurementHistoryStoreError, .refusingRestoreOverValidPrimary)
        }
    }

    func testRestoreRefusesToOverwriteValidPrimary() throws {
        let store = makeStore()
        try store.save([m1])
        try store.save([m1, m2])
        let bytes = try fileBytes()

        XCTAssertThrowsError(try store.restoreFromBackup()) { error in
            XCTAssertEqual(error as? MeasurementHistoryStoreError, .refusingRestoreOverValidPrimary)
        }
        XCTAssertEqual(try fileBytes(), bytes)
    }

    func testDiscardCorruptHistoryQuarantinesAndRemoves() throws {
        try writeFile(Data("garbage".utf8))
        let store = makeStore()
        XCTAssertThrowsError(try store.load())

        try store.quarantineCorruptPrimaryAndRemove()

        XCTAssertEqual(try store.load(), .notFound)
        XCTAssertTrue(store.isWritable)
        let quarantineURL = URL(fileURLWithPath: fileURL.path + ".quarantine")
        XCTAssertEqual(try Data(contentsOf: quarantineURL), Data("garbage".utf8))

        // History is writable again from scratch.
        try store.save([m1])
        XCTAssertEqual(try makeStore().load(), .current([m1]))

        // Discard refuses over a valid primary.
        XCTAssertThrowsError(try store.quarantineCorruptPrimaryAndRemove()) { error in
            XCTAssertEqual(error as? MeasurementHistoryStoreError, .refusingDiscardOfValidPrimary)
        }
    }

    func testRestoreWithMissingBackupThrows() throws {
        try writeFile(Data("garbage".utf8))
        let store = makeStore()
        XCTAssertThrowsError(try store.load())

        XCTAssertThrowsError(try store.restoreFromBackup()) { error in
            XCTAssertEqual(error as? MeasurementHistoryStoreError, .backupMissing)
        }
        XCTAssertEqual(try fileBytes(), Data("garbage".utf8))
    }

    // MARK: - Repeated application initialization (fresh store per launch)

    /// Mirrors `AppModel.init`: a fresh store loads, and migrates only
    /// when the loaded result is legacy.
    private func simulateAppLaunch() throws -> [OkOkMeasurement] {
        let store = makeStore()
        let result = try store.load()
        if case .legacy = result {
            _ = try store.migrateIfNeeded()
        }
        return result.measurements
    }

    func testRepeatedInitializationFromLegacyDoesNotDuplicateOrDiscard() throws {
        try writeFile(legacyFixtureData)
        var bytesAfterFirstLaunch: Data?

        for launch in 1...3 {
            XCTAssertEqual(try simulateAppLaunch(), [m1, m2], "launch \(launch)")
            XCTAssertEqual(try makeStore().load(), .current([m1, m2]), "launch \(launch)")
            let records = try makeStore().load().measurements
            XCTAssertEqual(records.count, 2, "launch \(launch) must not duplicate")
            XCTAssertEqual(Set(records.map(\.id)), [id1, id2])
            if launch == 1 {
                bytesAfterFirstLaunch = try fileBytes()
            } else {
                XCTAssertEqual(try fileBytes(), bytesAfterFirstLaunch, "launch \(launch) must not rewrite")
            }
        }
        // The one-time legacy backup survived every launch untouched.
        XCTAssertEqual(try Data(contentsOf: makeStore().legacyBackupURL), legacyFixtureData)
    }

    func testRepeatedInitializationFromCurrentDoesNotDuplicateOrDiscard() throws {
        try makeStore().save([m1, m2, m3])
        let bytes = try fileBytes()

        for launch in 1...3 {
            let store = makeStore()
            XCTAssertEqual(try store.load(), .current([m1, m2, m3]), "launch \(launch)")
            XCTAssertEqual(try store.migrateIfNeeded(), .alreadyCurrent(recordCount: 3), "launch \(launch)")
            XCTAssertEqual(try simulateAppLaunch(), [m1, m2, m3], "launch \(launch)")
            XCTAssertEqual(try fileBytes(), bytes, "launch \(launch) must not rewrite")
        }
    }

    func testRepeatedInitializationOverCorruptFileNeverEmptiesOrOverwrites() throws {
        let corrupt = Data("corrupted_bytes".utf8)
        try writeFile(corrupt)

        for launch in 1...3 {
            let store = makeStore()
            XCTAssertThrowsError(try store.load(), "launch \(launch)") { error in
                guard let storeError = error as? MeasurementHistoryStoreError, case .corrupted = storeError else {
                    return XCTFail("launch \(launch): expected .corrupted, got \(error)")
                }
            }
            XCTAssertFalse(store.isWritable, "launch \(launch)")
            XCTAssertThrowsError(try store.migrateIfNeeded(), "launch \(launch)")
            XCTAssertThrowsError(try store.save([m1]), "launch \(launch)")
            XCTAssertEqual(try fileBytes(), corrupt, "launch \(launch) must preserve the original bytes")
        }
    }

    func testRepeatedInitializationOverUnsupportedVersionLeavesFileUntouched() throws {
        let json = "{\"schemaVersion\":999,\"measurements\":[\(m1ObjectJSON)]}"
        try writeFile(Data(json.utf8))

        for launch in 1...3 {
            let store = makeStore()
            XCTAssertThrowsError(try store.load(), "launch \(launch)") { error in
                XCTAssertEqual(error as? MeasurementHistoryStoreError,
                               .unsupportedVersion(found: 999, supported: 1), "launch \(launch)")
            }
            XCTAssertThrowsError(try store.save([m1]), "launch \(launch)")
            XCTAssertEqual(try fileBytes(), Data(json.utf8), "launch \(launch)")
        }
    }

    func testRepeatedInitializationDistinguishesAbsentAndLegacyEmptyHistories() throws {
        // Absent file: writable empty history, and launches create nothing.
        for launch in 1...2 {
            XCTAssertEqual(try simulateAppLaunch(), [], "launch \(launch)")
            XCTAssertEqual(try makeStore().load(), .notFound, "launch \(launch)")
            XCTAssertFalse(FileManager.default.fileExists(atPath: fileURL.path), "launch \(launch)")
        }

        // Legacy empty array is a real (empty) history: it migrates to the
        // versioned envelope and then stays byte-stable.
        try writeFile(Data("[]".utf8))
        XCTAssertEqual(try makeStore().load(), .legacy([]))
        XCTAssertEqual(try simulateAppLaunch(), [])
        XCTAssertEqual(try makeStore().load(), .current([]))
        let bytes = try fileBytes()
        XCTAssertEqual(try simulateAppLaunch(), [])
        XCTAssertEqual(try fileBytes(), bytes)
    }

    // MARK: - Backup fallback & concurrent writers (one store instance)

    func testRestoreFallsBackToValidLegacyBackupWhenRollingBackupCorrupt() throws {
        try writeFile(legacyFixtureData)
        let store = makeStore()
        _ = try store.migrateIfNeeded() // legacy + rolling backups hold the legacy bytes
        // Damage both the rolling backup and the primary; the one-time
        // legacy backup remains valid and must not be masked by the
        // corrupt rolling backup.
        try Data("rolling garbage".utf8).write(to: store.backupURL)
        try writeFile(Data("primary garbage".utf8))

        let corruptStore = makeStore()
        XCTAssertThrowsError(try corruptStore.load())
        guard case .valid(let count, _, let isLegacy) = corruptStore.inspectBackup(),
              count == 2, isLegacy
        else { return XCTFail("expected valid legacy backup fallback, got \(corruptStore.inspectBackup())") }

        let restored = try corruptStore.restoreFromBackup()

        XCTAssertEqual(restored, [m1, m2])
        XCTAssertEqual(try makeStore().load(), .current([m1, m2]))
        let quarantineURL = URL(fileURLWithPath: fileURL.path + ".quarantine")
        XCTAssertEqual(try Data(contentsOf: quarantineURL), Data("primary garbage".utf8))
    }

    func testConcurrentSavesOnOneStoreDoNotCorruptHistory() throws {
        nonisolated(unsafe) let store = makeStore()
        try store.save([m1])
        let candidates = (0..<20).map { index in
            OkOkMeasurement(
                id: UUID(), date: d1,
                reading: OkOkReading(variant: .c0, companyID: 0x4AC0, weightKg: 70 + Float(index), impedanceOhm: 450, isFinal: true),
                composition: nil)
        }
        let collector = ErrorCollector()

        DispatchQueue.concurrentPerform(iterations: candidates.count) { index in
            do {
                try store.save([candidates[index]])
            } catch {
                collector.add(error)
            }
        }

        XCTAssertTrue(collector.errors.isEmpty, "concurrent saves failed: \(collector.errors)")
        let final = try makeStore().load()
        guard case .current(let records) = final, records.count == 1,
              let only = records.first, candidates.contains(only)
        else { return XCTFail("final history must be exactly one submitted history, got \(final)") }
        XCTAssertTrue(store.isWritable)
    }

    // MARK: - Diagnostics hygiene & temp sweep

    func testDiagnosticsContainNoMeasurementValues() throws {
        try writeFile(legacyFixtureData)
        let text = makeStore().diagnostics().text

        XCTAssertTrue(text.contains("legacy"))
        XCTAssertTrue(text.contains("2 record"))
        for forbidden in ["70.5", "17.5", "00000000-0000-4000-8000", "2023"] {
            XCTAssertFalse(text.contains(forbidden), "diagnostics leaked \(forbidden)")
        }
    }

    func testStaleTemporarySweepRemovesOnlyStoreTemporaries() throws {
        let store = makeStore()
        try store.save([m1])
        let staleURL = tempDir.appendingPathComponent("measurements.json.tmp-stale")
        let keepURL = tempDir.appendingPathComponent("keepme.txt")
        try Data("stale".utf8).write(to: staleURL)
        try Data("keep".utf8).write(to: keepURL)

        try store.save([m1, m2])

        XCTAssertFalse(FileManager.default.fileExists(atPath: staleURL.path))
        XCTAssertEqual(try Data(contentsOf: keepURL), Data("keep".utf8))
        XCTAssertEqual(try makeStore().load(), .current([m1, m2]))
    }
}

/// Thread-safe error sink for the concurrent-save test.
private final class ErrorCollector: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [Error] = []

    var errors: [Error] {
        lock.lock()
        defer { lock.unlock() }
        return storage
    }

    func add(_ error: Error) {
        lock.lock()
        defer { lock.unlock() }
        storage.append(error)
    }
}
