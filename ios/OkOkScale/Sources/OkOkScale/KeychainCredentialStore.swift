#if canImport(SwiftUI)
import Foundation
import Security
import OkOkCore

/// iOS Keychain-backed device-credential store (M10.7 Slice F).
///
/// The long-lived `hdev_` credential is returned by the server
/// exactly once and is only ever kept here: a generic-password item
/// with `whenUnlockedThisDeviceOnly` accessibility (the app is
/// foreground-only, so unlocked-at-use is the right class, and
/// ThisDeviceOnly keeps the credential out of backups/migration —
/// a restored install has no credential and must pair again).
/// No shared access groups. Errors never carry the credential.
final class KeychainCredentialStore: DeviceCredentialStore, @unchecked Sendable {

    enum KeychainFailure: Error {
        case failed
    }

    private let service: String
    private let account: String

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

    func saveCredential(_ credential: String) throws {
        guard let data = credential.data(using: .utf8) else {
            throw KeychainFailure.failed
        }
        var attributes = baseQuery
        attributes[kSecValueData] = data
        attributes[kSecAttrAccessible] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly

        var status = SecItemUpdate(baseQuery as CFDictionary, attributes as CFDictionary)
        if status == errSecItemNotFound {
            status = SecItemAdd(attributes as CFDictionary, nil)
        }
        guard status == errSecSuccess else { throw KeychainFailure.failed }
    }

    func loadCredential() throws -> String? {
        var query = baseQuery
        query[kSecReturnData] = true
        query[kSecMatchLimit] = kSecMatchLimitOne

        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess,
              let data = item as? Data,
              let credential = String(data: data, encoding: .utf8)
        else { throw KeychainFailure.failed }
        return credential
    }

    func deleteCredential() throws {
        let status = SecItemDelete(baseQuery as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw KeychainFailure.failed
        }
    }

    /// Existence-only query: never materializes the credential.
    func hasCredential() -> Bool {
        var query = baseQuery
        query[kSecReturnAttributes] = true
        query[kSecMatchLimit] = kSecMatchLimitOne
        var item: CFTypeRef?
        return SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess
    }
}
#endif
