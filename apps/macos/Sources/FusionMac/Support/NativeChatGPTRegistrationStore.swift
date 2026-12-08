import CoreFoundation
import Darwin
import Foundation

enum NativeChatGPTRegistrationError: Error, Equatable {
    case unavailable, invalidMetadata, changed, alreadyActive, invalidTransition
}

/// Opaque routing metadata only. Retired IDs in chat preferences stay unavailable;
/// replacing the retired entry never edits those references or removes a vault record.
actor NativeChatGPTRegistrationStore {
    enum Status: String, Codable, Sendable { case pending, active, retired }
    struct Entry: Codable, Equatable, Sendable {
        let id: UUID
        let status: Status
        var unifiedChatGPT: Bool? = nil
    }
    struct Snapshot: Equatable, Sendable {
        let hostID: String
        let entry: Entry
        var legacyMigrationRegistrationID: UUID? = nil
    }
    struct Creation: Equatable, Sendable { let hostID: String; let id: UUID }
    static let fileName = "registrations.json"
    static let migrationFileName = "chatgpt-migration.json"
    static let maximumBytes = 4096
    private let lease: NativeChatGPTNamespaceLease
    private let synchronize: @Sendable (Int32) -> Int32
    private let closeDescriptor: @Sendable (Int32) -> Int32
    private var observed = false
    private var expectedBytes: Data?
    private var migrationObserved = false
    private var expectedMigrationBytes: Data?
    private var poisoned = false

    init(lease: NativeChatGPTNamespaceLease,
         synchronize: @escaping @Sendable (Int32) -> Int32 = { Darwin.fsync($0) },
         closeDescriptor: @escaping @Sendable (Int32) -> Int32 = { Darwin.close($0) }) {
        self.lease = lease; self.synchronize = synchronize; self.closeDescriptor = closeDescriptor
    }

    func load() throws -> Snapshot? {
        guard !poisoned else { throw NativeChatGPTRegistrationError.changed }
        let bytes = try lease.withCurrentRoot { try read(directory: $0) }
        try checkExpected(bytes)
        let result = try bytes.map(Self.decode)
        observed = true; expectedBytes = bytes
        let migrationBytes = try lease.withCurrentRoot { try read(directory: $0, migration: true) }
        try checkExpected(migrationBytes, migration: true)
        migrationObserved = true; expectedMigrationBytes = migrationBytes
        guard let migrationBytes else { return result }
        let migration = try Self.decode(migrationBytes)
        guard let result, migration.hostID == result.hostID, migration.entry.unifiedChatGPT == true,
              migration.entry.status == .active, let original = migration.legacyMigrationRegistrationID else {
            throw NativeChatGPTRegistrationError.invalidMetadata
        }
        return Snapshot(hostID: result.hostID,
            entry: Entry(id: result.entry.id, status: result.entry.status,
                unifiedChatGPT: migration.entry.id == result.entry.id ? true : nil),
            legacyMigrationRegistrationID: original)
    }

    /// Creates the host ID only with the first pending registration. Loading does not create metadata.
    func createRegistration() throws -> Creation {
        let prior = try load()
        guard prior == nil || prior?.entry.status == .retired else { throw NativeChatGPTRegistrationError.alreadyActive }
        var id = UUID()
        while id == prior?.entry.id { id = UUID() }
        let next = Snapshot(hostID: prior?.hostID ?? "urn:uuid:" + UUID().uuidString.lowercased(),
                            entry: Entry(id: id, status: .pending), legacyMigrationRegistrationID: prior?.legacyMigrationRegistrationID)
        try save(next)
        return Creation(hostID: next.hostID, id: id)
    }

    @discardableResult
    func markActive(id: UUID) throws -> Snapshot { try transition(id: id, to: .active) }

    /// Only an explicit owner may retire after sign-out/abandonment; startup never repairs a pending record.
    @discardableResult
    func markRetired(id: UUID) throws -> Snapshot { try transition(id: id, to: .retired) }

    /// Records admission only for the exact active registration; it is never an identity alias.
    func acknowledgeUnifiedChatGPT(id: UUID) throws -> UUID {
        guard let prior = try load(), prior.entry.id == id, prior.entry.status == .active else {
            throw NativeChatGPTRegistrationError.invalidTransition
        }
        let original = prior.legacyMigrationRegistrationID ?? id
        if prior.entry.unifiedChatGPT != true || prior.legacyMigrationRegistrationID == nil {
            try save(Snapshot(hostID: prior.hostID, entry: Entry(id: id, status: .active, unifiedChatGPT: true),
                              legacyMigrationRegistrationID: original), migration: true)
        }
        return original
    }

    private func transition(id: UUID, to status: Status) throws -> Snapshot {
        guard let prior = try load(), prior.entry.id == id else { throw NativeChatGPTRegistrationError.invalidTransition }
        if prior.entry.status == status { return prior }
        guard status == .retired || (status == .active && prior.entry.status == .pending) else {
            throw NativeChatGPTRegistrationError.invalidTransition
        }
        let next = Snapshot(hostID: prior.hostID, entry: Entry(id: id, status: status, unifiedChatGPT: prior.entry.unifiedChatGPT), legacyMigrationRegistrationID: prior.legacyMigrationRegistrationID)
        try save(next)
        return next
    }

    private func checkExpected(_ bytes: Data?, migration: Bool = false) throws {
        if migration ? migrationObserved : observed, bytes != (migration ? expectedMigrationBytes : expectedBytes) {
            poisoned = true
            throw NativeChatGPTRegistrationError.changed
        }
    }

    private func save(_ value: Snapshot, migration: Bool = false) throws {
        guard !poisoned, migration ? migrationObserved : observed else { throw NativeChatGPTRegistrationError.changed }
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        // The old registration envelope stays readable by the paired rollback build.
        let entry = migration ? value.entry : Entry(id: value.entry.id, status: value.entry.status)
        let bytes = try encoder.encode(Document(version: 1, hostID: value.hostID, entry: entry,
            legacyMigrationRegistrationID: migration ? value.legacyMigrationRegistrationID : nil))
        let name = migration ? Self.migrationFileName : Self.fileName
        guard bytes.count <= Self.maximumBytes else { throw NativeChatGPTRegistrationError.invalidMetadata }
        do {
            try lease.withCurrentRoot { directory in
                try checkExpected(read(directory: directory, migration: migration), migration: migration)
                let temporary = (migration ? ".chatgpt-migration-" : ".registrations-") + UUID().uuidString + ".tmp"
                let fd = openat(directory, temporary, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
                guard fd >= 0 else { throw NativeChatGPTRegistrationError.unavailable }
                // Failed staging files are retained, never deleted or treated as authority.
                do {
                    try Self.validate(fd)
                    try bytes.withUnsafeBytes { buffer in
                        var offset = 0
                        while offset < buffer.count {
                            let count = Darwin.write(fd, buffer.baseAddress!.advanced(by: offset), buffer.count - offset)
                            if count < 0, errno == EINTR { continue }
                            guard count > 0 else { throw NativeChatGPTRegistrationError.unavailable }
                            offset += count
                        }
                    }
                    guard synchronize(fd) == 0 else { throw NativeChatGPTRegistrationError.unavailable }
                } catch {
                    guard closeDescriptor(fd) == 0 else { throw NativeChatGPTNamespaceError.cleanupIncomplete }
                    throw error
                }
                guard closeDescriptor(fd) == 0 else { throw NativeChatGPTNamespaceError.cleanupIncomplete }
                // Re-read the exact expected bytes immediately before replacement. The namespace
                // lease serializes cooperating writers; it is not protection from a hostile same-user process.
                try checkExpected(read(directory: directory, migration: migration), migration: migration)
                let renamed: Int32
                if (migration ? expectedMigrationBytes : expectedBytes) == nil {
                    renamed = renameatx_np(directory, temporary, directory, name, UInt32(RENAME_EXCL))
                } else {
                    renamed = renameat(directory, temporary, directory, name)
                }
                guard renamed == 0, synchronize(directory) == 0,
                      try read(directory: directory, migration: migration) == bytes else { throw NativeChatGPTRegistrationError.unavailable }
            }
            if migration { expectedMigrationBytes = bytes } else { expectedBytes = bytes }
        } catch {
            // A failed commit/readback can have changed durable bytes. Never retry by reseeding.
            poisoned = true
            throw error
        }
    }

    private func read(directory: Int32, migration: Bool = false) throws -> Data? {
        let fd = openat(directory, migration ? Self.migrationFileName : Self.fileName, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        if fd < 0, errno == ENOENT { return nil }
        guard fd >= 0 else { throw NativeChatGPTRegistrationError.unavailable }
        let result: Data
        do {
            try Self.validate(fd)
            var bytes = Data(), buffer = [UInt8](repeating: 0, count: 1024)
            while true {
                let count = Darwin.read(fd, &buffer, buffer.count)
                if count < 0, errno == EINTR { continue }
                guard count >= 0 else { throw NativeChatGPTRegistrationError.unavailable }
                if count == 0 { break }
                guard bytes.count + count <= Self.maximumBytes else { throw NativeChatGPTRegistrationError.invalidMetadata }
                bytes.append(contentsOf: buffer.prefix(count))
            }
            try Self.validate(fd)
            result = bytes
        } catch {
            guard closeDescriptor(fd) == 0 else { throw NativeChatGPTNamespaceError.cleanupIncomplete }
            throw error
        }
        guard closeDescriptor(fd) == 0 else { throw NativeChatGPTNamespaceError.cleanupIncomplete }
        return result
    }

    private static func validate(_ fd: Int32) throws {
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
              info.st_uid == geteuid(), info.st_mode & 0o777 == 0o600, info.st_nlink == 1 else {
            throw NativeChatGPTRegistrationError.unavailable
        }
        guard info.st_size >= 0, info.st_size <= maximumBytes else { throw NativeChatGPTRegistrationError.invalidMetadata }
    }

    private static func decode(_ data: Data) throws -> Snapshot {
        do {
            try NativeSubscriptionStrictJSON.validate(data, maximumBytes: maximumBytes)
            guard let object = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                  (Set(object.keys) == ["version", "hostID", "entry"] || Set(object.keys) == ["version", "hostID", "entry", "legacyMigrationRegistrationID"]),
                  let version = object["version"] as? NSNumber, CFGetTypeID(version) != CFBooleanGetTypeID(), version == 1,
                  let entry = object["entry"] as? [String: Any], (Set(entry.keys) == ["id", "status"] || Set(entry.keys) == ["id", "status", "unifiedChatGPT"]) else {
                throw NativeChatGPTRegistrationError.invalidMetadata
            }
            let value = try JSONDecoder().decode(Document.self, from: data)
            guard value.version == 1, value.hostID.hasPrefix("urn:uuid:"), value.hostID.utf8.count == 45,
                  let host = UUID(uuidString: String(value.hostID.dropFirst(9))), isV4(host), isV4(value.entry.id), value.legacyMigrationRegistrationID.map(isV4) ?? true else {
                throw NativeChatGPTRegistrationError.invalidMetadata
            }
            return Snapshot(hostID: value.hostID, entry: value.entry, legacyMigrationRegistrationID: value.legacyMigrationRegistrationID)
        } catch { throw NativeChatGPTRegistrationError.invalidMetadata }
    }

    private static func isV4(_ value: UUID) -> Bool { value.uuid.6 >> 4 == 4 && value.uuid.8 >> 6 == 2 }
    private struct Document: Codable { let version: Int; let hostID: String; let entry: Entry; let legacyMigrationRegistrationID: UUID? }
}
