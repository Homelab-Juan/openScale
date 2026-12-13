import Foundation

/// Pinned Health ingest contract constants (Recuerdos M10.6
/// OpenAPI / ADR 0014 frozen registry). Type spellings mirror the
/// wire DTO exactly; unknown fields are rejected server-side, so no
/// field may be added here without a contract change.
public enum HealthContract {
    public static let version = "1.0"

    public static let locationNone = "none"
    public static let locationNativeClient = "native_client"
    public static let locationUnknownLegacy = "unknown_legacy"

    public static let calculatorNone = "none"
    public static let calculatorOkOkV2LibIOSPort = "okok_v2lib_ios_port"
    public static let calculatorUnknownLegacy = "unknown_legacy"

    public static let decoderOkOkParserIOS = "okok_parser_ios"
    public static let decoderUnknownLegacy = "unknown_legacy"
}

/// Fail-closed builder errors. The server would reject these inputs
/// anyway (422-class); throwing locally means no invalid or
/// fabricated payload is ever constructed for upload.
public enum HealthPayloadError: Error, Equatable, Sendable {
    /// Stamped snapshots must carry the profile snapshot.
    case missingProfileSnapshot
    /// `unknown_legacy` config status is not stampable on
    /// new-contract events (server rejects it); never rewrite it.
    case unstampableProfileStatus
    case nonFiniteValue(kind: String)
    /// Server hard-rejects negative reported values.
    case negativeValue(kind: String)
    /// `String(describing:)` exponent forms violate the frozen
    /// decimal grammar; park instead of sending.
    case exponentDecimal(kind: String)
    /// Percent kinds are hard-bounded to the 0–100 scale domain.
    case percentOutOfRange(kind: String)
    case invalidAgeYears
    case invalidHeightValue
    case invalidProfileSnapshot
    case invalidTimestampFields
    /// The stamped presence matrix demands a reported/sentinel/
    /// unsupported cell that the capture cannot evidence; emitting
    /// `missing` would only earn a permanent server 422. Park locally.
    case incompleteStampedValue(kind: String)
}

/// One `values[]` entry. `value`/`unit` are explicit nulls unless
/// reported — absence is never encoded as a reported zero.
public struct HealthMetricValuePayload: Codable, Equatable, Sendable {
    public var kind: String
    public var presenceStatus: String
    public var value: String?
    public var unit: String?
    public var calculationLocation: String
    public var calculatorId: String
    public var decoderId: String

    public init(
        kind: String,
        presenceStatus: String,
        value: String?,
        unit: String?,
        calculationLocation: String,
        calculatorId: String,
        decoderId: String
    ) {
        self.kind = kind
        self.presenceStatus = presenceStatus
        self.value = value
        self.unit = unit
        self.calculationLocation = calculationLocation
        self.calculatorId = calculatorId
        self.decoderId = decoderId
    }

    private enum CodingKeys: String, CodingKey {
        case kind, presenceStatus, value, unit, calculationLocation, calculatorId, decoderId
    }

    /// Explicit nulls (absent ≡ null server-side, but the wire form
    /// stays self-describing and identical across SDKs).
    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(kind, forKey: .kind)
        try container.encode(presenceStatus, forKey: .presenceStatus)
        if let value { try container.encode(value, forKey: .value) } else { try container.encodeNil(forKey: .value) }
        if let unit { try container.encode(unit, forKey: .unit) } else { try container.encodeNil(forKey: .unit) }
        try container.encode(calculationLocation, forKey: .calculationLocation)
        try container.encode(calculatorId, forKey: .calculatorId)
        try container.encode(decoderId, forKey: .decoderId)
    }
}

public struct HealthProfileSnapshotPayload: Codable, Equatable, Sendable {
    public var ageYears: Int?
    public var sexCategory: String?
    public var sexEncoding: String?
    public var heightValue: String?
    public var heightUnit: String?
    public var profileConfigStatus: String?
    public var unitPreferencesReported: String?
    public var activityLevelReported: String?
    public var athleteModeReported: String?

    public init(
        ageYears: Int? = nil,
        sexCategory: String? = nil,
        sexEncoding: String? = nil,
        heightValue: String? = nil,
        heightUnit: String? = nil,
        profileConfigStatus: String? = nil,
        unitPreferencesReported: String? = nil,
        activityLevelReported: String? = nil,
        athleteModeReported: String? = nil
    ) {
        self.ageYears = ageYears
        self.sexCategory = sexCategory
        self.sexEncoding = sexEncoding
        self.heightValue = heightValue
        self.heightUnit = heightUnit
        self.profileConfigStatus = profileConfigStatus
        self.unitPreferencesReported = unitPreferencesReported
        self.activityLevelReported = activityLevelReported
        self.athleteModeReported = athleteModeReported
    }

    private enum CodingKeys: String, CodingKey {
        case ageYears, sexCategory, sexEncoding, heightValue, heightUnit
        case profileConfigStatus, unitPreferencesReported, activityLevelReported, athleteModeReported
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        if let ageYears { try container.encode(ageYears, forKey: .ageYears) } else { try container.encodeNil(forKey: .ageYears) }
        if let sexCategory { try container.encode(sexCategory, forKey: .sexCategory) } else { try container.encodeNil(forKey: .sexCategory) }
        if let sexEncoding { try container.encode(sexEncoding, forKey: .sexEncoding) } else { try container.encodeNil(forKey: .sexEncoding) }
        if let heightValue { try container.encode(heightValue, forKey: .heightValue) } else { try container.encodeNil(forKey: .heightValue) }
        if let heightUnit { try container.encode(heightUnit, forKey: .heightUnit) } else { try container.encodeNil(forKey: .heightUnit) }
        if let profileConfigStatus { try container.encode(profileConfigStatus, forKey: .profileConfigStatus) } else { try container.encodeNil(forKey: .profileConfigStatus) }
        if let unitPreferencesReported { try container.encode(unitPreferencesReported, forKey: .unitPreferencesReported) } else { try container.encodeNil(forKey: .unitPreferencesReported) }
        if let activityLevelReported { try container.encode(activityLevelReported, forKey: .activityLevelReported) } else { try container.encodeNil(forKey: .activityLevelReported) }
        if let athleteModeReported { try container.encode(athleteModeReported, forKey: .athleteModeReported) } else { try container.encodeNil(forKey: .athleteModeReported) }
    }
}

/// Bounded reported-only extensions subtree. `sourceWeightUnit` is
/// the frame-reported unit token (Slice D); the key name is chosen
/// to avoid the server's reserved-key list (`source` alone would
/// reject; `sourceWeightUnit` does not). Present iff the scale
/// frame reported a unit — assumed units (V20/VF0) stay absent.
public struct HealthExtensionsPayload: Codable, Equatable, Sendable {
    public var sourceWeightUnit: String

    public init(sourceWeightUnit: String) {
        self.sourceWeightUnit = sourceWeightUnit
    }
}

/// The frozen `HealthIngestRequest` DTO. Pure value: building it
/// performs no networking and no clock reads (M10.8 enqueues the
/// encoded form verbatim so fingerprints survive retries).
public struct HealthEventPayload: Codable, Equatable, Sendable {
    public var contractVersion: String
    public var eventId: String
    public var measuredInstant: String?
    public var measuredLocal: String?
    public var measuredTimezone: String?
    public var measuredOffsetSeconds: Int?
    public var clientCreatedAt: String?
    public var deviceSlot: String?
    public var deviceClassReported: String?
    public var profileSnapshot: HealthProfileSnapshotPayload?
    public var values: [HealthMetricValuePayload]
    public var extensions: HealthExtensionsPayload?

    public init(
        contractVersion: String,
        eventId: String,
        measuredInstant: String?,
        measuredLocal: String?,
        measuredTimezone: String?,
        measuredOffsetSeconds: Int?,
        clientCreatedAt: String?,
        deviceSlot: String?,
        deviceClassReported: String?,
        profileSnapshot: HealthProfileSnapshotPayload?,
        values: [HealthMetricValuePayload],
        extensions: HealthExtensionsPayload?
    ) {
        self.contractVersion = contractVersion
        self.eventId = eventId
        self.measuredInstant = measuredInstant
        self.measuredLocal = measuredLocal
        self.measuredTimezone = measuredTimezone
        self.measuredOffsetSeconds = measuredOffsetSeconds
        self.clientCreatedAt = clientCreatedAt
        self.deviceSlot = deviceSlot
        self.deviceClassReported = deviceClassReported
        self.profileSnapshot = profileSnapshot
        self.values = values
        self.extensions = extensions
    }

    private enum CodingKeys: String, CodingKey {
        case contractVersion, eventId, measuredInstant, measuredLocal, measuredTimezone
        case measuredOffsetSeconds, clientCreatedAt, deviceSlot, deviceClassReported
        case profileSnapshot, values, extensions
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(contractVersion, forKey: .contractVersion)
        try container.encode(eventId, forKey: .eventId)
        if let measuredInstant { try container.encode(measuredInstant, forKey: .measuredInstant) } else { try container.encodeNil(forKey: .measuredInstant) }
        if let measuredLocal { try container.encode(measuredLocal, forKey: .measuredLocal) } else { try container.encodeNil(forKey: .measuredLocal) }
        if let measuredTimezone { try container.encode(measuredTimezone, forKey: .measuredTimezone) } else { try container.encodeNil(forKey: .measuredTimezone) }
        if let measuredOffsetSeconds { try container.encode(measuredOffsetSeconds, forKey: .measuredOffsetSeconds) } else { try container.encodeNil(forKey: .measuredOffsetSeconds) }
        if let clientCreatedAt { try container.encode(clientCreatedAt, forKey: .clientCreatedAt) } else { try container.encodeNil(forKey: .clientCreatedAt) }
        if let deviceSlot { try container.encode(deviceSlot, forKey: .deviceSlot) } else { try container.encodeNil(forKey: .deviceSlot) }
        if let deviceClassReported { try container.encode(deviceClassReported, forKey: .deviceClassReported) } else { try container.encodeNil(forKey: .deviceClassReported) }
        if let profileSnapshot { try container.encode(profileSnapshot, forKey: .profileSnapshot) } else { try container.encodeNil(forKey: .profileSnapshot) }
        try container.encode(values, forKey: .values)
        if let extensions { try container.encode(extensions, forKey: .extensions) } else { try container.encodeNil(forKey: .extensions) }
    }

    /// Deterministic wire bytes (sorted keys, compact).
    public func encodedJSON() throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return try encoder.encode(self)
    }
}

/// Pure, deterministic builder for the frozen Health event contract
/// (Slice E). Exactly 11 canonical entries in registry order,
/// presence/sentinel semantics mirrored from the audited matrix,
/// `String(describing:)` decimal identity for Float-origin values,
/// integer text for `metabolic_age`, verbatim capture strings for
/// timestamps/snapshot/slot. Measurements with capture metadata
/// build stamped (new-contract) payloads; measurements without
/// build legacy-epoch payloads (`unknown_legacy` stamps, all-null
/// snapshot) — legacy facts are never upgraded to stamped ones.
public enum HealthPayloadBuilder {

    private struct Stamps: Equatable {
        var location: String
        var calculator: String
        var decoder: String
    }

    private static let stampedDirect = Stamps(
        location: HealthContract.locationNone,
        calculator: HealthContract.calculatorNone,
        decoder: HealthContract.decoderOkOkParserIOS)
    private static let stampedCalculated = Stamps(
        location: HealthContract.locationNativeClient,
        calculator: HealthContract.calculatorOkOkV2LibIOSPort,
        decoder: HealthContract.decoderOkOkParserIOS)
    private static let stampedNonReported = Stamps(
        location: HealthContract.locationNone,
        calculator: HealthContract.calculatorNone,
        decoder: HealthContract.decoderOkOkParserIOS)
    private static let legacyDirectReported = Stamps(
        location: HealthContract.locationNone,
        calculator: HealthContract.calculatorNone,
        decoder: HealthContract.decoderUnknownLegacy)
    private static let legacyAll = Stamps(
        location: HealthContract.locationUnknownLegacy,
        calculator: HealthContract.calculatorUnknownLegacy,
        decoder: HealthContract.decoderUnknownLegacy)

    public static func build(measurement: OkOkMeasurement) throws -> HealthEventPayload {
        if let capture = measurement.capture {
            return try stamped(measurement: measurement, capture: capture)
        }
        return try legacy(measurement: measurement)
    }

    // MARK: - Decimal formatting (R-2)

    /// Pinned formatter: Swift shortest-round-trip description for
    /// Float-origin values (`70.0`, `450.0`, `17.7536`), fail-closed
    /// on anything the frozen decimal grammar cannot carry.
    static func decimalString(_ value: Float, kind: String, isPercent: Bool = false) throws -> String {
        guard value.isFinite else { throw HealthPayloadError.nonFiniteValue(kind: kind) }
        if value == 0 { return "0.0" }
        if value < 0 { throw HealthPayloadError.negativeValue(kind: kind) }
        if isPercent, value > 100 { throw HealthPayloadError.percentOutOfRange(kind: kind) }
        let text = String(describing: value)
        guard !text.contains("e"), !text.contains("E") else {
            throw HealthPayloadError.exponentDecimal(kind: kind)
        }
        return text
    }

    // MARK: - Stamped (new-contract) construction

    private static func stamped(measurement: OkOkMeasurement, capture: HealthCaptureMetadata) throws -> HealthEventPayload {
        guard let snapshot = capture.profileSnapshot else {
            throw HealthPayloadError.missingProfileSnapshot
        }
        guard snapshot.profileConfigStatus != .unknownLegacy else {
            throw HealthPayloadError.unstampableProfileStatus
        }
        // Verbatim fields are validated fail-closed: the server
        // hard-rejects these shapes, so park locally instead of
        // constructing a payload that can only earn a 422.
        guard snapshot.ageYears >= 0 else { throw HealthPayloadError.invalidAgeYears }
        guard Self.passesServerDecimalGrammar(snapshot.heightValue),
              !Self.isNegativeNonzeroDecimal(snapshot.heightValue),
              !snapshot.heightUnit.isEmpty
        else { throw HealthPayloadError.invalidHeightValue }
        guard snapshot.sexCategory == HealthProfileSnapshot.sexMale
                || snapshot.sexCategory == HealthProfileSnapshot.sexFemale,
              snapshot.sexEncoding == HealthProfileSnapshot.sexEncodingBoolIsMaleV1
        else { throw HealthPayloadError.invalidProfileSnapshot }
        try Self.validateCaptureTimestamps(capture)

        let variant = measurement.variant
        let unsupportedVariant = variant == "OKOK V11" || variant == "OKOK VF0"
        let impedance = measurement.impedanceOhm
        let sentinelEvidenced = variant == "OKOK V20" || variant == "OKOK C0"
        let impedanceIsSentinel = impedance == 0 && sentinelEvidenced

        var values: [HealthMetricValuePayload] = []

        values.append(HealthMetricValuePayload(
            kind: "weight",
            presenceStatus: "reported",
            value: try decimalString(measurement.weightKg, kind: "weight"),
            unit: "kg",
            calculationLocation: stampedDirect.location,
            calculatorId: stampedDirect.calculator,
            decoderId: stampedDirect.decoder
        ))

        // Impedance presence: variant-unsupported > sentinel > reported.
        let impedanceEntry: HealthMetricValuePayload
        if unsupportedVariant {
            impedanceEntry = nonReported(kind: "impedance", presence: "unsupported", stamps: stampedNonReported)
        } else if impedance != nil, impedanceIsSentinel {
            impedanceEntry = nonReported(kind: "impedance", presence: "sentinel_missing", stamps: stampedNonReported)
        } else if let impedance {
            impedanceEntry = HealthMetricValuePayload(
                kind: "impedance",
                presenceStatus: "reported",
                value: try decimalString(impedance, kind: "impedance"),
                unit: "Ohm",
                calculationLocation: stampedDirect.location,
                calculatorId: stampedDirect.calculator,
                decoderId: stampedDirect.decoder
            )
        } else {
            // Not producible by the parser (V20/C0 always carry a
            // value), and the stamped matrix rejects `missing`
            // impedance outright — park instead of emitting it.
            throw HealthPayloadError.incompleteStampedValue(kind: "impedance")
        }
        values.append(impedanceEntry)

        let composition = measurement.composition
        let age = snapshot.ageYears
        func compositionPresence(kind: String) throws -> String {
            if unsupportedVariant { return "unsupported" }
            if impedanceIsSentinel { return "missing" }
            // impedance == nil already threw above.
            if age <= 5 { return "missing" }
            if age <= 17 {
                switch kind {
                case "water_percent", "protein_percent", "visceral_fat_index":
                    return "sentinel_missing" // lib emits literal 0 in this cell
                case "metabolic_age":
                    return "missing" // pub. gate filters it out
                default:
                    guard compositionFloat(kind, composition) != nil else {
                        throw HealthPayloadError.incompleteStampedValue(kind: kind)
                    }
                    return "reported"
                }
            }
            guard compositionValuePresent(kind, composition) else {
                throw HealthPayloadError.incompleteStampedValue(kind: kind)
            }
            return "reported"
        }

        let compositionKinds: [(kind: String, unit: String?, isPercent: Bool)] = [
            ("body_fat_percent", "%", true),
            ("water_percent", "%", true),
            ("muscle_percent", "%", true),
            ("protein_percent", "%", true),
            ("bone_mass", "kg", false),
            ("lean_body_mass", "kg", false),
            ("basal_metabolic_rate", "kcal", false),
            ("visceral_fat_index", nil, false),
        ]
        for spec in compositionKinds {
            let presence = try compositionPresence(kind: spec.kind)
            if presence == "reported" {
                let floatValue = compositionFloat(spec.kind, composition)!
                values.append(HealthMetricValuePayload(
                    kind: spec.kind,
                    presenceStatus: "reported",
                    value: try decimalString(floatValue, kind: spec.kind, isPercent: spec.isPercent),
                    unit: spec.unit,
                    calculationLocation: stampedCalculated.location,
                    calculatorId: stampedCalculated.calculator,
                    decoderId: stampedCalculated.decoder
                ))
            } else {
                values.append(nonReported(kind: spec.kind, presence: presence, stamps: stampedNonReported))
            }
        }

        let metabolicPresence = try compositionPresence(kind: "metabolic_age")
        if metabolicPresence == "reported" {
            guard composition!.metabolicAge! >= 0 else {
                throw HealthPayloadError.negativeValue(kind: "metabolic_age")
            }
            values.append(HealthMetricValuePayload(
                kind: "metabolic_age",
                presenceStatus: "reported",
                value: String(composition!.metabolicAge!),
                unit: nil,
                calculationLocation: stampedCalculated.location,
                calculatorId: stampedCalculated.calculator,
                decoderId: stampedCalculated.decoder
            ))
        } else {
            values.append(nonReported(kind: "metabolic_age", presence: metabolicPresence, stamps: stampedNonReported))
        }

        return HealthEventPayload(
            contractVersion: HealthContract.version,
            eventId: measurement.id.uuidString,
            measuredInstant: capture.measuredInstant,
            measuredLocal: capture.measuredLocal,
            measuredTimezone: capture.measuredTimezone,
            measuredOffsetSeconds: capture.measuredOffsetSeconds,
            // Diagnostic/untrusted hint only; excluded from the
            // server fingerprint. In M10.7 construction == capture.
            clientCreatedAt: capture.measuredInstant,
            deviceSlot: capture.deviceSlot,
            deviceClassReported: variant,
            profileSnapshot: HealthProfileSnapshotPayload(
                ageYears: snapshot.ageYears,
                sexCategory: snapshot.sexCategory,
                sexEncoding: snapshot.sexEncoding,
                heightValue: snapshot.heightValue,
                heightUnit: snapshot.heightUnit,
                profileConfigStatus: snapshot.profileConfigStatus.rawValue,
                unitPreferencesReported: snapshot.unitPreferencesReported,
                activityLevelReported: nil,
                athleteModeReported: nil
            ),
            values: values,
            extensions: capture.sourceWeightUnit.map { HealthExtensionsPayload(sourceWeightUnit: $0.rawValue) }
        )
    }

    // MARK: - Legacy construction (no capture metadata)

    private static func legacy(measurement: OkOkMeasurement) throws -> HealthEventPayload {
        let variant = measurement.variant
        let unsupportedVariant = variant == "OKOK V11" || variant == "OKOK VF0"
        let impedance = measurement.impedanceOhm
        let sentinelEvidenced = (variant == "OKOK V20" || variant == "OKOK C0") && impedance == 0

        var values: [HealthMetricValuePayload] = []
        values.append(HealthMetricValuePayload(
            kind: "weight",
            presenceStatus: "reported",
            value: try decimalString(measurement.weightKg, kind: "weight"),
            unit: "kg",
            calculationLocation: legacyDirectReported.location,
            calculatorId: legacyDirectReported.calculator,
            decoderId: legacyDirectReported.decoder
        ))

        if unsupportedVariant {
            values.append(nonReported(kind: "impedance", presence: "unsupported", stamps: legacyAll))
        } else if sentinelEvidenced {
            values.append(nonReported(kind: "impedance", presence: "sentinel_missing", stamps: legacyAll))
        } else if let impedance {
            values.append(HealthMetricValuePayload(
                kind: "impedance",
                presenceStatus: "reported",
                value: try decimalString(impedance, kind: "impedance"),
                unit: "Ohm",
                calculationLocation: legacyDirectReported.location,
                calculatorId: legacyDirectReported.calculator,
                decoderId: legacyDirectReported.decoder
            ))
        } else {
            values.append(nonReported(kind: "impedance", presence: "missing", stamps: legacyAll))
        }

        let composition = measurement.composition
        let compositionKinds: [(kind: String, unit: String?, isPercent: Bool)] = [
            ("body_fat_percent", "%", true),
            ("water_percent", "%", true),
            ("muscle_percent", "%", true),
            ("protein_percent", "%", true),
            ("bone_mass", "kg", false),
            ("lean_body_mass", "kg", false),
            ("basal_metabolic_rate", "kcal", false),
            ("visceral_fat_index", nil, false),
        ]
        for spec in compositionKinds {
            // Legacy mapping: variant-unsupported and sentinel cells
            // are evidenced by the stored record; otherwise present
            // fields report verbatim (literal zeros retained — the
            // age cell is irrecoverable) and absent fields are
            // missing, never unsupported.
            let presence: String
            if unsupportedVariant {
                presence = "unsupported"
            } else if sentinelEvidenced {
                presence = "missing"
            } else {
                presence = compositionFloat(spec.kind, composition) != nil ? "reported" : "missing"
            }
            if presence == "reported" {
                values.append(HealthMetricValuePayload(
                    kind: spec.kind,
                    presenceStatus: "reported",
                    value: try decimalString(compositionFloat(spec.kind, composition)!, kind: spec.kind, isPercent: spec.isPercent),
                    unit: spec.unit,
                    calculationLocation: legacyAll.location,
                    calculatorId: legacyAll.calculator,
                    decoderId: legacyAll.decoder
                ))
            } else {
                values.append(nonReported(kind: spec.kind, presence: presence, stamps: legacyAll))
            }
        }

        let metabolicPresence: String
        if unsupportedVariant {
            metabolicPresence = "unsupported"
        } else if sentinelEvidenced {
            metabolicPresence = "missing"
        } else {
            metabolicPresence = composition?.metabolicAge != nil ? "reported" : "missing"
        }
        if metabolicPresence == "reported" {
            guard composition!.metabolicAge! >= 0 else {
                throw HealthPayloadError.negativeValue(kind: "metabolic_age")
            }
            values.append(HealthMetricValuePayload(
                kind: "metabolic_age",
                presenceStatus: "reported",
                value: String(composition!.metabolicAge!),
                unit: nil,
                calculationLocation: legacyAll.location,
                calculatorId: legacyAll.calculator,
                decoderId: legacyAll.decoder
            ))
        } else {
            values.append(nonReported(kind: "metabolic_age", presence: metabolicPresence, stamps: legacyAll))
        }

        // Legacy instant comes from the stored (whole-second) date;
        // local/tz/offset/slot were never recorded and stay null.
        let instant = MeasuredTimeFields.capture(from: measurement.date, timeZone: TimeZone(secondsFromGMT: 0)!).instant

        return HealthEventPayload(
            contractVersion: HealthContract.version,
            eventId: measurement.id.uuidString,
            measuredInstant: instant,
            measuredLocal: nil,
            measuredTimezone: nil,
            measuredOffsetSeconds: nil,
            clientCreatedAt: nil,
            deviceSlot: nil,
            deviceClassReported: variant,
            // All-null snapshot: server disposition `missing`, inputs
            // never backfilled from today's profile.
            profileSnapshot: HealthProfileSnapshotPayload(),
            values: values,
            extensions: nil
        )
    }

    // MARK: - Helpers

    /// Mirrors the server decimal grammar (normalize.go): optional
    /// `-`, digits, optional `.` + digits. No exponent/inf/nan.
    static func passesServerDecimalGrammar(_ text: String) -> Bool {
        var rest = Substring(text)
        if rest.hasPrefix("-") { rest = rest.dropFirst() }
        guard !rest.isEmpty else { return false }
        let parts = rest.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 1 || parts.count == 2 else { return false }
        func allDigits(_ part: Substring) -> Bool {
            !part.isEmpty && part.allSatisfy { $0 >= "0" && $0 <= "9" }
        }
        guard allDigits(parts[0]) else { return false }
        return parts.count == 1 || allDigits(parts[1])
    }

    static func isNegativeNonzeroDecimal(_ text: String) -> Bool {
        text.hasPrefix("-") && text.dropFirst().contains { $0 >= "1" && $0 <= "9" }
    }

    private static func validateCaptureTimestamps(_ capture: HealthCaptureMetadata) throws {
        guard MeasuredTimeFields.parsesAsInstant(capture.measuredInstant),
              MeasuredTimeFields.parsesAsLocal(capture.measuredLocal),
              (-43200...50400).contains(capture.measuredOffsetSeconds)
        else { throw HealthPayloadError.invalidTimestampFields }
        if let timezone = capture.measuredTimezone {
            guard timezone == "UTC" || timezone.contains("/") else {
                throw HealthPayloadError.invalidTimestampFields
            }
        }
    }

    private static func nonReported(kind: String, presence: String, stamps: Stamps) -> HealthMetricValuePayload {
        HealthMetricValuePayload(
            kind: kind,
            presenceStatus: presence,
            value: nil,
            unit: nil,
            calculationLocation: stamps.location,
            calculatorId: stamps.calculator,
            decoderId: stamps.decoder
        )
    }

    private static func compositionFloat(_ kind: String, _ composition: OkOkComposition?) -> Float? {
        guard let composition else { return nil }
        switch kind {
        case "body_fat_percent": return composition.bodyFatPercent
        case "water_percent": return composition.waterPercent
        case "muscle_percent": return composition.musclePercent
        case "protein_percent": return composition.proteinPercent
        case "bone_mass": return composition.boneKg
        case "lean_body_mass": return composition.lbmKg
        case "basal_metabolic_rate": return composition.bmrKcal
        case "visceral_fat_index": return composition.visceralFat
        default: return nil
        }
    }

    private static func compositionValuePresent(_ kind: String, _ composition: OkOkComposition?) -> Bool {
        if kind == "metabolic_age" { return composition?.metabolicAge != nil }
        return compositionFloat(kind, composition) != nil
    }
}
