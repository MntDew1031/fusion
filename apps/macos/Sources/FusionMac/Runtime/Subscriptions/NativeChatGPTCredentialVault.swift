import Foundation
import Security

/// Separate service and bounds; never probes managed vendor or other Fusion credential services.
/// The production owner must hold its SIWC namespace lock for every operation and owned request.
struct NativeChatGPTCredentialVault: Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    private let backend: any NativeKeychainBackend
    private let now: @Sendable () -> Date
    init(backend: any NativeKeychainBackend, now: @escaping @Sendable () -> Date = { Date() }) {
        self.backend = backend; self.now = now
    }
    var description: String { "NativeChatGPTCredentialVault([redacted])" }
    var debugDescription: String { description }

    func save(_ record: NativeChatGPTCredentialRecord) throws {
        let data = try record.encoded(), key = account(record.registrationID)
        do {
            try backend.write(data, account: key)
            guard let stored = try backend.read(account: key), stored.count <= NativeChatGPTCredentialRecord.maximumBytes,
                  stored == data else { throw NativeChatGPTCredentialRecordError.storageUnavailable }
        } catch { throw NativeChatGPTCredentialRecordError.storageUnavailable }
    }

    func load(registrationID: UUID, expectedHostID: String,
              expectedIdentity: NativeChatGPTAccountIdentity? = nil) throws -> NativeChatGPTCredentialRecord? {
        let data: Data?
        do {
            try Task.checkCancellation()
            let read = NativeChatGPTCredentialRead(backend: backend, account: account(registrationID))
            data = try read.wait()
        }
        catch is CancellationError { throw CancellationError() }
        catch { throw NativeChatGPTCredentialRecordError.storageUnavailable }
        guard let data else { return nil }
        return try NativeChatGPTCredentialRecord.decode(data, registrationID: registrationID,
            expectedHostID: expectedHostID, expectedIdentity: expectedIdentity, now: now())
    }

    func remove(registrationID: UUID, expectedHostID: String,
                expectedIdentity: NativeChatGPTAccountIdentity? = nil) throws {
        guard try load(registrationID: registrationID, expectedHostID: expectedHostID,
                       expectedIdentity: expectedIdentity) != nil else { return }
        let key = account(registrationID)
        do {
            try backend.remove(account: key)
            guard try backend.read(account: key) == nil else { throw NativeChatGPTCredentialRecordError.storageUnavailable }
        } catch { throw NativeChatGPTCredentialRecordError.storageUnavailable }
    }

    private func account(_ registrationID: UUID) -> String { registrationID.uuidString.lowercased() }
}

/// The OS read may outlive cancellation; it owns no session, namespace, mutation or publication callback.
private final class NativeChatGPTCredentialRead: @unchecked Sendable {
    private let lock = NSLock()
    private let ready = DispatchSemaphore(value: 0)
    private var retired = false
    private var result: Result<Data?, Error>?

    init(backend: any NativeKeychainBackend, account: String) {
        DispatchQueue.global(qos: .userInitiated).async { [self] in
            let value = Result { try backend.read(account: account) }
            lock.withLock {
                guard !retired else { return }
                result = value
                ready.signal()
            }
        }
    }

    func wait() throws -> Data? {
        defer { lock.withLock { retired = true; result = nil } }
        // SecItemCopyMatching cannot be interrupted; bound its caller's cancellation latency to 50 ms.
        while ready.wait(timeout: .now() + .milliseconds(50)) == .timedOut {
            try Task.checkCancellation()
        }
        try Task.checkCancellation()
        return try lock.withLock {
            guard let result else { throw CancellationError() }
            return try result.get()
        }
    }
}

/// File-based Keychain uses the existing application's ACL, without synchronization or plaintext fallback.
/// This adapter is explicit; the vault has no default backend and construction performs no Keychain access.
struct SystemNativeChatGPTKeychainBackend: NativeKeychainBackend {
    static let service = "com.obsidian-raven.fusion.mac.dev.chatgpt-siwc"
    let serviceName: String
    init() { serviceName = Self.service }
#if FUSION_CHATGPT_CATALOG_QA
    init(catalogQACandidateID: String) throws {
        guard UUID(uuidString: catalogQACandidateID)?.uuidString == catalogQACandidateID else {
            throw NativeChatGPTCredentialRecordError.invalidRecord
        }
        serviceName = "com.obsidian-raven.fusion.mac.qa." + catalogQACandidateID.lowercased() + ".chatgpt-siwc"
    }
#endif
    private func query(account: String) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: serviceName,
         kSecAttrAccount as String: account, kSecUseDataProtectionKeychain as String: false,
         kSecAttrSynchronizable as String: false]
    }
    func write(_ data: Data, account: String) throws {
        guard data.count <= NativeChatGPTCredentialRecord.maximumBytes else { throw NativeChatGPTCredentialRecordError.invalidRecord }
        let base = query(account: account)
        let attributes: [String: Any] = [kSecValueData as String: data]
        var status = SecItemUpdate(base as CFDictionary, attributes as CFDictionary)
        if status == errSecItemNotFound {
            status = SecItemAdd(base.merging(attributes) { _, new in new } as CFDictionary, nil)
        }
        guard status == errSecSuccess else { throw NativeChatGPTCredentialRecordError.storageUnavailable }
    }
    func read(account: String) throws -> Data? {
        var query = query(account: account)
        query[kSecReturnData as String] = true; query[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let data = result as? Data,
              data.count <= NativeChatGPTCredentialRecord.maximumBytes else { throw NativeChatGPTCredentialRecordError.storageUnavailable }
        return data
    }
    func remove(account: String) throws {
        let status = SecItemDelete(query(account: account) as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw NativeChatGPTCredentialRecordError.storageUnavailable }
    }
}
