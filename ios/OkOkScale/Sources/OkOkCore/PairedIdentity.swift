import Foundation

/// Paired-device identity bundle (M10.8 Slices A+B): the long-lived
/// device credential **and** the stable opaque `ownerScope` returned
/// by the pairing exchange, stored together as ONE Keychain item so
/// the pair can never become mismatched through partial updates.
///
/// - `credential` is a bearer secret (`hdev_` + 43-char canonical
///   RawURLEncoding of 32 random bytes, 48 chars total).
/// - `ownerScope` is NOT a credential and grants no authorization
///   (`hscope_` + same encoding, 50 chars total). It is a random,
///   rotation-stable identifier for the (household, owner) pair that
///   lets the client bind each queued measurement to its owner and
///   refuse cross-owner delivery after a re-pair. It is never derived
///   from user/household IDs, emails, names, or profile data.
///
/// The credential may only ever live in the Keychain bundle: never
/// in UserDefaults, history JSON, the outbox, diagnostics, or logs.
/// The owner scope is a non-secret identifier that *does* persist
/// by design — in capture metadata in history JSON and as the
/// entry key in the outbox — but it must likewise never appear in
/// logs, diagnostics, UI status text, or the ingestion body, and
/// it grants no authorization anywhere.
public struct PairedIdentity: Equatable, Sendable {
    public var credential: String
    public var ownerScope: String

    public init(credential: String, ownerScope: String) {
        self.credential = credential
        self.ownerScope = ownerScope
    }

    /// Both halves well-formed. Stores validate this before touching
    /// any persisted state, so an invalid replacement can never
    /// clobber a previously verified identity.
    public var isWellFormed: Bool {
        Self.isWellFormedCredential(credential) && Self.isWellFormedOwnerScope(ownerScope)
    }

    /// Server credential format: `hdev_` + 43-char canonical
    /// RawURLEncoding of 32 random bytes (48 chars total). Mirrors
    /// the server's canonical re-encode equality check: non-canonical
    /// trailing bits or alphabet violations are malformed.
    public static func isWellFormedCredential(_ credential: String) -> Bool {
        isCanonicalSecret(credential, prefix: "hdev_")
    }

    /// Owner-scope format: `hscope_` + 43-char canonical
    /// RawURLEncoding of 32 random bytes (50 chars total).
    public static func isWellFormedOwnerScope(_ scope: String) -> Bool {
        isCanonicalSecret(scope, prefix: "hscope_")
    }

    static func isCanonicalSecret(_ value: String, prefix: String) -> Bool {
        guard value.hasPrefix(prefix), value.count == prefix.count + 43 else { return false }
        let payload = String(value.dropFirst(prefix.count))
        guard payload.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" }) else { return false }
        var standard = payload.replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")
        standard += "="
        guard let data = Data(base64Encoded: standard), data.count == 32 else { return false }
        let reencoded = data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
        return reencoded == payload
    }
}

/// What a paired-identity store currently holds, classified without
/// ever exposing values in diagnostics.
///
/// - `none`: no item stored.
/// - `verified`: a well-formed bundle (credential + owner scope).
///   Only this state may upload.
/// - `unverifiedLegacyCredential`: an M10.7-format item — a bare
///   credential with no owner scope (or a bundle missing its scope).
///   The credential may still exist server-side, but its owner is
///   unknown to this client, so it is **unverified for
///   synchronization**: the owner must pair again through the
///   Recuerdos UI. Nothing is guessed from it.
/// - `corrupt`: data is present but irrecoverably inconsistent
///   (undecodable, wrong version, malformed credential). This is
///   the one state where deleting the stored item without a
///   successful replacement is sanctioned.
public enum PairedIdentityLoadState: Equatable, Sendable {
    case none
    case verified(PairedIdentity)
    case unverifiedLegacyCredential
    case corrupt

    public var verifiedIdentity: PairedIdentity? {
        if case .verified(let identity) = self { return identity }
        return nil
    }

    /// Any stored material at all (verified or not) — drives the
    /// "remove credential" affordance, never upload eligibility.
    public var hasStoredMaterial: Bool {
        switch self {
        case .none: return false
        case .verified, .unverifiedLegacyCredential, .corrupt: return true
        }
    }
}

/// Record that a verified identity has been *applied* to the
/// durable outbox (pause cleared / mismatched queue parked).
/// Pairing saves the Keychain bundle first and applies it to the
/// outbox second; a crash in between leaves the new bundle
/// unapplied. The app persists this record (scope + SHA-256
/// fingerprint of the credential — a one-way digest that cannot
/// authenticate anything) and, on launch, re-applies when the
/// current identity differs from the record, rather than leaving
/// the current owner's queue paused forever.
public struct PairedIdentityApplication: Equatable, Sendable {
    public var ownerScope: String
    public var credentialFingerprint: String

    public init(ownerScope: String, credentialFingerprint: String) {
        self.ownerScope = ownerScope
        self.credentialFingerprint = credentialFingerprint
    }

    public init(identity: PairedIdentity) {
        self.ownerScope = identity.ownerScope
        self.credentialFingerprint = SHA256.hexDigest(of: identity.credential)
    }

    /// True when `identity` has not been applied to the outbox yet
    /// (no record, different scope, or a rotated credential).
    public static func needsApplication(identity: PairedIdentity, applied: PairedIdentityApplication?) -> Bool {
        applied != PairedIdentityApplication(identity: identity)
    }
}

/// Errors never carry credential/scope values.
public enum PairedIdentityStoreError: Error, Equatable, Sendable {
    /// Identity failed format validation; stored state untouched.
    case invalidIdentity
    /// Underlying storage failed; stored state untouched. `status`
    /// carries the platform status (e.g. Keychain OSStatus) when the
    /// store has one — diagnostics only, never identity material.
    case storageFailed(status: Int32?)
}

/// Storage for the paired identity bundle. Implementations must
/// keep both halves out of UserDefaults/files/logs; the production
/// implementation is a single iOS Keychain item (app target).
/// Replacement is atomic: `saveIdentity` validates first, then
/// replaces the one stored item — a failed or interrupted save
/// leaves the previous identity fully intact.
public protocol PairedIdentityStore: Sendable {
    func saveIdentity(_ identity: PairedIdentity) throws
    func loadState() throws -> PairedIdentityLoadState
    func deleteIdentity() throws
}

public extension PairedIdentityStore {
    /// Verified identity only; nil for none/legacy/corrupt.
    func loadIdentity() throws -> PairedIdentity? {
        try loadState().verifiedIdentity
    }

    /// True only for a verified bundle.
    func hasVerifiedIdentity() -> Bool {
        (try? loadIdentity()) != nil
    }

    /// True when any material (even legacy/unverified) is stored.
    func hasStoredMaterial() -> Bool {
        guard let state = try? loadState() else { return false }
        return state.hasStoredMaterial
    }
}

/// On-disk (Keychain payload) encoding for the bundle: compact
/// sorted-key JSON `{"credential":…,"ownerScope":…,"v":1}`.
/// Legacy items are the bare credential string, which decodes as
/// `.unverifiedLegacyCredential` — never upgraded by guessing.
public enum PairedIdentityCodec {
    private struct Bundle: Codable {
        var v: Int
        var credential: String
        var ownerScope: String?
    }

    public static func encode(_ identity: PairedIdentity) throws -> Data {
        guard identity.isWellFormed else { throw PairedIdentityStoreError.invalidIdentity }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return try encoder.encode(Bundle(v: 1, credential: identity.credential, ownerScope: identity.ownerScope))
    }

    public static func decodeState(_ data: Data) -> PairedIdentityLoadState {
        guard !data.isEmpty, let text = String(data: data, encoding: .utf8) else { return .corrupt }
        // Legacy M10.7 item: the bare credential string.
        if text.hasPrefix("hdev_") {
            return PairedIdentity.isWellFormedCredential(text) ? .unverifiedLegacyCredential : .corrupt
        }
        guard let bundle = try? JSONDecoder().decode(Bundle.self, from: data) else { return .corrupt }
        if bundle.v != 1 { return .corrupt }
        guard PairedIdentity.isWellFormedCredential(bundle.credential) else { return .corrupt }
        guard let scope = bundle.ownerScope, !scope.isEmpty else {
            // Well-formed credential, missing scope: unverified, the
            // same treatment as a legacy item — never guessed.
            return .unverifiedLegacyCredential
        }
        guard PairedIdentity.isWellFormedOwnerScope(scope) else { return .corrupt }
        return .verified(PairedIdentity(credential: bundle.credential, ownerScope: scope))
    }
}

/// Thread-safe in-memory identity store for tests/previews.
public final class InMemoryPairedIdentityStore: PairedIdentityStore, @unchecked Sendable {
    private let lock = NSLock()
    private var raw: String?
    /// Test seam: when true, `saveIdentity` throws without mutating,
    /// simulating an interrupted/failed replacement.
    public var simulatedSaveFailure = false

    public init(storedIdentity: PairedIdentity? = nil) {
        if let storedIdentity, let data = try? PairedIdentityCodec.encode(storedIdentity) {
            raw = String(data: data, encoding: .utf8)
        }
    }

    /// Seeds an M10.7-format item (bare credential, no scope).
    public init(legacyCredential: String) {
        raw = legacyCredential
    }

    /// Seeds arbitrary raw stored text (corrupt-item tests).
    public init(corruptRawValue: String?) {
        raw = corruptRawValue
    }

    /// Current raw stored text (test assertions only).
    public var storedRawValue: String? {
        lock.lock()
        defer { lock.unlock() }
        return raw
    }

    public func saveIdentity(_ identity: PairedIdentity) throws {
        // Validate before touching storage: an invalid replacement
        // must never clobber the previously verified identity.
        guard identity.isWellFormed else { throw PairedIdentityStoreError.invalidIdentity }
        let data = try PairedIdentityCodec.encode(identity)
        guard let text = String(data: data, encoding: .utf8) else {
            throw PairedIdentityStoreError.storageFailed(status: nil)
        }
        lock.lock()
        defer { lock.unlock() }
        if simulatedSaveFailure { throw PairedIdentityStoreError.storageFailed(status: nil) }
        raw = text
    }

    public func loadState() throws -> PairedIdentityLoadState {
        lock.lock()
        defer { lock.unlock() }
        guard let raw else { return .none }
        return PairedIdentityCodec.decodeState(Data(raw.utf8))
    }

    public func deleteIdentity() throws {
        lock.lock()
        defer { lock.unlock() }
        raw = nil
    }
}
