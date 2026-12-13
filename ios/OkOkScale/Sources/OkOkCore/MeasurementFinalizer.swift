import Foundation

/// Everything needed to freeze one measurement's provenance at
/// finalization time. Values are read at the moment of the first
/// final frame; later profile/slot changes never rewrite a pending
/// or finalized measurement.
public struct CaptureContext: Equatable, Sendable {
    public var profile: ScaleProfile
    public var profileConfigStatus: ProfileConfigStatus
    public var unitPreferencesReported: String?
    public var deviceSlot: String?
    /// Verified paired owner scope at finalization (M10.8), or nil
    /// when unpaired/unverified — nil captures stay local-only.
    public var ownerScope: String?

    public init(
        profile: ScaleProfile,
        profileConfigStatus: ProfileConfigStatus,
        unitPreferencesReported: String? = nil,
        deviceSlot: String? = nil,
        ownerScope: String? = nil
    ) {
        self.profile = profile
        self.profileConfigStatus = profileConfigStatus
        self.unitPreferencesReported = unitPreferencesReported
        self.deviceSlot = deviceSlot
        self.ownerScope = ownerScope
    }
}

public enum FinalizeOutcome: Equatable, Sendable {
    /// Measurement created and committed; scanner should stop.
    case finalized(OkOkMeasurement)
    /// Commit threw. The pending measurement (same UUID) is retained
    /// for retry by a later final callback in the same session; it
    /// was NOT published as saved.
    case persistenceFailed(OkOkMeasurement)
    /// This session already produced its one measurement.
    case alreadyFinalized(measurementID: UUID)
    case ignoredNotFinal
    case ignoredStaleSession
    case ignoredOutOfRangeWeight
}

/// Exactly-once measurement finalization per intentional scan
/// session (M10.7 Slice A).
///
/// The BLE scanner may deliver the scale's final frame repeatedly
/// within one session; those repeats must not mint duplicates. This
/// latch therefore owns the whole finalization — composition,
/// capture metadata, UUID minting and the persistence commit — not
/// merely scanner stop. Semantics are per intentional session (the
/// mission's definition): an explicit stop/start is a new weigh-in
/// attempt, and if the scale still broadcasts its settled frame the
/// new session finalizes it as a new measurement. That cannot
/// duplicate server-side: an abandoned pending measurement was
/// never persisted, and only persisted measurements ever upload.
///
/// - `beginSession()` (explicit scan start) resets the latch and
///   returns the session token every callback must present. Delayed
///   callbacks carrying an older token are ignored as stale.
/// - The first in-range final frame mints the measurement UUID
///   exactly once and attempts the injected commit. Success latches
///   the session: further finals are `alreadyFinalized`.
/// - On commit failure the pending measurement is retained and a
///   later final callback in the same session retries the commit
///   with the same UUID and the same immutable capture — a second
///   UUID is never minted for a retry. Retries ignore the new
///   reading/context; the first settled frame stays authoritative.
/// - Beginning a new session abandons any uncommitted pending
///   measurement (it was never persisted or published, so no
///   identity existed anywhere) and allows a fresh weigh-in.
///
/// Thread-safe: racing final callbacks serialize on the lock, so
/// concurrent finals commit exactly once.
public final class MeasurementFinalizer: @unchecked Sendable {
    public typealias Commit = (OkOkMeasurement) throws -> Void

    private let commit: Commit
    private let now: () -> Date
    private let timeZone: () -> TimeZone

    private let lock = NSLock()
    private var activeSession: UUID?
    private var finalizedID: UUID?
    private var pending: OkOkMeasurement?

    public init(
        commit: @escaping Commit,
        now: @escaping () -> Date = { Date() },
        timeZone: @escaping () -> TimeZone = { TimeZone.current }
    ) {
        self.commit = commit
        self.now = now
        self.timeZone = timeZone
    }

    /// Start a new intentional scan session, resetting the latch.
    @discardableResult
    public func beginSession() -> UUID {
        lock.lock()
        defer { lock.unlock() }
        let token = UUID()
        activeSession = token
        finalizedID = nil
        pending = nil
        return token
    }

    /// Attempt to finalize one reading under `session`.
    public func finalize(
        reading: OkOkReading,
        session: UUID,
        context: CaptureContext
    ) -> FinalizeOutcome {
        lock.lock()
        defer { lock.unlock() }

        guard session == activeSession else { return .ignoredStaleSession }
        guard reading.isFinal else { return .ignoredNotFinal }
        if let finalizedID { return .alreadyFinalized(measurementID: finalizedID) }

        // Retry path: same pending measurement, same UUID, same capture.
        if let pending {
            do {
                try commit(pending)
                finalizedID = pending.id
                self.pending = nil
                return .finalized(pending)
            } catch {
                return .persistenceFailed(pending)
            }
        }

        // Save gate (unchanged from the app): implausible weights do
        // not claim the latch; a later in-range final may still land.
        guard reading.weightKg.isFinite, (5...400).contains(reading.weightKg) else {
            return .ignoredOutOfRangeWeight
        }

        let composition = OkOkComposition.compute(reading: reading, profile: context.profile)
        let date = now()
        let snapshot = HealthProfileSnapshot.capture(
            profile: context.profile,
            status: context.profileConfigStatus,
            unitPreferencesReported: context.unitPreferencesReported
        )
        let capture = HealthCaptureMetadata.capture(
            profileSnapshot: snapshot,
            deviceSlot: context.deviceSlot,
            sourceWeightUnit: reading.sourceUnit,
            from: date,
            timeZone: timeZone(),
            ownerScope: context.ownerScope
        )
        let measurement = OkOkMeasurement(
            id: UUID(),
            date: date,
            reading: reading,
            composition: composition,
            capture: capture
        )
        pending = measurement
        do {
            try commit(measurement)
            finalizedID = measurement.id
            pending = nil
            return .finalized(measurement)
        } catch {
            return .persistenceFailed(measurement)
        }
    }
}
