import CryptoKit
import Darwin
import Foundation
import FusionCore

/// App-private storage only. All store instances share the root's advisory lock;
/// callers publish a candidate in memory or dispatch it only after save succeeds.
actor NativeVaultSyncJournalStore {
    struct Snapshot: Equatable, Sendable {
        let journal: NativeVaultSyncJournal
        let sha256: String
    }
    enum Failure: Error, Equatable { case unsafeStorage, busy, changed, unavailable, uncertain }
    enum Boundary: Sendable { case staged, published }
    private let binding: NativeVaultSyncJournal.Binding
    private let rootURL: URL
    private let fileName: String
    private let checkpoint: @Sendable (Boundary) throws -> Void
    private static let maximumBytes = NativeVaultSyncJournal.maximumBytes
    private static let lockName = ".writer.lock"

    init(binding: NativeVaultSyncJournal.Binding, rootURL: URL? = nil,
         checkpoint: @escaping @Sendable (Boundary) throws -> Void = { _ in }) throws {
        _ = try NativeVaultSyncJournal(binding: binding)
        self.binding = binding
        self.rootURL = rootURL ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("FusionVaultSync", isDirectory: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        fileName = Self.digest(try encoder.encode(binding)) + ".json"
        self.checkpoint = checkpoint
    }

    func load() throws -> Snapshot? {
        try withLockedRoot { root in
            let snapshot = try read(root)
            try validateRoot(root)
            return snapshot
        }
    }

    /// A nil expected digest means create-only. A stale digest never overwrites
    /// another writer; malformed existing bytes are retained for inspection.
    func save(_ journal: NativeVaultSyncJournal, expectedSHA256: String?) throws -> Snapshot {
        guard journal.binding == binding else { throw NativeVaultSyncJournal.Failure.wrongBinding }
        let bytes = try journal.encoded()
        return try withLockedRoot { root in
            let current = try read(root)
            guard current?.sha256 == expectedSHA256 else { throw Failure.changed }
            let stageName = ".pending-" + UUID().uuidString.lowercased()
            let stage = try AgentWorkspaceDescriptor(openat(root.value, stageName,
                O_RDWR | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK, 0o600))
            defer { stage.close() }
            _ = try privateFile(stage, parent: root, name: stageName, maximum: Self.maximumBytes)
            try bytes.withUnsafeBytes { raw in
                var offset = 0
                while offset < raw.count {
                    let written = Darwin.write(stage.value, raw.baseAddress!.advanced(by: offset), raw.count - offset)
                    if written < 0, errno == EINTR { continue }
                    guard written > 0 else { throw Failure.unavailable }
                    offset += written
                }
            }
            guard fsync(stage.value) == 0, fsync(root.value) == 0 else { throw Failure.uncertain }
            try checkpoint(.staged)
            try validateRoot(root)
            guard try read(root)?.sha256 == expectedSHA256 else { throw Failure.changed }
            _ = try privateFile(stage, parent: root, name: stageName, maximum: Self.maximumBytes)
            let flags = UInt32(RENAME_NOFOLLOW_ANY | RENAME_RESOLVE_BENEATH) | (current == nil ? UInt32(RENAME_EXCL) : 0)
            guard renameatx_np(root.value, stageName, root.value, fileName, flags) == 0 else { throw Failure.uncertain }
            // From publication onward failure is ambiguous: keep both caller and
            // persisted pending state intact and require a fresh load/CAS.
            try checkpoint(.published)
            guard fsync(root.value) == 0 else { throw Failure.uncertain }
            try validateRoot(root)
            guard let saved = try read(root), saved.sha256 == Self.digest(bytes), saved.journal == journal else {
                throw Failure.uncertain
            }
            return saved
        }
    }

    private func withLockedRoot<T>(_ operation: (AgentWorkspaceDescriptor) throws -> T) throws -> T {
        let prepared = try ProjectFileWriteRecoveryBootstrap(appRoot: rootURL, budget: ProjectResourceBudget()).prepare()
        let root = try AgentWorkspaceRoot.openAbsoluteDirectory(prepared.path)
        defer { root.close() }
        try validateRoot(root)
        let lock = try AgentWorkspaceDescriptor(openat(root.value, Self.lockName,
            O_RDWR | O_CREAT | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK, 0o600))
        defer { lock.close() }
        _ = try privateFile(lock, parent: root, name: Self.lockName, maximum: 0)
        guard flock(lock.value, LOCK_EX | LOCK_NB) == 0 else {
            if errno == EWOULDBLOCK || errno == EAGAIN { throw Failure.busy }
            throw Failure.unavailable
        }
        defer { _ = flock(lock.value, LOCK_UN) }
        _ = try privateFile(lock, parent: root, name: Self.lockName, maximum: 0)
        let result = try operation(root)
        _ = try privateFile(lock, parent: root, name: Self.lockName, maximum: 0)
        return result
    }

    private func validateRoot(_ root: AgentWorkspaceDescriptor) throws {
        let reopened = try AgentWorkspaceRoot.openAbsoluteDirectory(rootURL.path)
        defer { reopened.close() }
        var value = stat()
        guard fstat(root.value, &value) == 0, value.st_mode & S_IFMT == S_IFDIR,
              value.st_uid == geteuid(), value.st_mode & 0o7777 == 0o700, value.st_flags == 0,
              try root.metadata() == reopened.metadata() else { throw Failure.unsafeStorage }
        _ = try NativeAgentFileMetadata.requirePlainMetadata(root.value)
    }

    private func privateFile(_ file: AgentWorkspaceDescriptor, parent: AgentWorkspaceDescriptor,
                             name: String, maximum: Int) throws -> ProjectContentMetadata {
        var value = stat(), linked = stat()
        guard fstat(file.value, &value) == 0, fstatat(parent.value, name, &linked, AT_SYMLINK_NOFOLLOW) == 0,
              value.st_mode & S_IFMT == S_IFREG, value.st_uid == geteuid(), value.st_mode & 0o7777 == 0o600,
              value.st_nlink == 1, value.st_flags == 0, value.st_size >= 0, value.st_size <= maximum,
              try ProjectContentMetadata(value) == ProjectContentMetadata(linked) else { throw Failure.unsafeStorage }
        _ = try NativeAgentFileMetadata.requirePlainMetadata(file.value)
        return try ProjectContentMetadata(value)
    }

    private func read(_ root: AgentWorkspaceDescriptor) throws -> Snapshot? {
        let raw = openat(root.value, fileName, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
        if raw < 0, errno == ENOENT { return nil }
        guard raw >= 0 else { throw Failure.unsafeStorage }
        let file = try AgentWorkspaceDescriptor(raw)
        defer { file.close() }
        let before = try privateFile(file, parent: root, name: fileName, maximum: Self.maximumBytes)
        var bytes = Data()
        let io = ProjectContentPOSIXFileSystem()
        while bytes.count < before.byteCount {
            let chunk = try io.read(file.value, offset: bytes.count, count: min(16_384, Int(before.byteCount) - bytes.count))
            guard !chunk.isEmpty else { throw Failure.changed }
            bytes.append(chunk)
        }
        guard try privateFile(file, parent: root, name: fileName, maximum: Self.maximumBytes) == before else { throw Failure.changed }
        let journal = try NativeVaultSyncJournal.decode(bytes, expectedBinding: binding)
        return Snapshot(journal: journal, sha256: Self.digest(bytes))
    }
    private static func digest(_ bytes: Data) -> String {
        SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
    }
}
