import Foundation
import FusionCore
import Security
import XCTest
@testable import FusionMac

final class NativeInstallationIDTests: XCTestCase {
    private let mac = UUID()

    func testStoredIdentifierSurvivesStoreRecreationAndUsesV4() async throws {
        let backend = InstallationIDFixture()
        let first = await store(backend).identifier()
        let second = await store(backend).identifier()
        let id = try XCTUnwrap(first)
        XCTAssertEqual(id, second)
        XCTAssertEqual(id.uuid.6 >> 4, 4)
        XCTAssertEqual(id.uuid.8 & 0xc0, 0x80)
        XCTAssertEqual(backend.insertCount, 2)
        XCTAssertEqual(backend.entries.count, 2)
    }

    func testConcurrentStoresReturnTheSamePersistedIdentifier() async throws {
        let backend = InstallationIDFixture()
        let firstStore = store(backend)
        let secondStore = store(backend)
        async let first = firstStore.identifier()
        async let second = secondStore.identifier()
        let values = await (first, second)
        XCTAssertNotNil(values.0)
        XCTAssertEqual(values.0, values.1)
    }

    func testDuplicateInsertRereadsWinningIdentifier() async {
        let seed = InstallationIDFixture()
        let winner = await store(seed).identifier()
        let backend = InstallationIDFixture(winner: seed.entries)
        let actual = await store(backend).identifier()
        XCTAssertNotNil(winner)
        XCTAssertEqual(actual, winner)
        XCTAssertEqual(backend.readCount, 4)
        XCTAssertEqual(backend.insertCount, 2)
    }

    func testDuplicateWithoutReadableWinnerOmitsIdentifier() async {
        let backend = InstallationIDFixture(changedWithoutWinner: true)
        let actual = await store(backend).identifier()
        XCTAssertNil(actual)
        XCTAssertEqual(backend.insertCount, 1)
    }

    func testCopiedKeychainRotatesTheIdentifierOnlyOnTheOtherMac() async throws {
        let original = InstallationIDFixture()
        let first = await store(original).identifier()
        let old = original.entries
        let copied = InstallationIDFixture(entries: old)
        let otherMac = UUID()
        let migrated = store(copied, hardwareID: otherMac)
        let reopened = store(copied, hardwareID: otherMac)
        async let firstLaunch = migrated.identifier()
        async let secondLaunch = reopened.identifier()
        let values = await (firstLaunch, secondLaunch)
        XCTAssertNotNil(values.0)
        XCTAssertEqual(values.0, values.1)
        XCTAssertNotEqual(values.0, first)
        XCTAssertEqual(copied.entries.count, 3)
        for (account, value) in old { XCTAssertEqual(copied.entries[account], value) }
        let originalID = await store(original).identifier()
        XCTAssertEqual(originalID, first)
    }

    func testUnboundLegacyItemIsNeverUsedEvenWhenItsIdentifierIsValid() async {
        let old = UUID()
        let backend = InstallationIDFixture(entries: ["installation": Data(old.uuidString.utf8)])
        let actual = await store(backend).identifier()
        XCTAssertNotNil(actual)
        XCTAssertNotEqual(actual, old)
        XCTAssertEqual(backend.insertCount, 2)
    }

    func testDifferentInstallationsOnOneMacUseIndependentSaltsAndRandomIdentifiers() async throws {
        let first = InstallationIDFixture()
        let second = InstallationIDFixture()
        let firstID = await store(first).identifier()
        let secondID = await store(second).identifier()
        let firstBinding = try XCTUnwrap(first.entries.keys.first { $0.hasPrefix("installation.") })
        let secondBinding = try XCTUnwrap(second.entries.keys.first { $0.hasPrefix("installation.") })
        XCTAssertNotEqual(firstID, secondID)
        XCTAssertNotEqual(firstBinding, secondBinding)
        XCTAssertFalse(firstBinding.contains(mac.uuidString))
    }

    func testUnreadableHardwareOmitsIdentifierWithoutTouchingKeychain() async {
        let backend = InstallationIDFixture()
        let actual = await KeychainNativeInstallationIDStore(backend: backend, hardwareID: { nil }).identifier()
        XCTAssertNil(actual)
        XCTAssertEqual(backend.readCount, 0)
    }

    func testStorageFailuresOmitIdentifierWithoutFallback() async {
        for backend in [InstallationIDFixture(failRead: true), InstallationIDFixture(failSave: true),
                        InstallationIDFixture(failReadAfterSave: true),
                        InstallationIDFixture(entries: ["device-binding-salt.v1": Data(repeating: 11, count: 16)],
                                              failSave: true)] {
            let actual = await store(backend).identifier()
            XCTAssertNil(actual)
            XCTAssertLessThanOrEqual(backend.insertCount, 1)
        }
    }

    func testProductionAttributesUseSeparateUnsyncedFileKeychainService() {
        let query = SystemNativeInstallationIDBackend.query
        XCTAssertEqual(query[kSecUseDataProtectionKeychain as String] as? Bool, false)
        XCTAssertEqual(query[kSecAttrSynchronizable as String] as? Bool, false)
        XCTAssertNil(query[kSecAttrAccessible as String])
        XCTAssertNil(query[kSecAttrAccessGroup as String])
        XCTAssertNotEqual(query[kSecAttrService as String] as? String, SystemNativeKeychainBackend.service)
        XCTAssertEqual(query[kSecUseAuthenticationUI as String] as? String, kSecUseAuthenticationUIFail as String)
    }

    private func store(_ backend: InstallationIDFixture, hardwareID: UUID? = nil) -> KeychainNativeInstallationIDStore {
        let hardwareID = hardwareID ?? mac
        return KeychainNativeInstallationIDStore(backend: backend, hardwareID: { hardwareID })
    }

    func testAuthStartOmitsAbsentIdentifierAndSendsCanonicalOptionalField() async throws {
        let issuer = try NativeIssuer("https://fusion.example")
        for id in [nil, UUID()] as [UUID?] {
            let attempt = try NativePKCE.makeAttempt(issuer: issuer, installationID: id)
            let transport = InstallationIDTransport { request in
                let body = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(request.httpBody)) as? [String: Any])
                XCTAssertEqual(body["installationId"] as? String, id?.uuidString.lowercased())
                XCTAssertEqual(Set(body.keys), Set(["protocolVersion", "state", "codeChallenge", "codeChallengeMethod"] + (id == nil ? [] : ["installationId"])))
                let transaction = UUID().uuidString.lowercased()
                let response: [String: Any] = ["protocolVersion": 1, "issuer": issuer.rawValue,
                    "transactionId": transaction,
                    "authorizationUrl": issuer.rawValue + "/native/auth/authorize?transactionId=" + transaction,
                    "expiresAt": "2033-05-18T03:34:20.000Z"]
                return NativeHTTPResult(statusCode: 200, url: request.url!, mimeType: "application/json",
                                        data: try JSONSerialization.data(withJSONObject: response))
            }
            _ = try await URLSessionNativeAuthClient(transport: transport, now: { Date(timeIntervalSince1970: 2_000_000_000) }).start(attempt)
            XCTAssertFalse(String(describing: attempt).contains(id?.uuidString ?? "installationId"))
        }
    }

    func testAdvertisementRequiresExactCapabilityAndKeepsOldServersCompatible() async throws {
        let issuer = try NativeIssuer("https://fusion.example")
        for advertised in [nil, "native-installation-id-v1", "native-installation-id-v2", "NATIVE-INSTALLATION-ID-V1"] as [String?] {
            let transport = InstallationIDTransport { request in
                let object: [String: Any] = ["protocolVersion": 1, "issuer": issuer.rawValue, "supportedProtocolVersions": [1],
                    "authentication": ["method": "browser-pkce-broker", "refreshSupported": false],
                    "capabilities": NativeCapability.allCases.map(\.rawValue) + (advertised.map { [$0] } ?? [])]
                return NativeHTTPResult(statusCode: 200, url: request.url!, mimeType: "application/json",
                                        data: try JSONSerialization.data(withJSONObject: object))
            }
            let descriptor = try await URLSessionNativeAuthClient(transport: transport).capabilities(issuer: issuer)
            XCTAssertEqual(descriptor.advertisesInstallationID, advertised == "native-installation-id-v1")
        }
    }

    func testAttemptRejectsNonV4Identifiers() throws {
        let issuer = try NativeIssuer("https://fusion.example")
        for raw in ["12345678-1234-1234-9234-123456789abc", "12345678-1234-4234-7234-123456789abc"] {
            XCTAssertThrowsError(try NativePKCE.makeAttempt(issuer: issuer, installationID: UUID(uuidString: raw)))
        }
    }
}

private struct InstallationIDTransport: NativeHTTPTransport {
    let response: @Sendable (URLRequest) throws -> NativeHTTPResult
    init(_ response: @escaping @Sendable (URLRequest) throws -> NativeHTTPResult) { self.response = response }
    func send(_ request: URLRequest, maximumResponseBytes: Int) async throws -> NativeHTTPResult { try response(request) }
}

/// All fixture state is protected by lock. No system Keychain calls occur.
final class InstallationIDFixture: NativeInstallationIDBackend, @unchecked Sendable {
    private let lock = NSLock()
    private var values: [String: Data]
    private let winner: [String: Data]?
    private let failRead: Bool
    private let failSave: Bool
    private let failReadAfterSave: Bool
    private let changedWithoutWinner: Bool
    private var reads = 0
    private var saves = 0
    var readCount: Int { lock.withLock { reads } }
    var insertCount: Int { lock.withLock { saves } }
    var entries: [String: Data] { lock.withLock { values } }

    init(entries: [String: Data] = [:], winner: [String: Data]? = nil,
         failRead: Bool = false, failSave: Bool = false, failReadAfterSave: Bool = false,
         changedWithoutWinner: Bool = false) {
        self.values = entries; self.winner = winner; self.failRead = failRead; self.failSave = failSave
        self.failReadAfterSave = failReadAfterSave; self.changedWithoutWinner = changedWithoutWinner
    }

    func read(account: String) throws -> Data? {
        try lock.withLock {
            reads += 1
            if failRead || (failReadAfterSave && saves > 0) { throw NativeInstallationIDStorageError.unavailable }
            return values[account]
        }
    }

    func insert(_ value: Data, account: String) throws {
        try lock.withLock {
            saves += 1
            if failSave { throw NativeInstallationIDStorageError.unavailable }
            if let winner, let existing = winner[account] {
                values[account] = existing
                throw NativeInstallationIDStorageError.duplicate
            }
            guard values[account] == nil, !changedWithoutWinner else { throw NativeInstallationIDStorageError.duplicate }
            values[account] = value
        }
    }
}
