#if canImport(SwiftUI)
import Combine
import Foundation
import OkOkCore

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
/// pain point when building with xtool on Linux.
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
    @Published var measurements: [OkOkMeasurement] {
        didSet { saveMeasurements() }
    }

    /// Latest parsed frame (preview or final) for the live readout.
    @Published var liveReading: OkOkReading?
    @Published var isScanning = false
    @Published var bluetoothPoweredOn = false
    @Published var bluetoothAuthorized = false
    @Published var logEntries: [AdvertisementLogEntry] = []

    private let scanner = BleScanner()
    private static let profileKey = "profile"
    private static let unitKey = "displayUnit"

    init() {
        if let data = UserDefaults.standard.data(forKey: Self.profileKey),
           let decoded = try? JSONDecoder().decode(ScaleProfile.self, from: data) {
            profile = decoded
        } else {
            profile = ScaleProfile(age: 30, isMale: true, heightCm: 175)
        }
        if let raw = UserDefaults.standard.string(forKey: Self.unitKey),
           let unit = DisplayUnit(rawValue: raw) {
            displayUnit = unit
        } else {
            displayUnit = .kg
        }
        measurements = Self.loadMeasurements()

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
        scanner.onReading = { [weak self] reading in
            self?.handle(reading: reading)
        }
    }

    // MARK: - Scanning

    func toggleScan() {
        if isScanning {
            scanner.stopScan()
            isScanning = false
        } else {
            liveReading = nil
            scanner.startScan()
            isScanning = scanner.isScanning
        }
    }

    private func handle(reading: OkOkReading) {
        liveReading = reading
        guard reading.isFinal else { return }

        // Android semantics: publish once on the settled frame, then stop.
        // Sanity-filter the value the way openScale's valid-range check does.
        scanner.stopScan()
        isScanning = false

        guard (5...400).contains(reading.weightKg) else { return }
        let composition = OkOkComposition.compute(reading: reading, profile: profile)
        let measurement = OkOkMeasurement(date: Date(), reading: reading, composition: composition)
        measurements.insert(measurement, at: 0)
    }

    func deleteMeasurement(_ measurement: OkOkMeasurement) {
        measurements.removeAll { $0.id == measurement.id }
    }

    func clearLog() {
        logEntries.removeAll()
    }

    /// Composition estimate for whatever is currently on screen.
    var liveComposition: OkOkComposition? {
        guard let liveReading else { return nil }
        return OkOkComposition.compute(reading: liveReading, profile: profile)
    }

    // MARK: - Persistence

    private func saveProfile() {
        if let data = try? JSONEncoder().encode(profile) {
            UserDefaults.standard.set(data, forKey: Self.profileKey)
        }
    }

    private static var measurementsURL: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        let dir = base.appendingPathComponent("OkOkScale", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("measurements.json")
    }

    private static func loadMeasurements() -> [OkOkMeasurement] {
        guard let data = try? Data(contentsOf: measurementsURL) else { return [] }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return (try? decoder.decode([OkOkMeasurement].self, from: data)) ?? []
    }

    private func saveMeasurements() {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        guard let data = try? encoder.encode(measurements) else { return }
        try? data.write(to: Self.measurementsURL, options: .atomic)
    }
}
#endif
