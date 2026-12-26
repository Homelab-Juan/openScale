import Foundation
import OkOkCore

/// Apple Health write-access state, mirrored from
/// `HKAuthorizationStatus` so the app model and UI never depend on
/// HealthKit types directly.
enum AppleHealthShareStatus: Equatable, Sendable {
    /// HealthKit unavailable on this device (`isHealthDataAvailable()`
    /// is false), or no determinable type exists.
    case unavailable
    /// The user has not been asked yet.
    case notDetermined
    /// The user granted write (share) access.
    case authorized
    /// The user denied write (share) access.
    case denied
}

enum AppleHealthServiceError: Error {
    case healthDataUnavailable
    case unsupportedMetric
    case saveFailed
}

#if canImport(HealthKit)
import HealthKit

/// Thin HealthKit adapter: availability, share-only authorization,
/// and sample saving. All mapping/ledger logic lives in OkOkCore;
/// this type only translates specs to `HKQuantitySample`s.
///
/// A fresh `HKHealthStore` is created per call so the service stays
/// a value type and no non-Sendable store is ever shared or stored.
struct AppleHealthService {

    static var isAvailable: Bool {
        HKHealthStore.isHealthDataAvailable()
    }

    /// Current share status for the primary type (body mass). With
    /// write-only requests this reflects the user's share decision;
    /// reading it never reads health data.
    func shareStatus() -> AppleHealthShareStatus {
        guard Self.isAvailable,
              let type = HKObjectType.quantityType(forIdentifier: .bodyMass)
        else { return .unavailable }
        switch HKHealthStore().authorizationStatus(for: type) {
        case .sharingAuthorized:
            return .authorized
        case .sharingDenied:
            return .denied
        case .notDetermined:
            return .notDetermined
        @unknown default:
            return .notDetermined
        }
    }

    /// Ask for **write-only** access to the mapped metrics. Nothing
    /// is ever requested for reading (`read: []`): deletion uses
    /// `deleteObjects(of:predicate:)` with an external-UUID metadata
    /// predicate, which removes only samples this app previously
    /// saved and does not require read authorization. Requesting read
    /// here crashes on iOS unless `NSHealthShareUsageDescription` is
    /// present in the executing app's Info.plist (observed inside
    /// LiveContainer), and is unnecessary privilege.
    /// Returns the resulting share status (the completion's
    /// `success` only means the prompt finished).
    func requestAuthorization() async -> AppleHealthShareStatus {
        guard Self.isAvailable else { return .unavailable }
        let types = Set(
            AppleHealthMetric.allCases.compactMap {
                HKObjectType.quantityType(forIdentifier: $0.identifier)
            })
        guard !types.isEmpty else { return .unavailable }

        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            HKHealthStore().requestAuthorization(toShare: types, read: []) { _, _ in
                continuation.resume()
            }
        }
        return shareStatus()
    }

    /// Delete this app's samples for one measurement, matched by
    /// the `HKMetadataKeyExternalUUID` written at export time.
    /// Returns the total number of samples deleted across metrics.
    /// HealthKit only deletes objects this app previously saved.
    func deleteSamples(externalUUID: String, metrics: [AppleHealthMetric]) async throws -> Int {
        guard Self.isAvailable else { throw AppleHealthServiceError.healthDataUnavailable }
        var total = 0
        for metric in metrics {
            guard let type = HKObjectType.quantityType(forIdentifier: metric.identifier)
            else { throw AppleHealthServiceError.unsupportedMetric }
            let predicate = HKQuery.predicateForObjects(
                withMetadataKey: HKMetadataKeyExternalUUID,
                allowedValues: [externalUUID])
            total += try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Int, Error>) in
                HKHealthStore().deleteObjects(of: type, predicate: predicate) { success, deletedCount, error in
                    if let error {
                        continuation.resume(throwing: error)
                    } else if success {
                        continuation.resume(returning: deletedCount)
                    } else {
                        continuation.resume(throwing: AppleHealthServiceError.saveFailed)
                    }
                }
            }
        }
        return total
    }

    /// Save all specs as quantity samples in one batch. Each sample
    /// carries the measurement's original date (start == end), the
    /// app as its (automatic) source, and the sync metadata that
    /// prevents duplicate samples on retry: an equal-version
    /// `HKMetadataKeySyncIdentifier` never replaces/duplicates the
    /// existing sample.
    func save(_ specs: [AppleHealthSampleSpec]) async throws {
        guard Self.isAvailable else { throw AppleHealthServiceError.healthDataUnavailable }
        guard !specs.isEmpty else { return }
        let samples = try specs.map { spec -> HKQuantitySample in
            guard let type = HKObjectType.quantityType(forIdentifier: spec.metric.identifier)
            else { throw AppleHealthServiceError.unsupportedMetric }
            let quantity = HKQuantity(unit: spec.unit.hkUnit, doubleValue: spec.value)
            let metadata: [String: Any] = [
                HKMetadataKeyExternalUUID: spec.externalUUID,
                HKMetadataKeySyncIdentifier: spec.syncIdentifier,
                HKMetadataKeySyncVersion: spec.syncVersion,
            ]
            return HKQuantitySample(
                type: type, quantity: quantity,
                start: spec.date, end: spec.date, metadata: metadata)
        }

        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            HKHealthStore().save(samples) { success, error in
                if let error {
                    continuation.resume(throwing: error)
                } else if success {
                    continuation.resume()
                } else {
                    continuation.resume(throwing: AppleHealthServiceError.saveFailed)
                }
            }
        }
    }
}

private extension AppleHealthMetric {
    var identifier: HKQuantityTypeIdentifier {
        switch self {
        case .bodyMass: return .bodyMass
        case .bodyFatPercentage: return .bodyFatPercentage
        case .leanBodyMass: return .leanBodyMass
        }
    }
}

private extension AppleHealthUnit {
    var hkUnit: HKUnit {
        switch self {
        case .kilogram: return .gramUnit(with: .kilo)
        case .percentFraction: return .percent()
        }
    }
}
#else
/// Non-HealthKit platforms (e.g. Linux host builds): same API,
/// always unavailable. Keeps `AppModel` free of conditional call
/// sites; the SwiftUI app only ships to platforms with HealthKit.
struct AppleHealthService {
    static var isAvailable: Bool { false }

    func shareStatus() -> AppleHealthShareStatus { .unavailable }

    func requestAuthorization() async -> AppleHealthShareStatus { .unavailable }

    func save(_ specs: [AppleHealthSampleSpec]) async throws {
        throw AppleHealthServiceError.healthDataUnavailable
    }

    func deleteSamples(externalUUID: String, metrics: [AppleHealthMetric]) async throws -> Int {
        throw AppleHealthServiceError.healthDataUnavailable
    }
}
#endif
