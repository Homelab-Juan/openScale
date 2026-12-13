#if canImport(SwiftUI)
import Foundation
import Security
import OkOkCore

/// iOS Keychain-backed paired-identity store (M10.7 credential
/// store, M10.8 Slice B bundle).
///
/// One generic-password item (`whenUnlockedThisDeviceOnly`, no
/// shared access groups) holds the whole identity bundle as
/// `PairedIdentityCodec` JSON: credential + owner scope together,
/// so the pair can never become mismatched through partial
/// updates. Replacement is a single `SecItemUpdate` (or add when
/// absent) — never delete-then-add — and validation happens in
/// the codec before any Keychain call, so a failed/interrupted
/// replacement leaves the prior bundle intact. Legacy M10.7 items
/// (bare credential string) decode as unverified; they are only
/// ever replaced by a successful re-pair or deleted when corrupt.
final class KeychainPairedIdentityStore: PairedIdentityStore, @unchecked Sendable {

    enum KeychainFailure: Error {
        case failed
    }

    private let service: String
    private let account: String

    // Same service/account as the M10.7 credential-only item, so an
    // existing legacy credential is found and classified unverified
    // (M10.8 Slice B) instead of being silently orphaned.
    init(service: String = "com.juanr.okokscale", account: String = "deviceCredential") {
        self.service = service
        self.account = account
    }

    private var baseQuery: [CFString: Any] {
        [
            kSecClass: kSecClassGenericPassword,
            kSecAttrService: service,
            kSecAttrAccount: account,
        ]
    }

    /// Atomically replaces the single stored item with the encoded
    /// bundle. Throws `PairedIdentityStoreError` (never logging
    /// values) on validation/storage failure, leaving any prior
    /// identity untouched.
    func saveIdentity(_ identity: PairedIdentity) throws {
        let data: Data
        do {
            data = try PairedIdentityCodec.encode(identity)
        } catch let error as PairedIdentityStoreError {
            throw error
        } catch {
            throw PairedIdentityStoreError.storageFailed(status: nil)
        }

        var addAttributes: [CFString: Any] = baseQuery
        addAttributes[kSecValueData] = data
        addAttributes[kSecAttrAccessible] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly

        // Add-first: SecItemUpdate with search attributes (class/
        // service/account) in the UPDATE dictionary can fail with
        // errSecParam before the not-found check on some iOS
        // versions, which stranded fresh installs (exchange 201,
        // save always threw). Add first; only a duplicate falls
        // back to updating the value alone, which also keeps the
        // replacement atomic (no delete-then-add window).
        var status = SecItemAdd(addAttributes as CFDictionary, nil)
        if status == errSecDuplicateItem {
            status = SecItemUpdate(
                baseQuery as CFDictionary,
                [kSecValueData: data] as CFDictionary)
        }
        guard status == errSecSuccess else {
            throw PairedIdentityStoreError.storageFailed(status: status)
        }
    }

    func loadState() throws -> PairedIdentityLoadState {
        var query = baseQuery
        query[kSecReturnData] = true
        query[kSecMatchLimit] = kSecMatchLimitOne

        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        if status == errSecItemNotFound { return .none }
        guard status == errSecSuccess, let data = item as? Data else {
            throw PairedIdentityStoreError.storageFailed(status: status)
        }
        return PairedIdentityCodec.decodeState(data)
    }

    func deleteIdentity() throws {
        let status = SecItemDelete(baseQuery as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw PairedIdentityStoreError.storageFailed(status: status)
        }
    }
}
#endif
