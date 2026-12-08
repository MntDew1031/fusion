import CryptoKit
import Foundation
import Security

protocol NativeMCPCredentialVault: Sendable {
    func load(for server: NativeMCPServer) async throws -> String?
    func save(_ credential: String?, for server: NativeMCPServer) async throws
}

/// Same file-based Keychain contract as native model credentials, with a separate service.
struct SystemNativeMCPKeychainBackend: NativeKeychainBackend {
    static let service = "com.obsidian-raven.fusion.mac.dev.mcp-connections"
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
        guard status == errSecSuccess, let data = result as? Data, data.count <= 8_192 else { throw NativeMCPError.keychainUnavailable }
        return data
    }
    func write(_ data: Data, account: String) throws {
        let base = query(account: account), attributes = [kSecValueData as String: data]
        var status = SecItemUpdate(base as CFDictionary, attributes as CFDictionary)
        if status == errSecItemNotFound { status = SecItemAdd(base.merging(attributes) { _, new in new } as CFDictionary, nil) }
        guard status == errSecSuccess else { throw NativeMCPError.keychainUnavailable }
    }
    func remove(account: String) throws {
        let status = SecItemDelete(query(account: account) as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw NativeMCPError.keychainUnavailable }
    }
}

actor KeychainNativeMCPCredentialVault: NativeMCPCredentialVault {
    private let backend: any NativeKeychainBackend
    init(backend: any NativeKeychainBackend = SystemNativeMCPKeychainBackend()) { self.backend = backend }
    func load(for server: NativeMCPServer) throws -> String? {
        guard server.authType != .none else { return nil }
        do {
            guard let data = try backend.read(account: partition(server)), let value = String(data: data, encoding: .utf8),
                  NativeMCPValidation.credential(value) else { return nil }
            return value
        } catch { throw NativeMCPError.keychainUnavailable }
    }
    func save(_ credential: String?, for server: NativeMCPServer) throws {
        if let credential, !NativeMCPValidation.credential(credential) { throw NativeMCPError.invalidCredential }
        do {
            let account = try partition(server)
            if let credential, server.authType != .none { try backend.write(Data(credential.utf8), account: account) }
            else { try backend.remove(account: account) }
        } catch { throw NativeMCPError.keychainUnavailable }
    }
    private func partition(_ server: NativeMCPServer) throws -> String {
        let endpoint = try NativeMCPValidation.endpoint(server.url).absoluteString
        let header = server.authType == .header ? try NativeMCPValidation.header(server.headerName) : ""
        let key = [server.id.uuidString.lowercased(), endpoint, server.authType.rawValue, header, server.credentialRevision?.uuidString ?? ""].joined(separator: "\u{0}")
        return SHA256.hash(data: Data(key.utf8)).map { String(format: "%02x", $0) }.joined()
    }
}
