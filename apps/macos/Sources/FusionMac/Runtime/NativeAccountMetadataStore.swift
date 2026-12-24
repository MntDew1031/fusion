import Darwin
import CryptoKit
import Foundation
import FusionCore

protocol NativeAccountMetadataStorage: Sendable {
    func load() async throws -> [NativeStoredAccount]
    func upsert(_ account: NativeStoredAccount) async throws
    func replace(_ account: NativeStoredAccount, expecting prior: NativeStoredAccount?) async throws -> Bool
    func remove(key: NativeAccountKey, matchingSessionId: UUID) async throws
    func restore(_ prior: NativeStoredAccount?, replacing: NativeStoredAccount) async throws
}

/// Metadata only. Filesystem access is descriptor-relative and refuses symlinks.
/// The process actor and advisory file lock serialize cooperating store instances.
actor NativeAccountMetadataStore: NativeAccountMetadataStorage, NativeRavenIdentityCaching {
    static let maximumBytes = 65_536
    static let maximumAccounts = 32
    let rootURL: URL
    private let fileName = "accounts.json"

    init(rootURL: URL? = nil) {
        self.rootURL = rootURL ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("com.obsidian-raven.fusion.mac.dev", isDirectory: true)
    }

    func load() throws -> [NativeStoredAccount] {
        guard let directory = try openRoot(create: false) else { return [] }
        defer { close(directory) }
        return try readAccounts(directory: directory)
    }

    func upsert(_ account: NativeStoredAccount) throws {
        try account.session.validate()
        try mutate { values in
            if let index = values.firstIndex(where: { $0.key == account.key }) { values[index] = account }
            else {
                guard values.count < Self.maximumAccounts else { throw NativeIdentityError.metadataUnavailable }
                values.append(account)
            }
        }
    }

    /// Publish only against the exact snapshot used by the caller. A reconnect
    /// or late sign-in must not replace another process's newer account record.
    func replace(_ account: NativeStoredAccount, expecting prior: NativeStoredAccount?) throws -> Bool {
        try account.session.validate()
        if let prior {
            try prior.session.validate()
            guard prior.key == account.key else { throw NativeIdentityError.metadataUnavailable }
        }
        return try mutateIf(createRoot: prior == nil) { values in
            let index = values.firstIndex(where: { $0.key == account.key })
            guard index.map({ values[$0] }) == prior else { return false }
            if let index { values[index] = account }
            else {
                guard values.count < Self.maximumAccounts else { throw NativeIdentityError.metadataUnavailable }
                values.append(account)
            }
            return true
        }
    }

    func remove(key: NativeAccountKey, matchingSessionId: UUID) throws {
        // An absent store does not need to be created merely to log out.
        guard let directory = try openRoot(create: false) else { return }
        close(directory)
        try mutate { $0.removeAll { $0.key == key && $0.session.sessionId == matchingSessionId } }
    }

    func restore(_ prior: NativeStoredAccount?, replacing: NativeStoredAccount) throws {
        if let prior {
            try prior.session.validate()
            guard prior.key == replacing.key else { throw NativeIdentityError.metadataUnavailable }
        }
        _ = try mutateIf(createRoot: false) { values in
            guard let index = values.firstIndex(where: { $0 == replacing }) else { return false }
            if let prior { values[index] = prior } else { values.remove(at: index) }
            return true
        }
    }

    private func mutate(_ body: (inout [NativeStoredAccount]) throws -> Void) throws {
        _ = try mutateIf { values in try body(&values); return true }
    }

    private func mutateIf(createRoot: Bool = true, _ body: (inout [NativeStoredAccount]) throws -> Bool) throws -> Bool {
        guard let directory = try openRoot(create: createRoot) else { return false }
        defer { close(directory) }
        var lock = openat(directory, ".accounts.lock", O_RDWR | O_NOFOLLOW | O_CLOEXEC)
        if lock < 0 && errno == ENOENT {
            lock = openat(directory, ".accounts.lock", O_RDWR | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, mode_t(0o600))
            if lock < 0 && errno == EEXIST { lock = openat(directory, ".accounts.lock", O_RDWR | O_NOFOLLOW | O_CLOEXEC) }
        }
        guard lock >= 0 else { throw NativeIdentityError.metadataUnavailable }
        defer { close(lock) }
        try validateFile(lock)
        let lockDeadline = ProcessInfo.processInfo.systemUptime + 2
        while flock(lock, LOCK_EX | LOCK_NB) != 0 {
            guard errno == EWOULDBLOCK || errno == EINTR,
                  ProcessInfo.processInfo.systemUptime < lockDeadline else { throw NativeIdentityError.metadataUnavailable }
            usleep(10_000)
        }
        defer { _ = flock(lock, LOCK_UN) }

        // Decode before every write. Corrupt/newer data is never replaced.
        var values = try readAccounts(directory: directory)
        guard try body(&values) else { return false }
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]; encoder.dateEncodingStrategy = .millisecondsSince1970
        let data: Data
        do { data = try encoder.encode(Document(schemaVersion: 1, accounts: values)) }
        catch { throw NativeIdentityError.metadataUnavailable }
        guard data.count <= Self.maximumBytes else { throw NativeIdentityError.metadataUnavailable }

        try writePrivate(data, named: fileName, directory: directory)
        return true
    }

    func readRavenIdentity(for scope: NativeCredentialKey) throws -> NativeRavenIdentityCacheEntry? {
        guard let directory = try openRoot(create: false) else { return nil }
        defer { close(directory) }
        let file = openat(directory, ravenIdentityFile(scope), O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        if file < 0 && errno == ENOENT { return nil }
        guard file >= 0 else { throw NativeIdentityError.metadataUnavailable }
        defer { close(file) }
        try validateFile(file, maximumBytes: Self.maximumIdentityBytes)
        let handle = FileHandle(fileDescriptor: file, closeOnDealloc: false)
        guard let data = try handle.read(upToCount: Self.maximumIdentityBytes + 1),
              data.count <= Self.maximumIdentityBytes else { throw NativeIdentityError.metadataCorrupt }
        let entry = try PropertyListDecoder().decode(NativeRavenIdentityCacheEntry.self, from: data)
        guard entry.identity.isValid, entry.picture?.count == entry.identity.picture?.size else {
            throw NativeIdentityError.metadataCorrupt
        }
        return entry
    }

    func saveRavenIdentity(_ entry: NativeRavenIdentityCacheEntry, for scope: NativeCredentialKey,
                           lease: NativeMemoryVault.Lease) throws {
        guard entry.identity.isValid, entry.picture?.count == entry.identity.picture?.size,
              let directory = try openRoot(create: true) else { throw NativeIdentityError.metadataUnavailable }
        defer { close(directory) }
        let encoder = PropertyListEncoder()
        encoder.outputFormat = .binary
        let data = try encoder.encode(entry)
        guard data.count <= Self.maximumIdentityBytes else { throw NativeIdentityError.metadataCorrupt }
        try writePrivate(data, named: ravenIdentityFile(scope), directory: directory, lease: lease)
    }

    func removeRavenIdentity(for scope: NativeCredentialKey) throws {
        guard let directory = try openRoot(create: false) else { return }
        defer { close(directory) }
        if unlinkat(directory, ravenIdentityFile(scope), 0) != 0 {
            guard errno == ENOENT else { throw NativeIdentityError.metadataUnavailable }
            return
        }
        guard fsync(directory) == 0 else { throw NativeIdentityError.metadataUnavailable }
    }

    private static let maximumIdentityBytes = NativeAccountRavenIdentity.maximumPictureBytes + 8_192

    private func ravenIdentityFile(_ scope: NativeCredentialKey) -> String {
        let fields = [scope.account.issuer.rawValue, scope.account.ownerId, scope.sessionId.uuidString]
        let key = fields.map { "\($0.utf8.count):\($0)" }.joined()
        let digest = SHA256.hash(data: Data(key.utf8)).map { String(format: "%02x", $0) }.joined()
        return "raven-identity-\(digest).plist"
    }

    private func writePrivate(_ data: Data, named name: String, directory: Int32,
                              lease: NativeMemoryVault.Lease? = nil) throws {
        let temporaryName = ".accounts-\(UUID().uuidString).tmp"
        let file = openat(directory, temporaryName, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, mode_t(0o600))
        guard file >= 0 else { throw NativeIdentityError.metadataUnavailable }
        defer { close(file); _ = unlinkat(directory, temporaryName, 0) }
        guard fchmod(file, mode_t(0o600)) == 0 else { throw NativeIdentityError.metadataUnavailable }
        try data.withUnsafeBytes { raw in
            var offset = 0
            while offset < raw.count {
                let count = Darwin.write(file, raw.baseAddress!.advanced(by: offset), raw.count - offset)
                if count < 0 && errno == EINTR { continue }
                guard count > 0 else { throw NativeIdentityError.metadataUnavailable }
                offset += count
            }
        }
        guard fsync(file) == 0 else { throw NativeIdentityError.metadataUnavailable }
        func publish() throws {
            guard renameat(directory, temporaryName, directory, name) == 0 else { throw NativeIdentityError.metadataUnavailable }
        }
        if let lease { try lease.active(publish) } else { try publish() }
        guard fsync(directory) == 0 else { throw NativeIdentityError.metadataUnavailable }
    }

    private func readAccounts(directory: Int32) throws -> [NativeStoredAccount] {
        let file = openat(directory, fileName, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        if file < 0 && errno == ENOENT { return [] }
        guard file >= 0 else { throw NativeIdentityError.metadataUnavailable }
        defer { close(file) }
        try validateFile(file)
        var data = Data()
        var bytes = [UInt8](repeating: 0, count: 4096)
        while true {
            let count = Darwin.read(file, &bytes, bytes.count)
            if count < 0 && errno == EINTR { continue }
            guard count >= 0 else { throw NativeIdentityError.metadataUnavailable }
            if count == 0 { break }
            guard data.count + count <= Self.maximumBytes else { throw NativeIdentityError.metadataCorrupt }
            data.append(contentsOf: bytes.prefix(count))
        }
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let version = object["schemaVersion"] as? NSNumber,
              CFGetTypeID(version) != CFBooleanGetTypeID()
        else { throw NativeIdentityError.metadataCorrupt }
        guard version.doubleValue == 1 else { throw NativeIdentityError.unsupportedMetadataSchema }
        guard Set(object.keys) == ["schemaVersion", "accounts"], let accounts = object["accounts"] as? [[String: Any]],
              accounts.count <= Self.maximumAccounts else { throw NativeIdentityError.metadataCorrupt }
        // Strict field allowlists prevent accidental token/grant serialization.
        for entry in accounts {
            guard Set(entry.keys) == ["session"], let session = entry["session"] as? [String: Any],
                  Set(session.keys) == ["issuer", "sessionId", "account", "expiresAt", "capabilities"],
                  let account = session["account"] as? [String: Any],
                  Set(account.keys).isSubset(of: ["ownerId", "displayName", "email", "organizationId"])
            else { throw NativeIdentityError.metadataCorrupt }
        }
        do {
            let decoder = JSONDecoder(); decoder.dateDecodingStrategy = .millisecondsSince1970
            let document = try decoder.decode(Document.self, from: data)
            var keys = Set<NativeAccountKey>()
            for account in document.accounts {
                try account.session.validate()
                guard keys.insert(account.key).inserted else { throw NativeIdentityError.metadataCorrupt }
            }
            return document.accounts
        } catch { throw NativeIdentityError.metadataCorrupt }
    }

    private func validateFile(_ file: Int32, maximumBytes: Int = NativeAccountMetadataStore.maximumBytes) throws {
        var info = stat()
        guard fstat(file, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG,
              info.st_uid == geteuid(), info.st_nlink == 1, info.st_mode & 0o777 == 0o600
        else { throw NativeIdentityError.metadataUnavailable }
        guard info.st_size <= maximumBytes else { throw NativeIdentityError.metadataCorrupt }
    }

    private func openRoot(create: Bool) throws -> Int32? {
        guard rootURL.isFileURL, rootURL.host == nil || rootURL.host == "", rootURL.query == nil, rootURL.fragment == nil,
              rootURL.path.hasPrefix("/") else {
            throw NativeIdentityError.metadataUnavailable
        }
        let components = rootURL.path.split(separator: "/").map(String.init)
        // Foundation standardization rewrites /private/var to /var on macOS;
        // validate lexical components instead, then open every component safely.
        guard components.count >= 2, !components.contains("."), !components.contains("..") else { throw NativeIdentityError.metadataUnavailable }
        var directory = open("/", O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard directory >= 0 else { throw NativeIdentityError.metadataUnavailable }
        do {
            for (index, component) in components.enumerated() {
                let isRoot = index == components.count - 1
                var next = openat(directory, component, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
                if next < 0 && errno == ENOENT && isRoot {
                    if !create { close(directory); return nil }
                    guard mkdirat(directory, component, mode_t(0o700)) == 0 || errno == EEXIST else { throw NativeIdentityError.metadataUnavailable }
                    next = openat(directory, component, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
                }
                guard next >= 0 else { throw NativeIdentityError.metadataUnavailable }
                close(directory); directory = next
                if isRoot {
                    var info = stat()
                    guard fstat(directory, &info) == 0, info.st_uid == geteuid(), info.st_mode & 0o777 == 0o700 else {
                        throw NativeIdentityError.metadataUnavailable
                    }
                }
            }
            return directory
        } catch { close(directory); throw NativeIdentityError.metadataUnavailable }
    }

    private struct Document: Codable { let schemaVersion: Int; let accounts: [NativeStoredAccount] }
}
