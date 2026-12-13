import Foundation
import XCTest
@testable import OkOkCore

/// M10.8 Slice B: atomic paired-identity bundle (credential +
/// owner scope in one Keychain item), legacy M10.7 compatibility,
/// corrupt/missing-scope handling. Synthetic secrets only.
final class PairedIdentityTests: XCTestCase {

    private let credential = PairingTests.canonicalCredential(0x62)
    private let oldCredential = PairingTests.canonicalCredential(0x63)
    private let ownerScope = PairingTests.canonicalScope(0x64)
    private var identity: PairedIdentity { PairedIdentity(credential: credential, ownerScope: ownerScope) }

    // MARK: - Format validation

    func testWellFormedFormats() {
        XCTAssertTrue(PairedIdentity.isWellFormedCredential(credential))
        XCTAssertTrue(PairedIdentity.isWellFormedOwnerScope(ownerScope))
        XCTAssertFalse(PairedIdentity.isWellFormedCredential(ownerScope))
        XCTAssertFalse(PairedIdentity.isWellFormedOwnerScope(credential))
        XCTAssertFalse(PairedIdentity.isWellFormedCredential("hdev_short"))
        XCTAssertFalse(PairedIdentity.isWellFormedOwnerScope("hscope_short"))
        // Non-canonical trailing bits rejected (43rd char constraint).
        let bad = "hscope_" + String(repeating: "a", count: 42) + "b"
        XCTAssertFalse(PairedIdentity.isWellFormedOwnerScope(bad))
        XCTAssertTrue(identity.isWellFormed)
    }

    // MARK: - Codec states

    func testCodecRoundTripVerified() throws {
        let data = try PairedIdentityCodec.encode(identity)
        XCTAssertEqual(PairedIdentityCodec.decodeState(data), .verified(identity))
        let text = String(decoding: data, as: UTF8.self)
        XCTAssertTrue(text.contains(credential), "bundle carries credential (Keychain payload only)")
        XCTAssertTrue(text.contains(ownerScope))
    }

    func testLegacyCredentialOnlyIsUnverified() {
        let state = PairedIdentityCodec.decodeState(Data(oldCredential.utf8))
        XCTAssertEqual(state, .unverifiedLegacyCredential)
        XCTAssertNil(state.verifiedIdentity)
        XCTAssertTrue(state.hasStoredMaterial)
    }

    func testBundleMissingScopeIsUnverifiedNotCorrupt() {
        let json = "{\"credential\":\"\(credential)\",\"v\":1}"
        XCTAssertEqual(PairedIdentityCodec.decodeState(Data(json.utf8)), .unverifiedLegacyCredential)
        let emptyScope = "{\"credential\":\"\(credential)\",\"ownerScope\":\"\",\"v\":1}"
        XCTAssertEqual(PairedIdentityCodec.decodeState(Data(emptyScope.utf8)), .unverifiedLegacyCredential)
    }

    func testCorruptStates() {
        let cases: [String] = [
            "garbage-not-json",
            "",
            "{\"v\":2,\"credential\":\"\(credential)\",\"ownerScope\":\"\(ownerScope)\"}",
            "{\"v\":1,\"credential\":\"nope\",\"ownerScope\":\"\(ownerScope)\"}",
            "{\"v\":1,\"credential\":\"\(credential)\",\"ownerScope\":\"hscope_nope\"}",
            "hdev_malformedlegacycredentialvaluepadding12",
        ]
        for raw in cases {
            XCTAssertEqual(PairedIdentityCodec.decodeState(Data(raw.utf8)), .corrupt, raw)
        }
        XCTAssertEqual(PairedIdentityCodec.decodeState(Data([0xFF, 0xFE, 0x00])), .corrupt)
    }

    // MARK: - Store semantics

    func testLegacyStoreIsUnverifiedAndNeverUsable() throws {
        let store = InMemoryPairedIdentityStore(legacyCredential: oldCredential)
        XCTAssertEqual(try store.loadState(), .unverifiedLegacyCredential)
        XCTAssertNil(try store.loadIdentity())
        XCTAssertFalse(store.hasVerifiedIdentity())
        XCTAssertTrue(store.hasStoredMaterial())
        XCTAssertFalse(store.hasVerifiedIdentity(), "legacy credential must not enable upload")
    }

    func testCorruptStoreLoadsCorruptAndRecoversByReplacementOrRemoval() throws {
        let store = InMemoryPairedIdentityStore(corruptRawValue: "not-a-bundle")
        XCTAssertEqual(try store.loadState(), .corrupt)
        XCTAssertNil(try store.loadIdentity())
        // Successful replacement overwrites corrupt material.
        try store.saveIdentity(identity)
        XCTAssertEqual(try store.loadState(), .verified(identity))
        // Removal (irrecoverably inconsistent) returns to none.
        let store2 = InMemoryPairedIdentityStore(corruptRawValue: "not-a-bundle")
        try store2.deleteIdentity()
        XCTAssertEqual(try store2.loadState(), .none)
    }

    func testInterruptedReplacementKeepsOldIdentity() throws {
        let old = PairedIdentity(credential: oldCredential, ownerScope: PairingTests.canonicalScope(0x65))
        let store = InMemoryPairedIdentityStore(storedIdentity: old)
        store.simulatedSaveFailure = true
        XCTAssertThrowsError(try store.saveIdentity(identity))
        XCTAssertEqual(try store.loadIdentity(), old, "failed save must leave prior bundle intact")
        store.simulatedSaveFailure = false
        try store.saveIdentity(identity)
        XCTAssertEqual(try store.loadIdentity(), identity)
    }

    func testRemovalClearsVerifiedIdentity() throws {
        let store = InMemoryPairedIdentityStore(storedIdentity: identity)
        XCTAssertTrue(store.hasVerifiedIdentity())
        try store.deleteIdentity()
        XCTAssertEqual(try store.loadState(), .none)
        XCTAssertFalse(store.hasStoredMaterial())
    }

    func testAppliedRecordDetectsUnappliedPairing() {
        let rotated = PairedIdentity(credential: PairingTests.canonicalCredential(0x67), ownerScope: ownerScope)
        let otherScope = PairedIdentity(credential: credential, ownerScope: PairingTests.canonicalScope(0x66))
        // No record yet -> needs application.
        XCTAssertTrue(PairedIdentityApplication.needsApplication(identity: identity, applied: nil))
        // Exact record -> applied.
        XCTAssertFalse(PairedIdentityApplication.needsApplication(
            identity: identity, applied: PairedIdentityApplication(identity: identity)))
        // Credential rotation (same scope) -> needs application:
        // this is the pairing crash window (H2) detection.
        XCTAssertTrue(PairedIdentityApplication.needsApplication(
            identity: rotated, applied: PairedIdentityApplication(identity: identity)))
        // Different owner scope -> needs application.
        XCTAssertTrue(PairedIdentityApplication.needsApplication(
            identity: otherScope, applied: PairedIdentityApplication(identity: identity)))
        // Fingerprint is a digest, never the credential itself.
        let record = PairedIdentityApplication(identity: identity)
        XCTAssertEqual(record.credentialFingerprint.count, 64)
        XCTAssertNotEqual(record.credentialFingerprint, credential)
        XCTAssertFalse(record.credentialFingerprint.contains("hdev_"))
    }

    func testEncodeRejectsMalformedIdentity() {
        XCTAssertThrowsError(try PairedIdentityCodec.encode(PairedIdentity(credential: "x", ownerScope: ownerScope)))
        XCTAssertThrowsError(try PairedIdentityCodec.encode(PairedIdentity(credential: credential, ownerScope: "x")))
    }
}
