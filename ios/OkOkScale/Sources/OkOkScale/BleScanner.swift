#if canImport(SwiftUI)
import CoreBluetooth
import Foundation
import OkOkCore

/// One captured advertisement, kept for the on-screen debug log.
/// The debug log is how we identify the exact scale variant on real hardware:
/// step on the scale, watch which company id arrives, done.
struct AdvertisementLogEntry: Identifiable {
    var id = UUID()
    var date: Date
    var deviceName: String?
    var companyID: UInt16
    var payloadHex: String
    var variant: OkOkReading.Variant?
    var weightKg: Float?
    var isFinal: Bool
}

/// Foreground BLE scanner for broadcast-only OKOK scales.
///
/// OKOK scales never accept a connection — they only advertise. So this is
/// strictly `CBCentralManager` scanning: no pairing, no GATT, nothing written
/// to the scale. `CBScanOptionAllowDuplicatesKey` is essential: without it iOS
/// coalesces repeated advertisements and the stable/final frame can be missed.
final class BleScanner: NSObject {
    private var central: CBCentralManager?

    var onStateChange: ((_ poweredOn: Bool, _ authorized: Bool) -> Void)?
    /// Reading plus the scan generation that delivered it, so the
    /// owner can discard callbacks from a superseded scan session.
    var onReading: ((_ reading: OkOkReading, _ generation: Int) -> Void)?
    var onAdvertisement: ((_ entry: AdvertisementLogEntry) -> Void)?

    private(set) var poweredOn = false
    private(set) var authorized = false
    private(set) var isScanning = false
    /// Incremented on every accepted `startScan()`; identifies the
    /// current intentional scan session to delegate callbacks.
    private(set) var scanGeneration = 0

    override init() {
        super.init()
        central = CBCentralManager(delegate: self, queue: .main)
    }

    func startScan() {
        guard let central, central.state == .poweredOn, !central.isScanning else { return }
        scanGeneration += 1
        central.scanForPeripherals(
            withServices: nil,
            options: [CBCentralManagerScanOptionAllowDuplicatesKey: true]
        )
        isScanning = true
    }

    func stopScan() {
        central?.stopScan()
        isScanning = false
    }
}

extension BleScanner: CBCentralManagerDelegate {
    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        poweredOn = central.state == .poweredOn
        authorized = CBCentralManager.authorization == .allowedAlways
        if !poweredOn {
            isScanning = false
        }
        onStateChange?(poweredOn, authorized)
    }

    func centralManager(
        _ central: CBCentralManager,
        didDiscover peripheral: CBPeripheral,
        advertisementData: [String: Any],
        rssi RSSI: NSNumber
    ) {
        guard let manufacturerData = advertisementData[CBAdvertisementDataManufacturerDataKey] as? Data,
              manufacturerData.count >= 2
        else { return }

        let companyID = UInt16(manufacturerData[0]) | (UInt16(manufacturerData[1]) << 8)
        let reading = OkOkParser.parse(manufacturerData: manufacturerData)

        // Log anything that is — or plausibly could be — an OKOK frame.
        // This keeps the debug screen useful for identifying an unknown variant
        // without flooding it with every neighbour's Bluetooth traffic.
        let looksLikeOkOk = reading != nil
            || (companyID & 0xFF) == 0xC0
            || companyID == 0x20CA || companyID == 0x11CA || companyID == 0xF0FF
        if looksLikeOkOk {
            let payload = manufacturerData.dropFirst(2)
            // The C0 payload embeds the scale MAC (bytes 7..<13):
            // mask it even in this local-only debug log.
            var logBytes = [UInt8](payload)
            if reading?.variant == .c0, logBytes.count >= 13 {
                for index in 7..<13 { logBytes[index] = 0 }
            }
            let entry = AdvertisementLogEntry(
                date: Date(),
                deviceName: advertisementData[CBAdvertisementDataLocalNameKey] as? String,
                companyID: companyID,
                payloadHex: logBytes.map { String(format: "%02X", $0) }.joined(),
                variant: reading?.variant,
                weightKg: reading?.weightKg,
                isFinal: reading?.isFinal ?? false
            )
            onAdvertisement?(entry)
        }

        if let reading {
            onReading?(reading, scanGeneration)
        }
    }
}
#endif
