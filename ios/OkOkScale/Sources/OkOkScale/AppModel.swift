#if canImport(SwiftUI)
import Combine
import Foundation
import OkOkCore

/// Thrown by the finalizer commit closure when the history is
/// blocked; the user-facing message is already published on the model.
enum FinalizedCommitError: Error {
    case historyBlocked
}

/// Whether the pairing UI should clear its token field after an
/// attempt: discarded when the token may have been consumed,
/// kept only on definitive server rejections.
enum PairingAttemptOutcome {
    case paired
    case tokenKept
    case tokenDiscarded
}

enum DisplayUnit: String, CaseIterable, Codable {
    case kg
    case lb

    var label: String { rawValue }

    /// Format a kilogram value in this unit with one decimal, e.g. "70.5 kg".
    func format(_ kg: Float) -> String {
        switch self {
        case .kg:
            return String(format: "%.1f kg", kg)
        case .lb:
            return String(format: "%.1f lb", kg * 2.20462)
        }
    }

    func formatKgValue(_ kg: Float) -> String {
        switch self {
        case .kg:
            return String(format: "%.1f", kg)
        case .lb:
            return String(format: "%.1f", kg * 2.20462)
        }
    }
}

/// App state: profile, saved measurements, live scale reading, debug log.
///
/// Persistence is deliberately dependency-free (JSON file + UserDefaults):
/// GRDB/SwiftData remain options later, but a personal weigh-in log does not
/// need a database framework — and SwiftData's `@Model` macro is a known
/// pain point when building with xtool on Linux. Measurement history goes
/// through `MeasurementHistoryStore` (OkOkCore): a versioned envelope over
/// the same `measurements.json` path, legacy bare-array migration, atomic
/// verify-before-commit writes with rolling/legacy backups, and a blocked
/// (never silently emptied) state when the file is unreadable.
///
/// `ObservableObject`/`@Published` rather than `@Observable`: the `@Observable`
/// macro from the Darwin SDK has a known version-coupling regression with
/// Swift 6.2 on Linux (xtool issue #197), and this app does not need the macro.
@MainActor
final class AppModel: ObservableObject {
    @Published var profile: ScaleProfile {
        didSet { saveProfile() }
    }
    @Published var displayUnit: DisplayUnit {
        didSet { UserDefaults.standard.set(displayUnit.rawValue, forKey: Self.unitKey) }
    }
    /// Saved history. Mutations go through `mutateMeasurements` (save first,
    /// publish after commit) — deliberately no `didSet` autosave, which used
    /// to turn a failed load (`[]`) into a file overwrite on first mutation.
    @Published var measurements: [OkOkMeasurement]

    /// Non-nil while the on-disk history is corrupt, unsupported, or
    /// unreadable. The primary file is preserved untouched and new weigh-ins
    /// are not saved until the user restores a backup or starts empty.
    @Published private(set) var historyLoadErrorMessage: String?
    /// Last save failure (previous valid file kept). Shown in the history card.
    @Published private(set) var historySaveErrorMessage: String?
    /// Non-blocking: legacy history loaded but its one-time migration failed;
    /// the original file is unchanged and migration retries on next save.
    @Published private(set) var historyMigrationWarningMessage: String?
    /// Value-free diagnostics over primary/backup state (counts/bytes only).
    @Published private(set) var historyDiagnosticsText = ""
    /// Record count of the backup `restoreHistoryFromBackup()` would use.
    @Published private(set) var backupRecordCount: Int?

    /// Latest parsed frame (preview or final) for the live readout.
    @Published var liveReading: OkOkReading?
    @Published var isScanning = false
    @Published var bluetoothPoweredOn = false
    @Published var bluetoothAuthorized = false
    @Published var logEntries: [AdvertisementLogEntry] = []

    private let scanner = BleScanner()
    private let measurementStore: MeasurementHistoryStore
    /// Lazy: its commit closure captures `self`, which is not fully
    /// initialized while `init` is still wiring scanner callbacks.
    /// The closure runs on the main queue (BLE delegate + AppModel
    /// are main-serialized); `assumeIsolated` makes that contract
    /// explicit and Swift 6-mode safe — off-main invocation traps
    /// instead of racing published state.
    private lazy var finalizer: MeasurementFinalizer = MeasurementFinalizer(commit: { [weak self] measurement in
        guard let self else { throw FinalizedCommitError.historyBlocked }
        try MainActor.assumeIsolated {
            try self.persistFinalized(measurement)
        }
    })

    // MARK: Recuerdos pairing (Slice F)

    private let deviceSlotStore = UserDefaultsDeviceSlotStore()
    /// Opaque slot minted/loaded once at launch; the same string is
    /// enrolled at pairing and stamped into every new capture.
    private let deviceSlot: String
    private let credentialStore: DeviceCredentialStore = KeychainCredentialStore()
    private lazy var pairingClient = PairingClient(
        transport: URLSessionTransport(),
        slotStore: deviceSlotStore,
        credentialStore: credentialStore
    )

    /// Normalized persisted Recuerdos base URL, nil until saved.
    @Published private(set) var savedServerURLString: String?
    /// Editable draft bound to the settings field.
    @Published var serverURLDraft = ""
    @Published private(set) var serverURLSaveErrorMessage: String?
    /// Paired state is purely local: a credential exists in Keychain.
    @Published private(set) var isPaired = false
    @Published private(set) var pairingInProgress = false
    @Published private(set) var pairingMessage: String?
    /// Whether the profile in use was ever explicitly configured by
    /// the user (persisted flag or inferred once at launch from a
    /// pre-flag valid profile). Drives snapshot `profileConfigStatus`;
    /// calculation falls back to the fabricated default while false.
    private var profileIsConfigured = false
    private var activeSession: UUID?
    private var activeScanGeneration: Int?
    private static let profileKey = "profile"
    private static let profileConfiguredKey = "profileConfigured"
    private static let unitKey = "displayUnit"
    private static let serverURLKey = "recuerdosBaseURL"
    private static let blockedHistoryMessage =
        "Saved history is unreadable and was left unchanged. New weigh-ins won't be saved until you recover it above — the original file is preserved."
    private static let genericHistoryErrorMessage =
        "Your measurement history couldn't be read or written. The previous history file was left unchanged."

    init() {
        // Historical classification (Slice B): absent key = fabricated
        // default, valid key = user configured at least once, invalid
        // key = unknown (values unusable, fabricated default is used
        // for calculation and never claimed as configured). A valid
        // pre-flag profile persists the explicit flag once, here.
        let configuredFlag: Bool? = UserDefaults.standard.object(forKey: Self.profileConfiguredKey) != nil
            ? UserDefaults.standard.bool(forKey: Self.profileConfiguredKey)
            : nil
        let classification = ProfileProvenance.classify(
            profileData: UserDefaults.standard.data(forKey: Self.profileKey),
            configuredFlag: configuredFlag
        )
        profile = classification.profile ?? ProfileProvenance.fabricatedDefault
        profileIsConfigured = classification.status == .userConfigured
        if classification.shouldPersistConfiguredFlag {
            UserDefaults.standard.set(true, forKey: Self.profileConfiguredKey)
        }
        deviceSlot = deviceSlotStore.loadOrCreate()
        if let storedServerURL = UserDefaults.standard.string(forKey: Self.serverURLKey),
           let validated = RecuerdosServerURL.validatedBaseURL(from: storedServerURL) {
            savedServerURLString = validated.absoluteString
            serverURLDraft = validated.absoluteString
        } else {
            serverURLDraft = UserDefaults.standard.string(forKey: Self.serverURLKey) ?? ""
        }
        isPaired = credentialStore.hasCredential()
        if let raw = UserDefaults.standard.string(forKey: Self.unitKey),
           let unit = DisplayUnit(rawValue: raw) {
            displayUnit = unit
        } else {
            displayUnit = .kg
        }
        let store = MeasurementHistoryStore(fileURL: Self.measurementsFileURL())
        measurementStore = store
        var loaded: [OkOkMeasurement] = []
        var loadError: String?
        var migrationWarning: String?
        do {
            let result = try store.load()
            loaded = result.measurements
            if case .legacy = result {
                do {
                    _ = try store.migrateIfNeeded()
                } catch {
                    migrationWarning =
                        "Your existing history loaded, but could not be migrated to the current format yet. The original file is unchanged and migration will retry on the next save."
                    // If migrateIfNeeded's re-read found the primary
                    // unreadable (it changed on disk after load()), the
                    // store is blocked: surface that as the load error
                    // too, so the recovery card shows instead of only the
                    // non-blocking migration warning.
                    if !store.isWritable, let blocked = store.blockedError {
                        loadError = Self.userMessage(for: blocked)
                    }
                }
            }
        } catch let error as MeasurementHistoryStoreError {
            loadError = Self.userMessage(for: error)
        } catch {
            loadError = Self.genericHistoryErrorMessage
        }
        measurements = loaded
        historyLoadErrorMessage = loadError
        historyMigrationWarningMessage = migrationWarning
        historyDiagnosticsText = store.diagnostics().text
        if case .valid(let recordCount, _, _) = store.inspectBackup() {
            backupRecordCount = recordCount
        }

        scanner.onStateChange = { [weak self] poweredOn, authorized in
            self?.bluetoothPoweredOn = poweredOn
            self?.bluetoothAuthorized = authorized
            if !poweredOn { self?.isScanning = false }
        }
        scanner.onAdvertisement = { [weak self] entry in
            guard let self else { return }
            logEntries.insert(entry, at: 0)
            if logEntries.count > 60 { logEntries.removeLast(logEntries.count - 60) }
        }
        scanner.onReading = { [weak self] reading, generation in
            self?.handle(reading: reading, generation: generation)
        }
    }

    // MARK: - Scanning

    func toggleScan() {
        if isScanning {
            scanner.stopScan()
            isScanning = false
            activeSession = nil
            activeScanGeneration = nil
        } else {
            liveReading = nil
            // Explicit scan start resets the finalization latch; the
            // session token + scanner generation reject delayed
            // callbacks from any previous session.
            activeSession = finalizer.beginSession()
            scanner.startScan()
            isScanning = scanner.isScanning
            activeScanGeneration = scanner.scanGeneration
            if !isScanning {
                activeSession = nil
                activeScanGeneration = nil
            }
        }
    }

    private func handle(reading: OkOkReading, generation: Int) {
        // Stale callbacks (previous session / after stop) touch
        // neither the live readout nor finalization.
        guard generation == activeScanGeneration, let session = activeSession else { return }
        liveReading = reading
        guard reading.isFinal else { return }

        // Exactly-once finalization (Slice A): the finalizer mints
        // the UUID once, freezes capture metadata, and commits via
        // the save-first closure. Only a successful commit stops the
        // scan; a failed commit keeps scanning so a later final
        // frame retries the same pending measurement.
        let outcome = finalizer.finalize(reading: reading, session: session, context: captureContext())
        if case .finalized = outcome {
            scanner.stopScan()
            isScanning = false
            activeSession = nil
            activeScanGeneration = nil
        }
    }

    /// Capture inputs frozen at finalization: current profile values,
    /// configured-vs-fabricated status, explicitly-set display unit
    /// (U-56; a kg fallback is not an explicit choice), device slot.
    private func captureContext() -> CaptureContext {
        CaptureContext(
            profile: profile,
            profileConfigStatus: ProfileProvenance.snapshotStatus(isConfigured: profileIsConfigured),
            unitPreferencesReported: ProfileProvenance.unitPreferencesReported(
                fromPersistedRawValue: UserDefaults.standard.string(forKey: Self.unitKey)
            ),
            deviceSlot: deviceSlot
        )
    }

    /// Save-first commit for finalized measurements: throws without
    /// publishing on failure (the finalizer retains the pending
    /// measurement for a same-UUID retry). Mirrors
    /// `mutateMeasurements`' blocked/error surfacing.
    private func persistFinalized(_ measurement: OkOkMeasurement) throws {
        guard measurementStore.isWritable, historyLoadErrorMessage == nil else {
            historySaveErrorMessage = Self.blockedHistoryMessage
            if historyLoadErrorMessage == nil, !measurementStore.isWritable,
               let blocked = measurementStore.blockedError {
                historyLoadErrorMessage = Self.userMessage(for: blocked)
                refreshHistoryDiagnostics()
            }
            throw FinalizedCommitError.historyBlocked
        }
        var copy = measurements
        copy.insert(measurement, at: 0)
        do {
            try measurementStore.save(copy)
            measurements = copy
            historySaveErrorMessage = nil
            historyMigrationWarningMessage = nil
        } catch let error as MeasurementHistoryStoreError {
            historySaveErrorMessage = Self.userMessage(for: error)
            if !measurementStore.isWritable, let blocked = measurementStore.blockedError {
                historyLoadErrorMessage = Self.userMessage(for: blocked)
                refreshHistoryDiagnostics()
            }
            throw error
        } catch {
            historySaveErrorMessage = Self.genericHistoryErrorMessage
            throw error
        }
    }

    func deleteMeasurement(_ measurement: OkOkMeasurement) {
        mutateMeasurements { $0.removeAll { $0.id == measurement.id } }
    }

    /// Save-first mutation: the store commits (and verifies) the new history
    /// on disk before `@Published` changes, so in-memory state never diverges
    /// from the file. While the primary is unreadable this refuses without
    /// touching the file.
    private func mutateMeasurements(_ change: (inout [OkOkMeasurement]) -> Void) {
        guard measurementStore.isWritable, historyLoadErrorMessage == nil else {
            historySaveErrorMessage = Self.blockedHistoryMessage
            // Keep the recovery card in sync if the store became blocked
            // without a load error having been published (see init).
            if historyLoadErrorMessage == nil, !measurementStore.isWritable,
               let blocked = measurementStore.blockedError {
                historyLoadErrorMessage = Self.userMessage(for: blocked)
                refreshHistoryDiagnostics()
            }
            return
        }
        var copy = measurements
        change(&copy)
        do {
            try measurementStore.save(copy)
            measurements = copy
            historySaveErrorMessage = nil
            historyMigrationWarningMessage = nil
        } catch let error as MeasurementHistoryStoreError {
            historySaveErrorMessage = Self.userMessage(for: error)
            if !measurementStore.isWritable, let blocked = measurementStore.blockedError {
                historyLoadErrorMessage = Self.userMessage(for: blocked)
                refreshHistoryDiagnostics()
            }
        } catch {
            historySaveErrorMessage = Self.genericHistoryErrorMessage
        }
    }

    /// Deliberate recovery (confirmation lives in the view): the damaged
    /// primary is quarantined byte-for-byte, then the backup's records become
    /// the history. Refuses over a valid primary.
    func restoreHistoryFromBackup() {
        do {
            measurements = try measurementStore.restoreFromBackup()
            historyLoadErrorMessage = nil
            historySaveErrorMessage = nil
            historyMigrationWarningMessage = nil
        } catch let error as MeasurementHistoryStoreError {
            historySaveErrorMessage = Self.userMessage(for: error)
        } catch {
            historySaveErrorMessage = Self.genericHistoryErrorMessage
        }
        refreshHistoryDiagnostics()
    }

    /// Deliberate "start empty": quarantines the damaged primary, removes it,
    /// and re-enables saving. Backups are retained.
    func discardUnreadableHistory() {
        do {
            try measurementStore.quarantineCorruptPrimaryAndRemove()
            measurements = []
            historyLoadErrorMessage = nil
            historySaveErrorMessage = nil
            historyMigrationWarningMessage = nil
        } catch let error as MeasurementHistoryStoreError {
            historySaveErrorMessage = Self.userMessage(for: error)
        } catch {
            historySaveErrorMessage = Self.genericHistoryErrorMessage
        }
        refreshHistoryDiagnostics()
    }

    private func refreshHistoryDiagnostics() {
        historyDiagnosticsText = measurementStore.diagnostics().text
        switch measurementStore.inspectBackup() {
        case .valid(let recordCount, _, _):
            backupRecordCount = recordCount
        default:
            backupRecordCount = nil
        }
    }

    /// User-facing history errors. Never includes measurement values.
    private static func userMessage(for error: MeasurementHistoryStoreError) -> String {
        switch error {
        case .corrupted:
            return "Your saved measurement history is unreadable (damaged data) and was left unchanged. New weigh-ins won't be saved until you recover it below — the original file is preserved."
        case .corruptedBackup:
            return "The backup history is damaged, so it cannot be restored. Your current file was left unchanged."
        case .unsupportedVersion(let found, let supported):
            return "Your saved history uses a newer format (version \(found)); this app supports version \(supported). It was left unchanged — update the app to read it. New weigh-ins won't be saved until you recover below."
        case .backupMissing:
            return "No backup history is available to restore from. Your current file was left unchanged."
        case .refusingRestoreOverValidPrimary:
            return "Your current history is valid, so it won't be replaced with an older backup."
        case .refusingDiscardOfValidPrimary:
            return "Your current history is valid, so it won't be discarded."
        case .verificationFailed:
            return "Your history couldn't be verified after writing, so the previous file was kept. Please try again."
        case .ioFailed:
            return genericHistoryErrorMessage
        }
    }

    func clearLog() {
        logEntries.removeAll()
    }

    /// Composition estimate for whatever is currently on screen.
    var liveComposition: OkOkComposition? {
        guard let liveReading else { return nil }
        return OkOkComposition.compute(reading: liveReading, profile: profile)
    }

    // MARK: - Recuerdos server configuration & pairing

    /// Validate and persist the non-secret base URL. Invalid input
    /// keeps the previously saved URL untouched.
    func saveServerURL() {
        guard let validated = RecuerdosServerURL.validatedBaseURL(from: serverURLDraft) else {
            serverURLSaveErrorMessage = "Enter a valid server URL: https://your-recuerdos-host (http://localhost:port works for local development)."
            return
        }
        UserDefaults.standard.set(validated.absoluteString, forKey: Self.serverURLKey)
        savedServerURLString = validated.absoluteString
        serverURLDraft = validated.absoluteString
        serverURLSaveErrorMessage = nil
    }

    func refreshPairingStatus() {
        isPaired = credentialStore.hasCredential()
    }

    /// Exchange a pasted one-time pairing token for a device
    /// credential. Single attempt, never retried blindly; the token
    /// itself is never persisted. The previous credential is
    /// replaced only after the new one is safely stored.
    func pair(token: String) async -> PairingAttemptOutcome {
        guard !pairingInProgress else { return .tokenKept }
        guard let savedServerURLString, let baseURL = URL(string: savedServerURLString) else {
            pairingMessage = "Save a valid Recuerdos server URL first."
            return .tokenKept
        }
        pairingInProgress = true
        pairingMessage = nil
        defer { pairingInProgress = false }
        do {
            try await pairingClient.exchange(baseURL: baseURL, pairingToken: token)
            refreshPairingStatus()
            pairingMessage = "Paired with Recuerdos. Measurements will sync in a later update."
            return .tokenDiscarded
        } catch let error as PairingError {
            if error == .credentialStorageFailed {
                // The server exchange already revoked the previous
                // credential atomically; the locally stored copy is
                // dead. Remove it so Paired state stays truthful.
                try? credentialStore.deleteCredential()
            }
            pairingMessage = error.userMessage
            refreshPairingStatus()
            return error.shouldDiscardPairingToken ? .tokenDiscarded : .tokenKept
        } catch {
            pairingMessage = PairingError.ambiguousOutcome.userMessage
            refreshPairingStatus()
            return .tokenDiscarded
        }
    }

    /// Remove the local credential only. The server-side credential
    /// stays active until revoked in Recuerdos; pairing again (with
    /// a fresh token) replaces it there atomically.
    func removeStoredCredential() {
        try? credentialStore.deleteCredential()
        refreshPairingStatus()
        pairingMessage = "Credential removed from this device. To reconnect, generate a fresh pairing token in Recuerdos Settings and pair again."
    }

    // MARK: - Persistence

    private func saveProfile() {
        if let data = try? JSONEncoder().encode(profile) {
            UserDefaults.standard.set(data, forKey: Self.profileKey)
            // Any user edit makes the profile explicitly configured
            // from now on (Slice B); snapshots stamp it as such.
            profileIsConfigured = true
            UserDefaults.standard.set(true, forKey: Self.profileConfiguredKey)
        }
    }

    /// Pure URL computation (same path as before hardening). The store
    /// creates the directory lazily on save/migration — merely computing or
    /// loading the history has no filesystem side effects.
    private static func measurementsFileURL() -> URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        let dir = base.appendingPathComponent("OkOkScale", isDirectory: true)
        return dir.appendingPathComponent("measurements.json")
    }
}
#endif
