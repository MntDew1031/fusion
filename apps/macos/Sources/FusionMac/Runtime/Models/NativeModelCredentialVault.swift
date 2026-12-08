import CryptoKit
import Foundation
import Security

protocol NativeModelCredentialVault: Sendable {
    func load(kind: NativeLocalProviderKind, endpoint: String) async throws -> String?
    func save(_ value: String?, kind: NativeLocalProviderKind, endpoint: String) async throws
}

/// Separate service from account login credentials. Explicit macOS file-based
/// Keychain supports this app's ad-hoc signing; the data-protection Keychain
/// requires an entitled access group. Items use the default application ACL and
/// never synchronize. No automatic backend fallback or plaintext storage.
struct SystemNativeModelKeychainBackend: NativeKeychainBackend {
    static let service = "com.obsidian-raven.fusion.mac.dev.model-connections"
    func query(account: String) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: Self.service,
         kSecAttrAccount as String: account, kSecUseDataProtectionKeychain as String: false,
         kSecAttrSynchronizable as String: false]
    }
    func read(account: String) throws -> Data? {
        var query = query(account: account)
        query[kSecReturnData as String] = true; query[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let data = result as? Data, data.count <= 1000 else {
            throw NativeModelConnectionError.keychainUnavailable
        }
        return data
    }
    func write(_ data: Data, account: String) throws {
        let base = query(account: account)
        let attributes: [String: Any] = [kSecValueData as String: data]
        var status = SecItemUpdate(base as CFDictionary, attributes as CFDictionary)
        if status == errSecItemNotFound { status = SecItemAdd(base.merging(attributes) { _, new in new } as CFDictionary, nil) }
        guard status == errSecSuccess else { throw NativeModelConnectionError.keychainUnavailable }
    }
    func remove(account: String) throws {
        let status = SecItemDelete(query(account: account) as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw NativeModelConnectionError.keychainUnavailable }
    }
}

actor KeychainNativeModelCredentialVault: NativeModelCredentialVault {
    private let backend: any NativeKeychainBackend
    init(backend: any NativeKeychainBackend = SystemNativeModelKeychainBackend()) { self.backend = backend }
    func load(kind: NativeLocalProviderKind, endpoint: String) throws -> String? {
        do {
            guard let data = try backend.read(account: partition(kind, endpoint)) else { return nil }
            guard data.count <= 1000, let value = String(data: data, encoding: .utf8), NativeModelEndpoint.validAPIKey(value) else {
                throw NativeModelConnectionError.keychainUnavailable
            }
            return value
        } catch { throw NativeModelConnectionError.keychainUnavailable }
    }
    func save(_ value: String?, kind: NativeLocalProviderKind, endpoint: String) throws {
        if let value, !NativeModelEndpoint.validAPIKey(value) { throw NativeModelConnectionError.invalidKey }
        do {
            let account = try partition(kind, endpoint)
            if let value { try backend.write(Data(value.utf8), account: account) }
            else { try backend.remove(account: account) }
        } catch { throw NativeModelConnectionError.keychainUnavailable }
    }
    private func partition(_ kind: NativeLocalProviderKind, _ endpoint: String) throws -> String {
        let canonical = try NativeModelEndpoint.canonicalBaseURL(endpoint, kind: kind)
        return SHA256.hash(data: Data((kind.rawValue + "\u{0}" + canonical).utf8))
            .map { String(format: "%02x", $0) }.joined()
    }
}
