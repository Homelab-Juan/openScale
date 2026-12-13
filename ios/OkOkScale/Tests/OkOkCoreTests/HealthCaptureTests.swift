import Foundation
import XCTest
@testable import OkOkCore

/// M10.7 capture-model tests: source-unit retention, profile
/// classification/snapshot, and the pinned timestamp grammar.
/// Synthetic values only.
final class HealthCaptureTests: XCTestCase {

    // MARK: - Helpers

    private func hex(_ string: String) -> Data {
        var bytes: [UInt8] = []
        var current: UInt8 = 0
        var nibbleCount = 0
        for character in string {
            guard let value = character.hexDigitValue else { continue }
            current = (current << 4) | UInt8(value)
            nibbleCount += 1
            if nibbleCount == 2 {
                bytes.append(current)
                current = 0
                nibbleCount = 0
            }
        }
        return Data(bytes)
    }

    private func manuf(companyID: UInt16, payload: Data) -> Data {
        var data = Data([UInt8(companyID & 0xFF), UInt8(companyID >> 8)])
        data.append(payload)
        return data
    }

    private func utcDate(_ year: Int, _ month: Int, _ day: Int, _ hour: Int, _ minute: Int, _ second: Int, _ millisecond: Int = 0) -> Date {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        var components = DateComponents()
        components.year = year
        components.month = month
        components.day = day
        components.hour = hour
        components.minute = minute
        components.second = second
        components.nanosecond = millisecond * 1_000_000
        return calendar.date(from: components)!
    }

    // MARK: - Parser source units (Slice D)

    func testC0SourceUnitsRetainedWhileCanonicalKgUnchanged() {
        let mac = "0C1122334455"
        // attrib: stable | divider0 | unit<<3
        let cases: [(String, SourceWeightUnit, Float)] = [
            ("02BC 1194 0000 21 \(mac)", .kg, 70.0),
            ("0578 1194 0000 09 \(mac)", .jin, 70.0),
            ("0607 1194 0000 11 \(mac)", .lb, 69.99),
            ("0B14 1194 0000 19 \(mac)", .stLb, 70.7604),
        ]
        for (payload, unit, kg) in cases {
            let reading = OkOkParser.finalReading(in: manuf(companyID: 0x4AC0, payload: hex(payload)))
            XCTAssertEqual(reading?.sourceUnit, unit, payload)
            XCTAssertEqual(reading?.weightKg ?? -1, kg, accuracy: 0.01, payload)
        }
        XCTAssertEqual(SourceWeightUnit.stLb.rawValue, "st_lb")
    }

    func testV11SourceUnitsRetained() {
        func v11Frame(weightRaw: Int, props: UInt8) -> Data {
            var payload = [UInt8](repeating: 0, count: 23)
            payload[3] = UInt8((weightRaw >> 8) & 0xFF)
            payload[4] = UInt8(weightRaw & 0xFF)
            payload[9] = props
            var checksum: UInt8 = 0xCA ^ 0x11
            for i in 0..<16 { checksum ^= payload[i] }
            payload[16] = checksum
            return manuf(companyID: 0x11CA, payload: Data(payload))
        }
        XCTAssertEqual(OkOkParser.finalReading(in: v11Frame(weightRaw: 705, props: 0x00))?.sourceUnit, .kg)
        XCTAssertEqual(OkOkParser.finalReading(in: v11Frame(weightRaw: 1543, props: 0x10))?.sourceUnit, .lb)
        XCTAssertEqual(OkOkParser.finalReading(in: v11Frame(weightRaw: 1400, props: 0x08))?.sourceUnit, .jin)
    }

    func testV20AndVF0ReportNoSourceUnit() {
        // V20 has no unit bits (parser assumes kg) — nothing observed.
        var v20Payload = [UInt8](repeating: 0, count: 19)
        v20Payload[6] = 0x01
        v20Payload[8] = UInt8((705 >> 8) & 0xFF)
        v20Payload[9] = UInt8(705 & 0xFF)
        v20Payload[10] = 0x11
        v20Payload[11] = 0x94
        var checksumVr: UInt8 = 0x20
        for i in 0..<12 { checksumVr ^= v20Payload[i] }
        v20Payload[12] = checksumVr
        let v20 = OkOkParser.finalReading(in: manuf(companyID: 0x20CA, payload: Data(v20Payload)))
        XCTAssertEqual(v20?.weightKg ?? -1, 70.5, accuracy: 0.001)
        XCTAssertNil(v20?.sourceUnit)

        let vf0 = OkOkParser.finalReading(in: manuf(companyID: 0xF0FF, payload: Data([0x00, 0x00, 0xEE, 0x02])))
        XCTAssertNil(vf0?.sourceUnit)
    }

    // MARK: - Profile classification (Slice B)

    private func encodedProfile() -> Data {
        try! JSONEncoder().encode(ScaleProfile(age: 41, isMale: false, heightCm: 167))
    }

    func testClassificationMissingKeyIsFabricatedDefault() {
        let result = ProfileProvenance.classify(profileData: nil, configuredFlag: nil)
        XCTAssertEqual(result.status, .appDefaultFabricated)
        XCTAssertNil(result.profile)
        XCTAssertFalse(result.shouldPersistConfiguredFlag)
        XCTAssertEqual(ProfileProvenance.fabricatedDefault, ScaleProfile(age: 30, isMale: true, heightCm: 175))
    }

    func testClassificationValidKeyIsConfiguredAndMigratesFlagOnce() {
        let noFlag = ProfileProvenance.classify(profileData: encodedProfile(), configuredFlag: nil)
        XCTAssertEqual(noFlag.status, .userConfigured)
        XCTAssertEqual(noFlag.profile, ScaleProfile(age: 41, isMale: false, heightCm: 167))
        XCTAssertTrue(noFlag.shouldPersistConfiguredFlag)

        let falseFlag = ProfileProvenance.classify(profileData: encodedProfile(), configuredFlag: false)
        XCTAssertEqual(falseFlag.status, .userConfigured)
        XCTAssertTrue(falseFlag.shouldPersistConfiguredFlag)

        let trueFlag = ProfileProvenance.classify(profileData: encodedProfile(), configuredFlag: true)
        XCTAssertEqual(trueFlag.status, .userConfigured)
        XCTAssertFalse(trueFlag.shouldPersistConfiguredFlag)
    }

    func testClassificationPresentButInvalidKeyIsUnknown() {
        for flag in [nil, true, false] as [Bool?] {
            let result = ProfileProvenance.classify(profileData: Data("garbage".utf8), configuredFlag: flag)
            XCTAssertEqual(result.status, .unknownLegacy)
            XCTAssertNil(result.profile)
            XCTAssertFalse(result.shouldPersistConfiguredFlag)
        }
        // A zero-byte blob is present-but-invalid, not missing.
        let empty = ProfileProvenance.classify(profileData: Data(), configuredFlag: nil)
        XCTAssertEqual(empty.status, .unknownLegacy)
    }

    func testSnapshotStatusNeverStampsConfiguredForFallbackValues() {
        XCTAssertEqual(ProfileProvenance.snapshotStatus(isConfigured: true), .userConfigured)
        XCTAssertEqual(ProfileProvenance.snapshotStatus(isConfigured: false), .appDefaultFabricated)
    }

    // MARK: - Profile snapshot contents

    func testSnapshotUsesApprovedTokensAndFloatHeightString() {
        let snapshot = HealthProfileSnapshot.capture(
            profile: ScaleProfile(age: 41, isMale: false, heightCm: 167),
            status: .userConfigured,
            unitPreferencesReported: "kg"
        )
        XCTAssertEqual(snapshot.ageYears, 41)
        XCTAssertEqual(snapshot.sexCategory, HealthProfileSnapshot.sexFemale)
        XCTAssertEqual(snapshot.sexEncoding, "bool_isMale_v1")
        XCTAssertEqual(snapshot.heightValue, "167.0") // String(describing: Float)
        XCTAssertEqual(snapshot.heightUnit, "cm")
        XCTAssertEqual(snapshot.profileConfigStatus, .userConfigured)
        XCTAssertEqual(snapshot.unitPreferencesReported, "kg")

        let male = HealthProfileSnapshot.capture(
            profile: ProfileProvenance.fabricatedDefault,
            status: .appDefaultFabricated,
            unitPreferencesReported: nil
        )
        XCTAssertEqual(male.sexCategory, "male")
        XCTAssertEqual(male.heightValue, "175.0")
        XCTAssertNil(male.unitPreferencesReported)
    }

    func testUnitPreferencesReportedSetVersusUnset() {
        XCTAssertEqual(ProfileProvenance.unitPreferencesReported(fromPersistedRawValue: "kg"), "kg")
        XCTAssertEqual(ProfileProvenance.unitPreferencesReported(fromPersistedRawValue: "lb"), "lb")
        XCTAssertNil(ProfileProvenance.unitPreferencesReported(fromPersistedRawValue: nil))
        XCTAssertNil(ProfileProvenance.unitPreferencesReported(fromPersistedRawValue: ""))
        XCTAssertNil(ProfileProvenance.unitPreferencesReported(fromPersistedRawValue: "stone"))
        XCTAssertNil(ProfileProvenance.unitPreferencesReported(fromPersistedRawValue: "KG"))
    }

    // MARK: - Timestamp capture (Slice E grammar)

    func testTimestampFieldsFromSingleInstantMadridWinter() {
        let date = utcDate(2026, 1, 15, 7, 30, 0, 123)
        let fields = MeasuredTimeFields.capture(from: date, timeZone: TimeZone(identifier: "Europe/Madrid")!)
        XCTAssertEqual(fields.instant, "2026-01-15T07:30:00.123Z")
        XCTAssertEqual(fields.local, "2026-01-15T08:30:00.123")
        XCTAssertEqual(fields.timezone, "Europe/Madrid")
        XCTAssertEqual(fields.offsetSeconds, 3600)
    }

    func testTimestampFieldsMadridSummerOffset() {
        let date = utcDate(2026, 7, 15, 7, 30, 0, 5)
        let fields = MeasuredTimeFields.capture(from: date, timeZone: TimeZone(identifier: "Europe/Madrid")!)
        XCTAssertEqual(fields.instant, "2026-07-15T07:30:00.005Z")
        XCTAssertEqual(fields.local, "2026-07-15T09:30:00.005")
        XCTAssertEqual(fields.offsetSeconds, 7200)
    }

    func testTimestampFieldsUTCZoneKeepsUTCToken() {
        let date = utcDate(2026, 1, 15, 7, 30, 0, 0)
        // Linux Foundation normalizes the "UTC" identifier to "GMT";
        // use the slash form here and assert the pure token rule below.
        let fields = MeasuredTimeFields.capture(from: date, timeZone: TimeZone(identifier: "Etc/UTC")!)
        XCTAssertEqual(fields.instant, "2026-01-15T07:30:00.000Z")
        XCTAssertEqual(fields.local, "2026-01-15T07:30:00.000")
        XCTAssertEqual(fields.timezone, "Etc/UTC")
        XCTAssertEqual(fields.offsetSeconds, 0)
        XCTAssertEqual(MeasuredTimeFields.serverAcceptableIdentifier("UTC"), "UTC")
        // Non-IANA identifiers are captured as unknown, offset still recorded.
        XCTAssertNil(MeasuredTimeFields.serverAcceptableIdentifier("EST"))
        XCTAssertNil(MeasuredTimeFields.serverAcceptableIdentifier("GMT"))
        XCTAssertEqual(MeasuredTimeFields.serverAcceptableIdentifier("America/New_York"), "America/New_York")
    }

    func testTimestampFieldsDSTFoldSecondOccurrenceCarriesStandardOffset() {
        // 2026-11-01T06:30:00.500Z is the second (EST, -18000) 01:30 in
        // America/New_York; 05:30Z is the first (EDT, -14400). Same
        // local text, different offset — preserved, never repaired.
        let tz = TimeZone(identifier: "America/New_York")!
        let first = MeasuredTimeFields.capture(from: utcDate(2026, 11, 1, 5, 30, 0, 500), timeZone: tz)
        let second = MeasuredTimeFields.capture(from: utcDate(2026, 11, 1, 6, 30, 0, 500), timeZone: tz)
        XCTAssertEqual(first.local, "2026-11-01T01:30:00.500")
        XCTAssertEqual(second.local, "2026-11-01T01:30:00.500")
        XCTAssertEqual(first.offsetSeconds, -14400)
        XCTAssertEqual(second.offsetSeconds, -18000)
        XCTAssertEqual(first.instant, "2026-11-01T05:30:00.500Z")
        XCTAssertEqual(second.instant, "2026-11-01T06:30:00.500Z")
    }

    func testLocalGrammarHasFixedMillisecondPrecisionAndNoSuffix() {
        let fields = MeasuredTimeFields.capture(
            from: utcDate(2026, 1, 15, 7, 30, 0, 0),
            timeZone: TimeZone(identifier: "Europe/Madrid")!
        )
        let localPattern = "^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}\\.[0-9]{3}$"
        XCTAssertNotNil(fields.local.range(of: localPattern, options: .regularExpression))
        XCTAssertFalse(fields.local.contains("Z"))
        XCTAssertFalse(fields.local.contains("+"))
        let instantPattern = "^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}\\.[0-9]{3}Z$"
        XCTAssertNotNil(fields.instant.range(of: instantPattern, options: .regularExpression))
    }

    // MARK: - Measurement capture persistence compatibility

    private func sampleCapture() -> HealthCaptureMetadata {
        HealthCaptureMetadata.capture(
            profileSnapshot: HealthProfileSnapshot.capture(
                profile: ScaleProfile(age: 41, isMale: false, heightCm: 167),
                status: .userConfigured,
                unitPreferencesReported: nil
            ),
            deviceSlot: "3f2a1b0c-9d8e-4f5a-9b8c-7d6e5f4a3b2c",
            sourceWeightUnit: .kg,
            from: utcDate(2026, 1, 15, 7, 30, 0, 123),
            timeZone: TimeZone(identifier: "Europe/Madrid")!
        )
    }

    func testMeasurementWithCaptureRoundTripsVerbatim() throws {
        let measurement = OkOkMeasurement(
            id: UUID(uuidString: "00000000-0000-4000-8000-0000000000a1")!,
            date: utcDate(2026, 1, 15, 7, 30, 0, 123),
            reading: OkOkReading(variant: .c0, companyID: 0x4AC0, weightKg: 70.5, impedanceOhm: 450, isFinal: true, sourceUnit: .kg),
            composition: nil,
            capture: sampleCapture()
        )
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys]
        let data = try encoder.encode(measurement)

        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let decoded = try decoder.decode(OkOkMeasurement.self, from: data)

        XCTAssertEqual(decoded.capture, measurement.capture)
        XCTAssertEqual(decoded.capture?.measuredInstant, "2026-01-15T07:30:00.123Z")
        XCTAssertEqual(decoded.capture?.measuredLocal, "2026-01-15T08:30:00.123")
        // The history `date` still truncates to whole seconds (.iso8601);
        // the capture strings above are the millisecond-precise record.
        XCTAssertEqual(decoded.date, utcDate(2026, 1, 15, 7, 30, 0, 0))
    }

    func testLegacyMeasurementWithoutCaptureKeyDecodesNilCapture() throws {
        let json = #"{"id":"00000000-0000-4000-8000-000000000002","date":"2023-11-14T23:13:20Z","variant":"OKOK V11","companyID":4554,"weightKg":75}"#
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let decoded = try decoder.decode(OkOkMeasurement.self, from: Data(json.utf8))
        XCTAssertNil(decoded.capture)
        XCTAssertEqual(decoded.weightKg, 75)
    }

    func testSnapshotImmutabilityAfterProfileChange() {
        // Capture is a value copy: later profile edits cannot rewrite it.
        var profile = ScaleProfile(age: 41, isMale: false, heightCm: 167)
        let snapshot = HealthProfileSnapshot.capture(profile: profile, status: .userConfigured, unitPreferencesReported: nil)
        profile.age = 99
        profile.isMale = true
        profile.heightCm = 200
        XCTAssertEqual(snapshot.ageYears, 41)
        XCTAssertEqual(snapshot.sexCategory, "female")
        XCTAssertEqual(snapshot.heightValue, "167.0")
    }
}
