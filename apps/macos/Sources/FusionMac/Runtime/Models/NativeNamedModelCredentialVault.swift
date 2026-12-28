import CryptoKit
import Foundation

/// A separate nonsynchronizing Keychain namespace. Only a committed generation
/// for the exact connection and endpoint may be used to build a request.
actor KeychainNativeNamedModelCredentialVault: NativeNamedModelCredentialVault {
    static let service = "com.obsidian-raven.fusion.mac.dev.model-connections.v2"
    private let backend: any NativeKeychainBackend

    init(backend: any NativeKeychainBackend = SystemNativeKeychainBackend(serviceName: KeychainNativeNamedModelCredentialVault.service)) {
        self.backend = backend
    }

    func load(_ scope: NativeNamedModelKeyScope) throws -> String? {
        do {
            guard let data = try backend.read(account: Self.account(for: scope)) else { return nil }
            guard let key = String(data: data, encoding: .utf8), NativeModelEndpoint.validAPIKey(key) else {
                throw NativeModelConnectionError.keychainUnavailable
            }
            return key
        } catch {
            throw NativeModelConnectionError.keychainUnavailable
        }
    }

    func save(_ value: String?, for scope: NativeNamedModelKeyScope) throws {
        if let value, !NativeModelEndpoint.validAPIKey(value) { throw NativeModelConnectionError.invalidKey }
        do {
            let account = Self.account(for: scope)
            if let value { try backend.write(Data(value.utf8), account: account) }
            else { try backend.remove(account: account) }
        } catch {
            throw NativeModelConnectionError.keychainUnavailable
        }
    }

    static func account(for scope: NativeNamedModelKeyScope) -> String {
        let fields = [scope.connectionID.uuidString.lowercased(), scope.endpoint, scope.revision.uuidString.lowercased()]
        return SHA256.hash(data: Data(fields.joined(separator: "\u{0}").utf8))
            .map { String(format: "%02x", $0) }.joined()
    }
}
