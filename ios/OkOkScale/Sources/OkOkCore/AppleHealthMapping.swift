import Foundation

/// Pure measurement → Apple Health (HealthKit) mapping.
///
/// Deliberately separate from the Recuerdos server integration
/// (`HealthCapture`/`HealthPayload`/`HealthSync`): this file knows
/// nothing about the network, and the Recuerdos files know nothing
/// about HealthKit. Everything here is value-type Foundation code so
/// the mapping and the export ledger are fully testable with
/// `swift test` on Linux; the HealthKit framework itself is only
/// touched in the app target (`AppleHealthService`).
///
/// Supported metrics, each verified against
/// `HKQuantityTypeIdentifier` and the `HKUnit` families:
///
/// - `bodyMass` — mass units; canonical value in kilograms.
/// - `bodyFatPercentage` — percent units. `HKUnit.percentUnit` is
///   documented as "% (0.0 - 1.0)", i.e. a fraction: a composition
///   value of 21.5 (percent points, the `OkOkV2Lib` scale) must be
///   written as `0.215`, never as `21.5`.
/// - `leanBodyMass` — mass units; canonical value in kilograms.
///
/// Bone mass is intentionally absent: HealthKit has no standard
/// quantity type for it (the body-measurements group is height,
/// bodyMass, bodyMassIndex, leanBodyMass, bodyFatPercentage,
/// waistCircumference), and no identifier is invented for it.

/// One mappable HealthKit quantity metric. Raw values are the
/// HealthKit identifier names, used for stable sync identifiers.
public enum AppleHealthMetric: String, CaseIterable, Codable, Equatable, Sendable {
    case bodyMass
    case bodyFatPercentage
    case leanBodyMass
}

/// Canonical unit a spec value is expressed in before it reaches
/// `HKQuantity`. Masses are kilograms; the percentage is a fraction
/// in `0...1` (see `AppleHealthMetric` notes above).
public enum AppleHealthUnit: String, Codable, Equatable, Sendable {
    case kilogram
    case percentFraction
}

/// One HealthKit quantity sample to write for one measurement.
/// `value` is canonical (kg, or fraction for percent); converting
/// it to an `HKQuantity` is the app target's job.
public struct AppleHealthSampleSpec: Equatable, Sendable {
    public var metric: AppleHealthMetric
    public var value: Double
    public var unit: AppleHealthUnit
    /// The measurement's original captured instant — never the
    /// export time.
    public var date: Date
    public var measurementID: UUID
    /// Value for `HKMetadataKeyExternalUUID`: the measurement UUID.
    public var externalUUID: String
    /// Value for `HKMetadataKeySyncIdentifier`. Stable per
    /// (measurement, metric): HealthKit replaces an existing sample
    /// with the same sync identifier only for a *greater* sync
    /// version, so an equal-version retry can never duplicate.
    public var syncIdentifier: String
    /// Value for `HKMetadataKeySyncVersion`. Constant for a given
    /// measurement+metric; see `syncIdentifier`.
    public var syncVersion: Int

    public init(
        metric: AppleHealthMetric,
        value: Double,
        unit: AppleHealthUnit,
        date: Date,
        measurementID: UUID,
        syncVersion: Int = AppleHealthMapping.syncVersion
    ) {
        self.metric = metric
        self.value = value
        self.unit = unit
        self.date = date
        self.measurementID = measurementID
        self.externalUUID = measurementID.uuidString
        self.syncIdentifier = AppleHealthMapping.syncIdentifier(
            measurementID: measurementID, metric: metric)
        self.syncVersion = syncVersion
    }
}

public enum AppleHealthMapping {
    /// Fixed forever for a given measurement+metric. Bumping it
    /// would let a retry *replace* the earlier sample, which is
    /// exactly what duplicate protection must prevent.
    public static let syncVersion = 1

    /// Weight plausibility window, matching the finalizer's save
    /// gate (`MeasurementFinalizer`): finalized measurements always
    /// satisfy it; the mapping re-checks so a decoded record can
    /// never produce an absurd sample.
    public static let bodyMassKilogramsRange: ClosedRange<Double> = 5...400

    public static func syncIdentifier(measurementID: UUID, metric: AppleHealthMetric) -> String {
        "\(measurementID.uuidString.lowercased())|\(metric.rawValue)"
    }

    /// Map one finalized measurement to its HealthKit sample specs.
    ///
    /// Pure and total: implausible or inconsistent fields are
    /// dropped per-metric (never fabricated, never clamped into
    /// existence), and bone mass is never mapped. Callers must only
    /// pass measurements that `MeasurementFinalizer` has committed;
    /// this function cannot enforce that — the app target's wiring
    /// (export from the `.finalized` result only) does.
    public static func specs(for measurement: OkOkMeasurement) -> [AppleHealthSampleSpec] {
        let weightKg = Double(measurement.weightKg)
        // An implausible weight invalidates the whole measurement
        // for export: composition percentages were derived from it.
        // (Finalized measurements always pass the finalizer's gate;
        // this guards decoded records.)
        guard weightKg.isFinite, bodyMassKilogramsRange.contains(weightKg) else {
            return []
        }
        let weightIsPlausible = true

        var specs: [AppleHealthSampleSpec] = [
            AppleHealthSampleSpec(
                metric: .bodyMass, value: weightKg, unit: .kilogram,
                date: measurement.date, measurementID: measurement.id)
        ]

        if let composition = measurement.composition {
            if let bodyFatPercent = composition.bodyFatPercent {
                let percentPoints = Double(bodyFatPercent)
                // Percent points → fraction for HKUnit.percent().
                if percentPoints.isFinite, percentPoints > 0, percentPoints <= 100 {
                    specs.append(AppleHealthSampleSpec(
                        metric: .bodyFatPercentage, value: percentPoints / 100,
                        unit: .percentFraction,
                        date: measurement.date, measurementID: measurement.id))
                }
            }
            if let lbmKg = composition.lbmKg {
                let lean = Double(lbmKg)
                // Lean mass cannot exceed total mass; an inconsistent
                // value is dropped rather than written.
                if lean.isFinite, lean > 0, weightIsPlausible, lean <= weightKg {
                    specs.append(AppleHealthSampleSpec(
                        metric: .leanBodyMass, value: lean, unit: .kilogram,
                        date: measurement.date, measurementID: measurement.id))
                }
            }
            // boneKg: no standard HealthKit type — intentionally not mapped.
        }

        return specs
    }
}

/// Durable record of which (measurement, metric) samples were
/// already handed to HealthKit successfully. The app target
/// persists `exportedKeys` (UserDefaults); this type owns the
/// key format and the pending-filter logic so both are testable.
///
/// Two layers of duplicate protection stack:
/// 1. This ledger: a retry after a successful save is filtered out
///    locally before HealthKit is touched.
/// 2. HealthKit sync metadata (equal-version sync identifier):
///    even if the ledger is lost (e.g. reinstall), a re-export of
///    the same measurement+metric does not create a second sample.
public struct AppleHealthExportLedger: Equatable, Sendable {
    public private(set) var exportedKeys: Set<String>

    public init(exportedKeys: [String] = []) {
        self.exportedKeys = Set(exportedKeys)
    }

    public init(exportedKeys: Set<String>) {
        self.exportedKeys = exportedKeys
    }

    public static func key(measurementID: UUID, metric: AppleHealthMetric) -> String {
        AppleHealthMapping.syncIdentifier(measurementID: measurementID, metric: metric)
    }

    public func contains(measurementID: UUID, metric: AppleHealthMetric) -> Bool {
        exportedKeys.contains(Self.key(measurementID: measurementID, metric: metric))
    }

    public func contains(_ spec: AppleHealthSampleSpec) -> Bool {
        contains(measurementID: spec.measurementID, metric: spec.metric)
    }

    /// True when any metric for this measurement is recorded.
    public func contains(measurementID: UUID) -> Bool {
        AppleHealthMetric.allCases.contains { contains(measurementID: measurementID, metric: $0) }
    }

    /// Forget every metric for one measurement (after its samples
    /// were deleted from HealthKit, or its local row is deleted
    /// without any export). Other measurements are untouched.
    public mutating func removeAll(measurementID: UUID) {
        for metric in AppleHealthMetric.allCases {
            exportedKeys.remove(Self.key(measurementID: measurementID, metric: metric))
        }
    }

    /// Record a successful export. Idempotent: marking twice is a
    /// no-op, because a partially-failed batch may be retried.
    public mutating func markExported(_ spec: AppleHealthSampleSpec) {
        exportedKeys.insert(Self.key(measurementID: spec.measurementID, metric: spec.metric))
    }

    public mutating func markExported(_ specs: [AppleHealthSampleSpec]) {
        for spec in specs { markExported(spec) }
    }

    /// Specs not yet known-exported, in mapping order.
    public func pendingSpecs(from specs: [AppleHealthSampleSpec]) -> [AppleHealthSampleSpec] {
        specs.filter { !contains($0) }
    }

    public func pendingSpecs(for measurement: OkOkMeasurement) -> [AppleHealthSampleSpec] {
        pendingSpecs(from: AppleHealthMapping.specs(for: measurement))
    }

    /// Sorted keys for persistence.
    public var persistedKeys: [String] { exportedKeys.sorted() }
}
