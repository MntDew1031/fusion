import Foundation
import XCTest
@testable import FusionMac

final class NativeChatGPTCredentialRecordTests: XCTestCase {
    private let host = "urn:uuid:45D47790-8C43-4C3D-A09D-749FD314DBA2"

    func testProtectedRoundTripReverifiesIdentityAndDoesNotExtendBearerExpiry() async throws {
        let fixture = try NativeChatGPTSessionFixture()
        let credentials = try await fixture.client.exchange(fixture.code())
        let registration = UUID(), backend = ChatGPTMemoryKeychain()
        let vault = NativeChatGPTCredentialVault(backend: backend, now: { fixture.clock.now() })
        let record = try NativeChatGPTCredentialRecord(registrationID: registration, hostID: host, credentials: credentials)
        try vault.save(record)
        fixture.clock.advance(4000) // The original signed ID token is now expired too.
        let loaded = try XCTUnwrap(vault.load(registrationID: registration, expectedHostID: host,
                                            expectedIdentity: credentials.identity))
        let restored = try loaded.restoreReadyCredentials()
        XCTAssertEqual(restored.identity, credentials.identity)
        XCTAssertEqual(restored.accessToken, credentials.accessToken)
        XCTAssertEqual(restored.refreshToken, credentials.refreshToken)
        XCTAssertEqual(restored.verifiedID.nonce, credentials.verifiedID.nonce)
        XCTAssertEqual(restored.expiresAt, credentials.expiresAt)
        XCTAssertLessThan(restored.expiresAt, fixture.clock.now())
        XCTAssertEqual(loaded.epoch, record.epoch)
        XCTAssertEqual(backend.keys, [registration.uuidString.lowercased()])
        for value in [String(describing: record), String(reflecting: record), String(reflecting: restored.identityEvidence)] {
            XCTAssertFalse(value.contains("synthetic")); XCTAssertFalse(value.contains(credentials.idToken))
        }
        XCTAssertNotEqual(SystemNativeChatGPTKeychainBackend.service, SystemNativeKeychainBackend.service)
        XCTAssertNotEqual(SystemNativeChatGPTKeychainBackend.service, SystemNativeModelKeychainBackend.service)
    }

    func testAuthorizationPendingContainsNoCredentialsAndCannotResumeExchange() throws {
        let registration = UUID(), operation = UUID(), backend = ChatGPTMemoryKeychain()
        let vault = NativeChatGPTCredentialVault(backend: backend)
        let record = try NativeChatGPTCredentialRecord(authorizationPending: registration, hostID: host, operationID: operation)
        try vault.save(record)
        let loaded = try XCTUnwrap(vault.load(registrationID: registration, expectedHostID: host))
        XCTAssertEqual(loaded.phase, .authorizationPending)
        XCTAssertEqual(loaded.operationID, operation)
        XCTAssertNil(loaded.identity)
        XCTAssertThrowsError(try loaded.restoreReadyCredentials()) {
            XCTAssertEqual($0 as? NativeChatGPTCredentialRecordError, .pendingOperation)
        }
        XCTAssertThrowsError(try loaded.credentialsForRevocation())
        let object = try json(record.encoded())
        XCTAssertNil(object["material"])
        let falselyReady = try changed(record.encoded()) { $0["phase"] = "ready"; $0.removeValue(forKey: "operationID") }
        XCTAssertThrowsError(try NativeChatGPTCredentialRecord.decode(falselyReady, registrationID: registration, expectedHostID: host))
    }

    func testRotationAndRevocationPendingBlockReadyRestoration() async throws {
        let fixture = try NativeChatGPTSessionFixture()
        let credentials = try await fixture.client.exchange(fixture.code())
        let registration = UUID(), backend = ChatGPTMemoryKeychain()
        let vault = NativeChatGPTCredentialVault(backend: backend, now: { fixture.clock.now() })
        let ready = try NativeChatGPTCredentialRecord(registrationID: registration, hostID: host, credentials: credentials)
        try vault.save(ready)
        let rotating = try ready.markPending(.rotationPending)
        try vault.save(rotating)
        let crashed = try XCTUnwrap(vault.load(registrationID: registration, expectedHostID: host))
        XCTAssertEqual(crashed.phase, .rotationPending)
        XCTAssertThrowsError(try crashed.restoreReadyCredentials())
        XCTAssertThrowsError(try crashed.credentialsForRevocation())
        XCTAssertThrowsError(try crashed.markPending(.rotationPending))

        let revoking = try ready.markPending(.revocationPending)
        try vault.save(revoking)
        let revokeCrash = try XCTUnwrap(vault.load(registrationID: registration, expectedHostID: host))
        XCTAssertThrowsError(try revokeCrash.restoreReadyCredentials())
        XCTAssertEqual(try revokeCrash.credentialsForRevocation().refreshToken, credentials.refreshToken)
        try vault.remove(registrationID: registration, expectedHostID: host, expectedIdentity: credentials.identity)
        XCTAssertNil(try vault.load(registrationID: registration, expectedHostID: host))
    }

    func testOmittedRefreshIDTokenRetainsOriginalProofAndFailedSaveLeavesPending() async throws {
        let fixture = try NativeChatGPTSessionFixture()
        let first = try await fixture.client.exchange(fixture.code())
        let registration = UUID(), backend = ChatGPTMemoryKeychain()
        let vault = NativeChatGPTCredentialVault(backend: backend, now: { fixture.clock.now() })
        let original = try NativeChatGPTCredentialRecord(registrationID: registration, hostID: host, credentials: first)
        try vault.save(original.markPending(.rotationPending))
        fixture.clock.advance(61)
        await fixture.transport.refreshResponse()
        let replacement = try await fixture.client.refresh(first)
        XCTAssertEqual(replacement.idToken, first.idToken)
        let rotated = try NativeChatGPTCredentialRecord(registrationID: registration, hostID: host, credentials: replacement)
        backend.failure = .write
        XCTAssertThrowsError(try vault.save(rotated))
        backend.failure = .none
        let blocked = try XCTUnwrap(vault.load(registrationID: registration, expectedHostID: host))
        XCTAssertEqual(blocked.phase, .rotationPending)
        XCTAssertThrowsError(try blocked.restoreReadyCredentials())
        try vault.save(rotated) // Retry persistence only, without another token request.
        let loaded = try XCTUnwrap(vault.load(registrationID: registration, expectedHostID: host))
        let restored = try loaded.restoreReadyCredentials()
        XCTAssertEqual(restored.refreshToken, "rotated-refresh")
        XCTAssertEqual(restored.verifiedID.nonce, first.verifiedID.nonce)
        XCTAssertNotEqual(loaded.epoch, original.epoch)
        let requests = await fixture.transport.requests
        XCTAssertEqual(requests.filter { $0.url == NativeChatGPTProtocolClient.tokenURL }.count, 2)
    }

    func testTamperedIdentityRegistrationAndSignedEvidenceFailClosed() async throws {
        let fixture = try NativeChatGPTSessionFixture()
        let credentials = try await fixture.client.exchange(fixture.code())
        let registration = UUID()
        let record = try NativeChatGPTCredentialRecord(registrationID: registration, hostID: host, credentials: credentials)
        let data = try record.encoded(), wrongSigning = try NativeChatGPTSigningFixture()
        var changes: [(inout [String: Any]) -> Void] = [
            { $0["registrationID"] = UUID().uuidString },
            { $0["hostID"] = "urn:uuid:55D47790-8C43-4C3D-A09D-749FD314DBA2" },
            { $0["issuer"] = "https://attacker.invalid" },
            { $0["version"] = 2 },
            { $0["phase"] = "unknown" },
            { $0["operationID"] = UUID().uuidString }
        ]
        changes += [
            { root in var material = root["material"] as! [String: Any]; material["subject"] = "other"; root["material"] = material },
            { root in var material = root["material"] as! [String: Any]; material["clientID"] = "oaiapp_other"; root["material"] = material },
            { root in Self.changeProof(&root) { $0["idToken"] = "forged" } },
            { root in Self.changeProof(&root) { $0["jwks"] = wrongSigning.jwks.base64EncodedString() } },
            { root in Self.changeProof(&root) { $0["receivedAt"] = 0 } },
            { root in
                var material = root["material"] as! [String: Any]
                var evidence = material["identityEvidence"] as! [String: Any]
                evidence["nonce"] = "wrong"
                material["identityEvidence"] = evidence; root["material"] = material
            }
        ]
        for change in changes {
            XCTAssertThrowsError(try NativeChatGPTCredentialRecord.decode(changed(data, change),
                registrationID: registration, expectedHostID: host, now: fixture.clock.now())) {
                XCTAssertEqual($0 as? NativeChatGPTCredentialRecordError, .invalidRecord)
            }
        }
        let other = try NativeChatGPTAccountIdentity(clientID: credentials.identity.clientID, subject: "other")
        XCTAssertThrowsError(try NativeChatGPTCredentialRecord.decode(data, registrationID: registration,
            expectedHostID: host, expectedIdentity: other, now: fixture.clock.now()))
    }

    func testMissingCorruptDuplicateAndOversizeRecordsAreNotSilentlyRestored() throws {
        let registration = UUID(), backend = ChatGPTMemoryKeychain()
        let vault = NativeChatGPTCredentialVault(backend: backend)
        XCTAssertNil(try vault.load(registrationID: registration, expectedHostID: host))
        let pending = try NativeChatGPTCredentialRecord(authorizationPending: registration, hostID: host)
        let valid = try pending.encoded()
        let duplicate = Data("{\"version\":1,".utf8) + valid.dropFirst()
        for invalid in [Data(), Data("not json".utf8), duplicate,
                        Data(repeating: 32, count: NativeChatGPTCredentialRecord.maximumBytes + 1)] {
            backend.replace(invalid, account: registration.uuidString.lowercased())
            XCTAssertThrowsError(try vault.load(registrationID: registration, expectedHostID: host))
        }
    }

    func testBackendFailuresAndMismatchedWriteOrRemovalReadbackStayFailures() throws {
        let registration = UUID(), backend = ChatGPTMemoryKeychain()
        let vault = NativeChatGPTCredentialVault(backend: backend)
        let pending = try NativeChatGPTCredentialRecord(authorizationPending: registration, hostID: host)
        for failure in [ChatGPTMemoryKeychain.Failure.write, .read, .corruptWrite] {
            backend.failure = failure
            XCTAssertThrowsError(try vault.save(pending)) {
                XCTAssertEqual($0 as? NativeChatGPTCredentialRecordError, .storageUnavailable)
            }
        }
        backend.failure = .none; try vault.save(pending)
        for failure in [ChatGPTMemoryKeychain.Failure.remove, .ignoreRemove] {
            backend.failure = failure
            XCTAssertThrowsError(try vault.remove(registrationID: registration, expectedHostID: host))
        }
        backend.failure = .none
        try vault.remove(registrationID: registration, expectedHostID: host)
        XCTAssertNil(try vault.load(registrationID: registration, expectedHostID: host))
    }

    func testMaximumBearerAndJWKSProofsFitRecordWithoutWeakeningIndividualBounds() throws {
        let signing = try NativeChatGPTSigningFixture(), now = Date(timeIntervalSince1970: 1_800_000_000)
        let identity = try NativeChatGPTAccountIdentity(clientID: "oaiapp_fixture", subject: "user-A")
        var keyObject: [String: Any] = ["keys": [signing.jwk], "padding": ""]
        let baseLength = try JSONSerialization.data(withJSONObject: keyObject).count
        keyObject["padding"] = String(repeating: "a", count: 65_536 - baseLength)
        let jwks = try JSONSerialization.data(withJSONObject: keyObject)
        XCTAssertEqual(jwks.count, 65_536)
        var claims: [String: Any] = ["iss": "https://auth.openai.com", "sub": "user-A", "aud": "oaiapp_fixture",
            "nonce": "fixture-nonce", "iat": now.timeIntervalSince1970, "exp": now.timeIntervalSince1970 + 3600,
            "padding": String(repeating: "a", count: 23_000)]
        let original = try signing.token(claims)
        claims.removeValue(forKey: "nonce"); claims["iat"] = now.timeIntervalSince1970 + 61
        let latest = try signing.token(claims), receipt = now.addingTimeInterval(61)
        let evidence = NativeChatGPTIdentityEvidence(idToken: original, jwks: jwks, nonce: "fixture-nonce", receivedAt: now)
            .refreshed(idToken: latest, jwks: jwks, startedAt: receipt, receivedAt: receipt)
        let credentials = try NativeChatGPTCredentials.restoring(accessToken: String(repeating: "/", count: 65_536),
            refreshToken: String(repeating: "+", count: 65_536),
            scopes: Set(NativeChatGPTAuthorizationAttempt.scopes.split(separator: " ").map(String.init)),
            receivedAt: receipt, expiresAt: receipt.addingTimeInterval(60), hasUnqualifiedRefreshTiming: false,
            identityEvidence: evidence, expectedIdentity: identity)
        let record = try NativeChatGPTCredentialRecord(registrationID: UUID(), hostID: host, credentials: credentials)
        let data = try record.encoded()
        XCTAssertGreaterThan(data.count, 256 * 1024)
        XCTAssertLessThanOrEqual(data.count, NativeChatGPTCredentialRecord.maximumBytes)
        let restored = try NativeChatGPTCredentialRecord.decode(data, registrationID: record.registrationID,
            expectedHostID: host, now: receipt).restoreReadyCredentials()
        XCTAssertEqual(restored.verifiedID.issuedAt, receipt)
        XCTAssertEqual(restored.verifiedID.nonce, "fixture-nonce")
        for key in ["accessToken", "refreshToken"] {
            let oversized = try changed(data) { root in
                var material = root["material"] as! [String: Any]
                material[key] = String(repeating: "a", count: 65_537); root["material"] = material
            }
            XCTAssertThrowsError(try NativeChatGPTCredentialRecord.decode(oversized, registrationID: record.registrationID,
                expectedHostID: host, now: receipt))
        }
        let oversizedProof = try changed(data) { root in
            Self.changeProof(&root) { $0["jwks"] = Data(repeating: 32, count: 65_537).base64EncodedString() }
        }
        XCTAssertThrowsError(try NativeChatGPTCredentialRecord.decode(oversizedProof, registrationID: record.registrationID,
            expectedHostID: host, now: receipt))
    }

    private func json(_ data: Data) throws -> [String: Any] {
        try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
    }
    private func changed(_ data: Data, _ change: (inout [String: Any]) -> Void) throws -> Data {
        var object = try json(data); change(&object)
        return try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys, .withoutEscapingSlashes])
    }
    private static func changeProof(_ root: inout [String: Any], _ change: (inout [String: Any]) -> Void) {
        var material = root["material"] as! [String: Any]
        var evidence = material["identityEvidence"] as! [String: Any]
        var original = evidence["original"] as! [String: Any]
        change(&original); evidence["original"] = original
        material["identityEvidence"] = evidence; root["material"] = material
    }
}

private final class ChatGPTMemoryKeychain: NativeKeychainBackend, @unchecked Sendable {
    enum Failure: Equatable { case none, read, write, remove, corruptWrite, ignoreRemove }
    private let lock = NSLock()
    private var records: [String: Data] = [:]
    private var failureValue: Failure = .none
    var failure: Failure {
        get { lock.withLock { failureValue } }
        set { lock.withLock { failureValue = newValue } }
    }
    var keys: [String] { lock.withLock { records.keys.sorted() } }
    func replace(_ data: Data, account: String) { lock.withLock { records[account] = data } }
    func write(_ data: Data, account: String) throws {
        try lock.withLock {
            guard failureValue != .write else { throw NativeChatGPTCredentialRecordError.storageUnavailable }
            records[account] = failureValue == .corruptWrite ? Data("corrupt".utf8) : data
        }
    }
    func read(account: String) throws -> Data? {
        try lock.withLock {
            guard failureValue != .read else { throw NativeChatGPTCredentialRecordError.storageUnavailable }
            return records[account]
        }
    }
    func remove(account: String) throws {
        try lock.withLock {
            guard failureValue != .remove else { throw NativeChatGPTCredentialRecordError.storageUnavailable }
            if failureValue != .ignoreRemove { records.removeValue(forKey: account) }
        }
    }
}
