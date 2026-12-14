import Foundation
import XCTest
@testable import OkOkCore

/// Apple Health mapping: measurement → HealthKit sample specs.
///
/// Pure-mapping tests only (no HealthKit framework on Linux):
/// metric selection, unit conversion (percent points → fraction),
/// per-metric plausibility gates, stable sync identifiers, and the
/// export-ledger duplicate filter. The exactly-once wiring
/// (export only from the finalizer's `.finalized` result) lives in
/// the app target and is exercised by cross-compilation + device
/// testing, not here.
final class AppleHealthMappingTests: XCTestCase {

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

    private let measurementID = UUID(uuidString: "3F2A1B0C-9D8E-4F5A-9B8C-7D6E5F4A3B2C")!

    private func measurement(
        weightKg: Float = 70.5,
        composition: OkOkComposition? = nil,
        date: Date? = nil
    ) -> OkOkMeasurement {
        let reading = OkOkReading(
            variant: .c0, companyID: 0x4AC0, weightKg: weightKg,
            impedanceOhm: 450, isFinal: true, sourceUnit: .kg)
        return OkOkMeasurement(
            id: measurementID, date: date ?? fixedDate,
            reading: reading, composition: composition)
    }

    private func composition(
        bodyFatPercent: Float? = 21.5,
        lbmKg: Float? = 55.3,
        boneKg: Float? = 2.7
    ) -> OkOkComposition {
        OkOkComposition(bodyFatPercent: bodyFatPercent, lbmKg: lbmKg, boneKg: boneKg)
    }

    // MARK: - Metric selection & units

    func testWeightOnlyMeasurementMapsToSingleBodyMassSpec() {
        let specs = AppleHealthMapping.specs(for: measurement())
        XCTAssertEqual(specs.count, 1)
        let spec = specs[0]
        XCTAssertEqual(spec.metric, .bodyMass)
        XCTAssertEqual(spec.value, 70.5, accuracy: 1e-9)
        XCTAssertEqual(spec.unit, .kilogram)
        XCTAssertEqual(spec.measurementID, measurementID)
    }

    func testCompositionMapsBodyFatAndLeanBodyMassButNeverBoneMass() {
        let specs = AppleHealthMapping.specs(for: measurement(composition: composition()))
        XCTAssertEqual(specs.map(\.metric), [.bodyMass, .bodyFatPercentage, .leanBodyMass])

        let fat = specs[1]
        XCTAssertEqual(fat.unit, .percentFraction)
        // Percent points → fraction for HKUnit.percent() (0.0...1.0).
        XCTAssertEqual(fat.value, 0.215, accuracy: 1e-9)

        let lean = specs[2]
        XCTAssertEqual(lean.unit, .kilogram)
        XCTAssertEqual(lean.value, 55.3, accuracy: 1e-6)

        // Bone mass (2.7 kg in the fixture) has no HealthKit type:
        // it must never appear as a spec, under any metric.
        XCTAssertFalse(specs.contains { abs($0.value - 2.7) < 1e-9 })
    }

    func testSpecDateIsMeasurementCaptureDateNotNow() {
        let past = fixedDate.addingTimeInterval(-86_400)
        let specs = AppleHealthMapping.specs(for: measurement(composition: composition(), date: past))
        XCTAssertFalse(specs.isEmpty)
        for spec in specs {
            XCTAssertEqual(spec.date, past)
        }
    }

    func testNilCompositionFieldsAreSkippedIndividually() {
        let bothNil = AppleHealthMapping.specs(for: measurement(
            composition: composition(bodyFatPercent: nil, lbmKg: nil)))
        XCTAssertEqual(bothNil.map(\.metric), [.bodyMass])

        let fatOnly = AppleHealthMapping.specs(for: measurement(
            composition: composition(lbmKg: nil)))
        XCTAssertEqual(fatOnly.map(\.metric), [.bodyMass, .bodyFatPercentage])

        let leanOnly = AppleHealthMapping.specs(for: measurement(
            composition: composition(bodyFatPercent: nil)))
        XCTAssertEqual(leanOnly.map(\.metric), [.bodyMass, .leanBodyMass])
    }

    // MARK: - Plausibility gates

    func testImplausibleBodyFatPercentIsDroppedNotFabricated() throws {
        for invalid in [Float(0), Float(-3), Float(100.1), Float.nan, Float.infinity] {
            let specs = AppleHealthMapping.specs(for: measurement(
                composition: composition(bodyFatPercent: invalid)))
            XCTAssertFalse(specs.contains { $0.metric == .bodyFatPercentage },
                           "bodyFatPercent \(invalid) must not map")
        }
        // Boundary: exactly 100 percent points is a fraction of 1.0.
        let boundary = AppleHealthMapping.specs(for: measurement(
            composition: composition(bodyFatPercent: 100)))
        let boundaryFat = try XCTUnwrap(boundary.first { $0.metric == .bodyFatPercentage })
        XCTAssertEqual(boundaryFat.value, 1.0, accuracy: 1e-12)
    }

    func testInconsistentLeanBodyMassIsDropped() {
        // Lean mass heavier than total mass is inconsistent data.
        let tooHeavy = AppleHealthMapping.specs(for: measurement(
            composition: composition(lbmKg: 71.0))) // weight is 70.5
        XCTAssertFalse(tooHeavy.contains { $0.metric == .leanBodyMass })

        for invalid in [Float(0), Float(-1), Float.nan, Float.infinity] {
            let specs = AppleHealthMapping.specs(for: measurement(
                composition: composition(lbmKg: invalid)))
            XCTAssertFalse(specs.contains { $0.metric == .leanBodyMass },
                           "lbmKg \(invalid) must not map")
        }
    }

    func testOutOfRangeWeightProducesNoSpecs() {
        // Same 5...400 kg window as the finalizer's save gate.
        for invalid in [Float(4.9), Float(400.1), Float.nan, Float.infinity, Float(0), Float(-70)] {
            let specs = AppleHealthMapping.specs(for: measurement(
                weightKg: invalid, composition: composition()))
            XCTAssertTrue(specs.isEmpty, "weightKg \(invalid) must not map any spec")
        }
    }

    // MARK: - Sync metadata

    func testSyncMetadataIsStablePerMeasurementAndMetric() {
        let specs = AppleHealthMapping.specs(for: measurement(composition: composition()))
        for spec in specs {
            XCTAssertEqual(spec.externalUUID, measurementID.uuidString)
            XCTAssertEqual(spec.syncVersion, AppleHealthMapping.syncVersion)
            XCTAssertEqual(
                spec.syncIdentifier,
                "\(measurementID.uuidString.lowercased())|\(spec.metric.rawValue)")
        }
        // Distinct metrics never share a sync identifier.
        XCTAssertEqual(Set(specs.map(\.syncIdentifier)).count, specs.count)
        // Re-mapping the same measurement is byte-stable (retry-safe).
        XCTAssertEqual(AppleHealthMapping.specs(for: measurement(composition: composition())), specs)
    }

    // MARK: - Export ledger (duplicate protection)

    func testLedgerFiltersExportedSpecsAndRetryIsIdempotent() {
        let specs = AppleHealthMapping.specs(for: measurement(composition: composition()))
        var ledger = AppleHealthExportLedger()
        XCTAssertEqual(ledger.pendingSpecs(from: specs), specs)

        // Simulate a batch where only bodyMass persisted, then a retry.
        ledger.markExported(specs[0])
        XCTAssertEqual(ledger.pendingSpecs(from: specs), Array(specs.dropFirst()))
        XCTAssertTrue(ledger.contains(specs[0]))

        // Marking again changes nothing (idempotent).
        let keysBefore = ledger.persistedKeys
        ledger.markExported(specs[0])
        XCTAssertEqual(ledger.persistedKeys, keysBefore)

        ledger.markExported(specs)
        XCTAssertTrue(ledger.pendingSpecs(from: specs).isEmpty)
        XCTAssertEqual(ledger.persistedKeys.count, 3)
    }

    func testLedgerPersistsAndRestoresKeys() {
        let specs = AppleHealthMapping.specs(for: measurement(composition: composition()))
        var ledger = AppleHealthExportLedger()
        ledger.markExported(Array(specs.prefix(2)))

        let restored = AppleHealthExportLedger(exportedKeys: ledger.persistedKeys)
        XCTAssertEqual(restored, ledger)
        // A different measurement is unaffected by this one's keys.
        let other = OkOkMeasurement(
            id: UUID(), date: fixedDate,
            reading: OkOkReading(variant: .c0, companyID: 0x4AC0, weightKg: 80,
                                 impedanceOhm: nil, isFinal: true),
            composition: nil)
        XCTAssertEqual(restored.pendingSpecs(for: other).count, 1)
    }

    func testLedgerRemoveAllClearsOnlyThatMeasurement() {
        let specs = AppleHealthMapping.specs(for: measurement(composition: composition()))
        var ledger = AppleHealthExportLedger()
        ledger.markExported(specs)
        let otherID = UUID()
        let other = OkOkMeasurement(
            id: otherID, date: fixedDate,
            reading: OkOkReading(variant: .c0, companyID: 0x4AC0, weightKg: 80,
                                 impedanceOhm: nil, isFinal: true),
            composition: nil)
        ledger.markExported(AppleHealthMapping.specs(for: other))

        XCTAssertTrue(ledger.contains(measurementID: measurementID))
        ledger.removeAll(measurementID: measurementID)
        XCTAssertFalse(ledger.contains(measurementID: measurementID))
        XCTAssertTrue(ledger.pendingSpecs(for: measurement(composition: composition())).count == 3)
        // The other measurement's export record survives untouched.
        XCTAssertTrue(ledger.contains(measurementID: otherID))
        XCTAssertEqual(ledger.persistedKeys.count, 1)

        // Removing again (retry after a partial failure) is a no-op.
        ledger.removeAll(measurementID: measurementID)
        XCTAssertEqual(ledger.persistedKeys.count, 1)
    }

    func testLedgerPendingForMeasurementSkipsFullyExportedMeasurement() {
        // The repeated-final-frame scenario at the mapping layer:
        // finalizing once exports every spec; any later export
        // attempt for the same measurement UUID enqueues nothing.
        let m = measurement(composition: composition())
        var ledger = AppleHealthExportLedger()
        let first = ledger.pendingSpecs(for: m)
        XCTAssertEqual(first.count, 3)
        ledger.markExported(first)
        XCTAssertTrue(ledger.pendingSpecs(for: m).isEmpty)
    }
}
