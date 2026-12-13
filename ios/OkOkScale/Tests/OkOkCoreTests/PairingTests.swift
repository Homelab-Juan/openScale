import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import Synchronization
import XCTest
@testable import OkOkCore

/// M10.7 Slice C/F core tests: device slot lifecycle, server-URL
/// validation, pairing exchange semantics. Synthetic tokens only.
final class PairingTests: XCTestCase {

    private let slot = "3F2A1B0C-9D8E-4F5A-9B8C-7D6E5F4A3B2C"
    private let token = "hpair_" + String(repeating: "a", count: 43)
    private let credential = PairingTests.canonicalCredential(0x62)
    private let oldCredential = PairingTests.canonicalCredential(0x63)
    private let ownerScope = PairingTests.canonicalScope(0x64)
    private let oldOwnerScope = PairingTests.canonicalScope(0x65)
    private var newIdentity: PairedIdentity { PairedIdentity(credential: credential, ownerScope: ownerScope) }
    private var oldIdentity: PairedIdentity { PairedIdentity(credential: oldCredential, ownerScope: oldOwnerScope) }

    /// Server-format credential: `hdev_` + RawURLEncoding(32 bytes).
    static func canonicalCredential(_ byte: UInt8) -> String {
        canonicalSecret(prefix: "hdev_", byte)
    }

    /// Server-format owner scope: `hscope_` + RawURLEncoding(32 bytes).
    static func canonicalScope(_ byte: UInt8) -> String {
        canonicalSecret(prefix: "hscope_", byte)
    }

    private static func canonicalSecret(prefix: String, _ byte: UInt8) -> String {
        var encoded = Data(repeating: byte, count: 32).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
        while encoded.hasSuffix("=") { encoded.removeLast() }
        return prefix + encoded
    }

    /// Canonical 201 exchange body for the new identity fixture.
    var exchangeSuccessBody: String {
        "{\"credential\":\"\(credential)\",\"ownerScope\":\"\(ownerScope)\"}"
    }

    // MARK: - Device slot

    func testSlotMintsUUIDv4AndPersistsAcrossInstances() {
        let store = InMemoryDeviceSlotStore()
        XCTAssertNil(store.peek())
        let minted = store.loadOrCreate()
        XCTAssertTrue(isUUIDv4(minted), minted)
        XCTAssertEqual(store.peek(), minted)
        XCTAssertEqual(store.loadOrCreate(), minted, "never regenerated on relaunch")
    }

    func testSlotFreshInstallMintsNewSlot() {
        let first = InMemoryDeviceSlotStore().loadOrCreate()
        let second = InMemoryDeviceSlotStore().loadOrCreate()
        XCTAssertNotEqual(first, second)
    }

    func testSlotPreexistingValidValueIsReusedVerbatim() {
        let store = InMemoryDeviceSlotStore(stored: slot)
        XCTAssertEqual(store.loadOrCreate(), slot)
    }

    func testSlotCorruptStoredValueIsReplaced() {
        let store = InMemoryDeviceSlotStore(stored: "0C:11:22:33:44:55")
        let minted = store.loadOrCreate()
        XCTAssertTrue(isUUIDv4(minted), minted)
        XCTAssertEqual(store.peek(), minted)
    }

    func testUserDefaultsSlotStorePersistsAndReuses() {
        let key = "testDeviceSlot-\(UUID().uuidString)"
        defer { UserDefaults.standard.removeObject(forKey: key) }
        let first = UserDefaultsDeviceSlotStore(defaults: .standard, key: key)
        let minted = first.loadOrCreate()
        XCTAssertTrue(isUUIDv4(minted), minted)
        // A second instance over the same defaults sees the same slot.
        let second = UserDefaultsDeviceSlotStore(defaults: .standard, key: key)
        XCTAssertEqual(second.peek(), minted)
        XCTAssertEqual(second.loadOrCreate(), minted)
    }

    private func isUUIDv4(_ string: String) -> Bool {
        guard let uuid = UUID(uuidString: string) else { return false }
        _ = uuid
        let chars = Array(string)
        guard chars.count == 36 else { return false }
        return chars[14] == "4" && ["8", "9", "A", "B"].contains(chars[19])
    }

    // MARK: - Server URL

    func testServerURLValidation() {
        XCTAssertEqual(RecuerdosServerURL.validatedBaseURL(from: "https://recuerdos.example.com")?.absoluteString,
                       "https://recuerdos.example.com")
        XCTAssertEqual(RecuerdosServerURL.validatedBaseURL(from: "https://recuerdos.example.com/")?.absoluteString,
                       "https://recuerdos.example.com")
        XCTAssertEqual(RecuerdosServerURL.validatedBaseURL(from: "  https://recuerdos.example.com  ")?.absoluteString,
                       "https://recuerdos.example.com")
        XCTAssertEqual(RecuerdosServerURL.validatedBaseURL(from: "http://localhost:8080")?.absoluteString,
                       "http://localhost:8080")
        XCTAssertEqual(RecuerdosServerURL.validatedBaseURL(from: "http://127.0.0.1:8080")?.absoluteString,
                       "http://127.0.0.1:8080")
        XCTAssertEqual(RecuerdosServerURL.validatedBaseURL(from: "http://[::1]:8080")?.absoluteString,
                       "http://[::1]:8080")

        XCTAssertNil(RecuerdosServerURL.validatedBaseURL(from: "http://recuerdos.example.com"))
        XCTAssertNil(RecuerdosServerURL.validatedBaseURL(from: "https://user:pass@recuerdos.example.com"))
        XCTAssertNil(RecuerdosServerURL.validatedBaseURL(from: "https://recuerdos.example.com?token=x"))
        XCTAssertNil(RecuerdosServerURL.validatedBaseURL(from: "https://recuerdos.example.com#frag"))
        XCTAssertNil(RecuerdosServerURL.validatedBaseURL(from: "ftp://recuerdos.example.com"))
        XCTAssertNil(RecuerdosServerURL.validatedBaseURL(from: ""))
        XCTAssertNil(RecuerdosServerURL.validatedBaseURL(from: "not a url"))
        XCTAssertNil(RecuerdosServerURL.validatedBaseURL(from: "recuerdos.example.com"))
    }

    func testExchangeURLEndpoint() {
        let base = RecuerdosServerURL.validatedBaseURL(from: "https://recuerdos.example.com/")!
        XCTAssertEqual(RecuerdosServerURL.exchangeURL(base: base).absoluteString,
                       "https://recuerdos.example.com/api/v1/health/pairing-tokens/exchange")
    }

    func testDowngradeRedirectDetection() {
        let https = URL(string: "https://example.com/api")!
        let http = URL(string: "http://example.com/api")!
        let httpsOther = URL(string: "https://other.example.com/api")!
        let httpsSameHost = URL(string: "https://example.com/other")!
        XCTAssertTrue(URLSessionTransport.isDowngradeRedirect(from: https, to: http))
        XCTAssertFalse(URLSessionTransport.isDowngradeRedirect(from: https, to: httpsOther))
        XCTAssertFalse(URLSessionTransport.isDowngradeRedirect(from: http, to: http))
        // Cross-host hops are blocked outright (token-bearing body).
        XCTAssertTrue(URLSessionTransport.isBlockedRedirect(from: https, to: httpsOther))
        XCTAssertTrue(URLSessionTransport.isBlockedRedirect(from: https, to: http))
        XCTAssertFalse(URLSessionTransport.isBlockedRedirect(from: https, to: httpsSameHost))
        // Same host, different port is a different origin: blocked.
        let httpsOtherPort = URL(string: "https://example.com:8443/api")!
        XCTAssertTrue(URLSessionTransport.isBlockedRedirect(from: https, to: httpsOtherPort))
        // Explicit default port equals implicit: not blocked.
        let httpsExplicit443 = URL(string: "https://example.com:443/other")!
        XCTAssertFalse(URLSessionTransport.isBlockedRedirect(from: https, to: httpsExplicit443))
    }

    // MARK: - Credential store (fake-backed semantics)

    func testInMemoryCredentialStoreCRUD() throws {
        let store = InMemoryPairedIdentityStore()
        XCTAssertNil(try store.loadIdentity())
        XCTAssertEqual(try store.loadState(), .none)
        XCTAssertFalse(store.hasVerifiedIdentity())
        try store.saveIdentity(oldIdentity)
        XCTAssertEqual(try store.loadIdentity(), oldIdentity)
        XCTAssertTrue(store.hasVerifiedIdentity())
        // Atomic replacement of the whole bundle.
        try store.saveIdentity(newIdentity)
        XCTAssertEqual(try store.loadIdentity(), newIdentity)
        try store.deleteIdentity()
        XCTAssertNil(try store.loadIdentity())
        XCTAssertFalse(store.hasVerifiedIdentity())
        // Invalid replacements never clobber stored state.
        try store.saveIdentity(oldIdentity)
        XCTAssertThrowsError(try store.saveIdentity(PairedIdentity(credential: "nope", ownerScope: ownerScope)))
        XCTAssertThrowsError(try store.saveIdentity(PairedIdentity(credential: credential, ownerScope: "nope")))
        XCTAssertEqual(try store.loadIdentity(), oldIdentity)
    }

    // MARK: - Exchange

    private final class FakeTransport: HTTPTransport, @unchecked Sendable {
        private let state = Mutex<[URLRequest]>([])
        var requests: [URLRequest] { state.withLock { $0 } }
        var handler: (URLRequest) throws -> (Data, HTTPURLResponse)

        init(handler: @escaping (URLRequest) throws -> (Data, HTTPURLResponse)) {
            self.handler = handler
        }

        func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
            state.withLock { $0.append(request) }
            return try handler(request)
        }
    }

    private final class FailingSaveStore: PairedIdentityStore, @unchecked Sendable {
        private let lock = NSLock()
        private var stored: PairedIdentity?
        init(stored: PairedIdentity?) { self.stored = stored }
        func saveIdentity(_ identity: PairedIdentity) throws {
            throw NSError(domain: "FailingSaveStore", code: 1, userInfo: nil)
        }
        func loadState() throws -> PairedIdentityLoadState {
            lock.lock()
            defer { lock.unlock() }
            return stored.map(PairedIdentityLoadState.verified) ?? .none
        }
        func deleteIdentity() throws {
            lock.lock()
            defer { lock.unlock() }
            stored = nil
        }
    }

    private func httpResponse(status: Int) -> HTTPURLResponse {
        HTTPURLResponse(
            url: URL(string: "https://recuerdos.example.com/api/v1/health/pairing-tokens/exchange")!,
            statusCode: status, httpVersion: nil, headerFields: nil)!
    }

    private func makeClient(
        transport: FakeTransport,
        credentials: PairedIdentityStore
    ) -> PairingClient {
        PairingClient(
            transport: transport,
            slotStore: InMemoryDeviceSlotStore(stored: slot),
            identityStore: credentials
        )
    }

    private var baseURL: URL { URL(string: "https://recuerdos.example.com")! }

    func testExchangeSuccessStoresCredentialAndSendsSlot() async throws {
        let credentials = InMemoryPairedIdentityStore(storedIdentity: oldIdentity)
        let transport = FakeTransport { _ in
            (Data(self.exchangeSuccessBody.utf8), self.httpResponse(status: 201))
        }
        let client = makeClient(transport: transport, credentials: credentials)

        try await client.exchange(baseURL: baseURL, pairingToken: "  \(token)  ")

        XCTAssertEqual(try credentials.loadIdentity(), newIdentity, "bundle replaced only after successful exchange")
        XCTAssertTrue(client.isPaired())
        XCTAssertEqual(transport.requests.count, 1)
        let request = try XCTUnwrap(transport.requests.first)
        XCTAssertEqual(request.httpMethod, "POST")
        XCTAssertEqual(request.url?.absoluteString,
                       "https://recuerdos.example.com/api/v1/health/pairing-tokens/exchange")
        let body = try XCTUnwrap(request.httpBody)
        let sent = try JSONSerialization.jsonObject(with: body) as! [String: Any]
        XCTAssertEqual(sent["pairingToken"] as? String, token, "token trimmed")
        XCTAssertEqual(sent["deviceSlot"] as? String, slot)
        XCTAssertEqual(Set(sent.keys), ["pairingToken", "deviceSlot"])
    }

    func testExchange401KeepsOldCredentialAndToken() async {
        let credentials = InMemoryPairedIdentityStore(storedIdentity: oldIdentity)
        let transport = FakeTransport { _ in (Data(), self.httpResponse(status: 401)) }
        let client = makeClient(transport: transport, credentials: credentials)

        do {
            try await client.exchange(baseURL: self.baseURL, pairingToken: self.token)
            XCTFail("must throw")
        } catch let error as PairingError {
            XCTAssertEqual(error, .rejected(.unauthorized))
            XCTAssertFalse(error.shouldDiscardPairingToken)
            XCTAssertRedacted(error)
        } catch {
            XCTFail("unexpected error \(error)")
        }
        XCTAssertEqual(try? credentials.loadIdentity(), oldIdentity)
        XCTAssertEqual(transport.requests.count, 1, "never blindly retried")
    }

    func testExchangeStatusMapping() async {
        let cases: [(Int, PairingError)] = [
            (400, .rejected(.badRequest)),
            (422, .rejected(.validation)),
            (429, .rejected(.rateLimited)),
            (500, .rejected(.serverError(statusCode: 500))),
        ]
        for (status, expected) in cases {
            let credentials = InMemoryPairedIdentityStore(storedIdentity: oldIdentity)
            let transport = FakeTransport { _ in (Data(), self.httpResponse(status: status)) }
            let client = makeClient(transport: transport, credentials: credentials)
            do {
                try await client.exchange(baseURL: baseURL, pairingToken: token)
                XCTFail("status \(status) must throw")
            } catch let error as PairingError {
                XCTAssertEqual(error, expected, "status \(status)")
            } catch {
                XCTFail("unexpected error \(error)")
            }
            XCTAssertEqual(try? credentials.loadIdentity(), oldIdentity, "status \(status)")
        }
    }

    func testExchangeAmbiguousTimeoutDiscardsTokenKeepsOldCredential() async {
        let credentials = InMemoryPairedIdentityStore(storedIdentity: oldIdentity)
        let transport = FakeTransport { _ in throw URLError(.timedOut) }
        let client = makeClient(transport: transport, credentials: credentials)

        do {
            try await client.exchange(baseURL: baseURL, pairingToken: token)
            XCTFail("must throw")
        } catch let error as PairingError {
            XCTAssertEqual(error, .ambiguousOutcome)
            XCTAssertTrue(error.shouldDiscardPairingToken)
            XCTAssertTrue(error.userMessage.contains("fresh token"))
            XCTAssertRedacted(error)
        } catch {
            XCTFail("unexpected error \(error)")
        }
        XCTAssertEqual(try? credentials.loadIdentity(), oldIdentity)
        XCTAssertEqual(transport.requests.count, 1, "ambiguous outcome must never be retried blindly")
    }

    func testExchangeMalformed201Response() async {
        let credentials = InMemoryPairedIdentityStore(storedIdentity: oldIdentity)
        let transport = FakeTransport { _ in (Data("not json".utf8), self.httpResponse(status: 201)) }
        let client = makeClient(transport: transport, credentials: credentials)
        do {
            try await client.exchange(baseURL: baseURL, pairingToken: token)
            XCTFail("must throw")
        } catch let error as PairingError {
            XCTAssertEqual(error, .malformedResponse)
            XCTAssertTrue(error.shouldDiscardPairingToken)
        } catch {
            XCTFail("unexpected error \(error)")
        }
        XCTAssertEqual(try? credentials.loadIdentity(), oldIdentity)
    }

    func testExchangeBadCredentialFormatRejected() async {
        let credentials = InMemoryPairedIdentityStore(storedIdentity: oldIdentity)
        let transport = FakeTransport { _ in (Data("{\"credential\":\"nope\",\"ownerScope\":\"\(self.ownerScope)\"}".utf8), self.httpResponse(status: 201)) }
        let client = makeClient(transport: transport, credentials: credentials)
        do {
            try await client.exchange(baseURL: baseURL, pairingToken: token)
            XCTFail("must throw")
        } catch let error as PairingError {
            XCTAssertEqual(error, .malformedResponse)
        } catch {
            XCTFail("unexpected error \(error)")
        }
        XCTAssertEqual(try? credentials.loadIdentity(), oldIdentity)
    }

    func testExchangeMissingOwnerScopeIsMalformedAndKeepsOldIdentity() async {
        // M10.8: a 201 without ownerScope (e.g. an older server) must
        // not enable synchronization or clobber the prior identity.
        let credentials = InMemoryPairedIdentityStore(storedIdentity: oldIdentity)
        let transport = FakeTransport { _ in
            (Data("{\"credential\":\"\(self.credential)\"}".utf8), self.httpResponse(status: 201))
        }
        let client = makeClient(transport: transport, credentials: credentials)
        do {
            try await client.exchange(baseURL: baseURL, pairingToken: token)
            XCTFail("must throw")
        } catch let error as PairingError {
            XCTAssertEqual(error, .malformedResponse)
            XCTAssertTrue(error.shouldDiscardPairingToken)
        } catch {
            XCTFail("unexpected error \(error)")
        }
        XCTAssertEqual(try? credentials.loadIdentity(), oldIdentity)
    }

    func testExchangeMalformedOwnerScopeRejected() async {
        let credentials = InMemoryPairedIdentityStore(storedIdentity: oldIdentity)
        let transport = FakeTransport { _ in
            (Data("{\"credential\":\"\(self.credential)\",\"ownerScope\":\"hscope_nope\"}".utf8), self.httpResponse(status: 201))
        }
        let client = makeClient(transport: transport, credentials: credentials)
        do {
            try await client.exchange(baseURL: baseURL, pairingToken: token)
            XCTFail("must throw")
        } catch let error as PairingError {
            XCTAssertEqual(error, .malformedResponse)
        } catch {
            XCTFail("unexpected error \(error)")
        }
        XCTAssertEqual(try? credentials.loadIdentity(), oldIdentity)
    }

    func testExchangeStorageFailureKeepsOldCredential() async {
        let credentials = FailingSaveStore(stored: oldIdentity)
        let transport = FakeTransport { _ in
            (Data(self.exchangeSuccessBody.utf8), self.httpResponse(status: 201))
        }
        let client = makeClient(transport: transport, credentials: credentials)
        do {
            try await client.exchange(baseURL: baseURL, pairingToken: token)
            XCTFail("must throw")
        } catch let error as PairingError {
            XCTAssertEqual(error, .credentialStorageFailed(status: -1))
            XCTAssertTrue(error.shouldDiscardPairingToken)
            XCTAssertRedacted(error)
        } catch {
            XCTFail("unexpected error \(error)")
        }
        XCTAssertEqual(try? credentials.loadIdentity(), oldIdentity,
                       "old identity must survive until a replacement is safely stored")
    }

    func testExchangeNonCanonicalCredentialRejected() async {
        // 43-char payload whose final char carries nonzero padding
        // bits: charset-valid but not canonical RawURLEncoding.
        let bad = "hdev_" + String(repeating: "a", count: 42) + "b"
        let credentials = InMemoryPairedIdentityStore(storedIdentity: oldIdentity)
        let transport = FakeTransport { _ in (Data("{\"credential\":\"\(bad)\",\"ownerScope\":\"\(self.ownerScope)\"}".utf8), self.httpResponse(status: 201)) }
        let client = makeClient(transport: transport, credentials: credentials)
        do {
            try await client.exchange(baseURL: baseURL, pairingToken: token)
            XCTFail("must throw")
        } catch let error as PairingError {
            XCTAssertEqual(error, .malformedResponse)
        } catch {
            XCTFail("unexpected error \(error)")
        }
        XCTAssertEqual(try? credentials.loadIdentity(), oldIdentity)
    }

    func testExchangeInvalidServerURLMakesNoRequest() async {
        let transport = FakeTransport { _ in (Data(), self.httpResponse(status: 201)) }
        let client = makeClient(transport: transport, credentials: InMemoryPairedIdentityStore())
        do {
            try await client.exchange(baseURL: URL(string: "http://example.com")!, pairingToken: token)
            XCTFail("must throw")
        } catch let error as PairingError {
            XCTAssertEqual(error, .invalidServerURL)
            XCTAssertFalse(error.shouldDiscardPairingToken)
        } catch {
            XCTFail("unexpected error \(error)")
        }
        XCTAssertEqual(transport.requests.count, 0)
    }

    func testExchangeEmptyTokenMakesNoRequest() async {
        let transport = FakeTransport { _ in (Data(), self.httpResponse(status: 201)) }
        let client = makeClient(transport: transport, credentials: InMemoryPairedIdentityStore())
        do {
            try await client.exchange(baseURL: baseURL, pairingToken: "   ")
            XCTFail("must throw")
        } catch let error as PairingError {
            XCTAssertEqual(error, .emptyPairingToken)
        } catch {
            XCTFail("unexpected error \(error)")
        }
        XCTAssertEqual(transport.requests.count, 0)
    }

    /// Error descriptions/messages must never contain token or
    /// credential material.
    private func XCTAssertRedacted(_ error: PairingError, file: StaticString = #filePath, line: UInt = #line) {
        let surfaces = [String(describing: error), error.userMessage]
        for surface in surfaces {
            XCTAssertFalse(surface.contains(token), "pairing token leaked into diagnostics", file: file, line: line)
            XCTAssertFalse(surface.contains(credential), "credential leaked into diagnostics", file: file, line: line)
            XCTAssertFalse(surface.contains(oldCredential), "old credential leaked into diagnostics", file: file, line: line)
            XCTAssertFalse(surface.contains(ownerScope), "owner scope leaked into diagnostics", file: file, line: line)
        }
    }
}
