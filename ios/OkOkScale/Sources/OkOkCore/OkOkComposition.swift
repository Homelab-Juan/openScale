import Foundation

/// Minimal user profile needed for body-composition estimates.
/// Mirrors the fields Android's `ScaleUser` carries into `OkOkV2Lib`.
public struct ScaleProfile: Codable, Equatable, Sendable {
    public var age: Int
    public var isMale: Bool
    /// Body height in cm.
    public var heightCm: Float

    public init(age: Int, isMale: Bool, heightCm: Float) {
        self.age = age
        self.isMale = isMale
        self.heightCm = heightCm
    }

    public var lib: OkOkV2Lib {
        OkOkV2Lib(age: age, sex: isMale ? 1 : 0, height: heightCm)
    }
}

/// Derived body-composition values for one reading, as computed by
/// `OkOkV2Lib` on the Android C0 path. All values `nil` when the scale
/// frame carries no impedance (V11/VF0) or no usable profile exists.
public struct OkOkComposition: Codable, Equatable, Sendable {
    public var bodyFatPercent: Float?
    public var waterPercent: Float?
    public var musclePercent: Float?
    public var visceralFat: Float?
    public var lbmKg: Float?
    public var boneKg: Float?
    public var bmrKcal: Float?
    public var proteinPercent: Float?
    public var metabolicAge: Int?

    public init(
        bodyFatPercent: Float? = nil,
        waterPercent: Float? = nil,
        musclePercent: Float? = nil,
        visceralFat: Float? = nil,
        lbmKg: Float? = nil,
        boneKg: Float? = nil,
        bmrKcal: Float? = nil,
        proteinPercent: Float? = nil,
        metabolicAge: Int? = nil
    ) {
        self.bodyFatPercent = bodyFatPercent
        self.waterPercent = waterPercent
        self.musclePercent = musclePercent
        self.visceralFat = visceralFat
        self.lbmKg = lbmKg
        self.boneKg = boneKg
        self.bmrKcal = bmrKcal
        self.proteinPercent = proteinPercent
        self.metabolicAge = metabolicAge
    }

    /// Compute composition for a reading that carries impedance.
    ///
    /// Mirrors the Android handler rule: composition is only computed when
    /// `profile.age > 5` and impedance is present and non-zero. Android only
    /// runs `OkOkV2Lib` inline for C0 (V20 impedance goes to openScale's generic
    /// enricher); applying the same vendor formulas to any impedance-bearing
    /// variant is the deliberate personal-app simplification.
    public static func compute(reading: OkOkReading, profile: ScaleProfile) -> OkOkComposition? {
        guard profile.age > 5, let imp = reading.impedanceOhm, imp > 0 else { return nil }
        let kg = reading.weightKg
        let lib = profile.lib
        let metabolicAge = lib.getBodyAge(weight: kg, impedance: imp)
        return OkOkComposition(
            bodyFatPercent: lib.getBodyFat(weight: kg, impedance: imp),
            waterPercent: lib.getWater(weight: kg, impedance: imp),
            musclePercent: lib.getMuscle(weight: kg, impedance: imp),
            visceralFat: lib.getVisceralFat(weight: kg, impedance: imp),
            lbmKg: lib.getLBM(weight: kg, impedance: imp),
            boneKg: lib.getBoneMass(weight: kg, impedance: imp),
            bmrKcal: lib.getBMR(weight: kg),
            proteinPercent: lib.getProtein(weight: kg, impedance: imp),
            // Android publishes metabolic age only inside 10...99 (the lib
            // returns 0 for age <= 17, which the range check filters out).
            metabolicAge: (10...99).contains(metabolicAge) ? metabolicAge : nil
        )
    }
}

/// One saved measurement (settled reading + optional composition).
///
/// `capture` is the immutable M10.7 capture metadata (profile
/// snapshot, device slot, source unit, precise timestamps). It is
/// optional so legacy records — which have none of those facts —
/// decode with `nil` and never gain fabricated provenance. The
/// on-disk envelope schema version is unchanged: absent-key decoding
/// keeps old files readable and old builds ignore the new key when
/// reading (an old build that saves would strip it, honestly
/// demoting those records to the legacy epoch).
public struct OkOkMeasurement: Codable, Equatable, Identifiable, Sendable {
    public var id: UUID
    public var date: Date
    public var variant: String
    public var companyID: UInt16
    public var weightKg: Float
    public var impedanceOhm: Float?
    public var composition: OkOkComposition?
    public var capture: HealthCaptureMetadata?

    public init(
        id: UUID = UUID(),
        date: Date,
        reading: OkOkReading,
        composition: OkOkComposition?,
        capture: HealthCaptureMetadata? = nil
    ) {
        self.id = id
        self.date = date
        self.variant = reading.variant.rawValue
        self.companyID = reading.companyID
        self.weightKg = reading.weightKg
        self.impedanceOhm = reading.impedanceOhm
        self.composition = composition
        self.capture = capture
    }
}
