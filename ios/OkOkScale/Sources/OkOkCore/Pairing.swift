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

    /// Health ingestion endpoint (M10.8 sender).
    public static func ingestionURL(base: URL) -> URL {
        base.appendingPathComponent("api/v1/health/measurement-events", isDirectory: false)
    }
}

// The paired identity (credential + owner scope) store lives in
// PairedIdentity.swift: one atomic Keychain bundle, never a
// credential alone (M10.8 Slice B).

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

    /// Effective port with scheme defaults (443/https, 80/http).
    static func effectivePort(of url: URL) -> Int? {
        if let port = url.port { return port }
        switch url.scheme?.lowercased() {
        case "https": return 443
        case "http": return 80
        default: return nil
        }
    }

    /// Redirects are refused on downgrade, cross-host hop, or port
    /// change: the exchange POST body carries the one-time pairing
    /// token (and the ingestion POST a bearer credential) and must
    /// never be forwarded to another origin — a different port is
    /// a different origin even on the same host.
    public static func isBlockedRedirect(from: URL, to: URL) -> Bool {
        isDowngradeRedirect(from: from, to: to)
            || from.host?.lowercased() != to.host?.lowercased()
            || effectivePort(of: from) != effectivePort(of: to)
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
    /// new credential was shown exactly once, so pairing must be
    /// repeated. The storage layer itself left any prior bundle
    /// untouched — but the server exchange already revoked the
    /// prior credential atomically, so the app layer deliberately
    /// removes that now-dead local copy (see AppModel.pair).
    /// `status` is the platform storage status (Keychain OSStatus)
    /// or -1 when the store reported none — surfaced in the user
    /// message so a repeat failure is diagnosable from one field
    /// report (e.g. -34018 missing entitlement, -25299 duplicate).
    case credentialStorageFailed(status: Int32)

    /// Whether the pasted pairing token should be discarded by the
    /// UI: kept only when the server definitively did not consume
    /// it (rejections, validation failures before any request).
    public var shouldDiscardPairingToken: Bool {
        switch self {
        case .ambiguousOutcome, .malformedResponse, .credentialStorageFailed(_):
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
        case .credentialStorageFailed(let status):
            return "Pairing succeeded on the server but the credential couldn't be saved securely on this device (keychain status \(status)). Generate a fresh token and pair again."
        }
    }
}

private struct PairingExchangeRequest: Encodable {
    var pairingToken: String
    var deviceSlot: String
}

private struct PairingExchangeResponse: Decodable {
    var credential: String
    /// Required since M10.8: a response without a well-formed scope
    /// is malformed for this client and enables no upload. (Older
    /// servers are simply not pairable by M10.8 clients.)
    var ownerScope: String
}

/// Native pairing-token exchange client (Slice F, M10.8 Slice B):
/// `POST /api/v1/health/pairing-tokens/exchange` with
/// `{pairingToken, deviceSlot}` -> `{credential, ownerScope}`.
///
/// Exactly one attempt is ever made per call — a one-time token is
/// never blindly retried after an ambiguous timeout. The previous
/// local identity bundle is replaced (atomically, one Keychain
/// item) only after a successful exchange response has been
/// validated and safely stored; rejected/malformed/ambiguous
/// failures leave it untouched (the one exception is a storage
/// failure after a committed exchange, where the app layer removes
/// the server-revoked prior copy — see `credentialStorageFailed`).
/// Both
/// response fields are required and validated before storage: a
/// credential without a scope never enables synchronization.
public final class PairingClient: Sendable {
    private let transport: HTTPTransport
    private let slotStore: DeviceSlotStore
    private let identityStore: PairedIdentityStore

    public init(
        transport: HTTPTransport,
        slotStore: DeviceSlotStore,
        identityStore: PairedIdentityStore
    ) {
        self.transport = transport
        self.slotStore = slotStore
        self.identityStore = identityStore
    }

    /// True only for a verified bundle (credential + owner scope).
    /// A legacy credential-only item is unverified for sync.
    public func isPaired() -> Bool {
        identityStore.hasVerifiedIdentity()
    }

    public func exchange(baseURL: URL, pairingToken rawToken: String) async throws {
        // Defense in depth: never send the token to a URL the
        // configuration validator would reject, whoever built it.
        // The request is built from the *validated* URL form.
        guard let validatedBaseURL = RecuerdosServerURL.validatedBaseURL(from: baseURL.absoluteString) else {
            throw PairingError.invalidServerURL
        }
        let token = rawToken.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !token.isEmpty else { throw PairingError.emptyPairingToken }

        let slot = slotStore.loadOrCreate()
        guard UUID(uuidString: slot) != nil else { throw PairingError.invalidDeviceSlot }

        var request = URLRequest(
            url: RecuerdosServerURL.exchangeURL(base: validatedBaseURL),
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
                  Self.isWellFormedCredential(decoded.credential),
                  PairedIdentity.isWellFormedOwnerScope(decoded.ownerScope)
            else { throw PairingError.malformedResponse }
            do {
                try identityStore.saveIdentity(PairedIdentity(
                    credential: decoded.credential,
                    ownerScope: decoded.ownerScope
                ))
            } catch let storeError as PairedIdentityStoreError {
                let status: Int32
                if case .storageFailed(let storeStatus) = storeError {
                    status = storeStatus ?? -1
                } else {
                    status = -1
                }
                throw PairingError.credentialStorageFailed(status: status)
            } catch {
                throw PairingError.credentialStorageFailed(status: -1)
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

    /// Server credential format check (see `PairedIdentity`).
    static func isWellFormedCredential(_ credential: String) -> Bool {
        PairedIdentity.isWellFormedCredential(credential)
    }
}
