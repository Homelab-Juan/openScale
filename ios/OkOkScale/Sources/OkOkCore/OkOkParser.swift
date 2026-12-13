import Foundation

/// Weight unit the scale frame itself reported, retained as provenance
/// at acquisition time (M10.7 Slice D). Canonical weight is always
/// stored in kg; this describes what the frame claimed before
/// normalization. `nil` when the frame carries no unit bits
/// (V20 assumes kg, VF0 has no unit byte) — assumed units are never
/// reported as observed ones.
public enum SourceWeightUnit: String, Codable, Equatable, Sendable {
    case kg
    case jin
    case lb
    case stLb = "st_lb"
}

/// One decoded OKOK broadcast frame.
///
/// Port of `OkOkHandler` (openScale Android, `core/bluetooth/scales/OkOkHandler.kt`).
/// OKOK scales are broadcast-only: they never accept a GATT connection, they just
/// advertise manufacturer data while you stand on them. This parser consumes the
/// manufacturer-data blob exactly as CoreBluetooth delivers it
/// (`CBAdvertisementDataManufacturerDataKey`): 2 little-endian company-id bytes
/// followed by the payload Android exposes as the per-company `ByteArray`.
public struct OkOkReading: Equatable, Sendable {
    public enum Variant: String, Sendable {
        /// Manufacturer id 0x20CA: stable flag + XOR checksum, weight + impedance.
        case v20 = "OKOK V20"
        /// Manufacturer id 0x11CA: XOR checksum, unit & resolution in body properties.
        case v11 = "OKOK V11"
        /// Manufacturer id 0xF0FF: simple weight field, no checksum, no stable flag.
        case vf0 = "OKOK VF0"
        /// Any manufacturer id whose low byte is 0xC0 (high byte changes per frame):
        /// weight + impedance, stability in the attribute byte, own MAC embedded.
        /// Rebranded scales advertise their own names (e.g. "OMIYA-C39-HW").
        case c0 = "OKOK C0"
    }

    public var variant: Variant
    public var companyID: UInt16
    /// Weight in kilograms (all unit conversions already applied, as in Android).
    public var weightKg: Float
    /// Raw impedance in ohms when the frame carries it (V20, C0). `nil` for V11/VF0.
    public var impedanceOhm: Float?
    /// True when the frame itself reports a settled/final measurement
    /// (V20 final flag, C0 stable bit). V11/VF0 have no such flag — every valid
    /// frame is treated as final, matching Android's publish-on-first-frame behaviour.
    public var isFinal: Bool
    /// Advertiser MAC embedded in a C0 frame (payload bytes 7..<13). iOS never
    /// exposes a peripheral's real MAC, but the C0 frame carries its own, which
    /// doubles as a stable device fingerprint on this platform.
    public var embeddedMAC: [UInt8]?
    /// Unit the frame reported (C0/V11 only; see `SourceWeightUnit`).
    public var sourceUnit: SourceWeightUnit?

    public init(
        variant: Variant,
        companyID: UInt16,
        weightKg: Float,
        impedanceOhm: Float?,
        isFinal: Bool,
        embeddedMAC: [UInt8]? = nil,
        sourceUnit: SourceWeightUnit? = nil
    ) {
        self.variant = variant
        self.companyID = companyID
        self.weightKg = weightKg
        self.impedanceOhm = impedanceOhm
        self.isFinal = isFinal
        self.embeddedMAC = embeddedMAC
        self.sourceUnit = sourceUnit
    }
}

public enum OkOkParser {

    // Known manufacturer ids (company ids, little-endian in the advertisement).
    private static let manufV20: UInt16 = 0x20CA
    private static let manufV11: UInt16 = 0x11CA
    private static let manufVF0: UInt16 = 0xF0FF

    // V20 payload indices
    private static let idxV20Final = 6
    private static let idxV20WeightMSB = 8
    private static let idxV20WeightLSB = 9
    private static let idxV20ImpedanceMSB = 10
    private static let idxV20ImpedanceLSB = 11
    private static let idxV20Checksum = 12
    private static let v20PayloadSize = 19

    // V11 payload indices
    private static let idxV11WeightMSB = 3
    private static let idxV11WeightLSB = 4
    private static let idxV11BodyProperties = 9
    private static let idxV11Checksum = 16
    private static let v11PayloadSize = 23 // IDX_V11_CHECKSUM + 6 + 1

    // VF0 payload indices
    private static let idxVF0WeightMSB = 3
    private static let idxVF0WeightLSB = 2

    // C0 payload indices
    private static let idxC0WeightMSB = 0
    private static let idxC0WeightLSB = 1
    private static let idxC0ImpedanceMSB = 2
    private static let idxC0ImpedanceLSB = 3
    private static let idxC0Attrib = 6
    private static let idxC0MAC = 7
    private static let c0FrameSize = 13

    private static let unitKG: UInt8 = 0
    private static let unitJin: UInt8 = 1
    private static let unitLB: UInt8 = 2
    private static let unitStLB: UInt8 = 3

    /// Kg per pound as used by Android's `ConverterUtils` (C0 path).
    private static let kgPerLBConverter: Float = 2.20462
    /// Kg per pound as hard-coded in Android's V11 parser.
    private static let kgPerLBV11: Float = 2.204623

    /// Parse a manufacturer-data blob.
    ///
    /// - Returns: a reading for every structurally valid frame, with `isFinal`
    ///   reflecting the frame's own stable/final flag. Use `finalReading(in:)`
    ///   if you only want settled measurements (Android's publish semantics).
    public static func parse(manufacturerData data: Data) -> OkOkReading? {
        guard data.count >= 2 else { return nil }
        let companyID = UInt16(data[0]) | (UInt16(data[1]) << 8)
        // Copy into a zero-based Data: slices keep offset indices on both
        // Darwin and Linux Foundation, which would trap the literal payload
        // indices used below. The copy is at most ~25 bytes.
        let payload = Data(data.dropFirst(2))

        switch companyID {
        case manufV20:
            return parseV20(payload, companyID: companyID)
        case manufV11:
            return parseV11(payload, companyID: companyID)
        case manufVF0:
            return parseVF0(payload, companyID: companyID)
        default:
            if (companyID & 0xFF) == 0xC0 {
                return parseC0(payload, companyID: companyID)
            }
            return nil
        }
    }

    /// Parse only settled measurements — Android's `onAdvertisement` publish rule.
    public static func finalReading(in data: Data) -> OkOkReading? {
        guard let reading = parse(manufacturerData: data), reading.isFinal else { return nil }
        return reading
    }

    // MARK: - V20

    private static func parseV20(_ data: Data, companyID: UInt16) -> OkOkReading? {
        guard data.count == v20PayloadSize else { return nil }

        // XOR checksum including implicit version 0x20, over bytes 0..<12.
        var checksum: UInt8 = 0x20
        for i in 0..<idxV20Checksum { checksum ^= data[i] }
        guard data[idxV20Checksum] == checksum else { return nil }

        let finalFlag = (data[idxV20Final] & 0x01) != 0
        let divider: Float = (data[idxV20Final] & 0x04) != 0 ? 100.0 : 10.0
        let weightRaw = u16be(data[idxV20WeightMSB], data[idxV20WeightLSB])
        let impedance = Float(u16be(data[idxV20ImpedanceMSB], data[idxV20ImpedanceLSB])) / 10.0

        return OkOkReading(
            variant: .v20,
            companyID: companyID,
            weightKg: Float(weightRaw) / divider,
            impedanceOhm: impedance,
            isFinal: finalFlag
        )
    }

    // MARK: - V11

    private static func parseV11(_ data: Data, companyID: UInt16) -> OkOkReading? {
        guard data.count == v11PayloadSize else { return nil }

        // XOR checksum with implicit 0xCA ^ 0x11, over bytes 0..<16.
        var checksum: UInt8 = 0xCA ^ 0x11
        for i in 0..<idxV11Checksum { checksum ^= data[i] }
        guard data[idxV11Checksum] == checksum else { return nil }

        let props = data[idxV11BodyProperties]

        // resolution ((props >> 1) & 3)
        let divider: Float
        switch (props >> 1) & 0x3 {
        case 0: divider = 10.0
        case 1: divider = 1.0
        case 2: divider = 100.0
        default: divider = 10.0
        }

        let weight = u16be(data[idxV11WeightMSB], data[idxV11WeightLSB])

        // unit ((props >> 3) & 3)
        let kg: Float?
        let sourceUnit: SourceWeightUnit?
        switch (props >> 3) & 0x3 {
        case unitKG:
            kg = Float(weight) / divider
            sourceUnit = .kg
        case unitJin:
            kg = Float(weight) / (divider * 2.0)
            sourceUnit = .jin
        case unitLB:
            kg = (Float(weight) / divider) / kgPerLBV11
            sourceUnit = .lb
        case unitStLB:
            let stones = Float(weight >> 8)
            let pounds = Float(weight & 0xFF) / divider
            kg = stones * 6.350293 + pounds * 0.453592
            sourceUnit = .stLb
        default:
            kg = nil
            sourceUnit = nil
        }
        guard let kg else { return nil }

        return OkOkReading(
            variant: .v11,
            companyID: companyID,
            weightKg: kg,
            impedanceOhm: nil,
            isFinal: true,
            sourceUnit: sourceUnit
        )
    }

    // MARK: - VF0

    private static func parseVF0(_ data: Data, companyID: UInt16) -> OkOkReading? {
        guard data.count >= 4 else { return nil }
        let raw = u16be(data[idxVF0WeightMSB], data[idxVF0WeightLSB])
        return OkOkReading(
            variant: .vf0,
            companyID: companyID,
            weightKg: Float(raw) / 10.0,
            impedanceOhm: nil,
            isFinal: true
        )
    }

    // MARK: - C0

    private static func parseC0(_ data: Data, companyID: UInt16) -> OkOkReading? {
        guard data.count >= c0FrameSize else { return nil }

        let attrib = data[idxC0Attrib]
        let isStable = (attrib & 0x01) != 0

        let divider: Float
        switch (attrib >> 1) & 0x3 {
        case 0: divider = 10.0
        case 1: divider = 1.0
        case 2: divider = 100.0
        default: divider = 10.0
        }

        let rawWeight = u16be(data[idxC0WeightMSB], data[idxC0WeightLSB])
        let kg: Float?
        let sourceUnit: SourceWeightUnit?
        switch (attrib >> 3) & 0x3 {
        case unitKG:
            kg = Float(rawWeight) / divider
            sourceUnit = .kg
        case unitJin:
            kg = Float(rawWeight) / divider / 2.0
            sourceUnit = .jin
        case unitLB:
            // Android: ConverterUtils.toKilogram(raw / divider, LB) == value / 2.20462
            kg = (Float(rawWeight) / divider) / kgPerLBConverter
            sourceUnit = .lb
        case unitStLB:
            let stones = Float(data[idxC0WeightMSB])
            let pounds = Float(data[idxC0WeightLSB]) / divider
            kg = stones * 6.350293 + pounds * 0.453592
            sourceUnit = .stLb
        default:
            kg = nil
            sourceUnit = nil
        }
        guard let kg else { return nil }

        let impedance = Float(u16be(data[idxC0ImpedanceMSB], data[idxC0ImpedanceLSB])) / 10.0
        let mac = Array(data[data.startIndex + idxC0MAC ..< data.startIndex + idxC0MAC + 6])

        return OkOkReading(
            variant: .c0,
            companyID: companyID,
            weightKg: kg,
            impedanceOhm: impedance,
            isFinal: isStable,
            embeddedMAC: mac,
            sourceUnit: sourceUnit
        )
    }

    // MARK: - Helpers

    private static func u16be(_ msb: UInt8, _ lsb: UInt8) -> Int {
        (Int(msb) << 8) | Int(lsb)
    }
}

extension OkOkReading {
    /// "0C:11:22:33:44:55" style rendering of the C0-embedded MAC, if present.
    public var embeddedMACString: String? {
        guard let embeddedMAC, embeddedMAC.count == 6 else { return nil }
        return embeddedMAC.map { String(format: "%02X", $0) }.joined(separator: ":")
    }
}
