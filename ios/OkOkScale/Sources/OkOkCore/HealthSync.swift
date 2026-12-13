import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// Queue-before-send orchestration, crash reconciliation, and the
/// single-flight upload sender (M10.8 Slices E+F).
///
/// Order for every measurement: history commit (finalizer) →
/// payload built once from immutable capture metadata → durable
/// outbox enqueue → sender claim → verified acknowledgement →
/// delivered receipt. Startup reconciliation rebuilds only events
/// with no entry or receipt (crash between history and outbox),
/// deterministically, under the original event UUID; existing
/// payloads are never overwritten, and a fingerprint mismatch for
/// the same event ID fails closed (parked `contract_mismatch`).

/// Mapping from local builder failures to stable generic parked
/// categories. No measurement values are ever included.
public enum HealthBuilderFailureCategory {
    public static func category(for error: HealthPayloadError) -> String {
        switch error {
        case .missingProfileSnapshot, .unstampableProfileStatus:
            return HealthOutboxErrorCategory.provenanceIncomplete
        case .incompleteStampedValue:
            return HealthOutboxErrorCategory.unsupportedPayload
        case .nonFiniteValue, .negativeValue, .exponentDecimal, .percentOutOfRange,
             .invalidAgeYears, .invalidHeightValue, .invalidProfileSnapshot, .invalidTimestampFields:
            return HealthOutboxErrorCategory.invalidCapture
        }
    }
}

public enum HealthEnqueueResult: Equatable, Sendable {
    /// Payload durably enqueued (or builder-failure parked, see below).
    case enqueued
    /// Builder could not construct a payload; a parked attention
    /// entry with a generic category was persisted instead.
    case parkedBuilderFailure(category: String)
    /// Entry already existed with identical bytes; untouched.
    case alreadyQueued
    /// Terminal receipt exists; never re-enqueued.
    case alreadyReceipted
    /// Same event ID produced different bytes; existing entry
    /// parked fail-closed, never overwritten.
    case collisionParked
    /// No capture owner scope (legacy or unpaired): local-only.
    case skippedUnscoped
}

public struct HealthReconcileSummary: Equatable, Sendable {
    public var enqueued = 0
    public var parkedBuilderFailures = 0
    public var alreadyPresent = 0
    public var collisions = 0
    public var skippedUnscoped = 0

    public init() {}
}

/// Builds payloads once and durably enqueues them; reconciles
/// history against the outbox after crashes.
public struct HealthOutboxReconciler {
    public let outbox: HealthOutboxStore

    public init(outbox: HealthOutboxStore) {
        self.outbox = outbox
    }

    /// Enqueue one finalized measurement if eligible. Pure
    /// ordering: history must already be committed by the caller.
    public func enqueue(_ measurement: OkOkMeasurement, atMs: Int64) throws -> HealthEnqueueResult {
        guard let capture = measurement.capture, let ownerScope = capture.ownerScope, !ownerScope.isEmpty else {
            return .skippedUnscoped
        }
        let eventId = measurement.id.uuidString
        let snapshot = try outbox.load()
        if let receipt = snapshot.receipt(eventId: eventId) {
            // A receipt under a different scope for the same event
            // ID is a collision to report, never a silent no-op:
            // the captured measurement must not be attributed to
            // the receipt's owner (scope is not in the payload).
            return receipt.ownerScope == ownerScope ? .alreadyReceipted : .collisionParked
        }

        // Build deterministically from immutable capture metadata
        // (never current profile/settings). clientCreatedAt is the
        // captured instant (builder-pinned), never upload time.
        let built: Result<String, HealthPayloadError>
        do {
            let payload = try HealthPayloadBuilder.build(measurement: measurement)
            built = .success(String(decoding: try payload.encodedJSON(), as: UTF8.self))
        } catch let error as HealthPayloadError {
            built = .failure(error)
        } catch {
            built = .failure(.invalidTimestampFields)
        }

        if let existing = snapshot.entry(eventId: eventId) {
            if existing.ownerScope != ownerScope {
                // Same event ID captured under a different scope
                // than the queued entry: fail closed. The existing
                // entry is parked for owner action, never sent
                // under the capture's scope by attribution drift.
                try outbox.markParked(eventId: eventId, category: HealthOutboxErrorCategory.contractMismatch)
                return .collisionParked
            }
            if existing.state == .parked {
                // Attention already recorded (builder failure or
                // permanent rejection): reconciliation never
                // re-decides a parked entry or overwrites its
                // category. Owner discard is the only way out.
                return .alreadyQueued
            }
            // Never overwrite an enqueued payload. Verify the
            // deterministic rebuild matches byte-for-byte; a
            // mismatch (or now-unbuildable) parks fail-closed.
            switch built {
            case .success(let payloadJSON) where existing.payloadJSON == payloadJSON:
                return .alreadyQueued
            case .success, .failure:
                try outbox.markParked(eventId: eventId, category: HealthOutboxErrorCategory.contractMismatch)
                return .collisionParked
            }
        }

        switch built {
        case .failure(let error):
            let category = HealthBuilderFailureCategory.category(for: error)
            let outcome = try outbox.enqueueParked(
                eventId: eventId, ownerScope: ownerScope, category: category, createdAtMs: atMs)
            return outcome == .enqueued ? .parkedBuilderFailure(category: category) : .alreadyQueued
        case .success(let payloadJSON):
            let outcome = try outbox.enqueue(
                eventId: eventId, ownerScope: ownerScope, payloadJSON: payloadJSON, createdAtMs: atMs)
            switch outcome {
            case .enqueued:
                return .enqueued
            case .alreadyQueuedSamePayload:
                return .alreadyQueued
            case .alreadyReceipted:
                return .alreadyReceipted
            case .collision:
                try outbox.markParked(eventId: eventId, category: HealthOutboxErrorCategory.contractMismatch)
                return .collisionParked
            }
        }
    }

    /// Startup reconciliation: every eligible capture with no
    /// entry/receipt gets its deterministic payload enqueued (or a
    /// parked builder-failure record); legacy/unscoped captures
    /// are skipped untouched. Oldest first so queue sequence
    /// follows measurement creation order. Throws only on outbox
    /// I/O failure (e.g. corrupt queue) — builder failures park.
    @discardableResult
    public func reconcile(measurements: [OkOkMeasurement], atMs: Int64) throws -> HealthReconcileSummary {
        var summary = HealthReconcileSummary()
        let ordered = measurements.sorted { a, b in
            if a.date != b.date { return a.date < b.date }
            return a.id.uuidString < b.id.uuidString
        }
        for measurement in ordered {
            switch try enqueue(measurement, atMs: atMs) {
            case .enqueued: summary.enqueued += 1
            case .parkedBuilderFailure: summary.parkedBuilderFailures += 1
            case .alreadyQueued, .alreadyReceipted: summary.alreadyPresent += 1
            case .collisionParked: summary.collisions += 1
            case .skippedUnscoped: summary.skippedUnscoped += 1
            }
        }
        return summary
    }
}

/// Per-measurement sync status for the History list, derived from
/// capture metadata + outbox state. Local persistence is never
/// presented as server acceptance.
public enum MeasurementSyncStatus: Equatable, Sendable {
    /// Legacy record (no capture metadata): local only, by design.
    case legacyLocalOnly
    /// Captured while unpaired/unverified: local only until a
    /// manual future flow (never auto-claimed by later pairing).
    case localOnlyNotLinked
    case waiting
    case retryScheduled
    case syncing
    case synced
    case authenticationPaused
    /// Parked with its generic category (no values).
    case parked(category: String?)
    case discarded

    public var displayText: String {
        switch self {
        case .legacyLocalOnly:
            return "Saved locally"
        case .localOnlyNotLinked:
            return "Saved locally — not linked to a Recuerdos account"
        case .waiting:
            return "Saved locally — waiting to sync"
        case .retryScheduled:
            return "Waiting to sync — will retry"
        case .syncing:
            return "Syncing…"
        case .synced:
            return "Synced"
        case .authenticationPaused:
            return "Sync paused — re-pair required"
        case .parked(let category):
            return HealthOutboxErrorCategory.userFacingText(for: category)
        case .discarded:
            return "Discarded from upload"
        }
    }

    public static func classify(
        measurement: OkOkMeasurement,
        snapshot: HealthOutboxSnapshot,
        syncingEventId: UUID? = nil
    ) -> MeasurementSyncStatus {
        if let syncingEventId, syncingEventId == measurement.id {
            return .syncing
        }
        if let receipt = snapshot.receipt(eventId: measurement.id.uuidString) {
            return receipt.terminalState == .delivered ? .synced : .discarded
        }
        if let entry = snapshot.entry(eventId: measurement.id.uuidString) {
            switch entry.state {
            case .pending: return .waiting
            case .retryScheduled: return .retryScheduled
            case .pausedAuthentication: return .authenticationPaused
            case .parked: return .parked(category: entry.lastErrorCategory)
            case .delivered: return .synced
            case .discarded: return .discarded
            }
        }
        guard let capture = measurement.capture else { return .legacyLocalOnly }
        return capture.ownerScope == nil ? .localOnlyNotLinked : .waiting
    }
}

/// Exponential backoff with jitter. Pure and injectable: the
/// jitter source is a closure so tests are deterministic. Delays
/// are bounded; there is no tight-loop retry path.
public struct HealthBackoffPolicy: Equatable, Sendable {
    public var baseDelaySeconds: Double
    public var maxDelaySeconds: Double

    public init(baseDelaySeconds: Double = 2, maxDelaySeconds: Double = 3600) {
        self.baseDelaySeconds = baseDelaySeconds
        self.maxDelaySeconds = maxDelaySeconds
    }

    /// Delay after attempt `attempt` (1-based persisted retry
    /// count). `jitter` is in [0, 1): adds up to +25% spread.
    public func delaySeconds(attempt: Int, jitter: Double) -> Double {
        let exponent = max(0, attempt - 1)
        var exponential = baseDelaySeconds
        for _ in 0..<exponent {
            exponential *= 2
            if exponential >= maxDelaySeconds { break }
        }
        let spread = min(max(jitter, 0), 1) * 0.25 * exponential
        return min(maxDelaySeconds, exponential + spread)
    }
}

public enum HealthDeliveryStop: Equatable, Sendable {
    /// Queue drained (nothing due for this scope).
    case queueEmpty
    /// No verified identity bundle (unpaired/legacy/corrupt).
    case noVerifiedIdentity
    /// Configured base URL failed validation; nothing sent.
    case invalidServerURL
    /// A persisted 401 pause is in effect until re-pairing.
    case authenticationPausePersisted
    /// This run hit a 401 and paused authentication.
    case authenticationPausedNow
    /// Transient failure: head entry rescheduled; later entries
    /// were not skipped ahead to.
    case transientBackoff
    /// Identity or server URL changed mid-run (e.g. credential
    /// removed): this run stops; a later run re-reads config.
    case configurationChanged
    /// Outbox I/O failed; sending stopped fail-closed.
    case outboxUnavailable
}

public struct HealthDeliverySummary: Equatable, Sendable {
    public var attemptedEventIds: [String] = []
    public var deliveredEventIds: [String] = []
    public var parkedEventIds: [String] = []
    public var retryScheduledEventIds: [String] = []
    public var authenticationPaused = false
    public var stopReason: HealthDeliveryStop = .queueEmpty
    public var alreadyRunning = false

    public init() {}
}

/// Single-flight upload sender. One upload at a time, creation
/// order, exact persisted bytes per attempt, strict acknowledgement
/// verification (201 fresh / 200 replayed with header, matching
/// eventId), and the frozen retry taxonomy:
///
/// | outcome | action |
/// |---|---|
/// | 201 valid ack / 200 valid replay ack | delivered receipt |
/// | network loss/timeout, 408, 429 (`Retry-After`), 5xx | retry with persisted backoff (head blocks the queue) |
/// | 401 | global authentication pause; queue retained |
/// | 400/409/413/422/other 4xx | parked (generic category) |
/// | redirect / other 2xx / malformed ack | fail closed: retry-scheduled ambiguous, never delivered |
///
/// Credentials travel only in the Authorization header of a
/// request to the validated base URL via the redirect-guarded
/// transport; nothing about the request/response is logged here.
/// Foreground/reachability triggers live in the app target; this
/// core sender is transport- and clock-injectable for tests.
public final class HealthOutboxSender: @unchecked Sendable {
    private let transport: HTTPTransport
    private let outbox: HealthOutboxStore
    private let identityStore: PairedIdentityStore
    private let baseURLProvider: @Sendable () -> URL?
    private let nowMsProvider: @Sendable () -> Int64
    private let jitterProvider: @Sendable () -> Double
    private let backoff: HealthBackoffPolicy
    private let onSyncingEventChange: @Sendable (String?) -> Void

    private let lock = NSLock()
    private var sending = false

    public init(
        transport: HTTPTransport,
        outbox: HealthOutboxStore,
        identityStore: PairedIdentityStore,
        baseURLProvider: @escaping @Sendable () -> URL?,
        nowMsProvider: @escaping @Sendable () -> Int64 = { Int64(Date().timeIntervalSince1970 * 1000) },
        jitterProvider: @escaping @Sendable () -> Double = { Double.random(in: 0..<1) },
        backoff: HealthBackoffPolicy = HealthBackoffPolicy(),
        onSyncingEventChange: @escaping @Sendable (String?) -> Void = { _ in }
    ) {
        self.transport = transport
        self.outbox = outbox
        self.identityStore = identityStore
        self.baseURLProvider = baseURLProvider
        self.nowMsProvider = nowMsProvider
        self.jitterProvider = jitterProvider
        self.backoff = backoff
        self.onSyncingEventChange = onSyncingEventChange
    }

    public var isSending: Bool {
        lock.lock()
        defer { lock.unlock() }
        return sending
    }

    private func beginSendingIfIdle() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if sending { return false }
        sending = true
        return true
    }

    private func endSending() {
        lock.lock()
        sending = false
        lock.unlock()
    }

    /// Deliver every currently-due entry for the verified scope, in
    /// order, until the queue drains or a head-of-line stop occurs.
    public func deliverEligible() async -> HealthDeliverySummary {
        guard beginSendingIfIdle() else {
            var summary = HealthDeliverySummary()
            summary.alreadyRunning = true
            summary.stopReason = .queueEmpty
            return summary
        }
        defer {
            endSending()
            onSyncingEventChange(nil)
        }

        var summary = HealthDeliverySummary()

        guard let identity = (try? identityStore.loadIdentity()) ?? nil else {
            summary.stopReason = .noVerifiedIdentity
            return summary
        }
        guard let baseURL = baseURLProvider(),
              let validatedBaseURL = RecuerdosServerURL.validatedBaseURL(from: baseURL.absoluteString)
        else {
            summary.stopReason = .invalidServerURL
            return summary
        }

        while true {
            // Re-validate configuration every iteration: removing
            // the credential or changing the server URL mid-run
            // stops this run instead of draining the queue under
            // stale captured configuration.
            guard let currentIdentity = (try? identityStore.loadIdentity()) ?? nil,
                  currentIdentity.credential == identity.credential,
                  currentIdentity.ownerScope == identity.ownerScope,
                  let currentBase = baseURLProvider(),
                  RecuerdosServerURL.validatedBaseURL(from: currentBase.absoluteString) == validatedBaseURL
            else {
                summary.stopReason = .configurationChanged
                return summary
            }
            let snapshot: HealthOutboxSnapshot
            do {
                snapshot = try outbox.load()
            } catch {
                summary.stopReason = .outboxUnavailable
                return summary
            }
            if snapshot.authenticationPaused {
                summary.authenticationPaused = true
                summary.stopReason = .authenticationPausePersisted
                return summary
            }
            let candidates = snapshot.entries
                .filter {
                    $0.ownerScope == identity.ownerScope
                        && ($0.state == .pending || $0.state == .retryScheduled)
                }
                .sorted { $0.sequence < $1.sequence }
            guard let head = candidates.first else {
                summary.stopReason = .queueEmpty
                return summary
            }
            let nowMs = nowMsProvider()
            if head.nextAttemptAtMs > nowMs {
                // Head-of-line: never skip ahead of a not-yet-due
                // retry to later entries.
                summary.stopReason = .queueEmpty
                return summary
            }
            guard let payloadJSON = head.payloadJSON, head.payloadFingerprint != nil else {
                // Defensive: a sendable entry without persisted bytes
                // is unconstructable — park, never fabricate a body.
                do {
                    try outbox.markParked(eventId: head.eventId, category: HealthOutboxErrorCategory.contractMismatch)
                    summary.parkedEventIds.append(head.eventId)
                    continue
                } catch {
                    summary.stopReason = .outboxUnavailable
                    return summary
                }
            }

            // Integrity: recompute the fingerprint over the exact
            // persisted bytes. A mismatch (tampered/corrupt entry
            // that somehow loaded) parks fail-closed — the altered
            // bytes are never sent.
            guard head.payloadFingerprint == SHA256.hexDigest(of: payloadJSON) else {
                do {
                    try outbox.markParked(eventId: head.eventId, category: HealthOutboxErrorCategory.contractMismatch)
                    summary.parkedEventIds.append(head.eventId)
                    onSyncingEventChange(nil)
                    continue
                } catch {
                    summary.stopReason = .outboxUnavailable
                    return summary
                }
            }

            // Persist attempt bookkeeping BEFORE the network. A
            // crash after this point retries the identical bytes.
            do {
                try outbox.recordAttempt(eventId: head.eventId, atMs: nowMs)
            } catch {
                summary.stopReason = .outboxUnavailable
                return summary
            }
            let attempt = head.retryCount + 1
            summary.attemptedEventIds.append(head.eventId)
            onSyncingEventChange(head.eventId)

            var request = URLRequest(
                url: RecuerdosServerURL.ingestionURL(base: validatedBaseURL),
                timeoutInterval: 30
            )
            request.httpMethod = "POST"
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.setValue("application/json", forHTTPHeaderField: "Accept")
            request.setValue("Bearer \(identity.credential)", forHTTPHeaderField: "Authorization")
            request.setValue(head.eventId, forHTTPHeaderField: "Idempotency-Key")
            request.httpBody = Data(payloadJSON.utf8)

            let data: Data
            let response: HTTPURLResponse
            do {
                (data, response) = try await transport.send(request)
            } catch {
                let category = (error as? URLError)?.code == .timedOut
                    ? HealthOutboxErrorCategory.requestTimeout
                    : HealthOutboxErrorCategory.networkUnavailable
                if scheduleRetry(eventId: head.eventId, attempt: attempt, nowMs: nowMsProvider(), category: category, summary: &summary) {
                    // Head-of-line stop: later entries are not attempted.
                    summary.stopReason = .transientBackoff
                    return summary
                }
                summary.stopReason = .outboxUnavailable
                return summary
            }

            switch Self.classify(statusCode: response.statusCode, data: data, response: response, eventId: head.eventId) {
            case .delivered:
                do {
                    try outbox.markDelivered(eventId: head.eventId, atMs: nowMsProvider())
                    summary.deliveredEventIds.append(head.eventId)
                    onSyncingEventChange(nil)
                    continue
                } catch {
                    summary.stopReason = .outboxUnavailable
                    return summary
                }
            case .pauseAuthentication:
                do {
                    try outbox.pauseAuthentication(eventId: head.eventId)
                } catch {
                    summary.stopReason = .outboxUnavailable
                    return summary
                }
                summary.authenticationPaused = true
                summary.stopReason = .authenticationPausedNow
                return summary
            case .park(let category):
                do {
                    try outbox.markParked(eventId: head.eventId, category: category)
                    summary.parkedEventIds.append(head.eventId)
                    onSyncingEventChange(nil)
                    continue
                } catch {
                    summary.stopReason = .outboxUnavailable
                    return summary
                }
            case .retry(let category, let retryAfterSeconds):
                let delay = retryAfterSeconds ?? backoff.delaySeconds(attempt: attempt, jitter: jitterProvider())
                if scheduleRetry(eventId: head.eventId, attempt: attempt, nowMs: nowMsProvider(), category: category, delaySeconds: delay, summary: &summary) {
                    summary.stopReason = .transientBackoff
                    return summary
                }
                summary.stopReason = .outboxUnavailable
                return summary
            }
        }
    }

    private func scheduleRetry(
        eventId: String,
        attempt: Int,
        nowMs: Int64,
        category: String,
        delaySeconds: Double? = nil,
        summary: inout HealthDeliverySummary
    ) -> Bool {
        let delay = delaySeconds ?? backoff.delaySeconds(attempt: attempt, jitter: jitterProvider())
        let next = nowMs + Int64(delay * 1000)
        do {
            try outbox.markRetryScheduled(eventId: eventId, nextAttemptAtMs: next, category: category)
            summary.retryScheduledEventIds.append(eventId)
            onSyncingEventChange(nil)
            return true
        } catch {
            return false
        }
    }

    private enum Outcome {
        case delivered
        case pauseAuthentication
        case park(category: String)
        case retry(category: String, retryAfterSeconds: Double?)
    }

    /// Strict response classification. Only a well-formed ack with
    /// the matching eventId delivers: 201 + replayed:false, or
    /// 200 + replayed:true + Idempotent-Replay: true. Malformed,
    /// mismatched, redirect, and other-2xx outcomes are ambiguous
    /// retries of the identical body — never delivered.
    private static func classify(statusCode: Int, data: Data, response: HTTPURLResponse, eventId: String) -> Outcome {
        switch statusCode {
        case 201:
            if let ack = decodeAck(data), ack.eventId.caseInsensitiveCompare(eventId) == .orderedSame, ack.replayed == false {
                return .delivered
            }
            return .retry(category: HealthOutboxErrorCategory.ambiguousResponse, retryAfterSeconds: nil)
        case 200:
            let replayHeader = response.value(forHTTPHeaderField: "Idempotent-Replay")?
                .trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if let ack = decodeAck(data), ack.eventId.caseInsensitiveCompare(eventId) == .orderedSame,
               ack.replayed == true, replayHeader == "true" {
                return .delivered
            }
            return .retry(category: HealthOutboxErrorCategory.ambiguousResponse, retryAfterSeconds: nil)
        case 401:
            return .pauseAuthentication
        case 408:
            return .retry(category: HealthOutboxErrorCategory.requestTimeout, retryAfterSeconds: nil)
        case 429:
            return .retry(category: HealthOutboxErrorCategory.rateLimited, retryAfterSeconds: retryAfterSeconds(from: response))
        case 400:
            return .park(category: HealthOutboxErrorCategory.invalidRequest)
        case 409:
            return .park(category: HealthOutboxErrorCategory.conflict)
        case 413:
            return .park(category: HealthOutboxErrorCategory.payloadTooLarge)
        case 422:
            return .park(category: HealthOutboxErrorCategory.validationFailed)
        case 300...399:
            return .retry(category: HealthOutboxErrorCategory.redirectBlocked, retryAfterSeconds: nil)
        case 400...499:
            return .park(category: HealthOutboxErrorCategory.serverRejected)
        case 500...599:
            return .retry(category: HealthOutboxErrorCategory.serverError, retryAfterSeconds: nil)
        default:
            return .retry(category: HealthOutboxErrorCategory.ambiguousResponse, retryAfterSeconds: nil)
        }
    }

    private struct Ack: Decodable {
        var eventId: String
        var replayed: Bool
    }

    private static func decodeAck(_ data: Data) -> Ack? {
        try? JSONDecoder().decode(Ack.self, from: data)
    }

    /// `Retry-After`: delta-seconds or HTTP-date, capped at 24h.
    /// Returns nil when absent/unparsable (caller uses backoff).
    static func retryAfterSeconds(from response: HTTPURLResponse) -> Double? {
        guard let raw = response.value(forHTTPHeaderField: "Retry-After")?
            .trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else { return nil }
        if let seconds = Int(raw), seconds > 0 {
            return min(Double(seconds), 86400)
        }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss zzz"
        guard let date = formatter.date(from: raw) else { return nil }
        let delta = date.timeIntervalSinceNow
        guard delta > 0 else { return nil }
        return min(delta, 86400)
    }
}
