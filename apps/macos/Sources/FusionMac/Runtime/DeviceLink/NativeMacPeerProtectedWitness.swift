#if (DEBUG && !FUSION_RELEASE_BUILD) || FUSION_LINKED_MACS_BETA
import CryptoKit
import Darwin
import Foundation

/// Installation-owned witness storage, outside the profile's backup boundary.
/// The injected protected item must be exclusive to this directory/installation
/// and implement atomic replace (the production Keychain adapter does).
/// No default path or Keychain is opened, and the caller creates the private
/// directory. A small protected anchor prevents replay of an older envelope;
/// encryption alone would not preserve the recovery store's rollback boundary.
/// A failed mutation may already be prepared/published; load reconciles it.
/// As with the repository's file stores, hostile same-user directory mutation
/// is not an atomic filesystem containment boundary.
final class NativeMacPeerProtectedWitness: NativeDeviceLinkSecretStorage, @unchecked Sendable {
    // NativeMacPeerRecoveryStore permits a prepared witness of twice its 8 MiB
    // development controller record. The ciphertext has only fixed overhead.
    static let maximumBytes = 16 * 1_048_576
    private static let header = Data("FusionMacPeerWitness-v1\0".utf8)
    private static let maximumEnvelopeBytes = maximumBytes + header.count + 28
    private static let recordName = "witness.envelope"
    private static let stageName = "witness.pending"
    private static let lockName = "witness.lock"

    private struct Pending: Codable { let digest: Data? } // nil is a deletion
    private struct Anchor: Codable {
        let version: Int
        let installation: UUID
        let key: Data
        var revision: UInt64
        var current: Data? = nil
        var pending: Pending? = nil
    }
    private struct State {
        var anchor: Anchor
        var protectedBytes: Data
        var plaintext: Data? = nil
    }
    private let installation: UUID
    private let keyStorage: any NativeDeviceLinkSecretStorage
    private let directoryPath: String
    private let directory: Int32
    private let directoryDevice: dev_t
    private let directoryInode: ino_t
    private let mutex = NSLock()

    init(directory: URL, installation: UUID, keyStorage: any NativeDeviceLinkSecretStorage) throws {
        guard directory.isFileURL else { throw NativeDeviceLinkStorageError.invalidRecord }
        let descriptor = try Self.openDirectory(directory.path)
        do {
            let info = try Self.metadata(descriptor)
            self.installation = installation
            self.keyStorage = keyStorage
            directoryPath = directory.path
            self.directory = descriptor
            directoryDevice = info.st_dev
            directoryInode = info.st_ino
        } catch {
            Darwin.close(descriptor)
            throw error
        }
    }

    deinit { Darwin.close(directory) }

    func load() throws -> Data? { try withLock { try settle()?.plaintext } }

    func save(_ data: Data) throws {
        try validate(data)
        try withLock { try commit(data, state: settle()) }
    }

    func replace(_ data: Data, expected: Data?) throws {
        try validate(data)
        if let expected { try validate(expected) }
        try withLock {
            let state = try settle()
            guard state?.plaintext == expected else { throw NativeDeviceLinkStorageError.recordChanged }
            try commit(data, state: state)
        }
    }

    /// Retain the installation key and a protected empty-state tombstone.
    /// Deleting that key would permit an old file to masquerade as a new store.
    func delete() throws {
        try withLock {
            guard let state = try settle(), state.plaintext != nil else { return }
            try commit(nil, state: state)
        }
    }

    private func validate(_ data: Data) throws {
        guard !data.isEmpty, data.count <= Self.maximumBytes else {
            throw NativeDeviceLinkStorageError.invalidRecord
        }
    }

    private var authenticatedContext: Data {
        Self.header + Data(installation.uuidString.utf8)
    }

    private func decode(_ bytes: Data, anchor: Anchor) throws -> Data {
        guard bytes.count <= Self.maximumEnvelopeBytes, bytes.starts(with: Self.header) else {
            throw NativeDeviceLinkStorageError.invalidRecord
        }
        do {
            let box = try ChaChaPoly.SealedBox(combined: Data(bytes.dropFirst(Self.header.count)))
            let plaintext = try ChaChaPoly.open(box, using: SymmetricKey(data: anchor.key),
                                               authenticating: authenticatedContext)
            try validate(plaintext)
            return plaintext
        } catch { throw NativeDeviceLinkStorageError.invalidRecord }
    }

    private func encode(_ data: Data, anchor: Anchor) throws -> Data {
        Self.header + (try ChaChaPoly.seal(data, using: SymmetricKey(data: anchor.key),
                                         authenticating: authenticatedContext)).combined
    }

    private func digest(_ bytes: Data?) -> Data? { bytes.map { Data(SHA256.hash(data: $0)) } }

    private func readAnchor() throws -> (Anchor, Data)? {
        guard let bytes = try keyStorage.load() else { return nil }
        guard bytes.count <= 4_096, let anchor = try? JSONDecoder().decode(Anchor.self, from: bytes),
              anchor.version == 1, anchor.installation == installation, anchor.key.count == 32,
              anchor.current.map({ $0.count == 32 }) ?? true,
              anchor.pending?.digest.map({ $0.count == 32 }) ?? true,
              anchor.pending == nil || anchor.revision > 0 else {
            throw NativeDeviceLinkStorageError.invalidRecord
        }
        return (anchor, bytes)
    }

    /// Finish only the exact prepared replacement. A missing key never creates
    /// authority for existing files, even if they cannot be decoded.
    private func settle() throws -> State? {
        let envelope = try read(Self.recordName, limit: Self.maximumEnvelopeBytes)
        let staged = try read(Self.stageName, limit: Self.maximumEnvelopeBytes, allowEmpty: true)
        guard let loaded = try readAnchor() else {
            guard envelope == nil, staged == nil else { throw NativeDeviceLinkStorageError.invalidRecord }
            return nil
        }
        var anchor = loaded.0
        var protectedBytes = loaded.1
        var current = envelope
        if let pending = anchor.pending {
            if digest(current) != pending.digest {
                guard digest(current) == anchor.current else { throw NativeDeviceLinkStorageError.invalidRecord }
                if let next = pending.digest {
                    guard let staged, digest(staged) == next else { throw NativeDeviceLinkStorageError.invalidRecord }
                    _ = try decode(staged, anchor: anchor)
                    try publishStage()
                    current = staged
                } else {
                    guard staged == nil else { throw NativeDeviceLinkStorageError.invalidRecord }
                    try remove(Self.recordName)
                    current = nil
                }
            } else if staged != nil {
                // A rename consumes its stage; never discard an unexplained file.
                throw NativeDeviceLinkStorageError.invalidRecord
            }
            if let current { _ = try decode(current, anchor: anchor) }
            // A prior attempt may have renamed/unlinked successfully but failed
            // its directory sync. Recovery must make that namespace durable too.
            guard fsync(directory) == 0 else { throw NativeDeviceLinkStorageError.unavailable }
            anchor.current = pending.digest
            anchor.pending = nil
            let closed = try JSONEncoder().encode(anchor)
            try keyStorage.replace(closed, expected: protectedBytes)
            protectedBytes = closed
        }
        guard digest(current) == anchor.current else { throw NativeDeviceLinkStorageError.invalidRecord }
        let plaintext = try current.map { try decode($0, anchor: anchor) }
        // The authenticated stable anchor proves a leftover stage was never
        // admitted. It can be partial after a crash during writeStage. Remove
        // only the reserved private regular file, without altering current.
        if anchor.pending == nil, try hasStage() {
            try remove(Self.stageName)
        }
        return State(anchor: anchor, protectedBytes: protectedBytes, plaintext: plaintext)
    }

    private func commit(_ data: Data?, state supplied: State?) throws {
        var state: State
        if let supplied { state = supplied }
        else {
            let key = SymmetricKey(size: .bits256).withUnsafeBytes { Data($0) }
            let anchor = Anchor(version: 1, installation: installation, key: key, revision: 0)
            let bytes = try JSONEncoder().encode(anchor)
            try keyStorage.replace(bytes, expected: nil)
            state = State(anchor: anchor, protectedBytes: bytes)
        }
        guard state.anchor.revision < UInt64.max else { throw NativeDeviceLinkStorageError.unavailable }
        let envelope = try data.map { try encode($0, anchor: state.anchor) }
        if let envelope { try writeStage(envelope) }
        state.anchor.revision += 1
        state.anchor.pending = Pending(digest: digest(envelope))
        let prepared = try JSONEncoder().encode(state.anchor)
        // After this CAS, failures leave the exact stage for settle(), rather
        // than deleting evidence whose publication may already be committed.
        try keyStorage.replace(prepared, expected: state.protectedBytes)
        _ = try settle()
    }

    private func withLock<T>(_ body: () throws -> T) throws -> T {
        try mutex.withLock {
            try validateDirectory()
            let fd = openat(directory, Self.lockName, O_RDWR | O_CREAT | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK, 0o600)
            guard fd >= 0 else { throw NativeDeviceLinkStorageError.unavailable }
            defer { Darwin.close(fd) }
            let info = try Self.privateFile(fd, maximum: 0)
            guard flock(fd, LOCK_EX | LOCK_NB) == 0 else { throw NativeDeviceLinkStorageError.unavailable }
            try namedIdentity(Self.lockName, matches: info)
            let result = try body()
            try namedIdentity(Self.lockName, matches: info)
            try validateDirectory()
            return result
        }
    }

    private func validateDirectory() throws {
        let fresh = try Self.openDirectory(directoryPath)
        defer { Darwin.close(fresh) }
        let named = try Self.metadata(fresh), held = try Self.metadata(directory)
        guard named.st_dev == directoryDevice, named.st_ino == directoryInode,
              held.st_dev == directoryDevice, held.st_ino == directoryInode,
              held.st_uid == getuid(), held.st_mode & 0o7777 == 0o700 else {
            throw NativeDeviceLinkStorageError.recordChanged
        }
    }

    /// Walk every component without following symlinks; never create or chmod
    /// caller-provided directories. Tests can supply a physical disposable 0700 root.
    private static func openDirectory(_ path: String) throws -> Int32 {
        let parts = path.split(separator: "/", omittingEmptySubsequences: true)
        guard path.hasPrefix("/"), path.utf8.count < 4_096, !path.utf8.contains(0),
              !parts.isEmpty, parts.count <= 64, !parts.contains("."), !parts.contains("..") else {
            throw NativeDeviceLinkStorageError.invalidRecord
        }
        var fd = Darwin.open("/", O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw NativeDeviceLinkStorageError.unavailable }
        do {
            for part in parts {
                let child = openat(fd, String(part), O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
                guard child >= 0 else { throw NativeDeviceLinkStorageError.unavailable }
                Darwin.close(fd)
                fd = child
            }
            let info = try metadata(fd)
            guard info.st_mode & S_IFMT == S_IFDIR, info.st_uid == getuid(), info.st_mode & 0o7777 == 0o700 else {
                throw NativeDeviceLinkStorageError.invalidRecord
            }
            return fd
        } catch { Darwin.close(fd); throw error }
    }

    private static func metadata(_ fd: Int32) throws -> stat {
        var info = stat()
        guard fstat(fd, &info) == 0 else { throw NativeDeviceLinkStorageError.unavailable }
        return info
    }

    private static func privateFile(_ fd: Int32, maximum: Int) throws -> stat {
        let info = try metadata(fd)
        guard info.st_mode & S_IFMT == S_IFREG, info.st_uid == getuid(),
              info.st_mode & 0o7777 == 0o600, info.st_nlink == 1,
              info.st_size >= 0, info.st_size <= off_t(maximum) else { throw NativeDeviceLinkStorageError.invalidRecord }
        return info
    }

    private func namedIdentity(_ name: String, matches held: stat) throws {
        var named = stat()
        guard fstatat(directory, name, &named, AT_SYMLINK_NOFOLLOW) == 0,
              named.st_dev == held.st_dev, named.st_ino == held.st_ino,
              named.st_mode == held.st_mode, named.st_uid == held.st_uid,
              named.st_nlink == 1, named.st_size == held.st_size else {
            throw NativeDeviceLinkStorageError.recordChanged
        }
    }

    private func read(_ name: String, limit: Int, allowEmpty: Bool = false) throws -> Data? {
        let fd = openat(directory, name, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
        if fd < 0 {
            guard errno == ENOENT else { throw NativeDeviceLinkStorageError.unavailable }
            return nil
        }
        defer { Darwin.close(fd) }
        let before = try Self.privateFile(fd, maximum: limit)
        guard allowEmpty || before.st_size > 0 else { throw NativeDeviceLinkStorageError.invalidRecord }
        var data = Data(count: Int(before.st_size))
        try data.withUnsafeMutableBytes { (buffer: UnsafeMutableRawBufferPointer) in
            var offset = 0
            while offset < buffer.count {
                let count = Darwin.read(fd, buffer.baseAddress!.advanced(by: offset), min(buffer.count - offset, 65_536))
                if count < 0, errno == EINTR { continue }
                guard count > 0 else { throw NativeDeviceLinkStorageError.unavailable }
                offset += count
            }
        }
        let after = try Self.privateFile(fd, maximum: limit)
        guard before.st_size == after.st_size,
              before.st_mtimespec.tv_sec == after.st_mtimespec.tv_sec,
              before.st_mtimespec.tv_nsec == after.st_mtimespec.tv_nsec else {
            throw NativeDeviceLinkStorageError.recordChanged
        }
        try namedIdentity(name, matches: after)
        return data
    }

    private func writeStage(_ bytes: Data) throws {
        let fd = openat(directory, Self.stageName, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw NativeDeviceLinkStorageError.unavailable }
        defer { Darwin.close(fd) }
        try bytes.withUnsafeBytes { (buffer: UnsafeRawBufferPointer) in
            var offset = 0
            while offset < buffer.count {
                let count = Darwin.write(fd, buffer.baseAddress!.advanced(by: offset), min(buffer.count - offset, 65_536))
                if count < 0, errno == EINTR { continue }
                guard count > 0 else { throw NativeDeviceLinkStorageError.unavailable }
                offset += count
            }
        }
        guard fsync(fd) == 0, fsync(directory) == 0, fcntl(fd, F_FULLFSYNC) == 0 else {
            throw NativeDeviceLinkStorageError.unavailable
        }
        let info = try Self.privateFile(fd, maximum: Self.maximumEnvelopeBytes)
        try namedIdentity(Self.stageName, matches: info)
    }

    private func publishStage() throws {
        try validateDirectory()
        guard renameat(directory, Self.stageName, directory, Self.recordName) == 0,
              fsync(directory) == 0 else { throw NativeDeviceLinkStorageError.unavailable }
    }

    private func hasStage() throws -> Bool {
        let fd = openat(directory, Self.stageName, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
        if fd < 0 {
            guard errno == ENOENT else { throw NativeDeviceLinkStorageError.unavailable }
            return false
        }
        defer { Darwin.close(fd) }
        let info = try Self.privateFile(fd, maximum: Self.maximumEnvelopeBytes)
        try namedIdentity(Self.stageName, matches: info)
        return true
    }

    private func remove(_ name: String) throws {
        guard unlinkat(directory, name, 0) == 0, fsync(directory) == 0 else {
            throw NativeDeviceLinkStorageError.unavailable
        }
    }
}
#endif
