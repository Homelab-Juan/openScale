import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

/// Current on-disk schema for the measurement history.
///
/// The legacy format (pre-hardening) was a bare JSON array of
/// `OkOkMeasurement` written directly to `measurements.json`. The current
/// format wraps the same records in a versioned envelope:
///
/// ```json
/// {"measurements":[…],"schemaVersion":1}
/// ```
///
/// Legacy bare arrays remain readable (see `MeasurementHistoryStore.load()` /
/// `migrateIfNeeded()`) and migrate losslessly: UUIDs, timestamps, variants,
/// weights, impedances and stored composition values are carried over
/// verbatim — nothing is recomputed.
public struct MeasurementHistoryEnvelope: Codable, Equatable, Sendable {
    /// Schema version written by this build.
    public static let currentSchemaVersion = 1

    public var schemaVersion: Int
    public var measurements: [OkOkMeasurement]

    public init(measurements: [OkOkMeasurement]) {
        self.schemaVersion = Self.currentSchemaVersion
        self.measurements = measurements
    }
}

/// Outcome of a successful (non-throwing) load.
public enum MeasurementHistoryLoadResult: Equatable, Sendable {
    /// No history file exists yet (first run). This is a writable empty
    /// history — distinct from a corrupt file, which throws.
    case notFound
    /// Legacy bare-array file. Readable, but not yet migrated.
    case legacy([OkOkMeasurement])
    /// Current versioned-envelope file.
    case current([OkOkMeasurement])

    public var measurements: [OkOkMeasurement] {
        switch self {
        case .notFound: return []
        case .legacy(let records), .current(let records): return records
        }
    }
}

/// Outcome of `MeasurementHistoryStore.migrateIfNeeded()`.
public enum MeasurementHistoryMigrationOutcome: Equatable, Sendable {
    case notFound
    case alreadyCurrent(recordCount: Int)
    case migrated(recordCount: Int)
}

/// Errors thrown by `MeasurementHistoryStore`.
///
/// No case ever carries file contents, decode descriptions, or measurement
/// values: diagnostics are limited to byte counts, a non-cryptographic
/// fingerprint, schema versions, record counts, and `NSError` domain/code.
public enum MeasurementHistoryStoreError: Error, Equatable, Sendable {
    public enum Stage: String, Equatable, Sendable {
        case createDirectory
        case readPrimary
        case readBackup
        case encode
        case writeTemporary
        case verifyTemporary
        case backupPrimary
        case replacePrimary
        case verifyCommitted
        case rollbackCommitted
        case quarantinePrimary
        case removePrimary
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

/// Inspection result for the backup candidate `restoreFromBackup()` would use.
public enum MeasurementHistoryBackupInspection: Equatable, Sendable {
    case absent
    case valid(recordCount: Int, byteCount: Int, isLegacyFormat: Bool)
    case corrupted(byteCount: Int, fingerprint: String)
    case unsupportedVersion(found: Int, supported: Int)
    case unreadable(domain: String, code: Int)
}

/// Value-free diagnostics over the primary and backup files (safe to show in
/// UI / share sheets): classifications, counts, byte sizes, fingerprints.
public struct MeasurementHistoryDiagnostics: Equatable, Sendable {
    public var primary: String
    public var rollingBackup: String
    public var legacyBackup: String
    public var supportedSchemaVersion: Int

    public init(primary: String, rollingBackup: String, legacyBackup: String, supportedSchemaVersion: Int) {
        self.primary = primary
        self.rollingBackup = rollingBackup
        self.legacyBackup = legacyBackup
        self.supportedSchemaVersion = supportedSchemaVersion
    }

    public var text: String {
        """
        Measurement history diagnostics (supported schema version \(supportedSchemaVersion))
        Primary: \(primary)
        Rolling backup: \(rollingBackup)
        Legacy backup: \(legacyBackup)
        """
    }
}

/// Corruption-safe, versioned, whole-file JSON store for `OkOkMeasurement`s.
///
/// Replaces the former `try?`-everywhere load/save in `AppModel`:
///
/// - Decoding never silently becomes an empty history. A missing file is a
///   legitimate writable empty history; malformed/truncated bytes and
///   unsupported future schema versions throw (`MeasurementHistoryStoreError`)
///   and leave the file byte-for-byte unchanged.
/// - `load()` is side-effect-free (no writes, no migration, no directory
///   creation). Migration is the explicit `migrateIfNeeded()` step.
/// - Writes are verify-before-commit: encode → write temp sibling in the same
///   directory → re-read and verify → refresh the rolling backup (byte copy of
///   the previous primary) → atomic `rename(2)` over the primary → re-read and
///   verify, rolling back to the previous bytes if the committed file does not
///   verify. The injected `writeTemporary` closure is the only seam; the store
///   owns backup ordering, verification, and the final replace.
/// - A `save` over a corrupt/unsupported primary is refused by re-reading the
///   primary first (defense in depth, independent of the caller's state), so
///   an unreadable history can never be overwritten by inserts or deletes.
///
/// File layout (all siblings of `fileURL`):
///
/// - `measurements.json` — primary (same path as before hardening)
/// - `measurements.json.bak` — rolling backup: previous primary, refreshed
///   before each successful replace
/// - `measurements.legacy.bak` — one-time byte copy of the original legacy
///   bare-array file, taken by the first migration; never overwritten
/// - `measurements.json.quarantine` (`-2`, `-3`, …) — byte copy of a corrupt
///   primary, made before any deliberate recovery removes/replaces it
/// - `*.tmp-<UUID>` — in-flight temporaries (same directory/filesystem)
///
/// Pure Foundation: testable on Linux without SwiftUI/CoreBluetooth. Every
/// public operation on one instance is serialized with a recursive lock, so
/// concurrent callers on that instance cannot interleave the
/// read-check-commit sequence or sweep each other's temporaries. The app
/// shares a single instance (`AppModel` is `@MainActor`); callers must do
/// the same for a given file — the lock does not coordinate separate
/// instances pointing at the same path.
public final class MeasurementHistoryStore {
    public let fileURL: URL
    /// Rolling backup (`<primary>.bak` unless overridden at init).
    public let backupURL: URL
    /// One-time legacy backup (`<stem>.legacy.bak` unless overridden at init).
    public let legacyBackupURL: URL

    private let writeTemporary: (Data, URL) throws -> Void

    /// Serializes public operations on this instance (see type doc).
    /// Recursive so internal helpers and the `blockedError` accessor may
    /// re-enter while an operation is in flight on the same thread.
    private let lock = NSRecursiveLock()

    private var _blockedError: MeasurementHistoryStoreError?

    /// The corruption/unsupported error that currently blocks saves, if any.
    /// Set when a load/save/migration encounters an unreadable primary;
    /// cleared by the next successful load/save/restore/discard.
    public private(set) var blockedError: MeasurementHistoryStoreError? {
        get {
            lock.lock()
            defer { lock.unlock() }
            return _blockedError
        }
        set {
            lock.lock()
            defer { lock.unlock() }
            _blockedError = newValue
        }
    }

    /// `false` while a corrupt/unsupported/unreadable primary is unresolved.
    /// `save` re-validates the primary on every call regardless of this flag.
    public var isWritable: Bool { blockedError == nil }

    /// - Parameters:
    ///   - fileURL: primary history file (its directory is created lazily by
    ///     `save`/`migrateIfNeeded`, never by init or `load`).
    ///   - backupURL: rolling backup override (test seam).
    ///   - legacyBackupURL: one-time legacy backup override (test seam).
    ///   - writeTemporary: writes the encoded envelope to the temp sibling
    ///     URL. Injectable for failure-injection tests; the store still owns
    ///     verification and the atomic replace, so a writer that throws or
    ///     writes garbage cannot touch the primary. Backup/quarantine
    ///     publications bypass this closure (direct atomic writes).
    public init(
        fileURL: URL,
        backupURL: URL? = nil,
        legacyBackupURL: URL? = nil,
        writeTemporary: ((Data, URL) throws -> Void)? = nil
    ) {
        self.fileURL = fileURL
        self.backupURL = backupURL ?? URL(fileURLWithPath: fileURL.path + ".bak")
        if let legacyBackupURL {
            self.legacyBackupURL = legacyBackupURL
        } else {
            let stem = fileURL.deletingPathExtension().lastPathComponent
            self.legacyBackupURL = fileURL
                .deletingLastPathComponent()
                .appendingPathComponent(stem + ".legacy.bak")
        }
        self.writeTemporary = writeTemporary ?? Self.defaultWriteTemporary
    }

    // MARK: - Classification

    enum Classification: Equatable {
        case legacy([OkOkMeasurement])
        case current([OkOkMeasurement])
        case corrupted(byteCount: Int, fingerprint: String)
        case unsupported(found: Int)
    }

    private struct SchemaVersionProbe: Codable {
        let schemaVersion: Int
    }

    static func fingerprint(of data: Data) -> String {
        // FNV-1a 64-bit: deterministic across processes (unlike hashValue)
        // and dependency-free (CryptoKit/CommonCrypto unavailable on Linux).
        // Diagnostic only — not a security hash.
        var hash: UInt64 = 0xcbf2_9ce4_8422_2325
        for byte in data {
            hash ^= UInt64(byte)
            hash &*= 0x1000_0000_01b3
        }
        return String(format: "%016llx", hash)
    }

    static func classify(_ data: Data) -> Classification {
        let decoder = makeDecoder()
        // Version gate first: an envelope-shaped object with a schemaVersion
        // is judged by its version before any record decoding is attempted.
        if let probe = try? decoder.decode(SchemaVersionProbe.self, from: data) {
            if probe.schemaVersion == MeasurementHistoryEnvelope.currentSchemaVersion {
                if let envelope = try? decoder.decode(MeasurementHistoryEnvelope.self, from: data) {
                    return .current(envelope.measurements)
                }
                return .corrupted(byteCount: data.count, fingerprint: fingerprint(of: data))
            }
            return .unsupported(found: probe.schemaVersion)
        }
        // Legacy bare array (cannot satisfy the object probe above).
        if let records = try? decoder.decode([OkOkMeasurement].self, from: data) {
            return .legacy(records)
        }
        return .corrupted(byteCount: data.count, fingerprint: fingerprint(of: data))
    }

    private static func makeDecoder() -> JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }

    private static func makeEncoder() -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys]
        return encoder
    }

    private func encodeEnvelope(_ records: [OkOkMeasurement]) throws -> Data {
        do {
            return try Self.makeEncoder().encode(MeasurementHistoryEnvelope(measurements: records))
        } catch {
            throw Self.ioError(.encode, error)
        }
    }

    /// Records as they will exist after an encode→decode round-trip.
    /// `.iso8601` drops fractional seconds, so verification compares against
    /// this normalized form rather than the in-memory originals.
    private func normalizedRecords(encodedAs envelopeData: Data) throws -> [OkOkMeasurement] {
        guard let envelope = try? Self.makeDecoder().decode(MeasurementHistoryEnvelope.self, from: envelopeData) else {
            throw MeasurementHistoryStoreError.verificationFailed(stage: .verifyTemporary)
        }
        return envelope.measurements
    }

    // MARK: - Load (side-effect-free)

    /// Reads and classifies the primary file. Never writes, migrates, or
    /// creates directories.
    ///
    /// - Throws: `.corrupted` / `.unsupportedVersion` for unreadable content
    ///   (file left byte-for-byte unchanged), `.ioFailed(.readPrimary)` for
    ///   I/O errors such as an unreadable/locked file.
    public func load() throws -> MeasurementHistoryLoadResult {
        lock.lock()
        defer { lock.unlock() }
        switch try readPrimary() {
        case .absent:
            blockedError = nil
            return .notFound
        case .present(_, let classification):
            switch classification {
            case .legacy(let records):
                blockedError = nil
                return .legacy(records)
            case .current(let records):
                blockedError = nil
                return .current(records)
            case .corrupted(let byteCount, let fingerprint):
                let error = MeasurementHistoryStoreError.corrupted(byteCount: byteCount, fingerprint: fingerprint)
                blockedError = error
                throw error
            case .unsupported(let found):
                let error = MeasurementHistoryStoreError.unsupportedVersion(
                    found: found, supported: MeasurementHistoryEnvelope.currentSchemaVersion)
                blockedError = error
                throw error
            }
        }
    }

    // MARK: - Migration

    /// Explicit, atomic legacy→current migration. `load()` alone never
    /// rewrites the file; call this once at launch if desired.
    ///
    /// For a legacy file: (1) publish a byte-exact copy to `legacyBackupURL`
    /// (never overwriting an existing one), (2) encode the versioned envelope
    /// and verify it round-trips to the same records, (3) refresh the rolling
    /// backup from the legacy bytes, (4) atomically replace the primary,
    /// (5) re-verify the committed file (rolling back on mismatch). Any
    /// failure before the rename leaves the legacy primary untouched with the
    /// legacy backup retained, so migration retries cleanly next launch.
    @discardableResult
    public func migrateIfNeeded() throws -> MeasurementHistoryMigrationOutcome {
        lock.lock()
        defer { lock.unlock() }
        switch try readPrimary() {
        case .absent:
            blockedError = nil
            return .notFound
        case .present(let data, let classification):
            switch classification {
            case .current(let records):
                blockedError = nil
                return .alreadyCurrent(recordCount: records.count)
            case .legacy(let records):
                try ensureLegacyBackup(originalBytes: data)
                try commit(records: records, previousPrimaryBytes: data, refreshRollingBackup: true)
                blockedError = nil
                return .migrated(recordCount: records.count)
            case .corrupted(let byteCount, let fingerprint):
                let error = MeasurementHistoryStoreError.corrupted(byteCount: byteCount, fingerprint: fingerprint)
                blockedError = error
                throw error
            case .unsupported(let found):
                let error = MeasurementHistoryStoreError.unsupportedVersion(
                    found: found, supported: MeasurementHistoryEnvelope.currentSchemaVersion)
                blockedError = error
                throw error
            }
        }
    }

    // MARK: - Save

    /// Atomically replaces the primary with the versioned envelope for
    /// `records`, after re-validating the existing primary.
    ///
    /// Refuses (throwing, touching nothing) while the primary is corrupt,
    /// unsupported, or unreadable. From a legacy primary, the first save also
    /// preserves the one-time legacy backup before replacing anything.
    /// On success the new file has been verified on disk; on failure the
    /// previous valid file is byte-for-byte intact.
    public func save(_ records: [OkOkMeasurement]) throws {
        lock.lock()
        defer { lock.unlock() }
        let previousBytes: Data?
        switch try readPrimary() {
        case .absent:
            previousBytes = nil
        case .present(let data, let classification):
            switch classification {
            case .legacy:
                try ensureLegacyBackup(originalBytes: data)
                previousBytes = data
            case .current:
                previousBytes = data
            case .corrupted(let byteCount, let fingerprint):
                let error = MeasurementHistoryStoreError.corrupted(byteCount: byteCount, fingerprint: fingerprint)
                blockedError = error
                throw error
            case .unsupported(let found):
                let error = MeasurementHistoryStoreError.unsupportedVersion(
                    found: found, supported: MeasurementHistoryEnvelope.currentSchemaVersion)
                blockedError = error
                throw error
            }
        }
        try commit(records: records, previousPrimaryBytes: previousBytes, refreshRollingBackup: true)
        blockedError = nil
    }

    // MARK: - Backup inspection, restore, discard

    /// Classifies the backup candidate (first valid of rolling backup, then
    /// legacy backup; if neither is valid, the first one present, so the
    /// failure reason is still reported) without mutating anything.
    public func inspectBackup() -> MeasurementHistoryBackupInspection {
        lock.lock()
        defer { lock.unlock() }
        guard let url = backupCandidateURL() else { return .absent }
        let data: Data
        do {
            data = try Data(contentsOf: url)
        } catch {
            let nsError = error as NSError
            return .unreadable(domain: nsError.domain, code: nsError.code)
        }
        switch Self.classify(data) {
        case .legacy(let records):
            return .valid(recordCount: records.count, byteCount: data.count, isLegacyFormat: true)
        case .current(let records):
            return .valid(recordCount: records.count, byteCount: data.count, isLegacyFormat: false)
        case .corrupted(let byteCount, let fingerprint):
            return .corrupted(byteCount: byteCount, fingerprint: fingerprint)
        case .unsupported(let found):
            return .unsupportedVersion(found: found, supported: MeasurementHistoryEnvelope.currentSchemaVersion)
        }
    }

    /// Deliberate recovery: replaces an unreadable primary with the backup's
    /// records. The corrupt primary is first quarantined byte-for-byte; the
    /// rolling backup is *not* overwritten with the corrupt bytes.
    ///
    /// Refuses to run over a valid primary (never silently restore a stale
    /// backup over a newer valid file; no timestamp comparisons).
    @discardableResult
    public func restoreFromBackup() throws -> [OkOkMeasurement] {
        lock.lock()
        defer { lock.unlock() }
        let primary: PrimaryRead
        do {
            primary = try readPrimary()
        } catch let error as MeasurementHistoryStoreError {
            blockedError = error
            throw error
        }

        var primaryBytes: Data?
        var primaryBlockedError: MeasurementHistoryStoreError?
        switch primary {
        case .absent:
            break
        case .present(let data, let classification):
            switch classification {
            case .legacy, .current:
                throw MeasurementHistoryStoreError.refusingRestoreOverValidPrimary
            case .corrupted(let byteCount, let fingerprint):
                primaryBytes = data
                primaryBlockedError = .corrupted(byteCount: byteCount, fingerprint: fingerprint)
            case .unsupported(let found):
                primaryBytes = data
                primaryBlockedError = .unsupportedVersion(
                    found: found, supported: MeasurementHistoryEnvelope.currentSchemaVersion)
            }
        }

        guard let candidateURL = backupCandidateURL() else {
            throw MeasurementHistoryStoreError.backupMissing
        }
        let backupData: Data
        do {
            backupData = try Data(contentsOf: candidateURL)
        } catch {
            throw Self.ioError(.readBackup, error)
        }
        let backupRecords: [OkOkMeasurement]
        switch Self.classify(backupData) {
        case .legacy(let records), .current(let records):
            backupRecords = records
        case .corrupted(let byteCount, let fingerprint):
            throw MeasurementHistoryStoreError.corruptedBackup(byteCount: byteCount, fingerprint: fingerprint)
        case .unsupported(let found):
            throw MeasurementHistoryStoreError.unsupportedVersion(
                found: found, supported: MeasurementHistoryEnvelope.currentSchemaVersion)
        }

        if let primaryBytes {
            try publishAtomically(primaryBytes, to: nextQuarantineURL(), stage: .quarantinePrimary)
        }
        do {
            try commit(records: backupRecords, previousPrimaryBytes: primaryBytes, refreshRollingBackup: false)
        } catch {
            if let primaryBlockedError { blockedError = primaryBlockedError }
            throw error
        }
        blockedError = nil
        return backupRecords
    }

    /// Deliberate "start empty" recovery: quarantines a byte-exact copy of the
    /// corrupt/unsupported primary, then removes it (next load is `.notFound`,
    /// writable). Refuses over a valid primary. Backups are retained.
    public func quarantineCorruptPrimaryAndRemove() throws {
        lock.lock()
        defer { lock.unlock() }
        let primary: PrimaryRead
        do {
            primary = try readPrimary()
        } catch let error as MeasurementHistoryStoreError {
            blockedError = error
            throw error
        }
        switch primary {
        case .absent:
            blockedError = nil
            return
        case .present(let data, let classification):
            switch classification {
            case .legacy, .current:
                throw MeasurementHistoryStoreError.refusingDiscardOfValidPrimary
            case .corrupted, .unsupported:
                try publishAtomically(data, to: nextQuarantineURL(), stage: .quarantinePrimary)
                do {
                    try FileManager.default.removeItem(at: fileURL)
                } catch {
                    blockedError = primaryBlockedError(for: classification)
                    throw Self.ioError(.removePrimary, error)
                }
                fsyncDirectory(at: fileURL.deletingLastPathComponent())
                blockedError = nil
            }
        }
    }

    /// Value-free summary of primary/backup state for UI and diagnostics.
    public func diagnostics() -> MeasurementHistoryDiagnostics {
        lock.lock()
        defer { lock.unlock() }
        return MeasurementHistoryDiagnostics(
            primary: describe(fileURL),
            rollingBackup: describe(backupURL),
            legacyBackup: describe(legacyBackupURL),
            supportedSchemaVersion: MeasurementHistoryEnvelope.currentSchemaVersion
        )
    }

    // MARK: - Commit core

    /// Verify-before-commit replacement of the primary. See the type doc for
    /// the step order. `previousPrimaryBytes` is the byte-exact content being
    /// replaced (rollback target); the rolling backup is refreshed from it
    /// only when `refreshRollingBackup` is true.
    private func commit(records: [OkOkMeasurement], previousPrimaryBytes: Data?, refreshRollingBackup: Bool) throws {
        sweepStaleTemporaries()
        let directory = fileURL.deletingLastPathComponent()
        try ensureDirectory(directory)

        let envelopeData = try encodeEnvelope(records)
        let expected = try normalizedRecords(encodedAs: envelopeData)

        let tempURL = directory.appendingPathComponent(fileURL.lastPathComponent + ".tmp-" + UUID().uuidString)
        var committed = false
        defer {
            if !committed { try? FileManager.default.removeItem(at: tempURL) }
        }

        do {
            try writeTemporary(envelopeData, tempURL)
        } catch {
            throw Self.ioError(.writeTemporary, error)
        }
        applyFileProtection(to: tempURL)

        // Verify the temp before touching primary or backup.
        guard let tempData = try? Data(contentsOf: tempURL),
              case .current(let tempRecords) = Self.classify(tempData),
              tempRecords == expected
        else {
            throw MeasurementHistoryStoreError.verificationFailed(stage: .verifyTemporary)
        }

        // Refresh the rolling backup from the previous primary. Only now —
        // after the temp verified — may anything else change.
        if refreshRollingBackup, let previousPrimaryBytes {
            try publishAtomically(previousPrimaryBytes, to: backupURL, stage: .backupPrimary)
        }

        // Atomic commit: same-directory rename over any existing file.
        try renameAtomically(from: tempURL, to: fileURL, stage: .replacePrimary)
        committed = true
        fsyncDirectory(at: directory)

        // Post-commit verification with rollback to the previous bytes.
        let verified: Bool
        if let committedData = try? Data(contentsOf: fileURL),
           case .current(let committedRecords) = Self.classify(committedData) {
            verified = committedRecords == expected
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
            } catch let error as MeasurementHistoryStoreError {
                throw error
            } catch {
                throw Self.ioError(.rollbackCommitted, error)
            }
            throw MeasurementHistoryStoreError.verificationFailed(stage: .verifyCommitted)
        }
    }

    /// Publishes `data` to `destination` via temp-sibling + verify + rename.
    /// Used for backups and quarantine (bypasses the injected writer).
    private func publishAtomically(_ data: Data, to destination: URL, stage: MeasurementHistoryStoreError.Stage) throws {
        if isDirectory(destination) {
            throw MeasurementHistoryStoreError.ioFailed(
                stage: stage, domain: "NSPOSIXErrorDomain", code: Int(EISDIR))
        }
        let directory = destination.deletingLastPathComponent()
        try ensureDirectory(directory)
        let tempURL = directory.appendingPathComponent(destination.lastPathComponent + ".tmp-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: tempURL) }

        do {
            try data.write(to: tempURL, options: [.atomic])
        } catch {
            throw Self.ioError(stage, error)
        }
        applyFileProtection(to: tempURL)
        guard let written = try? Data(contentsOf: tempURL), written == data else {
            throw MeasurementHistoryStoreError.verificationFailed(stage: stage)
        }
        // For the primary-rollback path the stage already names the purpose;
        // rename failures surface as that stage too.
        try renameAtomically(from: tempURL, to: destination, stage: stage)
        fsyncDirectory(at: directory)
    }

    private func ensureLegacyBackup(originalBytes: Data) throws {
        if FileManager.default.fileExists(atPath: legacyBackupURL.path) {
            if isDirectory(legacyBackupURL) {
                throw MeasurementHistoryStoreError.ioFailed(
                    stage: .backupPrimary, domain: "NSPOSIXErrorDomain", code: Int(EISDIR))
            }
            return // First preserved copy wins; never overwrite it.
        }
        try publishAtomically(originalBytes, to: legacyBackupURL, stage: .backupPrimary)
    }

    private func sweepStaleTemporaries() {
        let directory = fileURL.deletingLastPathComponent()
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: directory.path) else { return }
        for name in names where name.contains(".tmp-") {
            try? FileManager.default.removeItem(at: directory.appendingPathComponent(name))
        }
    }

    // MARK: - Primary/backup reading helpers

    private enum PrimaryRead {
        case absent
        case present(Data, Classification)
    }

    private func readPrimary() throws -> PrimaryRead {
        guard FileManager.default.fileExists(atPath: fileURL.path) else { return .absent }
        let data: Data
        do {
            data = try Data(contentsOf: fileURL)
        } catch {
            let error = Self.ioError(.readPrimary, error)
            blockedError = error
            throw error
        }
        return .present(data, Self.classify(data))
    }

    /// The backup `restoreFromBackup()` would use: the first *valid* file
    /// among rolling backup, then legacy backup (a corrupt rolling backup
    /// must not mask a valid legacy one). If neither is valid, the first
    /// present file, so callers still report its corruption/unsupported
    /// version instead of a misleading "missing".
    private func backupCandidateURL() -> URL? {
        var firstPresent: URL?
        for url in [backupURL, legacyBackupURL] {
            guard FileManager.default.fileExists(atPath: url.path) else { continue }
            if firstPresent == nil { firstPresent = url }
            if let data = try? Data(contentsOf: url) {
                switch Self.classify(data) {
                case .legacy, .current:
                    return url
                case .corrupted, .unsupported:
                    continue
                }
            }
        }
        return firstPresent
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

    private func primaryBlockedError(for classification: Classification) -> MeasurementHistoryStoreError? {
        switch classification {
        case .corrupted(let byteCount, let fingerprint):
            return .corrupted(byteCount: byteCount, fingerprint: fingerprint)
        case .unsupported(let found):
            return .unsupportedVersion(
                found: found, supported: MeasurementHistoryEnvelope.currentSchemaVersion)
        case .legacy, .current:
            return nil
        }
    }

    private func describe(_ url: URL) -> String {
        guard FileManager.default.fileExists(atPath: url.path) else { return "missing" }
        guard let data = try? Data(contentsOf: url) else { return "present but unreadable" }
        switch Self.classify(data) {
        case .legacy(let records):
            return "legacy bare array, \(records.count) record(s), \(data.count) byte(s)"
        case .current(let records):
            return "schema version \(MeasurementHistoryEnvelope.currentSchemaVersion), \(records.count) record(s), \(data.count) byte(s)"
        case .corrupted(let byteCount, let fingerprint):
            return "corrupt/unreadable content, \(byteCount) byte(s), fingerprint \(fingerprint)"
        case .unsupported(let found):
            return "unsupported schema version \(found) (supported \(MeasurementHistoryEnvelope.currentSchemaVersion)), \(data.count) byte(s)"
        }
    }

    // MARK: - Filesystem primitives

    private func ensureDirectory(_ directory: URL) throws {
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        } catch {
            throw Self.ioError(.createDirectory, error)
        }
        applyFileProtection(to: directory)
    }

    private func renameAtomically(from source: URL, to destination: URL, stage: MeasurementHistoryStoreError.Stage) throws {
        let result = rename(source.path, destination.path)
        if result != 0 {
            let code = errno
            throw MeasurementHistoryStoreError.ioFailed(
                stage: stage, domain: "NSPOSIXErrorDomain", code: Int(code))
        }
    }

    /// Best-effort directory fsync after a rename (power-loss hardening;
    /// rename itself is already atomic within a running system).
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
        // iOS: measurements are sensitive personal data; complete file
        // protection keeps them encrypted at rest until first unlock.
        // (Unavailable on Linux/macOS Foundation; defaults apply there.
        // `os(iOS)`, not `canImport(Darwin)`, so macOS builds skip this.)
        try? FileManager.default.setAttributes(
            [.protectionKey: FileProtectionType.complete], ofItemAtPath: url.path)
        #endif
    }

    private func isDirectory(_ url: URL) -> Bool {
        var isDirectory = ObjCBool(false)
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory) else { return false }
        return isDirectory.boolValue
    }

    private static func ioError(_ stage: MeasurementHistoryStoreError.Stage, _ error: Error) -> MeasurementHistoryStoreError {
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
