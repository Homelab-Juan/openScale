#if canImport(SwiftUI)
import Combine
import Foundation
import Network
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

    // MARK: Recuerdos pairing (Slice F) + durable sync (M10.8)

    private let deviceSlotStore = UserDefaultsDeviceSlotStore()
    /// Opaque slot minted/loaded once at launch; the same string is
    /// enrolled at pairing and stamped into every new capture.
    private let deviceSlot: String
    private let identityStore: PairedIdentityStore = KeychainPairedIdentityStore()
    private let serverURLBox = ServerURLBox()
    private let pathMonitor = NWPathMonitor()
    private var pathAvailable = false
    private var retryWakeupGeneration = 0
    private lazy var pairingClient = PairingClient(
        transport: URLSessionTransport(),
        slotStore: deviceSlotStore,
        identityStore: identityStore
    )

    /// Durable Health outbox (separate file from measurement
    /// history; same protected directory). Created in `init` next
    /// to the history store.
    private let outboxStore: HealthOutboxStore
    private lazy var reconciler = HealthOutboxReconciler(outbox: outboxStore)
    private lazy var syncSender = HealthOutboxSender(
        transport: URLSessionTransport(),
        outbox: outboxStore,
        identityStore: identityStore,
        baseURLProvider: { [box = serverURLBox] in
            box.urlString.flatMap(URL.init(string:))
        },
        onSyncingEventChange: { [weak self] eventId in
            let parsed = eventId.flatMap(UUID.init(uuidString:))
            Task { @MainActor [weak self] in self?.syncingEventId = parsed }
        }
    )

    /// Latest durable outbox view (entries + receipts + pause flag).
    @Published private(set) var syncSnapshot: HealthOutboxSnapshot = .empty
    /// Generic sync-queue problems (never values/scopes/credentials).
    @Published private(set) var syncMessage: String?
    /// Event currently being uploaded, if any (drives "Syncing…").
    @Published private(set) var syncingEventId: UUID?
    @Published private(set) var isSyncRunning = false
    /// A stored credential exists but is unverified for sync
    /// (legacy M10.7 item or corrupt bundle): re-pair required.
    @Published private(set) var pairedNeedsRepair = false
    /// Last verified server acknowledgement, when known locally.
    @Published private(set) var lastSyncedDate: Date?
    /// True while the outbox file itself is unreadable (corrupt or
    /// unsupported): sync is wedged until deliberate recovery.
    @Published private(set) var outboxNeedsAttention = false
    /// Value-free diagnostics over the outbox primary/backup.
    @Published private(set) var outboxDiagnosticsText = ""
    /// Queued count of the rolling backup recovery candidate.
    @Published private(set) var outboxBackupQueuedCount: Int?
    /// Set when a sync trigger arrives while a run is in flight,
    /// so the running loop re-checks the queue before finishing.
    private var synchronizeAgainRequested = false

    var waitingSyncCount: Int { syncSnapshot.pendingCount + syncSnapshot.retryScheduledCount }
    var retryingSyncCount: Int { syncSnapshot.retryScheduledCount }
    var parkedSyncCount: Int { syncSnapshot.parkedCount }
    var isAuthenticationPaused: Bool { syncSnapshot.authenticationPaused }
    var hasOwnerScopeMismatch: Bool { syncSnapshot.hasOwnerScopeMismatch }

    // MARK: Apple Health export (HealthKit writes, opt-in)

    /// One service value; methods create their `HKHealthStore`
    /// per call (see `AppleHealthService`).
    private let appleHealthService = AppleHealthService()

    /// User opt-in, persisted. Default off: nothing is exported
    /// until the user enables it in Settings (which also requests
    /// write authorization).
    @Published private(set) var appleHealthEnabled = false
    /// Last known HealthKit share status (refreshed at launch,
    /// on foreground, and around authorization/export).
    @Published private(set) var appleHealthShareStatus: AppleHealthShareStatus = .notDetermined
    /// Value-free export problems (never measurement values).
    @Published private(set) var appleHealthMessage: String?
    /// When the last sample batch was saved to HealthKit.
    @Published private(set) var lastAppleHealthExportDate: Date?

    var appleHealthAvailable: Bool { AppleHealthService.isAvailable }

    /// Samples HealthKit already accepted, per (measurement,
    /// metric); persisted in UserDefaults next to the pending set.
    private var appleHealthLedger = AppleHealthExportLedger()
    /// Measurements finalized *while export was enabled* whose
    /// HealthKit write has not succeeded yet. Only these are ever
    /// (re)tried — historical records are never backfilled.
    private var appleHealthPendingIDs: Set<UUID> = []

    private static let appleHealthEnabledKey = "appleHealthEnabled"
    private static let appleHealthLedgerKey = "appleHealthExportedKeys"
    private static let appleHealthPendingKey = "appleHealthPendingIDs"
    private static let appleHealthLastExportKey = "appleHealthLastExportAt"
    private static let genericAppleHealthErrorMessage =
        "Apple Health export couldn't finish. Your weigh-in is saved on this device (and Recuerdos sync is unaffected) — export will retry when the app is reopened."

    private static let nowMs = { Int64(Date().timeIntervalSince1970 * 1000) }
    private static let genericOutboxErrorMessage =
        "The sync queue couldn't be updated. Your weigh-ins are saved on this device and the queue file was left unchanged — they have not been lost."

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
        outboxStore = HealthOutboxStore(fileURL: Self.healthOutboxFileURL())
        if let storedServerURL = UserDefaults.standard.string(forKey: Self.serverURLKey),
           let validated = RecuerdosServerURL.validatedBaseURL(from: storedServerURL) {
            savedServerURLString = validated.absoluteString
            serverURLDraft = validated.absoluteString
            serverURLBox.urlString = validated.absoluteString
        } else {
            serverURLDraft = UserDefaults.standard.string(forKey: Self.serverURLKey) ?? ""
        }
        isPaired = identityStore.hasVerifiedIdentity()
        if let raw = UserDefaults.standard.string(forKey: Self.unitKey),
           let unit = DisplayUnit(rawValue: raw) {
            displayUnit = unit
        } else {
            displayUnit = .kg
        }
        // Apple Health opt-in state: off until the user enables it
        // in Settings. Ledger + pending set restore as-is; pending
        // entries only ever retry measurements finalized while
        // export was enabled (no historical backfill).
        appleHealthEnabled = UserDefaults.standard.bool(forKey: Self.appleHealthEnabledKey)
        appleHealthLedger = AppleHealthExportLedger(
            exportedKeys: UserDefaults.standard.stringArray(forKey: Self.appleHealthLedgerKey) ?? [])
        appleHealthPendingIDs = Set(
            (UserDefaults.standard.stringArray(forKey: Self.appleHealthPendingKey) ?? [])
                .compactMap { UUID(uuidString: $0) })
        let lastExportSeconds = UserDefaults.standard.double(forKey: Self.appleHealthLastExportKey)
        if lastExportSeconds > 0 {
            lastAppleHealthExportDate = Date(timeIntervalSince1970: lastExportSeconds)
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

        // M10.8 startup: classify any stored identity (legacy items
        // need re-pairing), prime sync state, arm reachability,
        // then reconcile crash-window captures and deliver.
        refreshPairingStatus()
        refreshAppleHealthStatus()
        refreshSyncState()
        startPathMonitor()
        Task { @MainActor [weak self] in
            await self?.synchronize()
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
        if case .finalized(let measurement) = outcome {
            scanner.stopScan()
            isScanning = false
            activeSession = nil
            activeScanGeneration = nil
            // History is durable at this point. Queue the immutable
            // payload (or a durable parked record) before any send.
            enqueueFinalized(measurement)
            // Independent Apple Health export (opt-in): runs in its
            // own task and can never affect the commit above or the
            // Recuerdos queue path. Only the committed measurement
            // (exactly-once, this session) is ever handed over.
            registerAppleHealthExport(measurement)
        }
    }

    /// Post-finalize sync trigger: durable enqueue first, delivery
    /// second. An enqueue failure leaves the measurement saved
    /// locally; startup reconciliation rebuilds the queue entry
    /// from the immutable capture metadata.
    private func enqueueFinalized(_ measurement: OkOkMeasurement) {
        Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                _ = try reconciler.enqueue(measurement, atMs: Self.nowMs())
                syncMessage = nil
            } catch {
                syncMessage = Self.genericOutboxErrorMessage
                refreshSyncState()
                return
            }
            refreshSyncState()
            await synchronize()
        }
    }

    // MARK: Apple Health export

    func refreshAppleHealthStatus() {
        appleHealthShareStatus = appleHealthService.shareStatus()
    }

    /// Settings toggle. Turning on runs the explicit authorization
    /// request; export only becomes enabled if write access was
    /// granted. Turning off stops future exports (already-written
    /// HealthKit samples are untouched; pending retries pause).
    func setAppleHealthEnabled(_ enabled: Bool) {
        if enabled {
            enableAppleHealth()
        } else {
            appleHealthEnabled = false
            UserDefaults.standard.set(false, forKey: Self.appleHealthEnabledKey)
            appleHealthMessage = nil
        }
    }

    /// Explicit user action: request write-only authorization for
    /// the mapped metrics. On denial the toggle stays off and the
    /// message points at the Health app — weigh-ins remain saved
    /// locally and Recuerdos sync is unaffected either way.
    func enableAppleHealth() {
        Task { @MainActor [weak self] in
            guard let self else { return }
            guard appleHealthService.shareStatus() != .unavailable else {
                appleHealthShareStatus = .unavailable
                appleHealthMessage = "Apple Health isn't available on this device, so weigh-ins can't be exported to it. Your weigh-ins are still saved on this device."
                return
            }
            let status = await appleHealthService.requestAuthorization()
            appleHealthShareStatus = status
            switch status {
            case .authorized:
                appleHealthEnabled = true
                UserDefaults.standard.set(true, forKey: Self.appleHealthEnabledKey)
                appleHealthMessage = nil
                // Retry anything finalized while previously enabled
                // whose write never landed.
                await retryPendingAppleHealthExports()
            case .unavailable:
                appleHealthMessage = "Apple Health isn't available on this device, so weigh-ins can't be exported to it. Your weigh-ins are still saved on this device."
            case .denied, .notDetermined:
                appleHealthMessage = "Apple Health write access wasn't granted. You can allow it in the Health app (your profile → Apps → OkOkScale), then turn export on again. Weigh-ins are saved on this device either way."
            }
        }
    }

    /// Post-finalize Apple Health trigger (opt-in only). Registers
    /// the committed measurement as pending *before* any attempt,
    /// then exports off the critical path: failures here never
    /// throw back into finalization.
    private func registerAppleHealthExport(_ measurement: OkOkMeasurement) {
        guard appleHealthEnabled else { return }
        appleHealthPendingIDs.insert(measurement.id)
        persistAppleHealthPending()
        Task { @MainActor [weak self] in
            await self?.exportMeasurementToAppleHealth(measurement)
        }
    }

    /// Foreground/re-enable retry for measurements finalized while
    /// export was enabled but never successfully written.
    private func retryPendingAppleHealthExports() async {
        guard appleHealthEnabled, !appleHealthPendingIDs.isEmpty else { return }
        // Deterministic order: oldest pending first.
        let byID = Dictionary(uniqueKeysWithValues: measurements.map { ($0.id, $0) })
        let due = appleHealthPendingIDs
            .compactMap { byID[$0] }
            .sorted { $0.date < $1.date }
        for measurement in due {
            await exportMeasurementToAppleHealth(measurement)
        }
    }

    private func exportMeasurementToAppleHealth(_ measurement: OkOkMeasurement) async {
        guard appleHealthEnabled else { return }
        let pending = appleHealthLedger.pendingSpecs(for: measurement)
        guard !pending.isEmpty else {
            appleHealthPendingIDs.remove(measurement.id)
            persistAppleHealthPending()
            return
        }
        refreshAppleHealthStatus()
        guard appleHealthShareStatus == .authorized else {
            // Not granted (anymore): keep the pending entry for a
            // later retry, surface the honest state, never crash.
            if appleHealthShareStatus == .denied {
                appleHealthMessage = "Apple Health write access is turned off for OkOkScale. Re-enable it in the Health app (your profile → Apps → OkOkScale), then reopen this app to retry. Your weigh-in is saved on this device."
            }
            return
        }
        do {
            try await appleHealthService.save(pending)
            appleHealthLedger.markExported(pending)
            UserDefaults.standard.set(appleHealthLedger.persistedKeys, forKey: Self.appleHealthLedgerKey)
            appleHealthPendingIDs.remove(measurement.id)
            persistAppleHealthPending()
            lastAppleHealthExportDate = Date()
            UserDefaults.standard.set(Date().timeIntervalSince1970, forKey: Self.appleHealthLastExportKey)
            appleHealthMessage = nil
        } catch {
            appleHealthMessage = Self.genericAppleHealthErrorMessage
        }
    }

    private func persistAppleHealthPending() {
        UserDefaults.standard.set(
            appleHealthPendingIDs.map(\.uuidString), forKey: Self.appleHealthPendingKey)
    }

    private func persistAppleHealthLedger() {
        UserDefaults.standard.set(
            appleHealthLedger.persistedKeys, forKey: Self.appleHealthLedgerKey)
    }

    /// Delete this measurement's Apple Health samples (matched by
    /// the external UUID written at export). Returns false — with
    /// `appleHealthMessage` set and the caller refusing deletion —
    /// when samples were exported but removal cannot be verified
    /// (unavailable, denied, or zero found while the ledger says
    /// exported). Never-exported measurements (or export never
    /// enabled) skip HealthKit entirely. On success the ledger and
    /// pending entries for the measurement are cleared.
    private func deleteFromAppleHealthIfNeeded(_ measurement: OkOkMeasurement) async -> Bool {
        let specs = AppleHealthMapping.specs(for: measurement)
        let exported = appleHealthLedger.contains(measurementID: measurement.id)
        guard !specs.isEmpty, exported || appleHealthEnabled else { return true }
        refreshAppleHealthStatus()
        do {
            let deleted = try await appleHealthService.deleteSamples(
                externalUUID: measurement.id.uuidString,
                metrics: specs.map(\.metric))
            if exported && deleted == 0 {
                appleHealthMessage = "Apple Health still holds this weigh-in but it couldn't be removed — check OkOkScale's access in the Health app (your profile → Apps → OkOkScale), then delete again. The weigh-in was kept."
                return false
            }
            appleHealthLedger.removeAll(measurementID: measurement.id)
            persistAppleHealthLedger()
            appleHealthPendingIDs.remove(measurement.id)
            persistAppleHealthPending()
            appleHealthMessage = nil
            return true
        } catch {
            appleHealthMessage = "This weigh-in couldn't be deleted from Apple Health, so it was kept on this device. Check OkOkScale's access in the Health app (your profile → Apps → OkOkScale), then delete again."
            return false
        }
    }

    /// Capture inputs frozen at finalization: current profile values,
    /// configured-vs-fabricated status, explicitly-set display unit
    /// (U-56; a kg fallback is not an explicit choice), device slot,
    /// and the verified owner scope active right now (nil when
    /// unpaired/unverified — such captures stay local-only forever).
    private func captureContext() -> CaptureContext {
        CaptureContext(
            profile: profile,
            profileConfigStatus: ProfileProvenance.snapshotStatus(isConfigured: profileIsConfigured),
            unitPreferencesReported: ProfileProvenance.unitPreferencesReported(
                fromPersistedRawValue: UserDefaults.standard.string(forKey: Self.unitKey)
            ),
            deviceSlot: deviceSlot,
            ownerScope: verifiedIdentity()?.ownerScope
        )
    }

    private func verifiedIdentity() -> PairedIdentity? {
        // One immediate retry absorbs a transient Keychain hiccup
        // at the settled frame; a persistent failure still yields
        // nil (capture stays local-only — never guess an owner).
        if let identity = (try? identityStore.loadIdentity()) ?? nil { return identity }
        return (try? identityStore.loadIdentity()) ?? nil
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

    /// Sync-aware deletion (M10.8 Slice H, owner decision
    /// 2026-12-14 superseding the delivered-row refusal):
    /// - A delivered (synced) row **may** be deleted locally and
    ///   from Apple Health. Its Recuerdos server copy is left
    ///   orphaned ("trash") by explicit owner choice — device
    ///   credentials cannot delete server events; delete it in
    ///   Recuerdos itself if wanted. The delivered receipt stays
    ///   in the outbox as history; with the local row gone,
    ///   reconciliation cannot resurrect it.
    /// - A queued row is discarded from the outbox first (durable
    ///   receipt), so reconciliation can never resurrect it; only
    ///   then is the local row removed. If the discard cannot be
    ///   persisted, deletion is refused rather than orphaning a
    ///   queue entry the user asked to delete.
    /// - Local-only/legacy rows delete as before.
    /// - Apple Health: when the weigh-in was exported (ledger) or
    ///   export is enabled, its HealthKit samples are deleted
    ///   *first* (matched by external UUID); if that cannot be
    ///   verified, deletion is refused and the row stays — mirroring
    ///   the outbox-discard refusal. A retry is idempotent: samples
    ///   already gone delete as zero-found success when the ledger
    ///   is already clear.
    func deleteMeasurement(_ measurement: OkOkMeasurement) {
        Task { @MainActor [weak self] in
            await self?.deleteMeasurementConfirmed(measurement)
        }
    }

    private func deleteMeasurementConfirmed(_ measurement: OkOkMeasurement) async {
        // Decide from a FRESH load, never the cached snapshot: if
        // the queue cannot be read, refuse deletion entirely
        // rather than deleting the row while its entry survives
        // (and would upload without a local row).
        let fresh: HealthOutboxSnapshot
        do {
            fresh = try outboxStore.load()
            syncSnapshot = fresh
            outboxNeedsAttention = false
        } catch {
            syncMessage = Self.genericOutboxErrorMessage
            outboxNeedsAttention = true
            refreshOutboxDiagnostics()
            return
        }
        // Delivered rows delete like any other (owner accepts the
        // orphaned Recuerdos server copy — see doc comment above).
        // Apple Health removal first: refusing here leaves every
        // store untouched, so the user can fix access and retry.
        guard await deleteFromAppleHealthIfNeeded(measurement) else { return }
        if fresh.entry(eventId: measurement.id.uuidString) != nil {
            do {
                _ = try outboxStore.discard(eventId: measurement.id.uuidString, atMs: Self.nowMs())
            } catch {
                syncMessage = Self.genericOutboxErrorMessage
                return
            }
        }
        mutateMeasurements { $0.removeAll { $0.id == measurement.id } }
        refreshSyncState()
    }

    /// Explicit owner discard of a queued/parked upload (keeps the
    /// local measurement; durably cancels the upload).
    func discardFromUpload(_ measurement: OkOkMeasurement) {
        do {
            _ = try outboxStore.discard(eventId: measurement.id.uuidString, atMs: Self.nowMs())
            syncMessage = nil
        } catch {
            syncMessage = Self.genericOutboxErrorMessage
        }
        refreshSyncState()
    }

    func syncStatus(for measurement: OkOkMeasurement) -> MeasurementSyncStatus {
        MeasurementSyncStatus.classify(
            measurement: measurement, snapshot: syncSnapshot, syncingEventId: syncingEventId)
    }

    func refreshSyncState() {
        do {
            syncSnapshot = try outboxStore.load()
            outboxNeedsAttention = false
            lastSyncedDate = syncSnapshot.lastDeliveredAtMs.map {
                Date(timeIntervalSince1970: Double($0) / 1000)
            }
        } catch {
            syncMessage = Self.genericOutboxErrorMessage
            outboxNeedsAttention = true
        }
        refreshOutboxDiagnostics()
    }

    private func refreshOutboxDiagnostics() {
        outboxDiagnosticsText = outboxStore.diagnosticsText()
        switch outboxStore.inspectBackup() {
        case .absent, .invalid:
            outboxBackupQueuedCount = nil
        case .valid(let queuedCount, _):
            outboxBackupQueuedCount = queuedCount
        }
    }

    /// Deliberate outbox recovery (confirmation lives in the view):
    /// quarantines the damaged primary byte-for-byte, then the
    /// rolling backup becomes the queue. Refuses over a valid queue.
    func restoreOutboxFromBackup() {
        do {
            _ = try outboxStore.restoreFromBackup()
            syncMessage = nil
        } catch {
            syncMessage = Self.genericOutboxErrorMessage
        }
        refreshSyncState()
        Task { @MainActor [weak self] in await self?.synchronize() }
    }

    /// Deliberate "start empty queue": quarantines the damaged
    /// outbox primary and removes it. History measurements are
    /// untouched; reconciliation re-queues eligible captures.
    func discardUnreadableOutbox() {
        do {
            try outboxStore.quarantineCorruptPrimaryAndRemove()
            syncMessage = nil
        } catch {
            syncMessage = Self.genericOutboxErrorMessage
        }
        refreshSyncState()
        Task { @MainActor [weak self] in await self?.synchronize() }
    }

    /// After a history recovery rewound the rows, discard queue
    /// entries whose measurements no longer exist locally so they
    /// cannot upload invisibly. Delivered receipts stay (the
    /// server copies exist); pending history is the user's record.
    private func discardOrphanedOutboxEntries() {
        let liveIds = Set(measurements.map { $0.id.uuidString.lowercased() })
        guard let snapshot = try? outboxStore.load() else {
            syncMessage = Self.genericOutboxErrorMessage
            return
        }
        for entry in snapshot.entries where !liveIds.contains(entry.eventId.lowercased()) {
            _ = try? outboxStore.discard(eventId: entry.eventId, atMs: Self.nowMs())
        }
        refreshSyncState()
    }

    // MARK: Applied-identity record (pairing crash window, H2 fix)

    private static let appliedScopeKey = "pairedIdentityAppliedScope"
    private static let appliedFingerprintKey = "pairedIdentityAppliedFingerprint"

    private func appliedIdentityRecord() -> PairedIdentityApplication? {
        guard let scope = UserDefaults.standard.string(forKey: Self.appliedScopeKey),
              let fingerprint = UserDefaults.standard.string(forKey: Self.appliedFingerprintKey)
        else { return nil }
        return PairedIdentityApplication(ownerScope: scope, credentialFingerprint: fingerprint)
    }

    private func markIdentityApplied(_ identity: PairedIdentity) {
        let record = PairedIdentityApplication(identity: identity)
        UserDefaults.standard.set(record.ownerScope, forKey: Self.appliedScopeKey)
        UserDefaults.standard.set(record.credentialFingerprint, forKey: Self.appliedFingerprintKey)
    }

    private func clearAppliedIdentityRecord() {
        UserDefaults.standard.removeObject(forKey: Self.appliedScopeKey)
        UserDefaults.standard.removeObject(forKey: Self.appliedFingerprintKey)
    }

    /// Reconcile → enforce current scope → deliver. Single-flight:
    /// concurrent triggers (launch, foreground, reachability,
    /// enqueue, retry) coalesce via `synchronizeAgainRequested`;
    /// the loop re-checks the queue before finishing so entries
    /// enqueued mid-run are never stranded until the next trigger.
    private func synchronize() async {
        guard !isSyncRunning else {
            synchronizeAgainRequested = true
            return
        }
        isSyncRunning = true
        defer {
            isSyncRunning = false
            syncingEventId = nil
            refreshSyncState()
            scheduleRetryWakeup()
        }
        while true {
            synchronizeAgainRequested = false
            do {
                _ = try reconciler.reconcile(measurements: measurements, atMs: Self.nowMs())
                if let identity = verifiedIdentity() {
                    // Crash-window repair: a bundle saved by pairing
                    // whose outbox application never ran (record
                    // mismatch) is applied with pause-clearing;
                    // an already-applied identity only parks
                    // mismatches and never clears a 401 pause.
                    let needsApplication = PairedIdentityApplication.needsApplication(
                        identity: identity, applied: appliedIdentityRecord())
                    try outboxStore.applyVerifiedIdentity(
                        ownerScope: identity.ownerScope, atMs: Self.nowMs(),
                        clearAuthenticationPause: needsApplication)
                    if needsApplication {
                        markIdentityApplied(identity)
                    }
                }
                syncMessage = nil
            } catch {
                syncMessage = Self.genericOutboxErrorMessage
                refreshSyncState()
                return
            }
            refreshSyncState()
            _ = await syncSender.deliverEligible()
            refreshSyncState()
            if hasDueEligibleEntry() {
                _ = await syncSender.deliverEligible()
                refreshSyncState()
            }
            if !synchronizeAgainRequested { break }
        }
    }

    private func hasDueEligibleEntry() -> Bool {
        guard let identity = verifiedIdentity(), !syncSnapshot.authenticationPaused else { return false }
        return !syncSnapshot.eligibleEntries(ownerScope: identity.ownerScope, atMs: Self.nowMs()).isEmpty
    }

    /// Wake delivery when the earliest retry deadline passes while
    /// the app stays active. Generation-guarded so stale timers
    /// never fire extra sends; HTTP results remain authoritative.
    private func scheduleRetryWakeup() {
        retryWakeupGeneration += 1
        let generation = retryWakeupGeneration
        guard let identity = verifiedIdentity() else { return }
        let next = syncSnapshot.entries
            .filter { $0.ownerScope == identity.ownerScope && ($0.state == .pending || $0.state == .retryScheduled) }
            .map(\.nextAttemptAtMs)
            .min()
        guard let next, next > Self.nowMs() else { return }
        let delayMs = next - Self.nowMs()
        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(delayMs) * 1_000_000)
            guard let self, generation == retryWakeupGeneration else { return }
            await synchronize()
        }
    }

    /// "Retry now": an explicit user retry resumes entries paused
    /// for the currently verified scope (fresh pairing or the
    /// crash-window between Keychain save and queue update), then
    /// reconciles and delivers. A still-revoked credential simply
    /// 401s again and re-pauses — nothing is discarded.
    func retrySyncNow() {
        Task { @MainActor [weak self] in
            guard let self else { return }
            if let identity = verifiedIdentity() {
                do {
                    try outboxStore.applyVerifiedIdentity(
                        ownerScope: identity.ownerScope, atMs: Self.nowMs(),
                        clearAuthenticationPause: true)
                    markIdentityApplied(identity)
                } catch {
                    syncMessage = Self.genericOutboxErrorMessage
                }
            }
            await synchronize()
        }
    }

    /// Foreground trigger (scenePhase → active in the view).
    /// Correctness never depends on background execution: delivery
    /// is foreground + reachability driven, guaranteed no-loss,
    /// never timely (force-quit disables any background work).
    func appDidEnterForeground() {
        refreshAppleHealthStatus()
        Task { @MainActor [weak self] in
            await self?.synchronize()
        }
        Task { @MainActor [weak self] in
            await self?.retryPendingAppleHealthExports()
        }
    }

    /// Reachability trigger only: an unavailable→available edge
    /// starts a delivery attempt; the HTTP result is authoritative.
    private func startPathMonitor() {
        pathMonitor.pathUpdateHandler = { [weak self] path in
            let satisfied = path.status == .satisfied
            Task { @MainActor [weak self] in
                guard let self else { return }
                let becameAvailable = satisfied && !pathAvailable
                pathAvailable = satisfied
                if becameAvailable {
                    await synchronize()
                }
            }
        }
        pathMonitor.start(queue: DispatchQueue(label: "com.juanr.okokscale.pathmonitor"))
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
            // Rows this restore rewound away must not upload invisibly.
            discardOrphanedOutboxEntries()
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
            discardOrphanedOutboxEntries()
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
        serverURLBox.urlString = validated.absoluteString
        serverURLSaveErrorMessage = nil
        // A newly configured server may unblock queued uploads.
        Task { @MainActor [weak self] in await self?.synchronize() }
    }

    /// Paired = verified bundle only. Legacy credential-only items
    /// (and corrupt bundles) surface as `pairedNeedsRepair`:
    /// synchronization stays disabled until the owner pairs again
    /// through Recuerdos Settings. A corrupt bundle is deleted —
    /// the one sanctioned no-replacement deletion, since its state
    /// is irrecoverably inconsistent.
    func refreshPairingStatus() {
        do {
            switch try identityStore.loadState() {
            case .verified:
                isPaired = true
                pairedNeedsRepair = false
            case .none:
                isPaired = false
                pairedNeedsRepair = false
            case .unverifiedLegacyCredential:
                isPaired = false
                pairedNeedsRepair = true
            case .corrupt:
                isPaired = false
                pairedNeedsRepair = true
                try? identityStore.deleteIdentity()
                clearAppliedIdentityRecord()
            }
        } catch {
            // Transient storage failure (e.g. Keychain locked):
            // report unpaired without destroying anything.
            isPaired = false
            pairedNeedsRepair = false
        }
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
            // Apply the new verified scope to the retained queue
            // (same scope resumes; different scope parks the old
            // queue as mismatch), then deliver what is eligible.
            if let identity = verifiedIdentity() {
                do {
                    try outboxStore.applyVerifiedIdentity(
                        ownerScope: identity.ownerScope, atMs: Self.nowMs(),
                        clearAuthenticationPause: true)
                    // Recorded only AFTER the application commits:
                    // a crash before this line leaves the record
                    // stale, and launch-time detection re-applies.
                    markIdentityApplied(identity)
                    syncMessage = nil
                } catch {
                    syncMessage = Self.genericOutboxErrorMessage
                }
            }
            refreshSyncState()
            pairingMessage = "Paired with Recuerdos. New weigh-ins will sync automatically when a connection is available."
            Task { @MainActor [weak self] in await self?.synchronize() }
            return .tokenDiscarded
        } catch let error as PairingError {
            if case .credentialStorageFailed = error {
                // The server exchange already revoked the previous
                // credential atomically; the locally stored copy is
                // dead. Remove it so Paired state stays truthful.
                try? identityStore.deleteIdentity()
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
        try? identityStore.deleteIdentity()
        clearAppliedIdentityRecord()
        refreshPairingStatus()
        refreshSyncState()
        pairingMessage = "Credential removed from this device. Queued weigh-ins stay on this device and won't upload until you pair again with a fresh token from Recuerdos Settings."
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

    /// Outbox lives beside the history in the same protected
    /// directory, under its own filename/backup/quarantine set.
    private static func healthOutboxFileURL() -> URL {
        measurementsFileURL().deletingLastPathComponent()
            .appendingPathComponent("health-outbox.json")
    }
}

/// Thread-safe holder for the configured base URL so the sender's
/// `@Sendable` provider closure never captures the `@MainActor`
/// model. Holds only the non-secret URL string.
private final class ServerURLBox: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: String?

    var urlString: String? {
        get {
            lock.lock()
            defer { lock.unlock() }
            return stored
        }
        set {
            lock.lock()
            stored = newValue
            lock.unlock()
        }
    }
}
#endif
