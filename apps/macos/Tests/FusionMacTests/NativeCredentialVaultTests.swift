import Foundation
import Security
import FusionCore
import XCTest
@testable import FusionMac

final class NativeCredentialVaultTests: XCTestCase {
    func testSignInQueryUsesLoginKeychainWithoutSynchronization() {
        let account = "qa-selftest-" + UUID().uuidString
        let query = SystemNativeKeychainBackend().query(account: account)
        XCTAssertEqual(query[kSecUseDataProtectionKeychain as String] as? Bool, false)
        XCTAssertEqual(query[kSecAttrSynchronizable as String] as? Bool, false)
        XCTAssertEqual(query[kSecAttrService as String] as? String, "com.obsidian-raven.fusion.mac.dev.native-auth")
        XCTAssertEqual(query[kSecAttrAccount as String] as? String, account)
        XCTAssertNil(query[kSecAttrAccessible as String])
    }

    func testVaultPreservesOnlyTypedSystemStatusForWriteAndRemoval() async throws {
        let backend = MemoryNativeKeychain(); backend.failure = NativeAuthStatus.osStatus(-34018)
        let vault = KeychainNativeCredentialVault(backend: backend)
        let key = NativeCredentialKey(account: NativeAccountKey(issuer: try NativeIssuer("https://one.example"), ownerId: "alice"), sessionId: UUID())
        do { try await vault.save(NativeAccessToken("fna1_" + String(repeating: "a", count: 43)), for: key); XCTFail("Expected failure") }
        catch { XCTAssertEqual(error as? NativeAuthStatus, .osStatus(-34018)) }
        let pair = try NativeSessionCredentials(accessToken: NativeAccessToken("fna1_" + String(repeating: "a", count: 43)),
            refreshCredential: NativeRefreshCredential("fnr1_" + String(repeating: "r", count: 43), expiresAt: Date().addingTimeInterval(3600)))
        do { try await vault.saveCredentials(pair, for: key); XCTFail("Expected failure") }
        catch { XCTAssertEqual(error as? NativeAuthStatus, .osStatus(-34018)) }
        do { try await vault.remove(for: key); XCTFail("Expected failure") }
        catch { XCTAssertEqual(error as? NativeAuthStatus, .osStatus(-34018)) }
    }

    func testIssuerAndOwnerPartitionsStayIndependent() async throws {
        let vault = KeychainNativeCredentialVault(backend: MemoryNativeKeychain())
        let a = NativeCredentialKey(account: NativeAccountKey(issuer: try NativeIssuer("https://one.example"), ownerId: "alice"), sessionId: UUID())
        let b = NativeCredentialKey(account: NativeAccountKey(issuer: try NativeIssuer("https://one.example"), ownerId: "bob"), sessionId: UUID())
        let c = NativeCredentialKey(account: NativeAccountKey(issuer: try NativeIssuer("https://two.example"), ownerId: "alice"), sessionId: UUID())
        let reauthenticated = NativeCredentialKey(account: a.account, sessionId: UUID())
        let one = try NativeAccessToken("fna1_" + String(repeating: "a", count: 43)), two = try NativeAccessToken("fna1_" + String(repeating: "b", count: 43))
        try await vault.save(one, for: a); try await vault.save(two, for: b)
        try await vault.save(two, for: reauthenticated)
        try await vault.remove(for: reauthenticated)
        let loadedA = try await vault.load(for: a), loadedB = try await vault.load(for: b), loadedC = try await vault.load(for: c)
        XCTAssertEqual(loadedA, one); XCTAssertEqual(loadedB, two); XCTAssertNil(loadedC)
        try await vault.remove(for: a)
        let afterA = try await vault.load(for: a), afterB = try await vault.load(for: b)
        XCTAssertNil(afterA); XCTAssertEqual(afterB, two)
    }
    func testKeychainFailuresNeverFallbackOrExposeBackendErrors() async throws {
        let backend = MemoryNativeKeychain(); backend.shouldFail = true
        let vault = KeychainNativeCredentialVault(backend: backend)
        let key = NativeCredentialKey(account: NativeAccountKey(issuer: try NativeIssuer("https://one.example"), ownerId: "alice"), sessionId: UUID())
        do { try await vault.save(NativeAccessToken("fna1_" + String(repeating: "a", count: 43)), for: key); XCTFail("Expected failure") }
        catch { XCTAssertEqual(error as? NativeIdentityError, .keychainUnavailable); XCTAssertFalse(error.localizedDescription.contains("SECRET")) }
        do { _ = try await vault.load(for: key); XCTFail("Expected failure") }
        catch { XCTAssertEqual(error as? NativeIdentityError, .keychainUnavailable) }
        do { try await vault.remove(for: key); XCTFail("Expected failure") }
        catch { XCTAssertEqual(error as? NativeIdentityError, .keychainUnavailable) }
    }
}

private final class MemoryNativeKeychain: NativeKeychainBackend, @unchecked Sendable {
    private let lock = NSLock()
    private var values: [String: Data] = [:]
    var shouldFail = false
    var failure: (any Error)?
    func write(_ data: Data, account: String) throws { lock.lock(); defer { lock.unlock() }; try check(); values[account] = data }
    func read(account: String) throws -> Data? { lock.lock(); defer { lock.unlock() }; try check(); return values[account] }
    func remove(account: String) throws { lock.lock(); defer { lock.unlock() }; try check(); values.removeValue(forKey: account) }
    private func check() throws { if let failure { throw failure }; if shouldFail { throw NSError(domain: "SECRET backend details", code: 1) } }
}
