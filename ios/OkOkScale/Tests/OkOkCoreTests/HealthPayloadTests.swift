import Foundation
import XCTest
@testable import OkOkCore

/// M10.7 Slice E: payload construction, presence matrix, decimal
/// guards, legacy shapes, and server-mirror canonical fingerprint
/// comparison against the committed GV-1…GV-6 fixtures (synthetic
/// values only; server fixture spellings from Recuerdos
/// `helpers_test.go` / `fingerprint_test.go`).
final class HealthPayloadTests: XCTestCase {

    // MARK: - Fixtures

    private let slot = "3f2a1b0c-9d8e-4f5a-9b8c-7d6e5f4a3b2c"
    private let eventID = UUID(uuidString: "00000000-0000-4000-8000-0000000000A1")!

    private func utcDate(_ second: Int = 0, _ millisecond: Int = 123) -> Date {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        var components = DateComponents()
        components.year = 2026
        components.month = 1
        components.day = 15
        components.hour = 7
        components.minute = 30
        components.second = second
        components.nanosecond = millisecond * 1_000_000
        return calendar.date(from: components)!
    }

    private func snapshot(age: Int = 41, isMale: Bool = false, heightCm: Float = 167,
                          status: ProfileConfigStatus = .userConfigured,
                          unitPref: String? = nil) -> HealthProfileSnapshot {
        HealthProfileSnapshot.capture(
            profile: ScaleProfile(age: age, isMale: isMale, heightCm: heightCm),
            status: status,
            unitPreferencesReported: unitPref
        )
    }

    private func stampedMeasurement(
        variant: OkOkReading.Variant = .c0,
        weightKg: Float = 70.5,
        impedance: Float? = 450,
        composition: OkOkComposition? = OkOkComposition(
            bodyFatPercent: 17.5, waterPercent: 56.5, musclePercent: 44.5,
            visceralFat: 6.5, lbmKg: 57.5, boneKg: 2.5, bmrKcal: 1696,
            proteinPercent: 21.5, metabolicAge: 23),
        sourceUnit: SourceWeightUnit? = .kg,
        snapshot: HealthProfileSnapshot? = nil,
        date: Date? = nil
    ) -> OkOkMeasurement {
        let capture = HealthCaptureMetadata.capture(
            profileSnapshot: snapshot ?? self.snapshot(),
            deviceSlot: slot,
            sourceWeightUnit: sourceUnit,
            from: date ?? utcDate(),
            timeZone: TimeZone(identifier: "Europe/Madrid")!
        )
        return OkOkMeasurement(
            id: eventID,
            date: date ?? utcDate(),
            reading: OkOkReading(variant: variant, companyID: 0x4AC0, weightKg: weightKg,
                                 impedanceOhm: impedance, isFinal: true, sourceUnit: sourceUnit),
            composition: composition,
            capture: capture
        )
    }

    private func value(_ payload: HealthEventPayload, _ kind: String) -> HealthMetricValuePayload {
        payload.values.first { $0.kind == kind }!
    }

    // MARK: - Stamped golden vector (Swift-generated)

    func testStampedGoldenPayloadExact() throws {
        let payload = try HealthPayloadBuilder.build(measurement: stampedMeasurement())

        XCTAssertEqual(payload.contractVersion, "1.0")
        XCTAssertEqual(payload.eventId, eventID.uuidString)
        XCTAssertEqual(payload.measuredInstant, "2026-01-15T07:30:00.123Z")
        XCTAssertEqual(payload.measuredLocal, "2026-01-15T08:30:00.123")
        XCTAssertEqual(payload.measuredTimezone, "Europe/Madrid")
        XCTAssertEqual(payload.measuredOffsetSeconds, 3600)
        XCTAssertEqual(payload.clientCreatedAt, "2026-01-15T07:30:00.123Z")
        XCTAssertEqual(payload.deviceSlot, slot)
        XCTAssertEqual(payload.deviceClassReported, "OKOK C0")
        XCTAssertEqual(payload.extensions?.sourceWeightUnit, "kg")

        let snapshot = payload.profileSnapshot
        XCTAssertEqual(snapshot?.ageYears, 41)
        XCTAssertEqual(snapshot?.sexCategory, "female")
        XCTAssertEqual(snapshot?.sexEncoding, "bool_isMale_v1")
        XCTAssertEqual(snapshot?.heightValue, "167.0")
        XCTAssertEqual(snapshot?.heightUnit, "cm")
        XCTAssertEqual(snapshot?.profileConfigStatus, "user_configured")
        XCTAssertNil(snapshot?.unitPreferencesReported)
        XCTAssertNil(snapshot?.activityLevelReported)
        XCTAssertNil(snapshot?.athleteModeReported)

        // Decimal identity is String(describing: Float) verbatim.
        let expectedValues: [(String, String, String?)] = [
            ("weight", "70.5", "kg"),
            ("impedance", "450.0", "Ohm"),
            ("body_fat_percent", "17.5", "%"),
            ("water_percent", "56.5", "%"),
            ("muscle_percent", "44.5", "%"),
            ("protein_percent", "21.5", "%"),
            ("bone_mass", "2.5", "kg"),
            ("lean_body_mass", "57.5", "kg"),
            ("basal_metabolic_rate", "1696.0", "kcal"),
            ("visceral_fat_index", "6.5", nil),
            ("metabolic_age", "23", nil),
        ]
        XCTAssertEqual(payload.values.map(\.kind), expectedValues.map(\.0))
        for (kind, text, unit) in expectedValues {
            let entry = value(payload, kind)
            XCTAssertEqual(entry.value, text, kind)
            XCTAssertEqual(entry.unit, unit, kind)
            XCTAssertEqual(entry.presenceStatus, "reported", kind)
        }
        for kind in ["weight", "impedance"] {
            let entry = value(payload, kind)
            XCTAssertEqual(entry.calculationLocation, "none", kind)
            XCTAssertEqual(entry.calculatorId, "none", kind)
            XCTAssertEqual(entry.decoderId, "okok_parser_ios", kind)
        }
        for kind in ["body_fat_percent", "water_percent", "muscle_percent", "protein_percent",
                     "bone_mass", "lean_body_mass", "basal_metabolic_rate",
                     "visceral_fat_index", "metabolic_age"] {
            let entry = value(payload, kind)
            XCTAssertEqual(entry.calculationLocation, "native_client", kind)
            XCTAssertEqual(entry.calculatorId, "okok_v2lib_ios_port", kind)
            XCTAssertEqual(entry.decoderId, "okok_parser_ios", kind)
        }

        // Normalized outcomes under the server D1.3 rule
        // (round-half-up Decimal(text) x scale).
        let scales: [String: Int] = [
            "weight": 1000, "impedance": 10, "body_fat_percent": 1000,
            "water_percent": 1000, "muscle_percent": 1000, "protein_percent": 1000,
            "bone_mass": 1000, "lean_body_mass": 1000, "basal_metabolic_rate": 1000,
            "visceral_fat_index": 1000, "metabolic_age": 1,
        ]
        let expectedScaled: [String: Int] = [
            "weight": 70500, "impedance": 4500, "body_fat_percent": 17500,
            "water_percent": 56500, "muscle_percent": 44500, "protein_percent": 21500,
            "bone_mass": 2500, "lean_body_mass": 57500, "basal_metabolic_rate": 1696000,
            "visceral_fat_index": 6500, "metabolic_age": 23,
        ]
        for (kind, scale) in scales {
            XCTAssertEqual(scaled(value(payload, kind).value!, scale), expectedScaled[kind], kind)
        }

        // Deterministic: rebuilding yields identical bytes.
        let again = try HealthPayloadBuilder.build(measurement: stampedMeasurement())
        XCTAssertEqual(try payload.encodedJSON(), try again.encodedJSON())
    }

    func testStampedPayloadJSONShapeAndExplicitNulls() throws {
        let payload = try HealthPayloadBuilder.build(measurement: stampedMeasurement())
        let data = try payload.encodedJSON()
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertEqual(Set(object.keys), [
            "contractVersion", "eventId", "measuredInstant", "measuredLocal",
            "measuredTimezone", "measuredOffsetSeconds", "clientCreatedAt",
            "deviceSlot", "deviceClassReported", "profileSnapshot",
            "values", "extensions",
        ])
        let values = try XCTUnwrap(object["values"] as? [[String: Any]])
        XCTAssertEqual(values.count, 11)
        for entry in values {
            XCTAssertEqual(Set(entry.keys), ["kind", "presenceStatus", "value", "unit",
                                             "calculationLocation", "calculatorId", "decoderId"])
            XCTAssertFalse(entry["value"] is NSNumber, "decimals must be strings, never JSON numbers")
        }
        // Index kinds carry an explicit null unit on the wire.
        let visceral = values.first { $0["kind"] as? String == "visceral_fat_index" }!
        XCTAssertTrue(visceral["unit"] is NSNull)
        // No forbidden identity keys anywhere (server scanRaw list).
        var keys: [String] = []
        collectKeys(object, into: &keys)
        for forbidden in ["mac", "macAddress", "embeddedMac", "companyID", "companyId",
                          "userId", "householdId", "ownerUserId", "credential", "token",
                          "source", "deviceRef", "slotRef", "slotDigest"] {
            XCTAssertFalse(keys.contains(forbidden), "forbidden key leaked: \(forbidden)")
        }
    }

    // MARK: - Presence matrix (stamped)

    func testPresenceMatrixUnsupportedVariant() throws {
        let measurement = stampedMeasurement(variant: .v11, impedance: nil, composition: nil)
        let payload = try HealthPayloadBuilder.build(measurement: measurement)
        XCTAssertEqual(value(payload, "weight").presenceStatus, "reported")
        for kind in ["impedance", "body_fat_percent", "water_percent", "muscle_percent",
                     "protein_percent", "bone_mass", "lean_body_mass",
                     "basal_metabolic_rate", "visceral_fat_index", "metabolic_age"] {
            let entry = value(payload, kind)
            XCTAssertEqual(entry.presenceStatus, "unsupported", kind)
            XCTAssertNil(entry.value, kind)
            XCTAssertNil(entry.unit, kind)
            XCTAssertEqual(entry.calculationLocation, "none", kind)
            XCTAssertEqual(entry.calculatorId, "none", kind)
            XCTAssertEqual(entry.decoderId, "okok_parser_ios", kind)
        }
    }

    func testPresenceMatrixSentinelImpedance() throws {
        let measurement = stampedMeasurement(impedance: 0, composition: nil)
        let payload = try HealthPayloadBuilder.build(measurement: measurement)
        XCTAssertEqual(value(payload, "impedance").presenceStatus, "sentinel_missing")
        XCTAssertNil(value(payload, "impedance").value)
        for kind in ["body_fat_percent", "water_percent", "muscle_percent", "protein_percent",
                     "bone_mass", "lean_body_mass", "basal_metabolic_rate",
                     "visceral_fat_index", "metabolic_age"] {
            XCTAssertEqual(value(payload, kind).presenceStatus, "missing", kind)
            XCTAssertEqual(value(payload, kind).calculationLocation, "none", kind)
            XCTAssertEqual(value(payload, kind).calculatorId, "none", kind)
            XCTAssertEqual(value(payload, kind).decoderId, "okok_parser_ios", kind)
        }
    }

    func testPresenceMatrixAgeAtMostFive() throws {
        let measurement = stampedMeasurement(
            impedance: 450, composition: nil,
            snapshot: snapshot(age: 5, isMale: true, heightCm: 110))
        let payload = try HealthPayloadBuilder.build(measurement: measurement)
        XCTAssertEqual(value(payload, "impedance").presenceStatus, "reported")
        for kind in ["body_fat_percent", "water_percent", "muscle_percent", "protein_percent",
                     "bone_mass", "lean_body_mass", "basal_metabolic_rate",
                     "visceral_fat_index", "metabolic_age"] {
            XCTAssertEqual(value(payload, kind).presenceStatus, "missing", kind)
        }
    }

    func testPresenceMatrixAgeSixToSeventeen() throws {
        // What the lib publishes at age 12: water/protein/visceral are
        // literal 0, metabolic age is filtered out.
        let composition = OkOkComposition(
            bodyFatPercent: 20, waterPercent: 0, musclePercent: 40,
            visceralFat: 0, lbmKg: 40, boneKg: 2, bmrKcal: 1400,
            proteinPercent: 0, metabolicAge: nil)
        let measurement = stampedMeasurement(
            impedance: 500, composition: composition,
            snapshot: snapshot(age: 12, isMale: true, heightCm: 150))
        let payload = try HealthPayloadBuilder.build(measurement: measurement)
        for kind in ["water_percent", "protein_percent", "visceral_fat_index"] {
            let entry = value(payload, kind)
            XCTAssertEqual(entry.presenceStatus, "sentinel_missing", kind)
            XCTAssertNil(entry.value, kind)
            XCTAssertNil(entry.unit, kind)
            XCTAssertEqual(entry.calculationLocation, "none", kind)
        }
        XCTAssertEqual(value(payload, "metabolic_age").presenceStatus, "missing")
        for kind in ["body_fat_percent", "muscle_percent", "bone_mass", "lean_body_mass", "basal_metabolic_rate"] {
            XCTAssertEqual(value(payload, kind).presenceStatus, "reported", kind)
            XCTAssertEqual(value(payload, kind).calculationLocation, "native_client", kind)
        }
    }

    // MARK: - Decimal and stamp guards

    func testBuilderRejectsNegativeNonFiniteExponentAndPercentOverflow() {
        XCTAssertThrowsError(try HealthPayloadBuilder.build(
            measurement: stampedMeasurement(weightKg: -1))) { error in
            XCTAssertEqual(error as? HealthPayloadError, .negativeValue(kind: "weight"))
        }
        XCTAssertThrowsError(try HealthPayloadBuilder.build(
            measurement: stampedMeasurement(weightKg: .nan))) { error in
            XCTAssertEqual(error as? HealthPayloadError, .nonFiniteValue(kind: "weight"))
        }
        let tinyBone = stampedMeasurement(composition: OkOkComposition(
            bodyFatPercent: 17.5, waterPercent: 56.5, musclePercent: 44.5,
            visceralFat: 6.5, lbmKg: 57.5, boneKg: 0.00001, bmrKcal: 1696,
            proteinPercent: 21.5, metabolicAge: 23))
        XCTAssertThrowsError(try HealthPayloadBuilder.build(measurement: tinyBone)) { error in
            XCTAssertEqual(error as? HealthPayloadError, .exponentDecimal(kind: "bone_mass"))
        }
        let fatOverflow = stampedMeasurement(composition: OkOkComposition(
            bodyFatPercent: 100.1, waterPercent: 56.5, musclePercent: 44.5,
            visceralFat: 6.5, lbmKg: 57.5, boneKg: 2.5, bmrKcal: 1696,
            proteinPercent: 21.5, metabolicAge: 23))
        XCTAssertThrowsError(try HealthPayloadBuilder.build(measurement: fatOverflow)) { error in
            XCTAssertEqual(error as? HealthPayloadError, .percentOutOfRange(kind: "body_fat_percent"))
        }
    }

    func testBuilderRejectsUnknownLegacyStatusAndMissingSnapshot() {
        let unknown = stampedMeasurement(snapshot: snapshot(status: .unknownLegacy))
        XCTAssertThrowsError(try HealthPayloadBuilder.build(measurement: unknown)) { error in
            XCTAssertEqual(error as? HealthPayloadError, .unstampableProfileStatus)
        }
        let noSnapshot = stampedMeasurement(snapshot: nil)
        // stampedMeasurement substitutes a snapshot when nil is passed
        // via its default; build one with a snapshot-less capture directly.
        var bare = noSnapshot
        bare.capture = HealthCaptureMetadata(
            profileSnapshot: nil, deviceSlot: slot, sourceWeightUnit: .kg,
            measuredInstant: "2026-01-15T07:30:00.123Z",
            measuredLocal: "2026-01-15T08:30:00.123",
            measuredTimezone: "Europe/Madrid", measuredOffsetSeconds: 3600)
        XCTAssertThrowsError(try HealthPayloadBuilder.build(measurement: bare)) { error in
            XCTAssertEqual(error as? HealthPayloadError, .missingProfileSnapshot)
        }
    }

    // MARK: - Fail-closed verbatim/incomplete shapes (review M1)

    func testBuilderFailClosedForVerbatimSnapshotFields() {
        XCTAssertThrowsError(try HealthPayloadBuilder.build(
            measurement: stampedMeasurement(snapshot: snapshot(age: -1)))) { error in
            XCTAssertEqual(error as? HealthPayloadError, .invalidAgeYears)
        }
        XCTAssertThrowsError(try HealthPayloadBuilder.build(
            measurement: stampedMeasurement(snapshot: snapshot(heightCm: 0.00001)))) { error in
            XCTAssertEqual(error as? HealthPayloadError, .invalidHeightValue)
        }
        XCTAssertThrowsError(try HealthPayloadBuilder.build(
            measurement: stampedMeasurement(snapshot: snapshot(heightCm: -5)))) { error in
            XCTAssertEqual(error as? HealthPayloadError, .invalidHeightValue)
        }
        let badSex = HealthProfileSnapshot(
            ageYears: 41, sexCategory: "unknown", sexEncoding: "bool_isMale_v1",
            heightValue: "167.0", heightUnit: "cm", profileConfigStatus: .userConfigured)
        XCTAssertThrowsError(try HealthPayloadBuilder.build(
            measurement: stampedMeasurement(snapshot: badSex))) { error in
            XCTAssertEqual(error as? HealthPayloadError, .invalidProfileSnapshot)
        }
    }

    func testBuilderFailClosedForIncompleteStampedShapes() {
        let partial = stampedMeasurement(composition: OkOkComposition(
            waterPercent: 56.5, musclePercent: 44.5, visceralFat: 6.5,
            lbmKg: 57.5, boneKg: 2.5, bmrKcal: 1696, proteinPercent: 21.5, metabolicAge: 23))
        XCTAssertThrowsError(try HealthPayloadBuilder.build(measurement: partial)) { error in
            XCTAssertEqual(error as? HealthPayloadError, .incompleteStampedValue(kind: "body_fat_percent"))
        }
        let noImpedance = stampedMeasurement(impedance: nil, composition: nil)
        XCTAssertThrowsError(try HealthPayloadBuilder.build(measurement: noImpedance)) { error in
            XCTAssertEqual(error as? HealthPayloadError, .incompleteStampedValue(kind: "impedance"))
        }
        let legacyNegativeAge = OkOkMeasurement(
            id: eventID, date: utcDate(0, 0),
            reading: OkOkReading(variant: .c0, companyID: 0x4AC0, weightKg: 70.5, impedanceOhm: 450, isFinal: true),
            composition: OkOkComposition(metabolicAge: -5))
        XCTAssertThrowsError(try HealthPayloadBuilder.build(measurement: legacyNegativeAge)) { error in
            XCTAssertEqual(error as? HealthPayloadError, .negativeValue(kind: "metabolic_age"))
        }
    }

    func testBuilderFailClosedForTimestampFields() {
        func mutated(_ mutate: (inout HealthCaptureMetadata) -> Void) -> OkOkMeasurement {
            var measurement = stampedMeasurement()
            var capture = measurement.capture!
            mutate(&capture)
            measurement.capture = capture
            return measurement
        }
        let cases: [(String, (inout HealthCaptureMetadata) -> Void)] = [
            ("local with Z suffix", { $0.measuredLocal = "2026-01-15T08:30:00.123Z" }),
            ("offset out of range", { $0.measuredOffsetSeconds = 99999 }),
            ("instant month 13", { $0.measuredInstant = "2026-13-15T07:30:00.123Z" }),
            ("abbreviated timezone", { $0.measuredTimezone = "EST" }),
            ("local without millis", { $0.measuredLocal = "2026-01-15 08:30:00" }),
        ]
        for (name, mutate) in cases {
            XCTAssertThrowsError(try HealthPayloadBuilder.build(measurement: mutated(mutate)), name) { error in
                XCTAssertEqual(error as? HealthPayloadError, .invalidTimestampFields, name)
            }
        }
    }

    func testBuilderDecimalFormattingPins() throws {
        // Measured Swift grammar (R-2): integral floats keep ".0".
        XCTAssertEqual(try HealthPayloadBuilder.decimalString(70, kind: "weight"), "70.0")
        XCTAssertEqual(try HealthPayloadBuilder.decimalString(450, kind: "impedance"), "450.0")
        XCTAssertEqual(try HealthPayloadBuilder.decimalString(2.69, kind: "bone_mass"), "2.69")
        XCTAssertEqual(try HealthPayloadBuilder.decimalString(0, kind: "water_percent", isPercent: true), "0.0")
        XCTAssertEqual(try HealthPayloadBuilder.decimalString(-0.0, kind: "water_percent", isPercent: true), "0.0")
    }

    // MARK: - Timestamp passthrough (no on-device DST repair)

    func testBuilderPreservesCapturedDSTGapLocalVerbatim() throws {
        var measurement = stampedMeasurement()
        measurement.capture = HealthCaptureMetadata(
            profileSnapshot: snapshot(),
            deviceSlot: slot,
            sourceWeightUnit: .kg,
            measuredInstant: "2026-03-08T07:30:00.000Z",
            measuredLocal: "2026-03-08T02:30:00.000", // never occurs in NY
            measuredTimezone: "America/New_York",
            measuredOffsetSeconds: -18000)
        let payload = try HealthPayloadBuilder.build(measurement: measurement)
        XCTAssertEqual(payload.measuredLocal, "2026-03-08T02:30:00.000")
        XCTAssertEqual(payload.measuredTimezone, "America/New_York")
        XCTAssertEqual(payload.measuredOffsetSeconds, -18000)
        XCTAssertEqual(payload.measuredInstant, "2026-03-08T07:30:00.000Z")
    }

    func testExtensionsOnlyWhenSourceUnitReported() throws {
        let withUnit = try HealthPayloadBuilder.build(measurement: stampedMeasurement(sourceUnit: .lb))
        XCTAssertEqual(withUnit.extensions?.sourceWeightUnit, "lb")
        let without = try HealthPayloadBuilder.build(measurement: stampedMeasurement(sourceUnit: nil))
        XCTAssertNil(without.extensions)
        // Consistent per event: nil encodes as explicit null, never {}.
        let data = try without.encodedJSON()
        let text = String(decoding: data, as: UTF8.self)
        XCTAssertTrue(text.contains("\"extensions\":null"))
    }

    // MARK: - Legacy epoch (GV-2 / GV-4 shapes)

    func testLegacyWeightOnlyV11MatchesGV2Outcome() throws {
        let measurement = OkOkMeasurement(
            id: UUID(uuidString: "00000000-0000-4000-8000-0000000000B2")!,
            date: utcDate(0, 0),
            reading: OkOkReading(variant: .v11, companyID: 0x11CA, weightKg: 75, impedanceOhm: nil, isFinal: true),
            composition: nil)
        let payload = try HealthPayloadBuilder.build(measurement: measurement)
        let weight = value(payload, "weight")
        XCTAssertEqual(weight.presenceStatus, "reported")
        XCTAssertEqual(weight.calculationLocation, "none")
        XCTAssertEqual(weight.calculatorId, "none")
        XCTAssertEqual(weight.decoderId, "unknown_legacy")
        XCTAssertEqual(scaled(weight.value!, 1000), 75000)
        for kind in ["impedance", "body_fat_percent", "water_percent", "muscle_percent",
                     "protein_percent", "bone_mass", "lean_body_mass",
                     "basal_metabolic_rate", "visceral_fat_index", "metabolic_age"] {
            let entry = value(payload, kind)
            XCTAssertEqual(entry.presenceStatus, "unsupported", kind)
            XCTAssertEqual(entry.calculationLocation, "unknown_legacy", kind)
            XCTAssertEqual(entry.calculatorId, "unknown_legacy", kind)
            XCTAssertEqual(entry.decoderId, "unknown_legacy", kind)
        }
        XCTAssertNil(payload.deviceSlot)
        XCTAssertNil(payload.measuredLocal)
        XCTAssertNil(payload.measuredTimezone)
        XCTAssertNil(payload.measuredOffsetSeconds)
        XCTAssertNil(payload.clientCreatedAt)
        XCTAssertNil(payload.extensions)
        XCTAssertEqual(payload.measuredInstant, "2026-01-15T07:30:00.000Z")
        // Snapshot present but all-null (server disposition `missing`).
        XCTAssertEqual(payload.profileSnapshot, HealthProfileSnapshotPayload())
    }

    func testLegacyPartialCompositionMatchesGV4Outcome() throws {
        let measurement = OkOkMeasurement(
            id: eventID,
            date: utcDate(0, 0),
            reading: OkOkReading(variant: .c0, companyID: 0x4AC0, weightKg: 70.5, impedanceOhm: 450, isFinal: true),
            composition: OkOkComposition(bodyFatPercent: 17.5, waterPercent: 0))
        let payload = try HealthPayloadBuilder.build(measurement: measurement)
        XCTAssertEqual(value(payload, "body_fat_percent").presenceStatus, "reported")
        XCTAssertEqual(value(payload, "body_fat_percent").decoderId, "unknown_legacy")
        XCTAssertEqual(scaled(value(payload, "body_fat_percent").value!, 1000), 17500)
        // Unevidenced legacy zero retained as reported (age unknown).
        XCTAssertEqual(value(payload, "water_percent").presenceStatus, "reported")
        XCTAssertEqual(value(payload, "water_percent").value, "0.0")
        XCTAssertEqual(scaled(value(payload, "water_percent").value!, 1000), 0)
        for kind in ["muscle_percent", "protein_percent", "bone_mass", "lean_body_mass",
                     "basal_metabolic_rate", "visceral_fat_index", "metabolic_age"] {
            XCTAssertEqual(value(payload, kind).presenceStatus, "missing", kind)
        }
        XCTAssertEqual(value(payload, "impedance").decoderId, "unknown_legacy")
        XCTAssertEqual(value(payload, "impedance").calculationLocation, "none")
    }

    func testLegacyNeverClaimsStampedCalculator() throws {
        let measurement = OkOkMeasurement(
            id: eventID, date: utcDate(0, 0),
            reading: OkOkReading(variant: .c0, companyID: 0x4AC0, weightKg: 70.5, impedanceOhm: 450, isFinal: true),
            composition: OkOkComposition(bodyFatPercent: 17.5, metabolicAge: 23))
        let payload = try HealthPayloadBuilder.build(measurement: measurement)
        for entry in payload.values {
            XCTAssertNotEqual(entry.calculatorId, "okok_v2lib_ios_port")
            XCTAssertNotEqual(entry.decoderId, "okok_parser_ios")
        }
    }

    // MARK: - Canonical fingerprint mirror (GV-1 pinned hash)

    func testGV1CanonicalFingerprintMatchesServerPin() {
        // Independent mirror of Recuerdos canonicalRequest +
        // SHA-256(prefix || canonical). The GV-1 fixture object
        // mirrors helpers_test.go gv1Map() spelling-for-spelling.
        let canonical = CanonicalMirror.canonicalRequest(object: gv1Object())
        let fingerprint = CanonicalMirror.sha256Hex(Data(("health.measurement_event.create/1\n" + canonical).utf8))
        XCTAssertEqual(fingerprint, "53a2a5d1349b4b67367caa6e51acba40ef3467a4435201b437dc9af1a4d43423")
    }

    func testCanonicalGoldenBytesMirror() {
        // fingerprint_test.go TestFingerprintGoldenCanonicalBytes pin.
        let raw = #"{"contractVersion":"1.0","eventId":"00000000-0000-4000-8000-0000000000a1","values":[{"kind":"weight","presenceStatus":"reported","value":"72.0","unit":"kg","calculationLocation":"none","calculatorId":"none","decoderId":"okok_parser_ios"}]}"#
        let object = try! JSONSerialization.jsonObject(with: Data(raw.utf8)) as! [String: Any]
        let want = #"{"contractVersion":"1.0","deviceClassReported":null,"deviceSlot":null,"eventId":"00000000-0000-4000-8000-0000000000a1","extensions":null,"measuredInstant":null,"measuredLocal":null,"measuredOffsetSeconds":null,"measuredTimezone":null,"profileSnapshot":null,"values":[{"calculationLocation":"none","calculatorId":"none","decoderId":"okok_parser_ios","kind":"weight","presenceStatus":"reported","unit":"kg","value":"72.0"}]}"#
        XCTAssertEqual(CanonicalMirror.canonicalRequest(object: object), want)
    }

    func testFingerprintDecimalStringIdentityGV5() {
        var a = gv1Object()
        var b = gv1Object()
        setValue(&a, kind: "weight", text: "72.0")
        setValue(&b, kind: "weight", text: "72.00")
        XCTAssertNotEqual(
            CanonicalMirror.fingerprint(object: a),
            CanonicalMirror.fingerprint(object: b))
        // Same normalized outcome, different identity.
        XCTAssertEqual(scaled("72.0", 1000), 72000)
        XCTAssertEqual(scaled("72.00", 1000), 72000)
    }

    func testBuilderCanonicalExcludesClientCreatedAt() throws {
        let payload = try HealthPayloadBuilder.build(measurement: stampedMeasurement())
        let object = try JSONSerialization.jsonObject(with: payload.encodedJSON()) as! [String: Any]
        var changed = object
        changed["clientCreatedAt"] = "2030-06-06T06:06:06Z"
        XCTAssertEqual(
            CanonicalMirror.canonicalRequest(object: object),
            CanonicalMirror.canonicalRequest(object: changed))
    }

    func testBuilderCanonicalSensitiveToDecimalSpellingAndSlot() throws {
        let payload = try HealthPayloadBuilder.build(measurement: stampedMeasurement())
        let base = CanonicalMirror.fingerprint(object: try JSONSerialization.jsonObject(with: payload.encodedJSON()) as! [String: Any])

        var object = try JSONSerialization.jsonObject(with: payload.encodedJSON()) as! [String: Any]
        var values = object["values"] as! [[String: Any]]
        values[0]["value"] = "70.50"
        object["values"] = values
        XCTAssertNotEqual(CanonicalMirror.fingerprint(object: object), base)

        var slotted = try JSONSerialization.jsonObject(with: payload.encodedJSON()) as! [String: Any]
        slotted["deviceSlot"] = "3f2a1b0c-9d8e-4f5a-9b8c-7d6e5f4a3b2d"
        XCTAssertNotEqual(CanonicalMirror.fingerprint(object: slotted), base)
    }

    func testAbsentUnitEqualsNullUnitInCanonicalMirror() {
        var a = gv1Object()
        var values = a["values"] as! [[String: Any]]
        let index = values.firstIndex { $0["kind"] as? String == "visceral_fat_index" }!
        values[index].removeValue(forKey: "unit")
        a["values"] = values
        XCTAssertEqual(
            CanonicalMirror.fingerprint(object: a),
            CanonicalMirror.fingerprint(object: gv1Object()))
    }

    // MARK: - Fixture helpers

    private func gv1Object() -> [String: Any] {
        func entry(_ kind: String, _ presence: String, _ value: Any, _ unit: Any,
                   _ loc: String, _ calc: String, _ dec: String) -> [String: Any] {
            ["kind": kind, "presenceStatus": presence, "value": value, "unit": unit,
             "calculationLocation": loc, "calculatorId": calc, "decoderId": dec]
        }
        let direct = ("none", "none", "okok_parser_ios")
        let comp = ("native_client", "okok_v2lib_ios_port", "okok_parser_ios")
        let values: [[String: Any]] = [
            entry("weight", "reported", "82.340", "kg", direct.0, direct.1, direct.2),
            entry("impedance", "reported", "512.5", "Ohm", direct.0, direct.1, direct.2),
            entry("body_fat_percent", "reported", "21.3750", "%", comp.0, comp.1, comp.2),
            entry("water_percent", "reported", "48.1255", "%", comp.0, comp.1, comp.2),
            entry("muscle_percent", "reported", "33.3333", "%", comp.0, comp.1, comp.2),
            entry("protein_percent", "reported", "18.05", "%", comp.0, comp.1, comp.2),
            entry("bone_mass", "reported", "2.7505", "kg", comp.0, comp.1, comp.2),
            entry("lean_body_mass", "reported", "64.802", "kg", comp.0, comp.1, comp.2),
            entry("basal_metabolic_rate", "reported", "1712.5", "kcal", comp.0, comp.1, comp.2),
            entry("visceral_fat_index", "reported", "7.25", NSNull(), comp.0, comp.1, comp.2),
            entry("metabolic_age", "reported", "31", NSNull(), comp.0, comp.1, comp.2),
        ]
        let snapshot: [String: Any] = [
            "ageYears": 41, "sexCategory": "female", "sexEncoding": "bool_isMale_v1",
            "heightValue": "167", "heightUnit": "cm", "profileConfigStatus": "user_configured",
            "unitPreferencesReported": NSNull(), "activityLevelReported": NSNull(),
            "athleteModeReported": NSNull(),
        ]
        return [
            "contractVersion": "1.0",
            "eventId": "00000000-0000-4000-8000-0000000000a1",
            "measuredInstant": "2026-01-15T07:30:00Z",
            "measuredLocal": NSNull(),
            "measuredTimezone": NSNull(),
            "measuredOffsetSeconds": NSNull(),
            "deviceSlot": slot,
            "deviceClassReported": "OKOK C0",
            "profileSnapshot": snapshot,
            "values": values,
            "extensions": [String: Any](),
        ]
    }

    private func setValue(_ object: inout [String: Any], kind: String, text: String) {
        var values = object["values"] as! [[String: Any]]
        let index = values.firstIndex { $0["kind"] as? String == kind }!
        values[index]["value"] = text
        object["values"] = values
    }

    private func collectKeys(_ value: Any, into keys: inout [String]) {
        if let dict = value as? [String: Any] {
            for (key, nested) in dict {
                keys.append(key)
                collectKeys(nested, into: &keys)
            }
        } else if let array = value as? [Any] {
            for nested in array { collectKeys(nested, into: &keys) }
        }
    }

    /// Exact-decimal round-half-up scaling mirror (D1.3) for the
    /// short synthetic strings used here.
    private func scaled(_ text: String, _ scale: Int) -> Int {
        let behavior = NSDecimalNumberHandler(
            roundingMode: .plain, scale: 0,
            raiseOnExactness: false, raiseOnOverflow: false,
            raiseOnUnderflow: false, raiseOnDivideByZero: false)
        let product = NSDecimalNumber(string: text)
            .multiplying(by: NSDecimalNumber(value: scale), withBehavior: behavior)
        return product.intValue
    }
}

// MARK: - Server canonical-form mirror (test-only)
//
// Independent re-implementation of Recuerdos `canonicalRequest` +
// `encodeCanonical` + fingerprint hash, over JSONSerialization
// object graphs, used to pin GV-1/GV-5 outcomes without CryptoKit
// (unavailable on Linux). String escaping follows Go's encoder
// with HTML escaping disabled; fractional JSON numbers never occur
// in these fixtures (decimals travel as strings).

private enum CanonicalMirror {

    static func fingerprint(object: [String: Any]) -> String {
        sha256Hex(Data(("health.measurement_event.create/1\n" + canonicalRequest(object: object)).utf8))
    }

    static func canonicalRequest(object: [String: Any]) -> String {
        func str(_ key: String) -> Any {
            if let value = object[key], !(value is NSNull) { return value }
            return NSNull()
        }

        var rows: [[String: Any]] = []
        for raw in (object["values"] as? [[String: Any]]) ?? [] {
            rows.append([
                "calculatorId": field(raw, "calculatorId"),
                "calculationLocation": field(raw, "calculationLocation"),
                "decoderId": field(raw, "decoderId"),
                "kind": field(raw, "kind"),
                "presenceStatus": field(raw, "presenceStatus"),
                "unit": field(raw, "unit"),
                "value": field(raw, "value"),
            ])
        }
        rows.sort { a, b in
            let ak = a["kind"] as? String ?? ""
            let bk = b["kind"] as? String ?? ""
            if ak != bk { return ak < bk }
            let au = a["unit"] as? String ?? ""
            let bu = b["unit"] as? String ?? ""
            if au != bu { return au < bu }
            let av = a["value"] as? String ?? ""
            let bv = b["value"] as? String ?? ""
            if av != bv { return av < bv }
            return encode(a) < encode(b)
        }

        let snapshotValue: Any
        if let snapshot = object["profileSnapshot"] as? [String: Any], !snapshotAllNull(snapshot) {
            snapshotValue = [
                "activityLevelReported": field(snapshot, "activityLevelReported"),
                "ageYears": field(snapshot, "ageYears"),
                "athleteModeReported": field(snapshot, "athleteModeReported"),
                "heightUnit": field(snapshot, "heightUnit"),
                "heightValue": field(snapshot, "heightValue"),
                "profileConfigStatus": field(snapshot, "profileConfigStatus"),
                "sexCategory": field(snapshot, "sexCategory"),
                "sexEncoding": field(snapshot, "sexEncoding"),
                "unitPreferencesReported": field(snapshot, "unitPreferencesReported"),
            ] as [String: Any]
        } else {
            snapshotValue = NSNull()
        }

        let extensionsValue: Any
        if let extensions = object["extensions"], !(extensions is NSNull) {
            extensionsValue = extensions
        } else {
            extensionsValue = NSNull()
        }

        let canonical: [String: Any] = [
            "contractVersion": str("contractVersion"),
            "deviceClassReported": str("deviceClassReported"),
            "deviceSlot": str("deviceSlot"),
            "eventId": str("eventId"),
            "extensions": extensionsValue,
            "measuredInstant": str("measuredInstant"),
            "measuredLocal": str("measuredLocal"),
            "measuredOffsetSeconds": str("measuredOffsetSeconds"),
            "measuredTimezone": str("measuredTimezone"),
            "profileSnapshot": snapshotValue,
            "values": rows,
        ]
        return encode(canonical)
    }

    private static func field(_ dict: [String: Any], _ key: String) -> Any {
        if let value = dict[key] { return value }
        return NSNull()
    }

    private static func snapshotAllNull(_ snapshot: [String: Any]) -> Bool {
        for key in ["ageYears", "sexCategory", "sexEncoding", "heightValue", "heightUnit",
                    "profileConfigStatus", "unitPreferencesReported",
                    "activityLevelReported", "athleteModeReported"] {
            if let value = snapshot[key], !(value is NSNull) { return false }
        }
        return true
    }

    static func encode(_ value: Any) -> String {
        switch value {
        case is NSNull:
            return "null"
        case let string as String:
            return escape(string)
        case let number as NSNumber:
            return String(number.int64Value)
        case let array as [Any]:
            return "[" + array.map(encode).joined(separator: ",") + "]"
        case let dict as [String: Any]:
            let keys = dict.keys.sorted()
            return "{" + keys.map { "\(escape($0)):\(encode(dict[$0]!))" }.joined(separator: ",") + "}"
        default:
            return "null"
        }
    }

    private static func escape(_ string: String) -> String {
        var out = "\""
        for scalar in string.unicodeScalars {
            switch scalar {
            case "\"": out += "\\\""
            case "\\": out += "\\\\"
            case "\n": out += "\\n"
            case "\r": out += "\\r"
            case "\t": out += "\\t"
            default:
                if scalar.value < 0x20 {
                    out += String(format: "\\u%04x", scalar.value)
                } else {
                    out.unicodeScalars.append(scalar)
                }
            }
        }
        return out + "\""
    }

    // MARK: SHA-256 (FIPS 180-4), test-only

    static func sha256Hex(_ data: Data) -> String {
        var bytes = [UInt8](data)
        let bitLength = UInt64(bytes.count) * 8
        bytes.append(0x80)
        while bytes.count % 64 != 56 { bytes.append(0) }
        for shift in stride(from: 56, through: 0, by: -8) {
            bytes.append(UInt8((bitLength >> shift) & 0xff))
        }

        var h: [UInt32] = [0x6a09e667, 0xbb67ae85, 0x3c6ef372, 0xa54ff53a,
                           0x510e527f, 0x9b05688c, 0x1f83d9ab, 0x5be0cd19]
        let k: [UInt32] = [
            0x428a2f98, 0x71374491, 0xb5c0fbcf, 0xe9b5dba5, 0x3956c25b, 0x59f111f1, 0x923f82a4, 0xab1c5ed5,
            0xd807aa98, 0x12835b01, 0x243185be, 0x550c7dc3, 0x72be5d74, 0x80deb1fe, 0x9bdc06a7, 0xc19bf174,
            0xe49b69c1, 0xefbe4786, 0x0fc19dc6, 0x240ca1cc, 0x2de92c6f, 0x4a7484aa, 0x5cb0a9dc, 0x76f988da,
            0x983e5152, 0xa831c66d, 0xb00327c8, 0xbf597fc7, 0xc6e00bf3, 0xd5a79147, 0x06ca6351, 0x14292967,
            0x27b70a85, 0x2e1b2138, 0x4d2c6dfc, 0x53380d13, 0x650a7354, 0x766a0abb, 0x81c2c92e, 0x92722c85,
            0xa2bfe8a1, 0xa81a664b, 0xc24b8b70, 0xc76c51a3, 0xd192e819, 0xd6990624, 0xf40e3585, 0x106aa070,
            0x19a4c116, 0x1e376c08, 0x2748774c, 0x34b0bcb5, 0x391c0cb3, 0x4ed8aa4a, 0x5b9cca4f, 0x682e6ff3,
            0x748f82ee, 0x78a5636f, 0x84c87814, 0x8cc70208, 0x90befffa, 0xa4506ceb, 0xbef9a3f7, 0xc67178f2,
        ]

        func rotr(_ x: UInt32, _ n: UInt32) -> UInt32 { (x >> n) | (x << (32 - n)) }

        for chunkStart in stride(from: 0, to: bytes.count, by: 64) {
            var w = [UInt32](repeating: 0, count: 64)
            for i in 0..<16 {
                let j = chunkStart + i * 4
                w[i] = (UInt32(bytes[j]) << 24) | (UInt32(bytes[j + 1]) << 16) | (UInt32(bytes[j + 2]) << 8) | UInt32(bytes[j + 3])
            }
            for i in 16..<64 {
                let s0 = rotr(w[i - 15], 7) ^ rotr(w[i - 15], 18) ^ (w[i - 15] >> 3)
                let s1 = rotr(w[i - 2], 17) ^ rotr(w[i - 2], 19) ^ (w[i - 2] >> 10)
                w[i] = w[i - 16] &+ s0 &+ w[i - 7] &+ s1
            }
            var (a, b, c, d, e, f, g, hh) = (h[0], h[1], h[2], h[3], h[4], h[5], h[6], h[7])
            for i in 0..<64 {
                let s1 = rotr(e, 6) ^ rotr(e, 11) ^ rotr(e, 25)
                let ch = (e & f) ^ (~e & g)
                let temp1 = hh &+ s1 &+ ch &+ k[i] &+ w[i]
                let s0 = rotr(a, 2) ^ rotr(a, 13) ^ rotr(a, 22)
                let maj = (a & b) ^ (a & c) ^ (b & c)
                let temp2 = s0 &+ maj
                hh = g; g = f; f = e; e = d &+ temp1; d = c; c = b; b = a; a = temp1 &+ temp2
            }
            h[0] = h[0] &+ a; h[1] = h[1] &+ b; h[2] = h[2] &+ c; h[3] = h[3] &+ d
            h[4] = h[4] &+ e; h[5] = h[5] &+ f; h[6] = h[6] &+ g; h[7] = h[7] &+ hh
        }
        return h.map { String(format: "%08x", $0) }.joined()
    }
}
