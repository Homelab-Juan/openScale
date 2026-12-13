import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

/// Durable local Health outbox (M10.8 Slice D): immutable payloads
/// queued under their captured owner scope, persisted **before**
/// the first network attempt, retried byte-for-byte, and only ever
/// marked delivered after a verified server acknowledgement.
///
/// Deliberately separate from `MeasurementHistoryStore` (history is
/// the record; this is the delivery queue), from the Keychain (the
/// credential is never stored here — only the non-secret owner
/// scope), and from any finance/browser queue. Storage reuses the
/// hardened M10.3 whole-file pattern suited to this single-device,
/// low-volume workload: versioned JSON envelope, atomic writes,
/// verify-before-commit with a rolling backup, corruption never
/// becomes an empty queue, and complete file protection on iOS.
///
/// Entries compact into small receipts on terminal states
/// (`delivered` / `discarded`). Receipts carry no measurement
/// values and no credentials; they exist so startup reconciliation
/// can never re-enqueue an event that already reached a terminal
/// state. Receipts are retained indefinitely in v1 (mirroring the
/// server's indefinite idempotency retention): pruning one could
/// resurrect a delivered/discarded event after a history restore,
/// and at personal weigh-in volume the whole-file rewrite cost is
/// negligible. A corrupt/unsupported primary is never silently
/// emptied — deliberate recovery (`restoreFromBackup` /
/// `quarantineCorruptPrimaryAndRemove`, mirroring the history
/// store) quarantines it byte-for-byte first.

/// Generic, stable error categories persisted on entries. Values
/// here must never contain measurement data, scopes, credentials,
/// or response bodies.
public enum HealthOutboxErrorCategory {
    public static let networkUnavailable = "network_unavailable"
    public static let requestTimeout = "request_timeout"
    public static let rateLimited = "rate_limited"
    public static let serverError = "server_error"
    public static let authenticationPaused = "authentication_paused"
    public static let ambiguousResponse = "ambiguous_response"
    public static let redirectBlocked = "redirect_blocked"
    public static let ownerScopeMismatch = "owner_scope_mismatch"
    public static let invalidCapture = "invalid_capture"
    public static let unsupportedPayload = "unsupported_payload"
    public static let provenanceIncomplete = "provenance_incomplete"
    public static let contractMismatch = "contract_mismatch"
    public static let invalidRequest = "invalid_request"
    public static let conflict = "conflict"
    public static let payloadTooLarge = "payload_too_large"
    public static let validationFailed = "validation_failed"
    public static let serverRejected = "server_rejected"

    /// User-facing generic text for a category (never values).
    public static func userFacingText(for category: String?) -> String {
        switch category {
        case ownerScopeMismatch:
            return "needs attention — captured for a different Recuerdos account"
        case invalidCapture, unsupportedPayload, provenanceIncomplete:
            return "needs attention — this weigh-in can't be prepared for sync"
        case contractMismatch:
            return "needs attention — sync data conflict"
        case validationFailed, invalidRequest, conflict, payloadTooLarge, serverRejected:
            return "needs attention — Recuerdos rejected this weigh-in"
        case authenticationPaused:
            return "sync paused — re-pairing required"
        default:
            return "needs attention"
        }
    }
}

public enum HealthOutboxEntryState: String, Codable, Equatable, Sendable {
    /// Ready for first upload.
    case pending
    /// Transient failure; retry after the persisted deadline.
    case retryScheduled = "retry_scheduled"
    /// Device credential rejected (401); wait for re-pair.
    case pausedAuthentication = "paused_authentication"
    /// Permanent rejection or unconstructable payload; owner action.
    case parked
    /// Server acknowledgement durably recorded (compacts to receipt).
    case delivered
    /// Owner explicitly cancelled before acceptance (compacts to receipt).
    case discarded
}

/// One queued event. `payloadJSON` is the exact body bytes (as a
/// string) generated once and persisted before first attempt; every
/// retry sends it verbatim — it is never regenerated or mutated.
/// Parked builder-failure entries carry no payload (payloadJSON
/// and its fingerprint are nil): there is nothing to send.
public struct HealthOutboxEntry: Codable, Equatable, Sendable {
    public var eventId: String
    public var ownerScope: String
    public var payloadJSON: String?
    /// SHA-256 hex of the exact payload bytes (local integrity
    /// check; distinct from the server canonical fingerprint).
    public var payloadFingerprint: String?
    /// Monotonic creation order; delivery follows it.
    public var sequence: Int64
    public var createdAtMs: Int64
    public var retryCount: Int
    public var nextAttemptAtMs: Int64
    public var lastAttemptAtMs: Int64?
    public var state: HealthOutboxEntryState
    public var lastErrorCategory: String?

    public init(
        eventId: String,
        ownerScope: String,
        payloadJSON: String?,
        payloadFingerprint: String?,
        sequence: Int64,
        createdAtMs: Int64,
        retryCount: Int,
        nextAttemptAtMs: Int64,
        lastAttemptAtMs: Int64? = nil,
        state: HealthOutboxEntryState,
        lastErrorCategory: String? = nil
    ) {
        self.eventId = eventId
        self.ownerScope = ownerScope
        self.payloadJSON = payloadJSON
        self.payloadFingerprint = payloadFingerprint
        self.sequence = sequence
        self.createdAtMs = createdAtMs
        self.retryCount = retryCount
        self.nextAttemptAtMs = nextAttemptAtMs
        self.lastAttemptAtMs = lastAttemptAtMs
        self.state = state
        self.lastErrorCategory = lastErrorCategory
    }
}

/// Terminal remnant of a delivered/discarded entry: enough to stop
/// reconciliation from resurrecting the event, nothing more.
public struct HealthOutboxReceipt: Codable, Equatable, Sendable {
    public var eventId: String
    public var ownerScope: String
    public var payloadFingerprint: String?
    public var terminalState: HealthOutboxEntryState
    public var terminalAtMs: Int64
    public var sequence: Int64

    public init(
        eventId: String,
        ownerScope: String,
        payloadFingerprint: String?,
        terminalState: HealthOutboxEntryState,
        terminalAtMs: Int64,
        sequence: Int64
    ) {
        self.eventId = eventId
        self.ownerScope = ownerScope
        self.payloadFingerprint = payloadFingerprint
        self.terminalState = terminalState
        self.terminalAtMs = terminalAtMs
        self.sequence = sequence
    }
}

/// Point-in-time view of the outbox. Event-ID lookups are
/// case-insensitive (UUID identity); everything else is exact.
public struct HealthOutboxSnapshot: Equatable, Sendable {
    public var entries: [HealthOutboxEntry]
    public var receipts: [HealthOutboxReceipt]
    /// Global authentication pause (a 401 was seen). While true the
    /// sender attempts nothing until a verified re-pair clears it.
    public var authenticationPaused: Bool

    public init(entries: [HealthOutboxEntry], receipts: [HealthOutboxReceipt], authenticationPaused: Bool) {
        self.entries = entries.sorted { $0.sequence < $1.sequence }
        self.receipts = receipts
        self.authenticationPaused = authenticationPaused
    }

    public static let empty = HealthOutboxSnapshot(entries: [], receipts: [], authenticationPaused: false)

    public func entry(eventId: String) -> HealthOutboxEntry? {
        entries.first { $0.eventId.caseInsensitiveCompare(eventId) == .orderedSame }
    }

    public func receipt(eventId: String) -> HealthOutboxReceipt? {
        receipts.first { $0.eventId.caseInsensitiveCompare(eventId) == .orderedSame }
    }

    public var pendingCount: Int { entries.filter { $0.state == .pending }.count }
    public var retryScheduledCount: Int { entries.filter { $0.state == .retryScheduled }.count }
    public var parkedCount: Int { entries.filter { $0.state == .parked }.count }
    public var hasOwnerScopeMismatch: Bool {
        entries.contains { $0.state == .parked && $0.lastErrorCategory == HealthOutboxErrorCategory.ownerScopeMismatch }
    }

    /// Last successful delivery time (ms), from delivered receipts.
    public var lastDeliveredAtMs: Int64? {
        receipts.filter { $0.terminalState == .delivered }.map(\.terminalAtMs).max()
    }

    /// Entries the sender may attempt for `ownerScope` at `nowMs`,
    /// in creation order. A transient failure of the head entry
    /// blocks later ones (the sender stops), preserving order.
    public func eligibleEntries(ownerScope: String, atMs: Int64) -> [HealthOutboxEntry] {
        entries
            .filter {
                $0.ownerScope == ownerScope
                    && ($0.state == .pending || $0.state == .retryScheduled)
                    && $0.nextAttemptAtMs <= atMs
            }
            .sorted { $0.sequence < $1.sequence }
    }
}

/// Outcome of an enqueue attempt against an existing event ID.
public enum HealthEnqueueOutcome: Equatable, Sendable {
    /// New entry persisted.
    case enqueued
    /// Same event ID + identical payload already queued; unchanged.
    case alreadyQueuedSamePayload
    /// A terminal receipt exists; never resurrect.
    case alreadyReceipted
    /// Same event ID but different payload bytes. Fail closed:
    /// the existing entry is untouched and must be parked/reported,
    /// never overwritten or sent twice.
    case collision
}

public enum HealthOutboxStoreError: Error, Equatable, Sendable {
    public enum Stage: String, Equatable, Sendable {
        case createDirectory, readPrimary, readBackup, encode, writeTemporary
        case verifyTemporary, backupPrimary, replacePrimary, verifyCommitted, rollbackCommitted
        case quarantinePrimary, removePrimary
    }

    case corrupted(byteCount: Int, fingerprint: String)
    case corruptedBackup(byteCount: Int, fingerprint: String)
    case unsupportedVersion(found: Int, supported: Int)
    case backupMissing
    case refusingRestoreOverValidPrimary
    case refusingDiscardOfValidPrimary
    case verificationFailed(stage: Stage)
    case ioFailed(stage: Stage, domain: String, code: Int)
}

/// Inspection result for the rolling backup (value-free counts).
public enum HealthOutboxBackupInspection: Equatable, Sendable {
    case absent
    case valid(queuedCount: Int, receiptCount: Int)
    case invalid
}

/// Versioned on-disk envelope for the outbox.
public struct HealthOutboxEnvelope: Codable, Equatable, Sendable {
    public static let currentSchemaVersion = 1

    public var schemaVersion: Int
    public var nextSequence: Int64
    public var authenticationPaused: Bool
    public var entries: [HealthOutboxEntry]
    public var receipts: [HealthOutboxReceipt]

    public init(
        schemaVersion: Int = HealthOutboxEnvelope.currentSchemaVersion,
        nextSequence: Int64 = 1,
        authenticationPaused: Bool = false,
        entries: [HealthOutboxEntry] = [],
        receipts: [HealthOutboxReceipt] = []
    ) {
        self.schemaVersion = schemaVersion
        self.nextSequence = nextSequence
        self.authenticationPaused = authenticationPaused
        self.entries = entries
        self.receipts = receipts
    }

    var snapshot: HealthOutboxSnapshot {
        HealthOutboxSnapshot(entries: entries, receipts: receipts, authenticationPaused: authenticationPaused)
    }
}

/// Whole-file, corruption-safe outbox store. Mirrors the
/// `MeasurementHistoryStore` commit discipline at smaller scale:
/// every mutation re-reads the primary (refusing over
/// corrupt/unsupported content, leaving it byte-for-byte intact),
/// encodes, writes a temp sibling, verifies the temp decodes to
/// exactly the intended envelope, refreshes the rolling backup
/// from the previous primary, atomically renames over the primary,
/// then re-verifies — rolling back on any mismatch. All public
/// operations on one instance are serialized.
public final class HealthOutboxStore: @unchecked Sendable { // all state behind `lock`; URLs immutable
    public let fileURL: URL
    public let backupURL: URL

    private let writeTemporary: (Data, URL) throws -> Void
    private let lock = NSRecursiveLock()

    /// - Parameter writeTemporary: injectable writer seam for
    ///   failure-injection tests (same role as the history store's).
    public init(
        fileURL: URL,
        backupURL: URL? = nil,
        writeTemporary: ((Data, URL) throws -> Void)? = nil
    ) {
        self.fileURL = fileURL
        self.backupURL = backupURL ?? URL(fileURLWithPath: fileURL.path + ".bak")
        self.writeTemporary = writeTemporary ?? Self.defaultWriteTemporary
    }

    // MARK: - Load

    /// Side-effect-free read. A missing file is a legitimately
    /// empty outbox; corrupt/unsupported content throws and leaves
    /// the file untouched (never an empty queue).
    public func load() throws -> HealthOutboxSnapshot {
        lock.lock()
        defer { lock.unlock() }
        switch try readPrimary() {
        case .absent:
            return .empty
        case .present(_, let classification):
            switch classification {
            case .current(let envelope):
                return envelope.snapshot
            case .corrupted(let byteCount, let fingerprint):
                throw HealthOutboxStoreError.corrupted(byteCount: byteCount, fingerprint: fingerprint)
            case .unsupported(let found):
                throw HealthOutboxStoreError.unsupportedVersion(found: found, supported: HealthOutboxEnvelope.currentSchemaVersion)
            }
        }
    }

    /// Value-free summary for UI/diagnostics: counts and the
    /// authentication-pause flag only — never payloads or scopes.
    public func diagnosticsText() -> String {
        lock.lock()
        defer { lock.unlock() }
        guard FileManager.default.fileExists(atPath: fileURL.path) else {
            return "Sync queue: empty (not created yet)."
        }
        guard let data = try? Data(contentsOf: fileURL) else {
            return "Sync queue: present but unreadable."
        }
        switch Self.classify(data) {
        case .current(let envelope):
            let s = envelope.snapshot
            return "Sync queue: \(s.entries.count) waiting, \(s.receipts.count) finished"
                + (s.authenticationPaused ? ", paused pending re-pairing" : "") + "."
        case .corrupted(let byteCount, let fingerprint):
            return "Sync queue: damaged (\(byteCount) bytes, fingerprint \(fingerprint)) — left unchanged."
        case .unsupported(let found):
            return "Sync queue: newer format v\(found) (supported v\(HealthOutboxEnvelope.currentSchemaVersion)) — left unchanged."
        }
    }

    /// Classifies the rolling backup without mutating anything.
    public func inspectBackup() -> HealthOutboxBackupInspection {
        lock.lock()
        defer { lock.unlock() }
        guard FileManager.default.fileExists(atPath: backupURL.path) else { return .absent }
        guard let data = try? Data(contentsOf: backupURL) else { return .invalid }
        switch Self.classify(data) {
        case .current(let envelope):
            return .valid(queuedCount: envelope.entries.count, receiptCount: envelope.receipts.count)
        case .corrupted, .unsupported:
            return .invalid
        }
    }

    /// Deliberate recovery: replaces an unreadable primary with the
    /// rolling backup's envelope. The corrupt primary is first
    /// quarantined byte-for-byte; the backup is not overwritten
    /// with the corrupt bytes. Refuses over a valid primary.
    @discardableResult
    public func restoreFromBackup() throws -> HealthOutboxSnapshot {
        lock.lock()
        defer { lock.unlock() }
        var primaryBytes: Data?
        switch try readPrimary() {
        case .absent:
            break
        case .present(let data, let classification):
            switch classification {
            case .current:
                throw HealthOutboxStoreError.refusingRestoreOverValidPrimary
            case .corrupted, .unsupported:
                primaryBytes = data
            }
        }
        guard FileManager.default.fileExists(atPath: backupURL.path) else {
            throw HealthOutboxStoreError.backupMissing
        }
        let backupData: Data
        do {
            backupData = try Data(contentsOf: backupURL)
        } catch {
            throw Self.ioError(.readBackup, error)
        }
        let backupEnvelope: HealthOutboxEnvelope
        switch Self.classify(backupData) {
        case .current(let envelope):
            backupEnvelope = envelope
        case .corrupted(let byteCount, let fingerprint):
            throw HealthOutboxStoreError.corruptedBackup(byteCount: byteCount, fingerprint: fingerprint)
        case .unsupported(let found):
            throw HealthOutboxStoreError.unsupportedVersion(found: found, supported: HealthOutboxEnvelope.currentSchemaVersion)
        }
        if let primaryBytes {
            try publishAtomically(primaryBytes, to: nextQuarantineURL(), stage: .quarantinePrimary)
        }
        // previousPrimaryBytes nil: the rolling backup must not be
        // overwritten during restore (it is the recovery source).
        try commit(envelope: backupEnvelope, previousPrimaryBytes: nil)
        return backupEnvelope.snapshot
    }

    /// Deliberate "start empty": quarantines a byte-exact copy of
    /// the corrupt/unsupported primary, then removes it (next load
    /// is an empty, writable queue). Refuses over a valid primary.
    /// Backups are retained. Queued payloads in the damaged file
    /// are NOT recovered by this path — restore-from-backup is the
    /// preservation path; this is the last-resort unblock.
    public func quarantineCorruptPrimaryAndRemove() throws {
        lock.lock()
        defer { lock.unlock() }
        switch try readPrimary() {
        case .absent:
            return
        case .present(let data, let classification):
            switch classification {
            case .current:
                throw HealthOutboxStoreError.refusingDiscardOfValidPrimary
            case .corrupted, .unsupported:
                try publishAtomically(data, to: nextQuarantineURL(), stage: .quarantinePrimary)
                do {
                    try FileManager.default.removeItem(at: fileURL)
                } catch {
                    throw Self.ioError(.removePrimary, error)
                }
                fsyncDirectory(at: fileURL.deletingLastPathComponent())
            }
        }
    }

    private func nextQuarantineURL() -> URL {
        let base = URL(fileURLWithPath: fileURL.path + ".quarantine")
        if !FileManager.default.fileExists(atPath: base.path) { return base }
        var suffix = 2
        while true {
            let candidate = URL(fileURLWithPath: base.path + "-\(suffix)")
            if !FileManager.default.fileExists(atPath: candidate.path) { return candidate }
            suffix += 1
        }
    }

    // MARK: - Mutations

    /// Durably queue an immutable payload. Idempotent for the same
    /// event ID + identical bytes; a different payload for an
    /// existing event ID is a collision and changes nothing.
    @discardableResult
    public func enqueue(eventId: String, ownerScope: String, payloadJSON: String, createdAtMs: Int64) throws -> HealthEnqueueOutcome {
        let fingerprint = SHA256.hexDigest(of: payloadJSON)
        var outcome: HealthEnqueueOutcome = .collision
        try mutate { envelope in
            if let receipt = envelope.receipts.first(where: { $0.eventId.caseInsensitiveCompare(eventId) == .orderedSame }) {
                // Scope divergence on a terminal event is a
                // collision, never a silent receipted no-op.
                outcome = receipt.ownerScope == ownerScope && receipt.payloadFingerprint == fingerprint
                    ? .alreadyReceipted : .collision
                return
            }
            if let existing = envelope.entries.first(where: { $0.eventId.caseInsensitiveCompare(eventId) == .orderedSame }) {
                outcome = existing.ownerScope == ownerScope && existing.payloadJSON == payloadJSON
                    ? .alreadyQueuedSamePayload : .collision
                return
            }
            envelope.entries.append(HealthOutboxEntry(
                eventId: eventId,
                ownerScope: ownerScope,
                payloadJSON: payloadJSON,
                payloadFingerprint: fingerprint,
                sequence: envelope.nextSequence,
                createdAtMs: createdAtMs,
                retryCount: 0,
                nextAttemptAtMs: createdAtMs,
                state: .pending
            ))
            envelope.nextSequence += 1
            outcome = .enqueued
        }
        return outcome
    }

    /// Durably record a builder-failure attention entry (no
    /// payload — nothing was constructable). Blocks reconciliation
    /// from retrying the builder for this event on every launch.
    @discardableResult
    public func enqueueParked(eventId: String, ownerScope: String, category: String, createdAtMs: Int64) throws -> HealthEnqueueOutcome {
        var outcome: HealthEnqueueOutcome = .collision
        try mutate { envelope in
            if let existing = envelope.entries.first(where: { $0.eventId.caseInsensitiveCompare(eventId) == .orderedSame }) {
                outcome = existing.ownerScope == ownerScope ? .alreadyQueuedSamePayload : .collision
                return
            }
            if let receipt = envelope.receipts.first(where: { $0.eventId.caseInsensitiveCompare(eventId) == .orderedSame }) {
                outcome = receipt.ownerScope == ownerScope ? .alreadyQueuedSamePayload : .collision
                return
            }
            envelope.entries.append(HealthOutboxEntry(
                eventId: eventId,
                ownerScope: ownerScope,
                payloadJSON: nil,
                payloadFingerprint: nil,
                sequence: envelope.nextSequence,
                createdAtMs: createdAtMs,
                retryCount: 0,
                nextAttemptAtMs: createdAtMs,
                state: .parked,
                lastErrorCategory: category
            ))
            envelope.nextSequence += 1
            outcome = .enqueued
        }
        return outcome
    }

    /// Persist attempt bookkeeping **before** the network attempt,
    /// so a crash mid-upload resumes as an ordinary retry of the
    /// same immutable payload (there is no persisted in-flight
    /// state to strand).
    public func recordAttempt(eventId: String, atMs: Int64) throws {
        try mutate { envelope in
            guard let index = envelope.entries.firstIndex(where: { $0.eventId.caseInsensitiveCompare(eventId) == .orderedSame }) else { return }
            envelope.entries[index].retryCount += 1
            envelope.entries[index].lastAttemptAtMs = atMs
        }
    }

    public func markRetryScheduled(eventId: String, nextAttemptAtMs: Int64, category: String) throws {
        try mutate { envelope in
            guard let index = envelope.entries.firstIndex(where: { $0.eventId.caseInsensitiveCompare(eventId) == .orderedSame }) else { return }
            envelope.entries[index].state = .retryScheduled
            envelope.entries[index].nextAttemptAtMs = nextAttemptAtMs
            envelope.entries[index].lastErrorCategory = category
        }
    }

    public func markParked(eventId: String, category: String) throws {
        try mutate { envelope in
            guard let index = envelope.entries.firstIndex(where: { $0.eventId.caseInsensitiveCompare(eventId) == .orderedSame }) else { return }
            envelope.entries[index].state = .parked
            envelope.entries[index].lastErrorCategory = category
        }
    }

    /// Compact an entry into a delivered receipt. Called only
    /// after the acknowledgement response has been verified.
    public func markDelivered(eventId: String, atMs: Int64) throws {
        try mutate { envelope in
            guard let index = envelope.entries.firstIndex(where: { $0.eventId.caseInsensitiveCompare(eventId) == .orderedSame }) else { return }
            let entry = envelope.entries.remove(at: index)
            envelope.receipts.append(HealthOutboxReceipt(
                eventId: entry.eventId,
                ownerScope: entry.ownerScope,
                payloadFingerprint: entry.payloadFingerprint,
                terminalState: .delivered,
                terminalAtMs: atMs,
                sequence: entry.sequence
            ))
        }
    }

    /// Explicit owner discard: compact to a discarded receipt so
    /// reconciliation can never re-enqueue this event. Returns
    /// true when an entry was discarded or already receipted.
    @discardableResult
    public func discard(eventId: String, atMs: Int64) throws -> Bool {
        var discarded = false
        try mutate { envelope in
            if envelope.receipts.contains(where: { $0.eventId.caseInsensitiveCompare(eventId) == .orderedSame }) {
                discarded = true
                return
            }
            guard let index = envelope.entries.firstIndex(where: { $0.eventId.caseInsensitiveCompare(eventId) == .orderedSame }) else { return }
            let entry = envelope.entries.remove(at: index)
            envelope.receipts.append(HealthOutboxReceipt(
                eventId: entry.eventId,
                ownerScope: entry.ownerScope,
                payloadFingerprint: entry.payloadFingerprint,
                terminalState: .discarded,
                terminalAtMs: atMs,
                sequence: entry.sequence
            ))
            discarded = true
        }
        return discarded
    }

    /// A 401 pauses delivery globally: the attempted entry moves to
    /// `pausedAuthentication` and the persisted flag stops the
    /// sender for every other entry until re-pairing.
    public func pauseAuthentication(eventId: String) throws {
        try mutate { envelope in
            envelope.authenticationPaused = true
            guard let index = envelope.entries.firstIndex(where: { $0.eventId.caseInsensitiveCompare(eventId) == .orderedSame }) else { return }
            envelope.entries[index].state = .pausedAuthentication
            envelope.entries[index].lastErrorCategory = HealthOutboxErrorCategory.authenticationPaused
        }
    }

    /// Apply a newly verified paired identity to the retained
    /// queue (re-pair enforcement, M10.8 Slice F):
    /// - entries for `ownerScope` resume (`pausedAuthentication`
    ///   → `pending`, immediately eligible) when
    ///   `clearAuthenticationPause` is set (a fresh pairing);
    /// - entries for any OTHER scope that could otherwise upload
    ///   are parked with `owner_scope_mismatch` — retained for
    ///   explicit owner discard, never sent under this credential;
    /// - already-parked entries keep their category.
    /// Startup enforcement passes `clearAuthenticationPause: false`
    /// (park mismatches only); a successful pairing passes true.
    public func applyVerifiedIdentity(ownerScope: String, atMs: Int64, clearAuthenticationPause: Bool) throws {
        try mutate { envelope in
            for index in envelope.entries.indices {
                var entry = envelope.entries[index]
                if entry.ownerScope == ownerScope {
                    if clearAuthenticationPause, entry.state == .pausedAuthentication {
                        entry.state = .pending
                        entry.nextAttemptAtMs = atMs
                        entry.lastErrorCategory = nil
                    }
                } else if entry.state == .pending || entry.state == .retryScheduled || entry.state == .pausedAuthentication {
                    entry.state = .parked
                    entry.lastErrorCategory = HealthOutboxErrorCategory.ownerScopeMismatch
                }
                envelope.entries[index] = entry
            }
            if clearAuthenticationPause {
                envelope.authenticationPaused = false
            }
        }
    }

    // MARK: - Commit core

    private enum Classification {
        case current(HealthOutboxEnvelope)
        case corrupted(byteCount: Int, fingerprint: String)
        case unsupported(found: Int)
    }

    private enum PrimaryRead {
        case absent
        case present(Data, Classification)
    }

    private struct SchemaVersionProbe: Codable { let schemaVersion: Int }

    private static func classify(_ data: Data) -> Classification {
        let decoder = JSONDecoder()
        if let probe = try? decoder.decode(SchemaVersionProbe.self, from: data) {
            if probe.schemaVersion == HealthOutboxEnvelope.currentSchemaVersion {
                if let envelope = try? decoder.decode(HealthOutboxEnvelope.self, from: data),
                   Self.structurallyValid(envelope) {
                    return .current(envelope)
                }
                return .corrupted(byteCount: data.count, fingerprint: MeasurementHistoryStore.fingerprint(of: data))
            }
            return .unsupported(found: probe.schemaVersion)
        }
        return .corrupted(byteCount: data.count, fingerprint: MeasurementHistoryStore.fingerprint(of: data))
    }

    /// Structural invariants beyond decodability. An envelope that
    /// decodes but violates these (duplicate event IDs, a payload
    /// whose fingerprint/payload-internal eventId does not match
    /// its entry, a sequence counter behind issued sequences,
    /// terminal states persisted as entries) is treated as
    /// corrupt: mutations refuse over it and the file is left
    /// untouched for deliberate quarantine/restore — a tampered
    /// payload is never silently sent.
    static func structurallyValid(_ envelope: HealthOutboxEnvelope) -> Bool {
        guard envelope.nextSequence >= 1 else { return false }
        var seenIds = Set<String>()
        var maxSequence: Int64 = 0
        for entry in envelope.entries {
            let key = entry.eventId.lowercased()
            guard seenIds.insert(key).inserted else { return false }
            guard entry.state != .delivered, entry.state != .discarded else { return false }
            maxSequence = max(maxSequence, entry.sequence)
            if let payload = entry.payloadJSON {
                guard entry.payloadFingerprint == SHA256.hexDigest(of: payload) else { return false }
                guard payloadEventId(payload)?.caseInsensitiveCompare(entry.eventId) == .orderedSame else { return false }
            } else {
                // Payload-less entries are builder-failure parked
                // records only.
                guard entry.payloadFingerprint == nil, entry.state == .parked else { return false }
            }
        }
        for receipt in envelope.receipts {
            let key = receipt.eventId.lowercased()
            guard seenIds.insert(key).inserted else { return false }
            guard receipt.terminalState == .delivered || receipt.terminalState == .discarded else { return false }
            maxSequence = max(maxSequence, receipt.sequence)
        }
        return envelope.nextSequence > maxSequence
    }

    private static func payloadEventId(_ payloadJSON: String) -> String? {
        guard let object = try? JSONSerialization.jsonObject(with: Data(payloadJSON.utf8)) as? [String: Any] else { return nil }
        return object["eventId"] as? String
    }

    private func readPrimary() throws -> PrimaryRead {
        guard FileManager.default.fileExists(atPath: fileURL.path) else { return .absent }
        let data: Data
        do {
            data = try Data(contentsOf: fileURL)
        } catch {
            throw Self.ioError(.readPrimary, error)
        }
        return .present(data, Self.classify(data))
    }

    /// Serialized read-modify-commit: re-reads the primary,
    /// refuses over corrupt/unsupported content (file untouched),
    /// applies `transform`, then commits atomically.
    private func mutate(_ transform: (inout HealthOutboxEnvelope) throws -> Void) throws {
        lock.lock()
        defer { lock.unlock() }
        let previousBytes: Data?
        var envelope: HealthOutboxEnvelope
        switch try readPrimary() {
        case .absent:
            previousBytes = nil
            envelope = HealthOutboxEnvelope()
        case .present(let data, let classification):
            switch classification {
            case .current(let current):
                previousBytes = data
                envelope = current
            case .corrupted(let byteCount, let fingerprint):
                throw HealthOutboxStoreError.corrupted(byteCount: byteCount, fingerprint: fingerprint)
            case .unsupported(let found):
                throw HealthOutboxStoreError.unsupportedVersion(found: found, supported: HealthOutboxEnvelope.currentSchemaVersion)
            }
        }
        try transform(&envelope)
        try commit(envelope: envelope, previousPrimaryBytes: previousBytes)
    }

    private func commit(envelope: HealthOutboxEnvelope, previousPrimaryBytes: Data?) throws {
        let directory = fileURL.deletingLastPathComponent()
        try ensureDirectory(directory)

        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let data: Data
        do {
            data = try encoder.encode(envelope)
        } catch {
            throw Self.ioError(.encode, error)
        }
        guard let expected = (try? JSONDecoder().decode(HealthOutboxEnvelope.self, from: data)) else {
            throw HealthOutboxStoreError.verificationFailed(stage: .verifyTemporary)
        }

        // Distinct temp suffix (not ".tmp-") so the history
        // store's stale-temp sweep in a shared directory can never
        // delete an in-flight outbox write.
        let tempURL = directory.appendingPathComponent(fileURL.lastPathComponent + ".pending-" + UUID().uuidString)
        var committed = false
        defer {
            if !committed { try? FileManager.default.removeItem(at: tempURL) }
        }
        do {
            try writeTemporary(data, tempURL)
        } catch {
            throw Self.ioError(.writeTemporary, error)
        }
        applyFileProtection(to: tempURL)
        guard let tempData = try? Data(contentsOf: tempURL),
              case .current(let tempEnvelope) = Self.classify(tempData),
              tempEnvelope == expected
        else {
            throw HealthOutboxStoreError.verificationFailed(stage: .verifyTemporary)
        }

        if let previousPrimaryBytes {
            try publishAtomically(previousPrimaryBytes, to: backupURL, stage: .backupPrimary)
        }
        try renameAtomically(from: tempURL, to: fileURL, stage: .replacePrimary)
        committed = true
        fsyncDirectory(at: directory)

        let verified: Bool
        if let committedData = try? Data(contentsOf: fileURL),
           case .current(let committedEnvelope) = Self.classify(committedData) {
            verified = committedEnvelope == expected
        } else {
            verified = false
        }
        guard verified else {
            do {
                if let previousPrimaryBytes {
                    try publishAtomically(previousPrimaryBytes, to: fileURL, stage: .rollbackCommitted)
                } else if FileManager.default.fileExists(atPath: fileURL.path) {
                    try FileManager.default.removeItem(at: fileURL)
                }
                fsyncDirectory(at: directory)
            } catch let error as HealthOutboxStoreError {
                throw error
            } catch {
                throw Self.ioError(.rollbackCommitted, error)
            }
            throw HealthOutboxStoreError.verificationFailed(stage: .verifyCommitted)
        }
    }

    private func publishAtomically(_ data: Data, to destination: URL, stage: HealthOutboxStoreError.Stage) throws {
        var isDirectory = ObjCBool(false)
        if FileManager.default.fileExists(atPath: destination.path, isDirectory: &isDirectory), isDirectory.boolValue {
            throw HealthOutboxStoreError.ioFailed(stage: stage, domain: "NSPOSIXErrorDomain", code: Int(EISDIR))
        }
        let directory = destination.deletingLastPathComponent()
        try ensureDirectory(directory)
        let tempURL = directory.appendingPathComponent(destination.lastPathComponent + ".pending-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: tempURL) }
        do {
            try data.write(to: tempURL, options: [.atomic])
        } catch {
            throw Self.ioError(stage, error)
        }
        applyFileProtection(to: tempURL)
        guard let written = try? Data(contentsOf: tempURL), written == data else {
            throw HealthOutboxStoreError.verificationFailed(stage: stage)
        }
        try renameAtomically(from: tempURL, to: destination, stage: stage)
        fsyncDirectory(at: directory)
    }

    // MARK: - Filesystem primitives (M10.3 pattern)

    private func ensureDirectory(_ directory: URL) throws {
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        } catch {
            throw Self.ioError(.createDirectory, error)
        }
        applyFileProtection(to: directory)
    }

    private func renameAtomically(from source: URL, to destination: URL, stage: HealthOutboxStoreError.Stage) throws {
        if rename(source.path, destination.path) != 0 {
            throw HealthOutboxStoreError.ioFailed(stage: stage, domain: "NSPOSIXErrorDomain", code: Int(errno))
        }
    }

    private func fsyncDirectory(at directory: URL) {
        #if canImport(Darwin) || canImport(Glibc)
        let fd = open(directory.path, O_RDONLY)
        if fd >= 0 {
            _ = fsync(fd)
            close(fd)
        }
        #endif
    }

    private func applyFileProtection(to url: URL) {
        #if os(iOS)
        try? FileManager.default.setAttributes(
            [.protectionKey: FileProtectionType.complete], ofItemAtPath: url.path)
        #endif
    }

    private static func ioError(_ stage: HealthOutboxStoreError.Stage, _ error: Error) -> HealthOutboxStoreError {
        let nsError = error as NSError
        return .ioFailed(stage: stage, domain: nsError.domain, code: nsError.code)
    }

    private static func defaultWriteTemporary(_ data: Data, to url: URL) throws {
        try data.write(to: url, options: [.atomic])
        #if canImport(Darwin) || canImport(Glibc)
        let fd = open(url.path, O_RDWR)
        if fd >= 0 {
            _ = fsync(fd)
            close(fd)
        }
        #endif
    }
}

/// Dependency-free SHA-256 (CryptoKit/CommonCrypto are unavailable
/// on Linux; the local payload fingerprint only needs a stable,
/// collision-resistant integrity check over persisted bytes).
public enum SHA256 {
    private static let k: [UInt32] = [
        0x428a2f98, 0x71374491, 0xb5c0fbcf, 0xe9b5dba5, 0x3956c25b, 0x59f111f1, 0x923f82a4, 0xab1c5ed5,
        0xd807aa98, 0x12835b01, 0x243185be, 0x550c7dc3, 0x72be5d74, 0x80deb1fe, 0x9bdc06a7, 0xc19bf174,
        0xe49b69c1, 0xefbe4786, 0x0fc19dc6, 0x240ca1cc, 0x2de92c6f, 0x4a7484aa, 0x5cb0a9dc, 0x76f988da,
        0x983e5152, 0xa831c66d, 0xb00327c8, 0xbf597fc7, 0xc6e00bf3, 0xd5a79147, 0x06ca6351, 0x14292967,
        0x27b70a85, 0x2e1b2138, 0x4d2c6dfc, 0x53380d13, 0x650a7354, 0x766a0abb, 0x81c2c92e, 0x92722c85,
        0xa2bfe8a1, 0xa81a664b, 0xc24b8b70, 0xc76c51a3, 0xd192e819, 0xd6990624, 0xf40e3585, 0x106aa070,
        0x19a4c116, 0x1e376c08, 0x2748774c, 0x34b0bcb5, 0x391c0cb3, 0x4ed8aa4a, 0x5b9cca4f, 0x682e6ff3,
        0x748f82ee, 0x78a5636f, 0x84c87814, 0x8cc70208, 0x90befffa, 0xa4506ceb, 0xbef9a3f7, 0xc67178f2,
    ]

    public static func hexDigest(of data: Data) -> String {
        digest(of: data).map { String(format: "%02x", $0) }.joined()
    }

    public static func hexDigest(of string: String) -> String {
        hexDigest(of: Data(string.utf8))
    }

    static func digest(of data: Data) -> [UInt8] {
        var h: [UInt32] = [0x6a09e667, 0xbb67ae85, 0x3c6ef372, 0xa54ff53a, 0x510e527f, 0x9b05688c, 0x1f83d9ab, 0x5be0cd19]
        var message = [UInt8](data)
        let bitLength = UInt64(message.count) * 8
        message.append(0x80)
        while message.count % 64 != 56 { message.append(0) }
        for shift in stride(from: 56, through: 0, by: -8) {
            message.append(UInt8((bitLength >> UInt64(shift)) & 0xff))
        }
        func rotr(_ x: UInt32, _ n: UInt32) -> UInt32 { (x >> n) | (x << (32 - n)) }
        for chunkStart in stride(from: 0, to: message.count, by: 64) {
            var w = [UInt32](repeating: 0, count: 64)
            for i in 0..<16 {
                let o = chunkStart + i * 4
                w[i] = UInt32(message[o]) << 24 | UInt32(message[o + 1]) << 16 | UInt32(message[o + 2]) << 8 | UInt32(message[o + 3])
            }
            for i in 16..<64 {
                let s0 = rotr(w[i - 15], 7) ^ rotr(w[i - 15], 18) ^ (w[i - 15] >> 3)
                let s1 = rotr(w[i - 2], 17) ^ rotr(w[i - 2], 19) ^ (w[i - 2] >> 10)
                w[i] = w[i - 16] &+ s0 &+ w[i - 7] &+ s1
            }
            var (a, b, c, d, e, f, g, hh) = (h[0], h[1], h[2], h[3], h[4], h[5], h[6], h[7])
            for i in 0..<64 {
                let s1 = rotr(e, 6) ^ rotr(e, 11) ^ rotr(e, 25)
                let ch = (e & f) ^ (~e & g)
                let t1 = hh &+ s1 &+ ch &+ k[i] &+ w[i]
                let s0 = rotr(a, 2) ^ rotr(a, 13) ^ rotr(a, 22)
                let maj = (a & b) ^ (a & c) ^ (b & c)
                let t2 = s0 &+ maj
                hh = g; g = f; f = e; e = d &+ t1; d = c; c = b; b = a; a = t1 &+ t2
            }
            h[0] &+= a
            h[1] &+= b
            h[2] &+= c
            h[3] &+= d
            h[4] &+= e
            h[5] &+= f
            h[6] &+= g
            h[7] &+= hh
        }
        return h.flatMap { [UInt8($0 >> 24), UInt8(($0 >> 16) & 0xff), UInt8(($0 >> 8) & 0xff), UInt8($0 & 0xff)] }
    }
}
