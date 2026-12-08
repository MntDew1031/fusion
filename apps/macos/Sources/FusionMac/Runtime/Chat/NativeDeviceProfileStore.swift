import Darwin
import Foundation
import FusionCore

enum NativeDeviceProfileError: Error, Equatable, LocalizedError, Sendable {
    case unavailable, unsafeStorage, corrupt, unsupportedSchema, ownerConflict, lockTimedOut, revisionOverflow

    var errorDescription: String? {
        switch self {
        case .unavailable: "Fusion could not load its device-local profile."
        case .unsafeStorage: "Fusion's device profile has unsafe ownership, permissions, or links."
        case .corrupt: "Fusion's device profile is corrupt and was left unchanged."
        case .unsupportedSchema: "Fusion's device profile was written by a newer app version."
        case .ownerConflict: "Local profile ownership disagrees across Fusion data. Nothing was reassigned."
        case .lockTimedOut: "Another Fusion process is preparing the device profile. Try again."
        case .revisionOverflow: "Fusion cannot allocate another durable chat operation safely."
        }
    }
}

private struct NativeDeviceProfileRecord: Codable, Equatable {
    static let schemaVersion = 1
    let version: Int
    let profileID: LocalProfileID
    let lastChatMutationSequence: UInt64

    init(profileID: LocalProfileID, lastChatMutationSequence: UInt64 = 0) {
        version = Self.schemaVersion; self.profileID = profileID
        self.lastChatMutationSequence = lastChatMutationSequence
    }
}

struct NativeDeviceProfileBootstrap: Equatable, Sendable {
    enum Origin: Hashable, Sendable { case existing, adoptedProjectGrant, createdWithPriorData, created }
    let profileID: LocalProfileID
    let origin: Origin
}

protocol NativeDeviceProfileProviding: Sendable {
    func bootstrap() async throws -> LocalProfileID
    func bootstrapWithOrigin() async throws -> NativeDeviceProfileBootstrap
    func mintChatMutationID(for ownerID: LocalProfileID) async throws -> NativeChatMutationID
    func readChatMutationSequence(for ownerID: LocalProfileID) async throws -> UInt64
    func advanceChatMutationSequence(
        toAtLeast minimum: UInt64,
        for ownerID: LocalProfileID,
        reserving remaining: UInt64
    ) async throws -> UInt64
}

extension NativeDeviceProfileProviding {
    func bootstrapWithOrigin() async throws -> NativeDeviceProfileBootstrap {
        NativeDeviceProfileBootstrap(profileID: try await bootstrap(), origin: .existing)
    }

    func readChatMutationSequence(for _: LocalProfileID) async throws -> UInt64 {
        throw NativeDeviceProfileError.unavailable
    }

    func advanceChatMutationSequence(
        toAtLeast _: UInt64,
        for _: LocalProfileID,
        reserving _: UInt64
    ) async throws -> UInt64 {
        throw NativeDeviceProfileError.unavailable
    }
}

/// Stable device-profile bootstrap and global chat mutation sequence authority.
/// The profile lock spans the fresh project-owner read and profile readback, so
/// cooperating first launches cannot publish different owners.
actor NativeDeviceProfileStore: NativeDeviceProfileProviding {
    private let rootURL: URL
    private let creatableSuffixCount: Int
    private let projectStorage: any ProjectGrantStoring
    private let checkpoint: @Sendable (Checkpoint) throws -> Void
    private let fileName = "device-profile.json"
    private let lockName = ".profile.lock"

    enum Checkpoint: Equatable, Sendable {
        case coordinationMissing, locked, temporarySynced, renamed, directorySynced
    }

    init(rootURL: URL? = nil, projectStorage: (any ProjectGrantStoring)? = nil,
         budget: ProjectResourceBudget = ProjectResourceBudget(),
         checkpoint: @escaping @Sendable (Checkpoint) throws -> Void = { _ in }) {
        let appRoot = rootURL ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("com.obsidian-raven.fusion.mac.dev", isDirectory: true)
        self.rootURL = appRoot
        creatableSuffixCount = rootURL == nil ? 1 : 1
        self.projectStorage = projectStorage ?? ProjectGrantStorage(
            rootURL: appRoot.appendingPathComponent("projects", isDirectory: true), budget: budget
        )
        self.checkpoint = checkpoint
    }

    func bootstrap() async throws -> LocalProfileID {
        try await bootstrapWithOrigin().profileID
    }

    func bootstrapWithOrigin() async throws -> NativeDeviceProfileBootstrap {
        let directory = try openRoot(create: true)
        defer { Darwin.close(directory) }
        try NativeDeviceProfileRestoreRegistry.shared.assertNormal(directory: directory)
        let lock = try openLock(directory)
        defer { Darwin.close(lock) }
        try acquire(lock)
        defer { _ = flock(lock, LOCK_UN) }
        try NativeDeviceProfileRestoreRegistry.shared.assertNormal(directory: directory)
        try checkpoint(.locked)

        let stored = try read(directory)
        let grants: ProjectGrantDocument?
        do { grants = try await projectStorage.load() }
        catch ProjectError.unsupportedMetadataSchema { throw NativeDeviceProfileError.unsupportedSchema }
        catch { throw NativeDeviceProfileError.corrupt }

        if let stored {
            guard grants == nil || grants?.profileID == stored.profileID else {
                throw NativeDeviceProfileError.ownerConflict
            }
            return NativeDeviceProfileBootstrap(profileID: stored.profileID, origin: .existing)
        }
        // Existing account, chat, or interrupted-write artifacts make a newly
        // minted owner an unsafe proxy for a first installation.
        let pristineBeforeCommit = grants == nil && pristineRoot(directory, profileExists: false)
        let winner = NativeDeviceProfileRecord(profileID: grants?.profileID ?? LocalProfileID())
        try commit(winner, directory: directory)
        guard try read(directory) == winner else { throw NativeDeviceProfileError.unavailable }
        let pristineAfterCommit = pristineBeforeCommit && pristineRoot(directory, profileExists: true)
        let origin: NativeDeviceProfileBootstrap.Origin
        if grants != nil { origin = .adoptedProjectGrant }
        else { origin = pristineAfterCommit ? .created : .createdWithPriorData }
        return NativeDeviceProfileBootstrap(profileID: winner.profileID, origin: origin)
    }

    /// Enumeration is an advisory eligibility check, not profile authority.
    /// Any uncertain read suppresses the automatic guide without changing boot.
    private func pristineRoot(_ directory: Int32, profileExists: Bool) -> Bool {
        let duplicate = openat(directory, ".", O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard duplicate >= 0 else { return false }
        guard let stream = fdopendir(duplicate) else { Darwin.close(duplicate); return false }
        defer { closedir(stream) }
        while true {
            errno = 0
            guard let entry = readdir(stream) else { return errno == 0 }
            let name = withUnsafePointer(to: &entry.pointee.d_name) {
                $0.withMemoryRebound(to: CChar.self, capacity: Int(entry.pointee.d_namlen) + 1) {
                    String(cString: $0)
                }
            }
            if name == "." || name == ".." || name == lockName { continue }
            if profileExists && name == fileName { continue }
            return false
        }
    }

    func mintChatMutationID(for ownerID: LocalProfileID) throws -> NativeChatMutationID {
        let directory = try openRoot(create: false)
        defer { Darwin.close(directory) }
        try NativeDeviceProfileRestoreRegistry.shared.assertNormal(directory: directory)
        let lock = try openLock(directory)
        defer { Darwin.close(lock) }
        try acquire(lock)
        defer { _ = flock(lock, LOCK_UN) }
        try NativeDeviceProfileRestoreRegistry.shared.assertNormal(directory: directory)
        guard let record = try read(directory), record.profileID == ownerID else {
            throw NativeDeviceProfileError.ownerConflict
        }
        guard record.lastChatMutationSequence < UInt64.max else {
            throw NativeDeviceProfileError.revisionOverflow
        }
        let next = record.lastChatMutationSequence + 1
        let updated = NativeDeviceProfileRecord(profileID: ownerID, lastChatMutationSequence: next)
        try commit(updated, directory: directory)
        guard try read(directory) == updated else { throw NativeDeviceProfileError.unavailable }
        return try NativeChatMutationID(sequence: next)
    }

    func readChatMutationSequence(for ownerID: LocalProfileID) async throws -> UInt64 {
        let directory = try openRoot(create: false)
        defer { Darwin.close(directory) }
        try NativeDeviceProfileRestoreRegistry.shared.assertNormal(directory: directory)
        let lock = try openLock(directory, createIfProfileMissing: false)
        defer { Darwin.close(lock) }
        try acquire(lock)
        defer { _ = flock(lock, LOCK_UN) }
        try NativeDeviceProfileRestoreRegistry.shared.assertNormal(directory: directory)
        guard let record = try read(directory) else {
            throw NativeDeviceProfileError.unavailable
        }
        guard record.profileID == ownerID else {
            throw NativeDeviceProfileError.ownerConflict
        }
        return record.lastChatMutationSequence
    }

    /// Restore-only monotone coordination with the legacy allocator. This does
    /// not mint an operation ID or create missing profile storage.
    func advanceChatMutationSequence(
        toAtLeast minimum: UInt64,
        for ownerID: LocalProfileID,
        reserving remaining: UInt64
    ) async throws -> UInt64 {
        let directory = try openRoot(create: false)
        defer { Darwin.close(directory) }
        try NativeDeviceProfileRestoreRegistry.shared.assertNormal(directory: directory)
        let lock = try openLock(directory, createIfProfileMissing: false)
        defer { Darwin.close(lock) }
        try acquire(lock)
        defer { _ = flock(lock, LOCK_UN) }
        try NativeDeviceProfileRestoreRegistry.shared.assertNormal(directory: directory)

        return try advanceExistingProfile(directory: directory, ownerID: ownerID,
            minimum: minimum, remaining: remaining)
    }

    private func advanceExistingProfile(directory: Int32, ownerID: LocalProfileID,
                                        minimum: UInt64, remaining: UInt64) throws -> UInt64 {
        guard let record = try read(directory) else {
            throw NativeDeviceProfileError.unavailable
        }
        guard record.profileID == ownerID else {
            throw NativeDeviceProfileError.ownerConflict
        }
        let target = max(record.lastChatMutationSequence, minimum)
        guard target <= UInt64.max - remaining else {
            throw NativeDeviceProfileError.revisionOverflow
        }

        if target > record.lastChatMutationSequence {
            let updated = NativeDeviceProfileRecord(
                profileID: record.profileID,
                lastChatMutationSequence: target
            )
            try commit(updated, directory: directory)
            guard try read(directory) == updated else {
                throw NativeDeviceProfileError.unavailable
            }
        } else {
            // A restore may retry after rename or directory sync became
            // uncertain. Prove the already-high-enough record is durable and
            // still exact before reporting success.
            guard fsync(directory) == 0 else { throw NativeDeviceProfileError.unavailable }
            try checkpoint(.directorySynced)
            guard try read(directory) == record else {
                throw NativeDeviceProfileError.unavailable
            }
        }
        return target
    }

    /// Permanent, existing-only maintenance claim. All profile instances sharing
    /// this physical root subsequently refuse ordinary bootstrap/mint/advance.
    func bindForChatRestore() async throws -> NativeDeviceProfileRestoreBinding {
        let directory = try openRoot(create: false)
        defer { Darwin.close(directory) }
        let lock = try openLock(directory, createIfProfileMissing: false)
        defer { Darwin.close(lock) }
        try acquire(lock); defer { _ = flock(lock, LOCK_UN) }
        guard let record = try read(directory) else { throw NativeDeviceProfileError.unavailable }
        return try NativeDeviceProfileRestoreRegistry.shared.claim(
            ownerID: record.profileID, directory: directory, coordination: lock, rootURL: rootURL)
    }

    func readForChatRestore(_ binding: NativeDeviceProfileRestoreBinding) async throws -> UInt64 {
        try withRestoreProfile(binding) { directory in
            guard let record = try read(directory), record.profileID == binding.ownerID else {
                throw NativeDeviceProfileError.ownerConflict
            }
            return record.lastChatMutationSequence
        }
    }

    func advanceForChatRestore(_ binding: NativeDeviceProfileRestoreBinding,
                              toAtLeast minimum: UInt64, reserving remaining: UInt64) async throws -> UInt64 {
        try withRestoreProfile(binding) { directory in
            try advanceExistingProfile(directory: directory, ownerID: binding.ownerID,
                minimum: minimum, remaining: remaining)
        }
    }

    private func withRestoreProfile<T>(_ binding: NativeDeviceProfileRestoreBinding,
                                       _ body: (Int32) throws -> T) throws -> T {
        let directory = try openRoot(create: false)
        defer { Darwin.close(directory) }
        let lock = try openLock(directory, createIfProfileMissing: false)
        defer { Darwin.close(lock) }
        try acquire(lock); defer { _ = flock(lock, LOCK_UN) }
        try validateRestoreProfile(binding, directory: directory, coordination: lock)
        let result = try body(directory)
        try validateRestoreProfile(binding, directory: directory, coordination: lock)
        return result
    }

    private func validateRestoreProfile(_ binding: NativeDeviceProfileRestoreBinding,
                                        directory: Int32, coordination: Int32) throws {
        try NativeDeviceProfileRestoreRegistry.shared.validate(binding, directory: directory, coordination: coordination)
        // Check the configured pathname too; the pinned directory alone cannot
        // prove that the profile path still refers to the advanced root.
        let current = try openRoot(create: false)
        defer { Darwin.close(current) }
        guard try NativeDeviceProfileRestoreBinding.identity(current) == binding.rootIdentity else {
            throw NativeDeviceProfileError.unsafeStorage
        }
        let currentLock = try openLock(current, createIfProfileMissing: false)
        defer { Darwin.close(currentLock) }
        guard try NativeDeviceProfileRestoreBinding.identity(currentLock) == binding.coordinationIdentity else {
            throw NativeDeviceProfileError.unsafeStorage
        }
        guard let record = try read(directory), record.profileID == binding.ownerID else {
            throw NativeDeviceProfileError.ownerConflict
        }
    }

    private func openLock(_ directory: Int32, createIfProfileMissing: Bool = true) throws -> Int32 {
        var fd = openat(directory, lockName, O_RDWR | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        if fd < 0 && errno == ENOENT {
            if !createIfProfileMissing {
                var info = stat()
                if fstatat(directory, fileName, &info, AT_SYMLINK_NOFOLLOW) == 0 {
                    throw NativeDeviceProfileError.unsafeStorage
                }
                guard errno == ENOENT else { throw NativeDeviceProfileError.unsafeStorage }
                throw NativeDeviceProfileError.unavailable
            }
            try checkpoint(.coordinationMissing)
            var info = stat()
            if fstatat(directory, fileName, &info, AT_SYMLINK_NOFOLLOW) == 0 {
                fd = openat(directory, lockName, O_RDWR | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
                guard fd >= 0 else { throw NativeDeviceProfileError.unsafeStorage }
            } else {
                guard errno == ENOENT else { throw NativeDeviceProfileError.unsafeStorage }
                fd = openat(directory, lockName,
                            O_RDWR | O_CREAT | O_EXCL | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC, mode_t(0o600))
                if fd < 0 && errno == EEXIST {
                    fd = openat(directory, lockName, O_RDWR | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
                }
            }
        }
        guard fd >= 0 else { throw NativeDeviceProfileError.unavailable }
        do { try validateFile(fd, maximumBytes: 4_096) }
        catch { Darwin.close(fd); throw error }
        return fd
    }

    private func acquire(_ lock: Int32) throws {
        let deadline = ProcessInfo.processInfo.systemUptime + 2
        while flock(lock, LOCK_EX | LOCK_NB) != 0 {
            guard errno == EWOULDBLOCK || errno == EINTR else { throw NativeDeviceProfileError.unavailable }
            guard ProcessInfo.processInfo.systemUptime < deadline else { throw NativeDeviceProfileError.lockTimedOut }
            usleep(10_000)
        }
    }

    private func read(_ directory: Int32) throws -> NativeDeviceProfileRecord? {
        try NativeDeviceProfileRecord.read(directory)
    }

    private func commit(_ record: NativeDeviceProfileRecord, directory: Int32) throws {
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
        guard let data = try? encoder.encode(record), data.count <= 4_096 else {
            throw NativeDeviceProfileError.corrupt
        }
        let name = ".profile-\(UUID().uuidString).tmp"
        let fd = openat(directory, name,
                        O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC, mode_t(0o600))
        guard fd >= 0 else { throw NativeDeviceProfileError.unavailable }
        defer { Darwin.close(fd); _ = unlinkat(directory, name, 0) }
        guard fchmod(fd, mode_t(0o600)) == 0 else { throw NativeDeviceProfileError.unavailable }
        try write(data, to: fd)
        guard fsync(fd) == 0 else { throw NativeDeviceProfileError.unavailable }
        try checkpoint(.temporarySynced)
        guard renameat(directory, name, directory, fileName) == 0 else {
            throw NativeDeviceProfileError.unavailable
        }
        try checkpoint(.renamed)
        guard fsync(directory) == 0 else { throw NativeDeviceProfileError.unavailable }
        try checkpoint(.directorySynced)
    }

    private func write(_ data: Data, to fd: Int32) throws {
        try data.withUnsafeBytes { raw in
            var offset = 0
            while offset < raw.count {
                let count = Darwin.write(fd, raw.baseAddress!.advanced(by: offset), raw.count - offset)
                if count < 0 && errno == EINTR { continue }
                guard count > 0 else { throw NativeDeviceProfileError.unavailable }
                offset += count
            }
        }
    }

    private func validateFile(_ fd: Int32, maximumBytes: Int) throws {
        var info = stat()
        guard fstat(fd, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG,
              info.st_uid == geteuid(), info.st_nlink == 1,
              info.st_mode & 0o7777 == 0o600,
              info.st_size >= 0, info.st_size <= maximumBytes else {
            throw NativeDeviceProfileError.unsafeStorage
        }
    }

    private func openRoot(create: Bool) throws -> Int32 {
        guard rootURL.isFileURL, (rootURL.host ?? "").isEmpty, rootURL.path.hasPrefix("/"),
              rootURL.query == nil, rootURL.fragment == nil else { throw NativeDeviceProfileError.unsafeStorage }
        let components = rootURL.path.split(separator: "/").map(String.init)
        guard components.count >= 2, components.count <= 64,
              !components.contains("."), !components.contains(".."),
              components.allSatisfy({ !$0.contains("\0") }) else { throw NativeDeviceProfileError.unsafeStorage }
        var directory = open("/", O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard directory >= 0 else { throw NativeDeviceProfileError.unavailable }
        do {
            for (index, component) in components.enumerated() {
                let owned = index >= components.count - creatableSuffixCount
                var next = openat(directory, component, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
                if next < 0 && errno == ENOENT && owned && create {
                    guard mkdirat(directory, component, mode_t(0o700)) == 0 || errno == EEXIST else {
                        throw NativeDeviceProfileError.unavailable
                    }
                    next = openat(directory, component, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
                }
                guard next >= 0 else { throw NativeDeviceProfileError.unavailable }
                Darwin.close(directory); directory = next
                if owned {
                    var info = stat()
                    guard fstat(directory, &info) == 0, (info.st_mode & S_IFMT) == S_IFDIR,
                          info.st_uid == geteuid(), info.st_mode & 0o7777 == 0o700 else {
                        throw NativeDeviceProfileError.unsafeStorage
                    }
                }
            }
            return directory
        } catch { Darwin.close(directory); throw error }
    }
}

/// Opaque physical profile authority; callers cannot substitute a counter from
/// a different provider/root. The registry retains it until process exit.
final class NativeDeviceProfileRestoreBinding: @unchecked Sendable {
    let ownerID: LocalProfileID
    let rootIdentity: String
    let coordinationIdentity: String
    private let directory: Int32
    private let coordination: Int32
    private let rootURL: URL
    fileprivate init(ownerID: LocalProfileID, directory: Int32, coordination: Int32, rootURL: URL) throws {
        self.ownerID = ownerID
        self.rootURL = rootURL
        rootIdentity = try Self.identity(directory)
        coordinationIdentity = try Self.identity(coordination)
        let rootCopy = fcntl(directory, F_DUPFD_CLOEXEC, 0)
        guard rootCopy >= 0 else { throw NativeDeviceProfileError.unavailable }
        let lockCopy = fcntl(coordination, F_DUPFD_CLOEXEC, 0)
        guard lockCopy >= 0 else { Darwin.close(rootCopy); throw NativeDeviceProfileError.unavailable }
        self.directory = rootCopy; self.coordination = lockCopy
    }
    deinit { Darwin.close(directory); Darwin.close(coordination) }

    /// Synchronous point-of-use namespace proof inside a chat transaction. It
    /// does not acquire the profile flock or await a profile actor.
    func validatePath() throws {
        // Preserve the exact already-validated pathname used by openRoot.
        // Foundation standardization can shorten /private/var to /var, which
        // introduces a symlink that this no-follow traversal correctly rejects.
        let components = rootURL.path.split(separator: "/").map(String.init)
        var current = open("/", O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard current >= 0 else { throw NativeDeviceProfileError.unavailable }
        defer { Darwin.close(current) }
        for component in components {
            let next = openat(current, component, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            guard next >= 0 else { throw NativeDeviceProfileError.unsafeStorage }
            Darwin.close(current); current = next
        }
        var info = stat()
        guard fstat(current, &info) == 0, info.st_uid == geteuid(),
              info.st_mode & 0o7777 == 0o700,
              try Self.identity(current) == rootIdentity else { throw NativeDeviceProfileError.unsafeStorage }
        let lock = openat(current, ".profile.lock", O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard lock >= 0 else { throw NativeDeviceProfileError.unsafeStorage }
        defer { Darwin.close(lock) }
        guard fstat(lock, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
              info.st_uid == geteuid(), info.st_nlink == 1, info.st_mode & 0o7777 == 0o600,
              try Self.identity(lock) == coordinationIdentity else { throw NativeDeviceProfileError.unsafeStorage }
    }
    /// Read the actual private profile record at the consuming write boundary,
    /// without a second flock or actor await. Ordinary allocators are excluded
    /// by the permanent maintenance claim; external file drift still refuses.
    func validateCounter(minimum: UInt64, reserving remaining: UInt64) throws {
        try validatePath()
        guard let record = try NativeDeviceProfileRecord.read(directory), record.profileID == ownerID else {
            throw NativeDeviceProfileError.ownerConflict
        }
        guard record.lastChatMutationSequence >= minimum,
              record.lastChatMutationSequence <= UInt64.max - remaining else {
            throw NativeDeviceProfileError.revisionOverflow
        }
        try validatePath()
    }

    fileprivate static func identity(_ descriptor: Int32) throws -> String {
        var info = stat()
        guard fstat(descriptor, &info) == 0 else { throw NativeDeviceProfileError.unavailable }
        return "\(info.st_dev):\(info.st_ino)"
    }
}

private final class NativeDeviceProfileRestoreRegistry: @unchecked Sendable {
    static let shared = NativeDeviceProfileRestoreRegistry()
    private let mutex = NSLock()
    private var bindings: [String: NativeDeviceProfileRestoreBinding] = [:]
    func assertNormal(directory: Int32) throws {
        let identity = try NativeDeviceProfileRestoreBinding.identity(directory)
        mutex.lock(); defer { mutex.unlock() }
        guard bindings[identity] == nil else { throw NativeDeviceProfileError.unavailable }
    }
    func claim(ownerID: LocalProfileID, directory: Int32, coordination: Int32, rootURL: URL) throws -> NativeDeviceProfileRestoreBinding {
        let identity = try NativeDeviceProfileRestoreBinding.identity(directory)
        let lockIdentity = try NativeDeviceProfileRestoreBinding.identity(coordination)
        mutex.lock(); defer { mutex.unlock() }
        if let existing = bindings[identity] {
            guard existing.ownerID == ownerID, existing.coordinationIdentity == lockIdentity else {
                throw NativeDeviceProfileError.unsafeStorage
            }
            return existing
        }
        let binding = try NativeDeviceProfileRestoreBinding(ownerID: ownerID, directory: directory, coordination: coordination, rootURL: rootURL)
        bindings[identity] = binding
        return binding
    }
    func validate(_ binding: NativeDeviceProfileRestoreBinding, directory: Int32, coordination: Int32) throws {
        let identity = try NativeDeviceProfileRestoreBinding.identity(directory)
        let lockIdentity = try NativeDeviceProfileRestoreBinding.identity(coordination)
        mutex.lock(); defer { mutex.unlock() }
        guard bindings[identity] === binding, binding.coordinationIdentity == lockIdentity else {
            throw NativeDeviceProfileError.unsafeStorage
        }
    }
}

private extension NativeDeviceProfileRecord {
    static func read(_ directory: Int32) throws -> NativeDeviceProfileRecord? {
        let fd = openat(directory, "device-profile.json", O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        if fd < 0 && errno == ENOENT { return nil }
        guard fd >= 0 else { throw NativeDeviceProfileError.unavailable }
        defer { Darwin.close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
              info.st_uid == geteuid(), info.st_nlink == 1,
              info.st_mode & 0o7777 == 0o600, info.st_size >= 0, info.st_size <= 4_096 else {
            throw NativeDeviceProfileError.unsafeStorage
        }
        var data = Data(), buffer = [UInt8](repeating: 0, count: 1_024)
        while true {
            let count = Darwin.read(fd, &buffer, buffer.count)
            if count < 0 && errno == EINTR { continue }
            guard count >= 0 else { throw NativeDeviceProfileError.unavailable }
            if count == 0 { break }
            guard data.count + count <= 4_096 else { throw NativeDeviceProfileError.corrupt }
            data.append(contentsOf: buffer.prefix(count))
        }
        do { try StrictLocalJSONDocument.validate(data) }
        catch { throw NativeDeviceProfileError.corrupt }
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              Set(object.keys) == ["version", "profileID", "lastChatMutationSequence"],
              let version = object["version"] as? NSNumber,
              CFGetTypeID(version) != CFBooleanGetTypeID() else { throw NativeDeviceProfileError.corrupt }
        guard version.intValue == NativeDeviceProfileRecord.schemaVersion else {
            throw NativeDeviceProfileError.unsupportedSchema
        }
        do { return try JSONDecoder().decode(NativeDeviceProfileRecord.self, from: data) }
        catch { throw NativeDeviceProfileError.corrupt }
    }

}
