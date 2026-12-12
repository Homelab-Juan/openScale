import XCTest
@testable import OkOkCore

/// Port of Android `OkOkHandlerTest` vectors plus synthetic frames for the
/// V20/V11/VF0 variants built from the parser specs in `OkOkHandler.kt`.
final class OkOkCoreTests: XCTestCase {

    // MARK: - Hex helpers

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

    /// Build a manufacturer-data blob: little-endian company id + payload.
    private func manuf(companyID: UInt16, payload: Data) -> Data {
        var data = Data([UInt8(companyID & 0xFF), UInt8(companyID >> 8)])
        data.append(payload)
        return data
    }

    // MARK: - C0 (vectors from Android OkOkHandlerTest)

    /// Kotlin synthetic sequence: idle → settling → impedance reported → stable.
    /// 70.0 kg (0x02BC = 700, divider 10), 450.0 ohm (0x1194 = 4500, divider 10).
    private let c0MAC = "0C1122334455"
    private func c0Frame(_ payloadHex: String) -> Data {
        manuf(companyID: 0x4AC0, payload: hex(payloadHex))
    }

    func testC0PublishesOnlyWhenStable() {
        let idle = c0Frame("0000 0000 0000 20 \(c0MAC)")
        let settling = c0Frame("02BC 0000 0000 20 \(c0MAC)")
        let impedanceOnly = c0Frame("02BC 1194 0000 20 \(c0MAC)")
        let stable = c0Frame("02BC 1194 0000 21 \(c0MAC)")

        XCTAssertNil(OkOkParser.finalReading(in: idle), "idle frame must not publish")
        // Preview parses non-stable frames (for the live readout) but flags them.
        XCTAssertEqual(OkOkParser.parse(manufacturerData: settling)?.weightKg ?? -1, 70.0, accuracy: 0.001)
        XCTAssertEqual(OkOkParser.parse(manufacturerData: settling)?.isFinal, false)
        XCTAssertNil(OkOkParser.finalReading(in: impedanceOnly))

        let reading = OkOkParser.finalReading(in: stable)
        XCTAssertNotNil(reading)
        XCTAssertEqual(reading?.variant, .c0)
        XCTAssertEqual(reading?.weightKg ?? -1, 70.0, accuracy: 0.001)
        XCTAssertEqual(reading?.impedanceOhm ?? -1, 450.0, accuracy: 0.001)
        XCTAssertEqual(reading?.embeddedMACString, "0C:11:22:33:44:55")
    }

    func testC0CompanyHighByteMayChangePerFrame() {
        let payload = hex("02BC 1194 0000 21 \(c0MAC)")
        for companyID: UInt16 in [0x4AC0, 0xF7C0, 0x0AC0] {
            let reading = OkOkParser.finalReading(in: manuf(companyID: companyID, payload: payload))
            XCTAssertEqual(reading?.weightKg ?? -1, 70.0, accuracy: 0.001, "company 0x\(String(companyID, radix: 16))")
        }
    }

    /// BENBO AM-D6 raw advertisement from openScale issue #1644 (in the Kotlin test):
    /// company 0x0AC0, payload decodes to 19.91 kg stable (attrib 0x25: divider 100).
    func testC0RealBENBOFrame() {
        let data = hex("C00A 07C7 1388 0000 25 E9CAE7DF2315")
        let reading = OkOkParser.finalReading(in: data)
        XCTAssertNotNil(reading)
        XCTAssertEqual(reading?.variant, .c0)
        XCTAssertEqual(reading?.weightKg ?? -1, 19.91, accuracy: 0.001)
        XCTAssertEqual(reading?.impedanceOhm ?? -1, 500.0, accuracy: 0.001)
        XCTAssertEqual(reading?.embeddedMACString, "E9:CA:E7:DF:23:15")
    }

    func testC0Units() {
        // LB: raw 1543 / 10 = 154.3 lb; attrib = stable | divider0 | unitLB<<3 = 0x11
        let lb = c0Frame("0607 1194 0000 11 \(c0MAC)")
        XCTAssertEqual(OkOkParser.finalReading(in: lb)?.weightKg ?? -1, 69.99, accuracy: 0.01)

        // Jin: raw 1400 / 10 = 140 jin = 70 kg; attrib = stable | unitJin<<3 = 0x09
        let jin = c0Frame("0578 1194 0000 09 \(c0MAC)")
        XCTAssertEqual(OkOkParser.finalReading(in: jin)?.weightKg ?? -1, 70.0, accuracy: 0.001)

        // St+lb: 11 st (byte0), 2.0 lb (byte1 = 20, divider 10); attrib = stable | unitStLB<<3 = 0x19
        let stlb = c0Frame("0B14 1194 0000 19 \(c0MAC)")
        XCTAssertEqual(OkOkParser.finalReading(in: stlb)?.weightKg ?? -1, 70.7604, accuracy: 0.001)
    }

    // MARK: - V20 (synthetic, per OkOkHandler.parseV20)

    private func v20Frame(final: Bool, divider100: Bool, weightRaw: Int, impedanceRaw: Int) -> Data {
        var payload = [UInt8](repeating: 0, count: 19)
        payload[6] = (final ? 0x01 : 0) | (divider100 ? 0x04 : 0)
        payload[8] = UInt8((weightRaw >> 8) & 0xFF)
        payload[9] = UInt8(weightRaw & 0xFF)
        payload[10] = UInt8((impedanceRaw >> 8) & 0xFF)
        payload[11] = UInt8(impedanceRaw & 0xFF)
        var checksum: UInt8 = 0x20
        for i in 0..<12 { checksum ^= payload[i] }
        payload[12] = checksum
        return manuf(companyID: 0x20CA, payload: Data(payload))
    }

    func testV20FinalAndPreview() {
        // 70.5 kg (705 / 10), 450.0 ohm (4500 / 10)
        let final = v20Frame(final: true, divider100: false, weightRaw: 705, impedanceRaw: 4500)
        let reading = OkOkParser.finalReading(in: final)
        XCTAssertEqual(reading?.variant, .v20)
        XCTAssertEqual(reading?.weightKg ?? -1, 70.5, accuracy: 0.001)
        XCTAssertEqual(reading?.impedanceOhm ?? -1, 450.0, accuracy: 0.001)

        let settling = v20Frame(final: false, divider100: false, weightRaw: 705, impedanceRaw: 0)
        XCTAssertNil(OkOkParser.finalReading(in: settling))
        XCTAssertEqual(OkOkParser.parse(manufacturerData: settling)?.weightKg ?? -1, 70.5, accuracy: 0.001)

        // Divider 100 via bit 2 of byte 6: 7050 / 100 = 70.5
        let fine = v20Frame(final: true, divider100: true, weightRaw: 7050, impedanceRaw: 4500)
        XCTAssertEqual(OkOkParser.finalReading(in: fine)?.weightKg ?? -1, 70.5, accuracy: 0.001)
    }

    func testV20RejectsBadChecksumAndWrongSize() {
        var corrupted = v20Frame(final: true, divider100: false, weightRaw: 705, impedanceRaw: 4500)
        corrupted[8] ^= 0xFF // break weight without fixing checksum (byte 10 in blob incl. company id)
        XCTAssertNil(OkOkParser.parse(manufacturerData: corrupted))

        let short = manuf(companyID: 0x20CA, payload: Data(repeating: 0, count: 18))
        XCTAssertNil(OkOkParser.parse(manufacturerData: short))
    }

    // MARK: - V11 (synthetic, per OkOkHandler.parseV11)

    private func v11Frame(weightRaw: Int, props: UInt8) -> Data {
        var payload = [UInt8](repeating: 0, count: 23)
        payload[3] = UInt8((weightRaw >> 8) & 0xFF)
        payload[4] = UInt8(weightRaw & 0xFF)
        payload[9] = props
        var checksum: UInt8 = 0xCA ^ 0x11
        for i in 0..<16 { checksum ^= payload[i] }
        payload[16] = checksum
        return manuf(companyID: 0x11CA, payload: Data(payload))
    }

    func testV11KilogramsAndPounds() {
        // props 0x00: unit kg, divider 10 → 705/10 = 70.5 kg, no impedance, always "final"
        let kg = OkOkParser.finalReading(in: v11Frame(weightRaw: 705, props: 0x00))
        XCTAssertEqual(kg?.variant, .v11)
        XCTAssertEqual(kg?.weightKg ?? -1, 70.5, accuracy: 0.001)
        XCTAssertNil(kg?.impedanceOhm)

        // props unit lb (2<<3 = 0x10), divider 10 → 1543/10 lb = 154.3 lb ≈ 69.99 kg
        let lb = OkOkParser.finalReading(in: v11Frame(weightRaw: 1543, props: 0x10))
        XCTAssertEqual(lb?.weightKg ?? -1, 69.99, accuracy: 0.01)
    }

    func testV11RejectsBadChecksum() {
        var corrupted = v11Frame(weightRaw: 705, props: 0x00)
        corrupted[5] ^= 0xFF // payload byte (blob offset 5 = payload 3, inside checksum range)
        XCTAssertNil(OkOkParser.parse(manufacturerData: corrupted))
    }

    // MARK: - VF0 (synthetic, per OkOkHandler.parseVF0)

    func testVF0() {
        // raw = u16be(payload[3], payload[2]) = 0x02EE = 750 → 75.0 kg
        let data = manuf(companyID: 0xF0FF, payload: Data([0x00, 0x00, 0xEE, 0x02]))
        let reading = OkOkParser.finalReading(in: data)
        XCTAssertEqual(reading?.variant, .vf0)
        XCTAssertEqual(reading?.weightKg ?? -1, 75.0, accuracy: 0.001)
        XCTAssertEqual(reading?.isFinal, true)
    }

    // MARK: - Non-OKOK data

    func testUnknownCompanyAndShortData() {
        XCTAssertNil(OkOkParser.parse(manufacturerData: manuf(companyID: 0x004C, payload: Data(repeating: 7, count: 20))))
        XCTAssertNil(OkOkParser.parse(manufacturerData: Data([0xC0])))
        XCTAssertNil(OkOkParser.parse(manufacturerData: Data()))
        // C0 company but truncated payload
        XCTAssertNil(OkOkParser.parse(manufacturerData: manuf(companyID: 0x4AC0, payload: Data(repeating: 0, count: 6))))
    }

    // MARK: - OkOkV2Lib (expected values from an independent Python reimplementation
    //         of the Kotlin formulas, cross-checked during the port)

    func testV2LibMale() {
        let lib = OkOkV2Lib(age: 30, sex: 1, height: 175)
        let w: Float = 70, imp: Float = 450
        XCTAssertEqual(lib.getBodyFat(weight: w, impedance: imp), 17.7536, accuracy: 0.02)
        XCTAssertEqual(lib.getMuscle(weight: w, impedance: imp), 44.7427, accuracy: 0.02)
        XCTAssertEqual(lib.getWater(weight: w, impedance: imp), 56.6046, accuracy: 0.02)
        XCTAssertEqual(lib.getBoneMass(weight: w, impedance: imp), 2.69, accuracy: 0.02)
        XCTAssertEqual(lib.getVisceralFat(weight: w, impedance: imp), 6.4956, accuracy: 0.02)
        XCTAssertEqual(lib.getLBM(weight: w, impedance: imp), 57.5725, accuracy: 0.02)
        XCTAssertEqual(lib.getProtein(weight: w, impedance: imp), 21.7989, accuracy: 0.02)
        XCTAssertEqual(lib.getBMR(weight: w), 1696, accuracy: 0.1)
        XCTAssertEqual(lib.getBodyAge(weight: w, impedance: imp), 23)
    }

    func testV2LibFemale() {
        // NOTE: fat-mass-derived expectations (bodyFat/bone/LBM) were
        // hand-verified: female fat mass = 165*-0.3332 + 60*0.7509 + 25*0.0196
        // + 500*0.0072 + 22.7193 = 16.885 kg → 28.14% of 60 kg.
        let lib = OkOkV2Lib(age: 25, sex: 0, height: 165)
        let w: Float = 60, imp: Float = 500
        XCTAssertEqual(lib.getBodyFat(weight: w, impedance: imp), 28.1422, accuracy: 0.02)
        XCTAssertEqual(lib.getMuscle(weight: w, impedance: imp), 39.6758, accuracy: 0.02)
        XCTAssertEqual(lib.getWater(weight: w, impedance: imp), 49.1517, accuracy: 0.02)
        XCTAssertEqual(lib.getBoneMass(weight: w, impedance: imp), 2.5123, accuracy: 0.02)
        XCTAssertEqual(lib.getVisceralFat(weight: w, impedance: imp), 3.6935, accuracy: 0.02)
        XCTAssertEqual(lib.getLBM(weight: w, impedance: imp), 43.1147, accuracy: 0.02)
        XCTAssertEqual(lib.getProtein(weight: w, impedance: imp), 18.519, accuracy: 0.02)
        XCTAssertEqual(lib.getBMR(weight: w), 1410.5, accuracy: 0.1)
        XCTAssertEqual(lib.getBodyAge(weight: w, impedance: imp), 26)
    }

    // MARK: - Composition plumbing

    func testCompositionFromC0Reading() {
        let stable = c0Frame("02BC 1194 0000 21 \(c0MAC)")
        let reading = OkOkParser.finalReading(in: stable)!
        let profile = ScaleProfile(age: 30, isMale: true, heightCm: 175)
        let composition = OkOkComposition.compute(reading: reading, profile: profile)
        XCTAssertNotNil(composition)
        XCTAssertEqual(composition?.bodyFatPercent ?? -1, 17.7536, accuracy: 0.02)
        XCTAssertEqual(composition?.metabolicAge, 23)
    }

    func testCompositionSkippedWithoutImpedanceOrProfile() {
        let vf0 = manuf(companyID: 0xF0FF, payload: Data([0x00, 0x00, 0xEE, 0x02]))
        let reading = OkOkParser.finalReading(in: vf0)!
        let profile = ScaleProfile(age: 30, isMale: true, heightCm: 175)
        XCTAssertNil(OkOkComposition.compute(reading: reading, profile: profile))

        let c0Reading = OkOkParser.finalReading(in: c0Frame("02BC 1194 0000 21 \(c0MAC)"))!
        XCTAssertNil(OkOkComposition.compute(reading: c0Reading, profile: ScaleProfile(age: 4, isMale: true, heightCm: 100)))
    }
}
