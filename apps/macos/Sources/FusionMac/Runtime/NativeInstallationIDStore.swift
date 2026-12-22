import CryptoKit
import Foundation
import IOKit
import Security

/// Call only after the current issuer's validated discovery advertises support.
/// This hint is unrelated to account credentials and survives sign-out.
protocol NativeInstallationIDProviding: Sendable {
    func identifier() async -> UUID?
}

protocol NativeInstallationIDBackend: Sendable {
    func read(account: String) throws -> Data?
    func insert(_ data: Data, account: String) throws
}

enum NativeInstallationIDStorageError: Error {
    case duplicate
    case unavailable
}

struct SystemNativeInstallationIDBackend: NativeInstallationIDBackend {
    /// Separate from account credential services and their sign-out cleanup.
    static var query: [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: "com.obsidian-raven.fusion.mac.installation-id.v1",
         kSecUseDataProtectionKeychain as String: false,
         kSecAttrSynchronizable as String: false,
         kSecUseAuthenticationUI as String: kSecUseAuthenticationUIFail]
    }

    func read(account: String) throws -> Data? {
        var query = Self.query
        query[kSecAttrAccount as String] = account
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let value = result as? Data else {
            throw NativeInstallationIDStorageError.unavailable
        }
        return value
    }

    func insert(_ data: Data, account: String) throws {
        var query = Self.query
        query[kSecAttrAccount as String] = account
        query[kSecValueData as String] = data
        let status = SecItemAdd(query as CFDictionary, nil)
        if status == errSecDuplicateItem { throw NativeInstallationIDStorageError.duplicate }
        guard status == errSecSuccess else { throw NativeInstallationIDStorageError.unavailable }
    }
}

/// A restored login Keychain can contain another Mac's hint. The salted binding
/// is the account attribute of the identifier item, so it must match before
/// the item can be read. The hardware UUID and binding never leave this store.
actor KeychainNativeInstallationIDStore: NativeInstallationIDProviding {
    private static let saltAccount = "device-binding-salt.v1"
    private let backend: any NativeInstallationIDBackend
    private let hardwareID: @Sendable () -> UUID?

    init(backend: any NativeInstallationIDBackend = SystemNativeInstallationIDBackend(),
         hardwareID: @escaping @Sendable () -> UUID? = { NativeInstallationHardwareID.read() }) {
        self.backend = backend
        self.hardwareID = hardwareID
    }

    func identifier() -> UUID? {
        guard !Task.isCancelled, let hardwareID = hardwareID() else { return nil }
        do {
            guard let salt = try readOrInsert(account: Self.saltAccount, value: {
                withUnsafeBytes(of: UUID().uuid) { Data($0) }
            }), salt.count == 16, !Task.isCancelled else { return nil }
            let account = Self.account(salt: salt, hardwareID: hardwareID)
            guard let data = try readOrInsert(account: account, value: {
                Data(UUID().uuidString.lowercased().utf8)
            }), !Task.isCancelled else { return nil }
            return Self.decode(data)
        } catch {
            // A missing hint follows the ordinary browser sign-in path.
        }
        return nil
    }

    private func readOrInsert(account: String, value: () -> Data) throws -> Data? {
        if let existing = try backend.read(account: account) { return existing }
        guard !Task.isCancelled else { return nil }
        do {
            try backend.insert(value(), account: account)
        } catch NativeInstallationIDStorageError.duplicate {
            // A complete competing insert uses the same salt or device-bound account.
        }
        return try backend.read(account: account)
    }

    private static func account(salt: Data, hardwareID: UUID) -> String {
        var input = Data("Fusion Mac installation binding v1\0".utf8)
        input.append(salt)
        withUnsafeBytes(of: hardwareID.uuid) { input.append(contentsOf: $0) }
        return "installation." + Data(SHA256.hash(data: input)).base64EncodedString()
    }

    private static func decode(_ data: Data) -> UUID? {
        guard data.count == 36, let string = String(data: data, encoding: .utf8),
              let id = UUID(uuidString: string), string.lowercased() == id.uuidString.lowercased(),
              id.uuid.6 >> 4 == 4, id.uuid.8 & 0xc0 == 0x80 else { return nil }
        return id
    }
}

private enum NativeInstallationHardwareID {
    static func read() -> UUID? {
        let service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOPlatformExpertDevice"))
        guard service != IO_OBJECT_NULL else { return nil }
        defer { IOObjectRelease(service) }
        guard let property = IORegistryEntryCreateCFProperty(service, kIOPlatformUUIDKey as CFString,
                                                              kCFAllocatorDefault, 0),
              let value = property.takeRetainedValue() as? String else { return nil }
        return UUID(uuidString: value)
    }
}
