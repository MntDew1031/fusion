import CryptoKit
import Foundation
import FusionCore
import Security

protocol NativeCredentialVault: Sendable {
    func save(_ token: NativeAccessToken, for key: NativeCredentialKey) async throws
    func load(for key: NativeCredentialKey) async throws -> NativeAccessToken?
    func remove(for key: NativeCredentialKey) async throws
    func saveCredentials(_ credentials: NativeSessionCredentials, for key: NativeCredentialKey) async throws
    func loadCredentials(for key: NativeCredentialKey) async throws -> NativeSessionCredentials?
    func removeCredentials(_ credentials: NativeSessionCredentials, for key: NativeCredentialKey) async throws -> Bool
}

extension NativeCredentialVault {
    func saveCredentials(_ credentials: NativeSessionCredentials, for key: NativeCredentialKey) async throws {
        guard credentials.refreshCredential == nil else { throw NativeIdentityError.keychainUnavailable }
        try await save(credentials.accessToken, for: key)
    }
    func loadCredentials(for key: NativeCredentialKey) async throws -> NativeSessionCredentials? {
        try await load(for: key).map { NativeSessionCredentials(accessToken: $0) }
    }
    func removeCredentials(_ credentials: NativeSessionCredentials, for key: NativeCredentialKey) async throws -> Bool {
        guard try await loadCredentials(for: key) == credentials else { return false }
        try await remove(for: key); return true
    }
}

protocol NativeKeychainBackend: Sendable {
    func write(_ data: Data, account: String) throws
    func read(account: String) throws -> Data?
    func remove(account: String) throws
}

/// Explicit macOS file-based Keychain supports this app's ad-hoc signing; the
/// data-protection Keychain requires an entitled access group. Items use the
/// default application ACL and never synchronize. No automatic backend fallback
/// or plaintext storage; no ThisDeviceOnly or backup-exclusion guarantee.
struct SystemNativeKeychainBackend: NativeKeychainBackend {
    static let service = "com.obsidian-raven.fusion.mac.dev.native-auth"
    let serviceName: String

    init(serviceName: String = Self.service) { self.serviceName = serviceName }

    func query(account: String) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: serviceName,
         kSecAttrAccount as String: account, kSecUseDataProtectionKeychain as String: false,
         kSecAttrSynchronizable as String: false]
    }
    func write(_ data: Data, account: String) throws {
        let attributes: [String: Any] = [kSecValueData as String: data]
        let base = query(account: account)
        var status = SecItemUpdate(base as CFDictionary, attributes as CFDictionary)
        if status == errSecItemNotFound { status = SecItemAdd(base.merging(attributes) { _, new in new } as CFDictionary, nil) }
        guard status == errSecSuccess else { throw NativeAuthStatus.osStatus(status) }
    }
    func read(account: String) throws -> Data? {
        var query = query(account: account)
        query[kSecReturnData as String] = true; query[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess else { throw NativeAuthStatus.osStatus(status) }
        guard let data = result as? Data, data.count <= 512 else { throw NativeIdentityError.keychainUnavailable }
        return data
    }
    func remove(account: String) throws {
        let status = SecItemDelete(query(account: account) as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw NativeAuthStatus.osStatus(status) }
    }
}

actor KeychainNativeCredentialVault: NativeCredentialVault {
    private let backend: any NativeKeychainBackend
    init(backend: any NativeKeychainBackend = SystemNativeKeychainBackend()) { self.backend = backend }
    func save(_ token: NativeAccessToken, for key: NativeCredentialKey) throws {
        do { try backend.write(Data(token.rawValue.utf8), account: partition(key)) }
        catch let status as NativeAuthStatus { throw status }
        catch { throw NativeIdentityError.keychainUnavailable }
    }
    func load(for key: NativeCredentialKey) throws -> NativeAccessToken? {
        try readCredentials(for: key)?.accessToken
    }
    func saveCredentials(_ credentials: NativeSessionCredentials, for key: NativeCredentialKey) async throws {
        guard let refresh = credentials.refreshCredential else { try save(credentials.accessToken, for: key); return }
        do {
            // One Keychain update atomically replaces both rotating credentials.
            let data = try JSONSerialization.data(withJSONObject: ["version": 1, "accessToken": credentials.accessToken.rawValue,
                "refreshToken": refresh.rawValue, "refreshExpiresAt": refresh.expiresAt.timeIntervalSince1970], options: [.sortedKeys])
            guard data.count <= 512 else { throw NativeIdentityError.keychainUnavailable }
            try backend.write(data, account: partition(key))
        } catch let status as NativeAuthStatus { throw status }
        catch { throw NativeIdentityError.keychainUnavailable }
    }
    func loadCredentials(for key: NativeCredentialKey) async throws -> NativeSessionCredentials? {
        try readCredentials(for: key)
    }
    private func readCredentials(for key: NativeCredentialKey) throws -> NativeSessionCredentials? {
        do {
            guard let data = try backend.read(account: partition(key)) else { return nil }
            guard data.count <= 512, let value = String(data: data, encoding: .utf8) else { throw NativeIdentityError.keychainUnavailable }
            if value.hasPrefix("fna1_") { return try NativeSessionCredentials(accessToken: NativeAccessToken(value)) }
            guard let object = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                  Set(object.keys) == ["version", "accessToken", "refreshToken", "refreshExpiresAt"],
                  let version = object["version"] as? NSNumber, CFGetTypeID(version) != CFBooleanGetTypeID(), version.doubleValue == 1,
                  let access = object["accessToken"] as? String, let refresh = object["refreshToken"] as? String,
                  let expiry = object["refreshExpiresAt"] as? NSNumber, CFGetTypeID(expiry) != CFBooleanGetTypeID()
            else { throw NativeIdentityError.keychainUnavailable }
            return try NativeSessionCredentials(accessToken: NativeAccessToken(access),
                refreshCredential: NativeRefreshCredential(refresh, expiresAt: Date(timeIntervalSince1970: expiry.doubleValue)))
        } catch let status as NativeAuthStatus { throw status }
        catch { throw NativeIdentityError.keychainUnavailable }
    }
    func removeCredentials(_ credentials: NativeSessionCredentials, for key: NativeCredentialKey) async throws -> Bool {
        guard try readCredentials(for: key) == credentials else { return false }
        try remove(for: key); return true
    }
    func remove(for key: NativeCredentialKey) throws {
        do { try backend.remove(account: partition(key)) }
        catch let status as NativeAuthStatus { throw status }
        catch { throw NativeIdentityError.keychainUnavailable }
    }
    private func partition(_ key: NativeCredentialKey) -> String {
        SHA256.hash(data: Data((key.account.issuer.rawValue + "\u{0}" + key.account.ownerId + "\u{0}" + key.sessionId.uuidString.lowercased()).utf8))
            .map { String(format: "%02x", $0) }.joined()
    }
}
