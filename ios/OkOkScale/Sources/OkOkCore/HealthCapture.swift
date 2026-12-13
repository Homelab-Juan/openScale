import Foundation

/// Wire tokens for `profileConfigStatus` (Recuerdos frozen contract,
/// ADR 0014 D2.5). New-contract snapshots must carry
/// `user_configured` or `app_default_fabricated` — the server rejects
/// `unknown_legacy` on stamped events, so that case exists only as a
/// local classification / legacy-epoch label and is never stamped on
/// a new measurement (see `ProfileProvenance`).
public enum ProfileConfigStatus: String, Codable, Equatable, Sendable {
    case userConfigured = "user_configured"
    case appDefaultFabricated = "app_default_fabricated"
    case unknownLegacy = "unknown_legacy"
}

/// Immutable copy of the profile context used to calculate one
/// measurement, captured at finalization (M10.7 Slice B). Field
/// spellings mirror the Recuerdos `HealthProfileSnapshotInput` DTO so
/// the payload builder is a verbatim copy. Height travels as a
/// `String(describing:)` decimal string (R-2 formatter rule, same as
/// every other Float-origin wire value).
public struct HealthProfileSnapshot: Codable, Equatable, Sendable {
    public static let sexMale = "male"
    public static let sexFemale = "female"
    public static let sexEncodingBoolIsMaleV1 = "bool_isMale_v1"
    public static let heightUnitCm = "cm"

    public var ageYears: Int
    public var sexCategory: String
    public var sexEncoding: String
    public var heightValue: String
    public var heightUnit: String
    public var profileConfigStatus: ProfileConfigStatus
    /// Explicitly-set display-unit raw value ("kg"/"lb"), or nil when
    /// the preference was never set (U-56 set-vs-unset rule: a kg
    /// fallback is not an explicit user choice).
    public var unitPreferencesReported: String?

    public init(
        ageYears: Int,
        sexCategory: String,
        sexEncoding: String,
        heightValue: String,
        heightUnit: String,
        profileConfigStatus: ProfileConfigStatus,
        unitPreferencesReported: String? = nil
    ) {
        self.ageYears = ageYears
        self.sexCategory = sexCategory
        self.sexEncoding = sexEncoding
        self.heightValue = heightValue
        self.heightUnit = heightUnit
        self.profileConfigStatus = profileConfigStatus
        self.unitPreferencesReported = unitPreferencesReported
    }

    /// Snapshot the exact profile used for calculation, with the
    /// approved R-3 sex tokens. `status` must describe the values
    /// actually used; callers resolve it via `ProfileProvenance`.
    public static func capture(
        profile: ScaleProfile,
        status: ProfileConfigStatus,
        unitPreferencesReported: String?
    ) -> HealthProfileSnapshot {
        HealthProfileSnapshot(
            ageYears: profile.age,
            sexCategory: profile.isMale ? sexMale : sexFemale,
            sexEncoding: sexEncodingBoolIsMaleV1,
            heightValue: String(describing: profile.heightCm),
            heightUnit: heightUnitCm,
            profileConfigStatus: status,
            unitPreferencesReported: unitPreferencesReported
        )
    }
}

/// Immutable capture-time metadata for one measurement (M10.7
/// Slices B–E). Created once at finalization and persisted beside
/// the measurement; the future outbox (M10.8) builds the Health
/// payload from this record verbatim instead of reconstructing
/// historical facts from the truncated `.iso8601` history date.
///
/// Legacy measurements carry `capture == nil`: absent is the only
/// honest legacy representation — snapshots, stamps, slots and
/// source units are never fabricated for them.
public struct HealthCaptureMetadata: Codable, Equatable, Sendable {
    public var profileSnapshot: HealthProfileSnapshot?
    /// Opaque device-slot UUID string paired with Recuerdos.
    public var deviceSlot: String?
    /// Unit the scale frame reported, when it reported one.
    public var sourceWeightUnit: SourceWeightUnit?
    /// UTC RFC 3339 instant from the single captured `Date`,
    /// millisecond precision, `Z` suffix (e.g. `2026-01-15T07:30:00.123Z`).
    public var measuredInstant: String
    /// Local wall-clock text `YYYY-MM-DDTHH:mm:ss.SSS` — no zone,
    /// no `Z`, no embedded offset (pinned grammar, Slice E).
    public var measuredLocal: String
    /// IANA timezone identifier, or nil when the device identifier
    /// is not an IANA slash/UTC name the server accepts.
    public var measuredTimezone: String?
    /// UTC offset of the local wall time at capture, in seconds.
    public var measuredOffsetSeconds: Int
    /// Opaque owner scope active at finalization (M10.8 Slice C),
    /// or nil when the device was unpaired/unverified at capture.
    /// Immutable local synchronization metadata: bound to this
    /// measurement forever, never transmitted in the ingestion body,
    /// never reassigned. Captures without a scope (unpaired at the
    /// time, or pre-M10.8 records) stay local-only — they are never
    /// adopted by a later pairing.
    public var ownerScope: String?

    public init(
        profileSnapshot: HealthProfileSnapshot?,
        deviceSlot: String?,
        sourceWeightUnit: SourceWeightUnit?,
        measuredInstant: String,
        measuredLocal: String,
        measuredTimezone: String?,
        measuredOffsetSeconds: Int,
        ownerScope: String? = nil
    ) {
        self.profileSnapshot = profileSnapshot
        self.deviceSlot = deviceSlot
        self.sourceWeightUnit = sourceWeightUnit
        self.measuredInstant = measuredInstant
        self.measuredLocal = measuredLocal
        self.measuredTimezone = measuredTimezone
        self.measuredOffsetSeconds = measuredOffsetSeconds
        self.ownerScope = ownerScope
    }

    /// Build capture metadata from the one captured instant. Every
    /// field derives from the same `Date` and explicit `timeZone`;
    /// DST gaps/folds are preserved verbatim (no on-device shifting
    /// or repair — the server applies the frozen derivation rules).
    public static func capture(
        profileSnapshot: HealthProfileSnapshot?,
        deviceSlot: String?,
        sourceWeightUnit: SourceWeightUnit?,
        from date: Date,
        timeZone: TimeZone,
        ownerScope: String? = nil
    ) -> HealthCaptureMetadata {
        let fields = MeasuredTimeFields.capture(from: date, timeZone: timeZone)
        return HealthCaptureMetadata(
            profileSnapshot: profileSnapshot,
            deviceSlot: deviceSlot,
            sourceWeightUnit: sourceWeightUnit,
            measuredInstant: fields.instant,
            measuredLocal: fields.local,
            measuredTimezone: fields.timezone,
            measuredOffsetSeconds: fields.offsetSeconds,
            ownerScope: ownerScope
        )
    }
}

/// The four server timestamp fields derived from one captured
/// instant. Grammar is pinned (Slice E):
///
/// - `instant`: `yyyy-MM-dd'T'HH:mm:ss.SSS'Z'` in GMT.
/// - `local`: `yyyy-MM-dd'T'HH:mm:ss.SSS` in the capture timezone.
/// - Fixed millisecond precision in both, matching the server
///   validator's accepted local layouts and RFC 3339 instant parse.
/// - POSIX locale + Gregorian calendar + explicit timezones only;
///   never device-locale formatting.
public struct MeasuredTimeFields: Equatable, Sendable {
    public var instant: String
    public var local: String
    public var timezone: String?
    public var offsetSeconds: Int

    public init(instant: String, local: String, timezone: String?, offsetSeconds: Int) {
        self.instant = instant
        self.local = local
        self.timezone = timezone
        self.offsetSeconds = offsetSeconds
    }

    private static let localPattern = "yyyy-MM-dd'T'HH:mm:ss.SSS"
    private static let instantPattern = "yyyy-MM-dd'T'HH:mm:ss.SSS'Z'"

    private static func formatter(pattern: String, timeZone: TimeZone) -> DateFormatter {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.timeZone = timeZone
        formatter.dateFormat = pattern
        return formatter
    }

    /// Calendar-validity checks mirroring the server parsers, for
    /// fail-closed payload validation of captured strings.
    static func parsesAsInstant(_ text: String) -> Bool {
        formatter(pattern: instantPattern, timeZone: TimeZone(secondsFromGMT: 0)!).date(from: text) != nil
    }

    static func parsesAsLocal(_ text: String) -> Bool {
        formatter(pattern: localPattern, timeZone: TimeZone(secondsFromGMT: 0)!).date(from: text) != nil
    }

    public static func capture(from date: Date, timeZone: TimeZone) -> MeasuredTimeFields {
        let gmt = TimeZone(secondsFromGMT: 0)!
        let instant = formatter(pattern: instantPattern, timeZone: gmt).string(from: date)
        let local = formatter(pattern: localPattern, timeZone: timeZone).string(from: date)
        return MeasuredTimeFields(
            instant: instant,
            local: local,
            timezone: serverAcceptableIdentifier(timeZone.identifier),
            offsetSeconds: timeZone.secondsFromGMT(for: date)
        )
    }

    /// The server accepts IANA names only: a slash form validated
    /// against the tz database, or exactly `UTC`. Other device
    /// identifiers (abbreviations, fixed-offset labels) would be
    /// rejected even alongside a valid instant, so they are captured
    /// as unknown (nil) rather than sent — the offset still records
    /// the capture displacement.
    static func serverAcceptableIdentifier(_ identifier: String) -> String? {
        if identifier == "UTC" || identifier.contains("/") {
            return identifier
        }
        return nil
    }
}

/// Historical profile classification (Slice B), decided from the
/// persisted profile blob and the explicit configured flag:
///
/// - Missing profile key ⇒ the app used the fabricated default.
/// - Present, decodable key ⇒ the user configured the profile at
///   least once (pre-flag installs are inferred configured once and
///   the flag is persisted then).
/// - Present but invalid/unreadable key ⇒ unknown: whether the user
///   ever configured it is irrecoverable, and no value may be
///   claimed as configured.
///
/// Pure and value-free: diagnostics must never expose profile fields.
public enum ProfileProvenance {

    /// Fabricated profile the app has always fallen back to.
    public static let fabricatedDefault = ScaleProfile(age: 30, isMale: true, heightCm: 175)

    public struct Classification: Equatable, Sendable {
        /// Resolved status of the persisted profile state.
        public var status: ProfileConfigStatus
        /// Decoded profile when readable; nil means the caller must
        /// use `fabricatedDefault` for calculation.
        public var profile: ScaleProfile?
        /// True when a pre-flag install's valid profile was inferred
        /// configured and the explicit flag should now be persisted.
        public var shouldPersistConfiguredFlag: Bool

        public init(status: ProfileConfigStatus, profile: ScaleProfile?, shouldPersistConfiguredFlag: Bool) {
            self.status = status
            self.profile = profile
            self.shouldPersistConfiguredFlag = shouldPersistConfiguredFlag
        }
    }

    public static func classify(profileData: Data?, configuredFlag: Bool?) -> Classification {
        // A decodable blob is evidence of configuration regardless
        // of the flag: no writer persists `false`, so the flag only
        // ever confirms (or migrates) that evidence.
        let decoded = profileData.flatMap { try? JSONDecoder().decode(ScaleProfile.self, from: $0) }
        if let decoded {
            return Classification(
                status: .userConfigured,
                profile: decoded,
                shouldPersistConfiguredFlag: configuredFlag != true
            )
        }
        if profileData == nil {
            return Classification(status: .appDefaultFabricated, profile: nil, shouldPersistConfiguredFlag: false)
        }
        // Present but unreadable (including a persisted configured
        // flag whose profile blob was lost): historical intent is
        // unknown; calculation falls back to the fabricated default.
        return Classification(status: .unknownLegacy, profile: nil, shouldPersistConfiguredFlag: false)
    }

    /// Wire status for a NEW measurement's snapshot. Only the two
    /// contract tokens are stampable on new-contract events:
    /// configured values stamp `user_configured`; every fallback
    /// path (never set, or unreadable-then-defaulted) used the
    /// fabricated default values for calculation, so it stamps
    /// `app_default_fabricated` — a statement about the values
    /// actually used, never a claim that the user configured them.
    /// `unknownLegacy` is thereby confined to local classification
    /// and legacy history, never to a new snapshot.
    public static func snapshotStatus(isConfigured: Bool) -> ProfileConfigStatus {
        isConfigured ? .userConfigured : .appDefaultFabricated
    }

    /// U-56 set-vs-unset rule for the display-unit preference: the
    /// raw value is reported only when explicitly persisted and
    /// valid; unset/invalid falls back to kg for display but must
    /// not be misrepresented as an explicit choice.
    public static func unitPreferencesReported(fromPersistedRawValue raw: String?) -> String? {
        guard let raw, raw == "kg" || raw == "lb" else { return nil }
        return raw
    }
}
