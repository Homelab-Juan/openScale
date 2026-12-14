#if canImport(SwiftUI)
import SwiftUI
import OkOkCore

struct ContentView: View {
    @StateObject private var model = AppModel()
    @Environment(\.scenePhase) private var scenePhase
    @State private var showDebug = false
    @State private var showRestoreConfirmation = false
    @State private var showDiscardConfirmation = false
    @State private var discardUploadCandidate: OkOkMeasurement?
    @State private var showOutboxRestoreConfirmation = false
    @State private var showOutboxDiscardConfirmation = false
    /// Transient: never persisted, cleared after pairing attempts
    /// whose token may have been consumed.
    @State private var pairingToken = ""

    var body: some View {
        TabView {
            NavigationStack {
                ScrollView {
                    VStack(spacing: 16) {
                        statusCard
                        readingCard
                        historyErrorCard
                        historyCard
                    }
                    .padding()
                }
                .navigationTitle("OKOK Scale")
            }
            .tabItem {
                Label("Scale", systemImage: "scalemass")
            }

            NavigationStack {
                ScrollView {
                    VStack(spacing: 16) {
                        profileCard
                        appleHealthCard
                        recuerdosCard
                        debugCard
                    }
                    .padding()
                }
                .navigationTitle("Settings")
            }
            .tabItem {
                Label("Settings", systemImage: "gearshape")
            }
        }
        .onChange(of: scenePhase) { _, phase in
            // Foreground is a delivery trigger (M10.8 Slice G);
            // the HTTP result stays authoritative.
            if phase == .active {
                model.appDidEnterForeground()
            }
        }
    }

    // MARK: - Cards

    private var statusCard: some View {
        VStack(spacing: 10) {
            HStack(spacing: 8) {
                Circle()
                    .fill(model.bluetoothPoweredOn ? Color.green : Color.secondary)
                    .frame(width: 10, height: 10)
                Text(bluetoothStatusText)
                    .font(.subheadline)
                Spacer()
                if model.isScanning {
                    ProgressView()
                }
            }

            Button(model.isScanning ? "Stop scanning" : "Start scanning — step on the scale") {
                model.toggleScan()
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.large)
            .tint(model.isScanning ? .red : .blue)

            if !model.bluetoothAuthorized {
                Text("Bluetooth permission is required. If prompted, please allow it — or enable it in Settings → Privacy & Security → Bluetooth.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .padding()
        .background(Color(.secondarySystemBackground))
        .clipShape(RoundedRectangle(cornerRadius: 12))
    }

    private var bluetoothStatusText: String {
        if !model.bluetoothAuthorized { return "Bluetooth permission needed" }
        return model.bluetoothPoweredOn ? "Bluetooth on" : "Bluetooth off"
    }

    @ViewBuilder
    private var readingCard: some View {
        VStack(spacing: 12) {
            if let reading = model.liveReading {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text(model.displayUnit.formatKgValue(reading.weightKg))
                        .font(.system(size: 56, weight: .bold, design: .rounded))
                    Text(model.displayUnit.label)
                        .font(.title3)
                        .foregroundStyle(.secondary)
                }
                HStack(spacing: 8) {
                    Text(reading.variant.rawValue).font(.caption).foregroundStyle(.secondary)
                    if reading.isFinal {
                        Label("Stable", systemImage: "checkmark.circle.fill")
                            .font(.caption)
                            .foregroundStyle(.green)
                    }
                    if let imp = reading.impedanceOhm {
                        Text(String(format: "%.0f Ω", imp)).font(.caption).foregroundStyle(.secondary)
                    }
                }
                if let composition = model.liveComposition {
                    compositionGrid(composition)
                } else if reading.impedanceOhm == nil {
                    Text("This scale variant broadcasts weight only — no body-composition data.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            } else {
                Text("No reading yet")
                    .font(.title3)
                    .foregroundStyle(.secondary)
                Text(model.isScanning ? "Waiting for the scale to broadcast…" : "Tap Start scanning, then step on the scale.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .padding()
        .frame(maxWidth: .infinity)
        .background(Color(.secondarySystemBackground))
        .clipShape(RoundedRectangle(cornerRadius: 12))
    }

    private func compositionGrid(_ composition: OkOkComposition) -> some View {
        LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible()), GridItem(.flexible())], spacing: 10) {
            tile("Body fat", composition.bodyFatPercent.map { String(format: "%.1f%%", $0) })
            tile("Water", composition.waterPercent.map { String(format: "%.1f%%", $0) })
            tile("Muscle", composition.musclePercent.map { String(format: "%.1f%%", $0) })
            tile("Visceral fat", composition.visceralFat.map { String(format: "%.1f", $0) })
            tile("Protein", composition.proteinPercent.map { String(format: "%.1f%%", $0) })
            tile("Bone", composition.boneKg.map { model.displayUnit.format($0) })
            tile("LBM", composition.lbmKg.map { model.displayUnit.format($0) })
            tile("BMR", composition.bmrKcal.map { String(format: "%.0f kcal", $0) })
            tile("Metabolic age", composition.metabolicAge.map { "\($0)" })
        }
    }

    private func tile(_ label: String, _ value: String?) -> some View {
        VStack(spacing: 2) {
            Text(value ?? "—")
                .font(.headline)
                .lineLimit(1)
                .minimumScaleFactor(0.7)
            Text(label)
                .font(.caption2)
                .foregroundStyle(.secondary)
        }
        .padding(.vertical, 6)
        .frame(maxWidth: .infinity)
        .background(Color(.tertiarySystemBackground))
        .clipShape(RoundedRectangle(cornerRadius: 8))
    }

    private var profileCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Profile (for body-composition estimates)")
                .font(.headline)

            Picker("Sex", selection: Binding(
                get: { model.profile.isMale },
                set: { model.profile.isMale = $0 }
            )) {
                Text("Male").tag(true)
                Text("Female").tag(false)
            }
            .pickerStyle(.segmented)

            Stepper("Age: \(model.profile.age)", value: Binding(
                get: { model.profile.age },
                set: { model.profile.age = $0 }
            ), in: 5...100)

            Stepper("Height: \(Int(model.profile.heightCm)) cm", value: Binding(
                get: { model.profile.heightCm },
                set: { model.profile.heightCm = Float($0) }
            ), in: 100...220, step: 1)

            Picker("Units", selection: $model.displayUnit) {
                Text("kg").tag(DisplayUnit.kg)
                Text("lb").tag(DisplayUnit.lb)
            }
            .pickerStyle(.segmented)
        }
        .padding()
        .background(Color(.secondarySystemBackground))
        .clipShape(RoundedRectangle(cornerRadius: 12))
    }

    /// Apple Health export (opt-in, write-only). Turning the toggle
    /// on requests HealthKit write authorization for weight, body
    /// fat and lean body mass only — nothing is read back. Exports
    /// happen after a weigh-in is saved on this device; failures
    /// retry on the next launch/foreground and never affect the
    /// saved weigh-in or Recuerdos sync below.
    private var appleHealthCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Text("Apple Health").font(.headline)
                Spacer()
                Label(appleHealthStatusText,
                      systemImage: model.appleHealthShareStatus == .authorized ? "checkmark.circle.fill" : "circle")
                    .font(.caption)
                    .foregroundStyle(model.appleHealthShareStatus == .authorized ? Color.green : Color.secondary)
            }
            if !model.appleHealthAvailable {
                Text("Apple Health isn't available on this device, so weigh-ins can't be exported to it. Weigh-ins are still saved on this device.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else {
                Toggle("Export weigh-ins to Apple Health", isOn: Binding(
                    get: { model.appleHealthEnabled },
                    set: { model.setAppleHealthEnabled($0) }
                ))
                .tint(.green)
                if model.appleHealthShareStatus == .denied {
                    Text("Write access was denied. You can allow it in the Health app (your profile → Apps → OkOkScale), then turn export on again.")
                        .font(.caption)
                        .foregroundStyle(.orange)
                }
                if let lastExported = model.lastAppleHealthExportDate {
                    syncRow("Last exported", lastExported.formatted(date: .abbreviated, time: .shortened))
                }
                if let message = model.appleHealthMessage {
                    Text(message).font(.caption).foregroundStyle(.orange)
                }
                Text("Writes each new weigh-in to Apple Health with its original time: weight, body-fat percentage (when measured) and lean body mass. Existing history is not backfilled, and weigh-ins are always saved on this device first. Deleting a weigh-in in History also removes its Apple Health samples (OkOkScale reads back only its own samples for that). This is separate from Recuerdos sync below.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .padding()
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color(.secondarySystemBackground))
        .clipShape(RoundedRectangle(cornerRadius: 12))
        .onAppear { model.refreshAppleHealthStatus() }
    }

    private var appleHealthStatusText: String {
        switch model.appleHealthShareStatus {
        case .unavailable: return "Not available"
        case .notDetermined: return "Not enabled"
        case .authorized: return "Exporting"
        case .denied: return "Access denied"
        }
    }

    /// Recuerdos server configuration + pairing (M10.7 Slice F)
    /// and durable-sync status (M10.8 Slice H). The pairing token
    /// is pasted, exchanged once, never stored; the paired identity
    /// bundle lives in Keychain. Saved locally never implies server
    /// acceptance — the History rows carry the per-measurement truth.
    private var recuerdosCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Text("Recuerdos sync").font(.headline)
                Spacer()
                Label(pairingStateText,
                      systemImage: model.isPaired ? "checkmark.circle.fill" : "circle")
                    .font(.caption)
                    .foregroundStyle(model.isPaired ? Color.green : (model.pairedNeedsRepair ? Color.orange : Color.secondary))
            }
            if model.pairedNeedsRepair {
                Text("This device was paired before synchronization existed (or its stored credential is damaged). Pair again with a fresh token to enable sync — your on-device history is untouched.")
                    .font(.caption)
                    .foregroundStyle(.orange)
            }

            TextField("Server URL", text: $model.serverURLDraft)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .keyboardType(.URL)
            if let saveError = model.serverURLSaveErrorMessage {
                Text(saveError).font(.caption).foregroundStyle(.orange)
            }
            Button("Save server URL") { model.saveServerURL() }
                .buttonStyle(.bordered)

            Divider()

            SecureField("Pairing token", text: $pairingToken)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .disabled(model.pairingInProgress)
            if model.pairingInProgress {
                ProgressView("Pairing…")
            }
            Button("Pair this device") {
                Task {
                    let outcome = await model.pair(token: pairingToken)
                    if outcome != .tokenKept { pairingToken = "" }
                }
            }
            .buttonStyle(.borderedProminent)
            .disabled(model.pairingInProgress
                || pairingToken.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            if let message = model.pairingMessage {
                Text(message).font(.caption)
            }
            if model.isPaired || model.pairedNeedsRepair {
                Button("Remove credential from this device", role: .destructive) {
                    model.removeStoredCredential()
                }
            }
            Text("In Recuerdos Settings, create a pairing token (valid 10 minutes, single use) and paste it here. You'll need to pair again after reinstalling the app, removing the credential, or revoking it on the server. If an attempt's outcome is uncertain, generate a fresh token instead of reusing the old one.")
                .font(.caption)
                .foregroundStyle(.secondary)

            Divider()
            syncStatusSection
        }
        .padding()
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color(.secondarySystemBackground))
        .clipShape(RoundedRectangle(cornerRadius: 12))
        .onAppear { model.refreshPairingStatus() }
    }

    private var pairingStateText: String {
        if model.isPaired { return "Paired" }
        return model.pairedNeedsRepair ? "Reconnect required" : "Not paired"
    }

    /// Counts and attention states from the durable outbox. No
    /// payload values, owner-scope identifiers, or credentials are
    /// ever shown here.
    @ViewBuilder
    private var syncStatusSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Sync status").font(.subheadline.weight(.semibold))
            if model.isSyncRunning {
                ProgressView("Syncing…")
            }
            if let lastSynced = model.lastSyncedDate {
                syncRow("Last synced", lastSynced.formatted(date: .abbreviated, time: .shortened))
            } else {
                syncRow("Last synced", "not yet on this device")
            }
            syncRow("Waiting to upload", "\(model.waitingSyncCount)")
            if model.retryingSyncCount > 0 {
                syncRow("Retrying (scheduled)", "\(model.retryingSyncCount)")
            }
            if model.parkedSyncCount > 0 {
                syncRow("Needs attention", "\(model.parkedSyncCount)")
            }
            if model.isAuthenticationPaused {
                Text("Sync paused — re-pairing required. Queued weigh-ins are retained on this device.")
                    .font(.caption).foregroundStyle(.orange)
            }
            if model.hasOwnerScopeMismatch {
                Text("Some queued weigh-ins belong to a different Recuerdos account and will not be sent. Discard them from History below to clear them.")
                    .font(.caption).foregroundStyle(.orange)
            }
            if let message = model.syncMessage {
                Text(message).font(.caption).foregroundStyle(.orange)
            }
            if model.outboxNeedsAttention {
                Text(model.outboxDiagnosticsText)
                    .font(.system(.caption2, design: .monospaced))
                    .foregroundStyle(.secondary)
                if let backupCount = model.outboxBackupQueuedCount {
                    Button("Restore sync queue from backup (\(backupCount) queued)") {
                        showOutboxRestoreConfirmation = true
                    }
                    .buttonStyle(.borderedProminent)
                }
                Button(role: .destructive) {
                    showOutboxDiscardConfirmation = true
                } label: {
                    Label("Discard damaged sync queue (keep quarantine copy)", systemImage: "trash")
                }
                Text("Your weigh-ins themselves are saved in History and are not affected either way.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Button("Retry now") {
                model.retrySyncNow()
            }
            .buttonStyle(.bordered)
            .disabled(model.isSyncRunning || !model.isPaired)
            Text("New weigh-ins are saved on this device first, then upload automatically when a connection is available. Uploads happen while the app is used or reopened — saving locally works offline either way.")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .confirmationDialog(
            "Restore sync queue from backup?",
            isPresented: $showOutboxRestoreConfirmation,
            titleVisibility: .visible
        ) {
            Button("Restore backup queue") { model.restoreOutboxFromBackup() }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("The damaged queue file is kept unchanged as a quarantine copy, and the backup queue takes its place. Nothing already synced is sent again.")
        }
        .confirmationDialog(
            "Discard damaged sync queue?",
            isPresented: $showOutboxDiscardConfirmation,
            titleVisibility: .visible
        ) {
            Button("Discard damaged queue", role: .destructive) { model.discardUnreadableOutbox() }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("The damaged queue file is kept unchanged as a quarantine copy and removed from use. Pending uploads ONLY in that damaged file will not be sent; your History weigh-ins stay saved on this device.")
        }
    }

    private func syncRow(_ label: String, _ value: String) -> some View {
        HStack {
            Text(label).font(.caption).foregroundStyle(.secondary)
            Spacer()
            Text(value).font(.caption)
        }
    }

    /// Shown only while the on-disk history is unreadable. The original file
    /// is preserved untouched; recovery is always an explicit, confirmed
    /// user choice (restore a backup, or quarantine + start empty).
    @ViewBuilder
    private var historyErrorCard: some View {
        if let message = model.historyLoadErrorMessage {
            VStack(alignment: .leading, spacing: 10) {
                Label("Saved history needs attention", systemImage: "exclamationmark.triangle.fill")
                    .font(.headline)
                    .foregroundStyle(.orange)
                Text(message)
                    .font(.subheadline)
                Text(model.historyDiagnosticsText)
                    .font(.system(.caption2, design: .monospaced))
                    .foregroundStyle(.secondary)
                if let backupCount = model.backupRecordCount {
                    Button("Restore \(backupCount) weigh-in\(backupCount == 1 ? "" : "s") from backup") {
                        showRestoreConfirmation = true
                    }
                    .buttonStyle(.borderedProminent)
                }
                Button(role: .destructive) {
                    showDiscardConfirmation = true
                } label: {
                    Label("Start empty (keep damaged file as quarantine)", systemImage: "trash")
                }
                ShareLink(item: model.historyDiagnosticsText) {
                    Label("Share diagnostics", systemImage: "square.and.arrow.up")
                }
            }
            .padding()
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color(.secondarySystemBackground))
            .clipShape(RoundedRectangle(cornerRadius: 12))
            .confirmationDialog(
                "Restore from backup?",
                isPresented: $showRestoreConfirmation,
                titleVisibility: .visible
            ) {
                Button("Restore backup") { model.restoreHistoryFromBackup() }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("Your backup becomes your history. The damaged file is kept unchanged as a quarantine copy, and nothing is overwritten silently.")
            }
            .confirmationDialog(
                "Start empty?",
                isPresented: $showDiscardConfirmation,
                titleVisibility: .visible
            ) {
                Button("Start empty", role: .destructive) { model.discardUnreadableHistory() }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("The damaged file is kept unchanged as a quarantine copy and removed from use. Your history then starts empty; backups are retained.")
            }
        }
    }

    @ViewBuilder
    private var historyCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("History").font(.headline)
            if let saveError = model.historySaveErrorMessage {
                Text(saveError)
                    .font(.caption)
                    .foregroundStyle(.orange)
            }
            if let migrationWarning = model.historyMigrationWarningMessage {
                Text(migrationWarning)
                    .font(.caption)
                    .foregroundStyle(.orange)
            }
            if model.measurements.isEmpty {
                Text(model.historyLoadErrorMessage != nil
                    ? "History is unavailable until it is recovered above."
                    : "No saved measurements yet. Settled weigh-ins appear here automatically.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else {
                ForEach(model.measurements) { measurement in
                    let status = model.syncStatus(for: measurement)
                    HStack(alignment: .top) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(measurement.date, style: .date)
                                .font(.subheadline)
                            Text(measurement.date, style: .time)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            Text(status.displayText)
                                .font(.caption2)
                                .foregroundStyle(syncStatusColor(status))
                            if status.isParked {
                                Button("Discard from upload", role: .destructive) {
                                    discardUploadCandidate = measurement
                                }
                                .font(.caption2)
                                .buttonStyle(.borderless)
                            }
                        }
                        Spacer()
                        if let bodyFat = measurement.composition?.bodyFatPercent {
                            Text(String(format: "%.1f%% fat", bodyFat))
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                        }
                        Text(model.displayUnit.format(measurement.weightKg))
                            .font(.headline)
                        // Every row is deletable locally (and from
                        // Apple Health); a synced row keeps its
                        // checkmark, and its Recuerdos server copy
                        // is left orphaned by owner choice (see
                        // AppModel.deleteMeasurement).
                        HStack(spacing: 8) {
                            if status == .synced {
                                Image(systemName: "checkmark.circle.fill")
                                    .foregroundStyle(.green)
                                    .accessibilityLabel("Synced to Recuerdos")
                            }
                            Button(role: .destructive) {
                                model.deleteMeasurement(measurement)
                            } label: {
                                Image(systemName: "trash")
                            }
                            .buttonStyle(.borderless)
                            .accessibilityLabel("Delete weigh-in")
                        }
                    }
                    .padding(.vertical, 2)
                }
            }
        }
        .padding()
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color(.secondarySystemBackground))
        .clipShape(RoundedRectangle(cornerRadius: 12))
        .confirmationDialog(
            "Discard this upload?",
            isPresented: Binding(
                get: { discardUploadCandidate != nil },
                set: { if !$0 { discardUploadCandidate = nil } }
            ),
            presenting: discardUploadCandidate
        ) { measurement in
            Button("Discard from upload", role: .destructive) {
                model.discardFromUpload(measurement)
                discardUploadCandidate = nil
            }
            Button("Cancel", role: .cancel) { discardUploadCandidate = nil }
        } message: { _ in
            Text("The weigh-in stays saved on this device and will never be sent to Recuerdos. This can't be undone.")
        }
    }

    private func syncStatusColor(_ status: MeasurementSyncStatus) -> Color {
        switch status {
        case .synced:
            return .green
        case .parked, .authenticationPaused:
            return .orange
        default:
            return .secondary
        }
    }

    private var debugCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("Debug — advertisements").font(.headline)
                Spacer()
                Button(showDebug ? "Hide" : "Show") { showDebug.toggle() }
                if showDebug && !model.logEntries.isEmpty {
                    Button("Clear") { model.clearLog() }
                }
            }
            if showDebug {
                Text("First run on your scale: step on it and check that a company id below matches a known variant (0x20CA, 0x11CA, 0xF0FF, or low byte 0xC0) and the weight parses. Send the top rows if it doesn't.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                if model.logEntries.isEmpty {
                    Text("Nothing captured yet.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(model.logEntries) { entry in
                        VStack(alignment: .leading, spacing: 2) {
                            HStack {
                                Text(String(format: "0x%04X", entry.companyID))
                                    .font(.caption2.weight(.bold))
                                Text(entry.variant?.rawValue ?? "unknown variant")
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                                Spacer()
                                Text(entry.date, style: .time)
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                            }
                            Text(entry.payloadHex)
                                .font(.system(.caption2, design: .monospaced))
                                .lineLimit(2)
                            if let kg = entry.weightKg {
                                Text("\(model.displayUnit.format(kg))\(entry.isFinal ? " · final" : " · live")")
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                            }
                        }
                        .padding(.vertical, 4)
                    }
                }
            }
        }
        .padding()
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color(.secondarySystemBackground))
        .clipShape(RoundedRectangle(cornerRadius: 12))
    }
}

private extension MeasurementSyncStatus {
    var isParked: Bool {
        if case .parked = self { return true }
        return false
    }
}
#endif
