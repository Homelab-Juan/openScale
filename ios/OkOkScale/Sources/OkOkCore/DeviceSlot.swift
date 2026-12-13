import Foundation

/// Opaque device-slot identity (M10.7 Slice C, Recuerdos ADR 0014 D3).
///
/// One stable slot per installation, minted once as a random UUIDv4
/// label and persisted on-device. It is never derived from a MAC,
/// company ID, email, or profile, and never regenerated on ordinary
/// relaunches or retries — the exact string enrolled at pairing is
/// the string stamped into every subsequent measurement payload
/// (the server binding digest is case-sensitive over the label).
/// A fresh installation has a fresh defaults container, hence a new
/// slot and a required re-pairing.
///
/// The household owns a single OKOK C0 scale, so per-install is the
/// smallest compatible granularity (ADR 0014's per-install×scale
/// slot collapses to one label here). The backend has no slot-update
/// path: replacing the physical scale later requires a fresh
/// pairing exchange, which atomically replaces the binding. No
/// multi-scale framework is built speculatively.
public protocol DeviceSlotStore: Sendable {
    /// Stored slot, or a newly minted + persisted UUIDv4 slot.
    /// A corrupt stored value is replaced (the old label is
    /// unrecoverable; that installation must re-pair).
    func loadOrCreate() -> String
    /// Stored slot without minting, for status/diagnostics.
    func peek() -> String?
}

/// `UserDefaults`-backed slot store. The slot is an opaque label
/// sent to the server in cleartext, not a secret — UserDefaults is
/// appropriate, unlike the device credential (Keychain only).
public final class UserDefaultsDeviceSlotStore: DeviceSlotStore, @unchecked Sendable {
    public static let defaultKey = "deviceSlot"

    private let defaults: UserDefaults
    private let key: String
    private let lock = NSLock()

    public init(defaults: UserDefaults = .standard, key: String = UserDefaultsDeviceSlotStore.defaultKey) {
        self.defaults = defaults
        self.key = key
    }

    public func loadOrCreate() -> String {
        lock.lock()
        defer { lock.unlock() }
        if let stored = peekLocked(), UUID(uuidString: stored) != nil {
            return stored
        }
        let minted = UUID().uuidString
        defaults.set(minted, forKey: key)
        // Flush promptly: losing a just-minted slot to a crash
        // window would orphan captures made under it.
        defaults.synchronize()
        return minted
    }

    public func peek() -> String? {
        lock.lock()
        defer { lock.unlock() }
        guard let stored = peekLocked(), UUID(uuidString: stored) != nil else { return nil }
        return stored
    }

    private func peekLocked() -> String? {
        defaults.string(forKey: key)
    }
}

/// In-memory slot store for tests and previews. A new instance
/// simulates a fresh installation (new slot on first use).
public final class InMemoryDeviceSlotStore: DeviceSlotStore, @unchecked Sendable {
    private let lock = NSLock()
    private var stored: String?

    public init(stored: String? = nil) {
        self.stored = stored
    }

    public func loadOrCreate() -> String {
        lock.lock()
        defer { lock.unlock() }
        if let stored, UUID(uuidString: stored) != nil { return stored }
        let minted = UUID().uuidString
        stored = minted
        return minted
    }

    public func peek() -> String? {
        lock.lock()
        defer { lock.unlock() }
        guard let stored, UUID(uuidString: stored) != nil else { return nil }
        return stored
    }
}
