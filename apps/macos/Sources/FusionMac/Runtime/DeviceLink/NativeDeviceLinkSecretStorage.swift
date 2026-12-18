import CryptoKit
import Foundation
import LocalAuthentication
import Security

protocol NativeDeviceLinkSecretStorage: Sendable {
    func load() throws -> Data?
    func save(_ data: Data) throws
    func delete() throws
    func replace(_ data: Data, expected: Data?) throws
}

extension NativeDeviceLinkSecretStorage {
    // Disposable in-memory fixtures can serialize this with their host.
    // The production Keychain stores and matches a revision in one SecItem update.
    func replace(_ data: Data, expected: Data?) throws {
        guard try load() == expected else { throw NativeDeviceLinkStorageError.recordChanged }
        try save(data)
    }
}

enum NativeDeviceLinkStorageError: Error, Equatable, LocalizedError, Sendable {
    case unavailable, invalidRecord, recordChanged

    var errorDescription: String? {
        "Secure device-link storage is unavailable. Unlock this Mac and try again."
    }
}

/// A single protected item commits link keys and their sequencing state together.
/// Explicit macOS file-based login Keychain matches Fusion's other credential vaults;
/// the shipping Mac app has no provisioning profile or entitled Keychain access group.
/// Items use the default application ACL and never synchronize. No automatic fallback
/// or plaintext file storage; no ThisDeviceOnly requirement on macOS.
struct KeychainNativeDeviceLinkSecretStorage: NativeDeviceLinkSecretStorage {
#if FUSION_QA_DEVICE_LINK
    static let service = NativeDeviceLinkQA.keychainService
#else
    static let service = "com.obsidian-raven.fusion.mac.dev.device-link"
#endif
    private static let defaultAccount = "computer"
    private static let maximumBytes = 2 * 1_024 * 1_024
    let serviceName: String
    let accountName: String

    init(serviceName: String = Self.service, accountName: String = Self.defaultAccount) {
        self.serviceName = serviceName
        self.accountName = accountName
    }

    func load() throws -> Data? {
#if FUSION_QA_DEVICE_LINK
        var attributes = try scopedQuery()
#else
        var attributes = try query()
#endif
        attributes[kSecReturnAttributes as String] = true
        attributes[kSecReturnData as String] = true
        attributes[kSecMatchLimit as String] = kSecMatchLimitOne
        var raw: CFTypeRef?
        let status = SecItemCopyMatching(attributes as CFDictionary, &raw)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess else { throw NativeDeviceLinkStorageError.unavailable }
        guard let result = raw as? [String: Any],
              result[kSecAttrSynchronizable as String] as? Bool != true,
              let data = result[kSecValueData as String] as? Data, !data.isEmpty, data.count <= Self.maximumBytes,
              result[kSecAttrGeneric as String] as? Data == Self.revision(data)
        else { throw NativeDeviceLinkStorageError.invalidRecord }
        return data
    }

    func save(_ data: Data) throws {
        try replace(data, expected: load())
    }

    func replace(_ data: Data, expected: Data?) throws {
        guard !data.isEmpty, data.count <= Self.maximumBytes else { throw NativeDeviceLinkStorageError.invalidRecord }
#if FUSION_QA_DEVICE_LINK
        var match = try scopedQuery()
#else
        var match = try query()
#endif
        let values: [String: Any] = [
            kSecValueData as String: data,
            kSecAttrGeneric as String: Self.revision(data),
        ]
        if let expected {
            match[kSecAttrGeneric as String] = Self.revision(expected)
            let status = SecItemUpdate(match as CFDictionary, values as CFDictionary)
            if status == errSecItemNotFound { throw NativeDeviceLinkStorageError.recordChanged }
            guard status == errSecSuccess else { throw NativeDeviceLinkStorageError.unavailable }
        } else {
#if FUSION_QA_DEVICE_LINK
            guard let keychains = match.removeValue(forKey: kSecMatchSearchList as String) as? [SecKeychain],
                  let keychain = keychains.first else { throw NativeDeviceLinkStorageError.unavailable }
            match[kSecUseKeychain as String] = keychain
#endif
            let status = SecItemAdd(match.merging(values) { _, value in value } as CFDictionary, nil)
            if status == errSecDuplicateItem { throw NativeDeviceLinkStorageError.recordChanged }
            guard status == errSecSuccess else { throw NativeDeviceLinkStorageError.unavailable }
        }
    }

    private static func revision(_ data: Data) -> Data { Data(SHA256.hash(data: data)) }

    func delete() throws {
#if FUSION_QA_DEVICE_LINK
        let status = SecItemDelete(try scopedQuery() as CFDictionary)
#else
        let status = SecItemDelete(try query() as CFDictionary)
#endif
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw NativeDeviceLinkStorageError.unavailable
        }
    }

    func query() throws -> [String: Any] {
        guard !serviceName.isEmpty else { throw NativeDeviceLinkStorageError.unavailable }
        let context = LAContext()
        context.interactionNotAllowed = true
        return [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: serviceName,
            kSecAttrAccount as String: accountName,
            kSecUseDataProtectionKeychain as String: false,
            kSecAttrSynchronizable as String: false,
            kSecUseAuthenticationContext as String: context,
        ]
    }

#if FUSION_QA_DEVICE_LINK
    private func scopedQuery() throws -> [String: Any] {
        guard serviceName == NativeDeviceLinkQA.keychainService else {
            throw NativeDeviceLinkStorageError.unavailable
        }
        var attributes = try query()
        attributes[kSecMatchSearchList as String] = [try NativeDeviceLinkQA.isolatedKeychain()]
        return attributes
    }
#endif
}
