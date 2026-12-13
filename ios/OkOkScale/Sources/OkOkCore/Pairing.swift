import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// Recuerdos base-URL validation (M10.7 Slice F). The base URL is
/// non-secret configuration; credentials never travel in it.
public enum RecuerdosServerURL {

    /// Validate + normalize a user-entered base URL. HTTPS is
    /// required except for explicitly configured localhost
    /// development addresses over HTTP. URLs carrying userinfo,
    /// query, or fragment are rejected. Returns the URL without a
    /// trailing slash, or nil when unacceptable.
    public static func validatedBaseURL(from raw: String) -> URL? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              trimmed.rangeOfCharacter(from: .whitespacesAndNewlines) == nil,
              var components = URLComponents(string: trimmed),
              let scheme = components.scheme?.lowercased(),
              let host = components.host, !host.isEmpty
        else { return nil }

        guard components.user == nil, components.password == nil,
              components.query == nil, components.fragment == nil
        else { return nil }

        let normalizedHost = host.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
        let isLocalhost = ["localhost", "127.0.0.1", "::1"].contains(normalizedHost)
        switch scheme {
        case "https":
            break
        case "http":
            guard isLocalhost else { return nil }
        default:
            return nil
        }

        components.scheme = scheme
        // Strip trailing slashes so endpoint appending is stable.
        while components.path.hasSuffix("/") { components.path.removeLast() }
        return components.url
    }

    public static func exchangeURL(base: URL) -> URL {
        base.appendingPathComponent("api/v1/health/pairing-tokens/exchange", isDirectory: false)
    }
}

/// Storage for the long-lived device credential. Implementations
/// must keep the credential out of UserDefaults/files/logs; the
/// production implementation is iOS Keychain (app target). Errors
/// never carry the credential value.
public protocol DeviceCredentialStore: Sendable {
    func saveCredential(_ credential: String) throws
    func loadCredential() throws -> String?
    func deleteCredential() throws
    /// Existence check without materializing the credential.
    /// Default implementation loads; Keychain overrides it with a
    /// data-free existence query.
    func hasCredential() -> Bool
}

public extension DeviceCredentialStore {
    func hasCredential() -> Bool {
        (try? loadCredential()) != nil
    }
}

/// Thread-safe in-memory credential store for tests/previews.
public final class InMemoryDeviceCredentialStore: DeviceCredentialStore, @unchecked Sendable {
    private let lock = NSLock()
    private var stored: String?

    public init(stored: String? = nil) {
        self.stored = stored
    }

    public func saveCredential(_ credential: String) throws {
        lock.lock()
        defer { lock.unlock() }
        stored = credential
    }

    public func loadCredential() throws -> String? {
        lock.lock()
        defer { lock.unlock() }
        return stored
    }

    public func deleteCredential() throws {
        lock.lock()
        defer { lock.unlock() }
        stored = nil
    }

    public func hasCredential() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return stored != nil
    }
}

/// Injectable transport so pairing is deterministically testable
/// without a network.
public protocol HTTPTransport: Sendable {
    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse)
}

/// Default `URLSession` transport. Redirects that downgrade
/// HTTPS -> HTTP are refused, so a credential-bearing exchange can
/// never be silently re-sent over plaintext.
public struct URLSessionTransport: HTTPTransport {
    public init() {}

    private static let session = URLSession(
        configuration: .default, delegate: RedirectGuard.delegate, delegateQueue: nil)

    public func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let (data, response) = try await Self.session.data(for: request)
        guard let httpResponse = response as? HTTPURLResponse else {
            throw URLError(.badServerResponse)
        }
        return (data, httpResponse)
    }

    /// True when following this redirect would downgrade transport
    /// security. Pure and unit-testable.
    public static func isDowngradeRedirect(from: URL, to: URL) -> Bool {
        from.scheme?.lowercased() == "https" && to.scheme?.lowercased() == "http"
    }

    /// Redirects are refused on downgrade or cross-host hop: the
    /// exchange POST body carries the one-time pairing token and
    /// must never be forwarded to another origin.
    public static func isBlockedRedirect(from: URL, to: URL) -> Bool {
        isDowngradeRedirect(from: from, to: to)
            || from.host?.lowercased() != to.host?.lowercased()
    }

    private final class RedirectGuard: NSObject, URLSessionTaskDelegate {
        static let delegate = RedirectGuard()

        func urlSession(
            _ session: URLSession,
            task: URLSessionTask,
            willPerformHTTPRedirection response: HTTPURLResponse,
            newRequest request: URLRequest,
            completionHandler: @escaping (URLRequest?) -> Void
        ) {
            if let original = task.originalRequest?.url, let target = request.url,
               URLSessionTransport.isBlockedRedirect(from: original, to: target) {
                completionHandler(nil)
            } else {
                completionHandler(request)
            }
        }
    }
}

public enum PairingRejection: Equatable, Sendable {
    case badRequest
    case unauthorized
    case validation
    case rateLimited
    case serverError(statusCode: Int)
}

/// Pairing failures. No case carries the pairing token, the device
/// credential, or response bodies — messages stay safe to log/show.
public enum PairingError: Error, Equatable, Sendable {
    case emptyPairingToken
    case invalidServerURL
    case invalidDeviceSlot
    /// The server definitively responded without consuming the
    /// token (exchange consumes only on success).
    case rejected(PairingRejection)
    /// Transport failed or timed out after the request may have
    /// been processed: outcome is uncertain. Never retry blindly;
    /// the owner must generate a fresh token.
    case ambiguousOutcome
    /// A 201 response body did not decode as a well-formed
    /// credential. The exchange may already have committed
    /// server-side; re-pair with a fresh token.
    case malformedResponse
    /// Exchange succeeded but local credential storage failed; the
    /// previously stored credential is untouched and the new one
    /// was shown exactly once, so pairing must be repeated.
    case credentialStorageFailed

    /// Whether the pasted pairing token should be discarded by the
    /// UI: kept only when the server definitively did not consume
    /// it (rejections, validation failures before any request).
    public var shouldDiscardPairingToken: Bool {
        switch self {
        case .ambiguousOutcome, .malformedResponse, .credentialStorageFailed:
            return true
        case .emptyPairingToken, .invalidServerURL, .invalidDeviceSlot, .rejected:
            return false
        }
    }

    public var userMessage: String {
        switch self {
        case .emptyPairingToken:
            return "Paste the pairing token from Recuerdos Settings."
        case .invalidServerURL:
            return "Enter a valid Recuerdos server URL (https://…, or http://localhost for development)."
        case .invalidDeviceSlot:
            return "This device's slot is corrupted. Restart the app and try pairing again."
        case .rejected(.unauthorized):
            return "Recuerdos rejected that pairing token — it may be expired or already used. Generate a fresh token in Recuerdos Settings and try again."
        case .rejected(.badRequest):
            return "Recuerdos couldn't accept the pairing request. Check the server URL, then try again."
        case .rejected(.validation):
            return "Recuerdos rejected the pairing details. Restart the app and try again with a fresh token."
        case .rejected(.rateLimited):
            return "Too many pairing attempts. Wait a few minutes, then try again."
        case .rejected(.serverError):
            return "The Recuerdos server errored during pairing. Try again in a moment."
        case .ambiguousOutcome:
            return "Pairing couldn't be confirmed — the token may already have been used. Generate a fresh token in Recuerdos Settings and try again; don't reuse the old one."
        case .malformedResponse:
            return "Recuerdos responded unexpectedly during pairing. Generate a fresh token and try again."
        case .credentialStorageFailed:
            return "Pairing succeeded on the server but the credential couldn't be saved securely on this device. Generate a fresh token and pair again."
        }
    }
}

private struct PairingExchangeRequest: Encodable {
    var pairingToken: String
    var deviceSlot: String
}

private struct PairingExchangeResponse: Decodable {
    var credential: String
}

/// Native pairing-token exchange client (Slice F):
/// `POST /api/v1/health/pairing-tokens/exchange` with
/// `{pairingToken, deviceSlot}` -> `{credential}`.
///
/// Exactly one attempt is ever made per call — a one-time token is
/// never blindly retried after an ambiguous timeout. The previous
/// local credential is replaced only after a successful exchange
/// has been safely stored; failures leave it untouched.
public final class PairingClient: Sendable {
    private let transport: HTTPTransport
    private let slotStore: DeviceSlotStore
    private let credentialStore: DeviceCredentialStore

    public init(
        transport: HTTPTransport,
        slotStore: DeviceSlotStore,
        credentialStore: DeviceCredentialStore
    ) {
        self.transport = transport
        self.slotStore = slotStore
        self.credentialStore = credentialStore
    }

    public func isPaired() -> Bool {
        credentialStore.hasCredential()
    }

    public func exchange(baseURL: URL, pairingToken rawToken: String) async throws {
        // Defense in depth: never send the token to a URL the
        // configuration validator would reject, whoever built it.
        guard RecuerdosServerURL.validatedBaseURL(from: baseURL.absoluteString) != nil else {
            throw PairingError.invalidServerURL
        }
        let token = rawToken.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !token.isEmpty else { throw PairingError.emptyPairingToken }

        let slot = slotStore.loadOrCreate()
        guard UUID(uuidString: slot) != nil else { throw PairingError.invalidDeviceSlot }

        var request = URLRequest(
            url: RecuerdosServerURL.exchangeURL(base: baseURL),
            timeoutInterval: 15
        )
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.httpBody = try JSONEncoder().encode(
            PairingExchangeRequest(pairingToken: token, deviceSlot: slot))

        let data: Data
        let response: HTTPURLResponse
        do {
            (data, response) = try await transport.send(request)
        } catch {
            // The request may have reached the server and consumed
            // the one-time token; the outcome is unknowable here.
            throw PairingError.ambiguousOutcome
        }

        switch response.statusCode {
        case 201:
            guard let decoded = try? JSONDecoder().decode(PairingExchangeResponse.self, from: data),
                  Self.isWellFormedCredential(decoded.credential)
            else { throw PairingError.malformedResponse }
            do {
                try credentialStore.saveCredential(decoded.credential)
            } catch {
                throw PairingError.credentialStorageFailed
            }
        case 400:
            throw PairingError.rejected(.badRequest)
        case 401:
            throw PairingError.rejected(.unauthorized)
        case 422:
            throw PairingError.rejected(.validation)
        case 429:
            throw PairingError.rejected(.rateLimited)
        default:
            throw PairingError.rejected(.serverError(statusCode: response.statusCode))
        }
    }

    /// Server credential format: `hdev_` + 43-char canonical
    /// RawURLEncoding of 32 random bytes (48 chars total). Mirrors
    /// the server's canonical re-encode equality check: non-canonical
    /// trailing bits or alphabet violations are malformed responses.
    static func isWellFormedCredential(_ credential: String) -> Bool {
        guard credential.hasPrefix("hdev_"), credential.count == 48 else { return false }
        let payload = String(credential.dropFirst(5))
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
