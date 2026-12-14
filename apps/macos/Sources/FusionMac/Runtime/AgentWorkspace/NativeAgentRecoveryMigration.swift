import CryptoKit
import Darwin
import Foundation

extension AgentWorkspaceRoot {
    static let legacyRecoveryBatchName = ".fusion-agent-recovery-legacy"

    /// The immutable intent is durable before any source name moves. Every
    /// no-replace step can resume from exactly one authenticated endpoint. A
    /// completion marker distinguishes interrupted work from a new legacy writer.
    func migrateLegacyRecovery(to recovery: AgentWorkspaceRoot,
                               authorization: NativeWorkspacePublicationFence,
                               grantID: String,
                               checkpoint: (String) throws -> Void = { _ in },
                               volumeID: UUID, legacyDevice: dev_t?,
                               validateStore: () throws -> Void = {}) throws -> (AgentWorkspaceRoot, AgentWorkspaceDescriptor)? {
        try recovery.validatePrivateRecoveryDirectory(); try validateStore()
        let batchName = Self.legacyRecoveryBatchName
        let initialNames = try legacyRecoveryNames()
        let batchExists = try recovery.recoveryEntryExists(batchName)
        guard batchExists || !initialNames.isEmpty else { return nil }
        guard identity.device == recovery.identity.device else { throw NativeAgentMutationFailure.conflict }

        let batch: AgentWorkspaceRoot
        let manifest: LegacyRecoveryManifest
        let manifestBytes: Data
        let lock: AgentWorkspaceDescriptor
        if batchExists {
            batch = try AgentWorkspaceRoot(url: recovery.url.appendingPathComponent(batchName, isDirectory: true))
            try batch.validatePrivateRecoveryDirectory()
            try recovery.authenticateMutationDirectory(parent: recovery.descriptor.value, leaf: batchName, expected: batch.identity)
            manifestBytes = try batch.readPrivateRecoveryRecord("migration.json")
            manifest = try JSONDecoder().decode(LegacyRecoveryManifest.self, from: manifestBytes)
            guard (manifest.version == 1 && manifest.volumeID == nil && manifest.lock.device == legacyDevice)
                    || (manifest.version == 2 && manifest.volumeID == volumeID) else { throw NativeAgentMutationFailure.conflict }
            guard manifest.version == 1 || (manifest.lock.generation != nil && manifest.lock.birthSeconds != nil && manifest.lock.birthNanos != nil) else {
                throw NativeAgentMutationFailure.conflict
            }
            guard manifest.artifacts.count <= 4096,
                  manifest.artifacts.keys.allSatisfy({ $0 == Self.recoveryArchiveName || Self.legacyJournalName($0) }),
                  manifest.lock.path == ".fusion-agent-recovery-lock",
                  manifest.artifacts.values.joined().allSatisfy({ $0.device == manifest.lock.device }) else { throw NativeAgentMutationFailure.conflict }
            let sourceLock = try recoveryEntryExists(".fusion-agent-recovery-lock")
            let movedLock = try batch.recoveryEntryExists(".fusion-agent-recovery-lock")
            guard sourceLock != movedLock else { throw NativeAgentMutationFailure.conflict }
            lock = try (sourceLock ? self : batch).lockExistingLegacyRecovery()
            guard try manifest.lock.matches(legacyLockEntry(lock), recordedDevice: manifest.lock.device, currentDevice: identity.device) else { throw NativeAgentMutationFailure.conflict }
        } else {
            guard initialNames.contains(".fusion-agent-recovery-lock") else { throw NativeAgentMutationFailure.conflict }
            try checkpoint("@beforeLegacyLock")
            lock = try lockExistingLegacyRecovery()
            // A legacy writer may have finished between the discovery scan and
            // flock. Only the inventory observed while holding its lock is bound.
            let lockedNames = try legacyRecoveryNames()
            guard lockedNames.contains(".fusion-agent-recovery-lock") else { throw NativeAgentMutationFailure.conflict }
            var inventories: [String: [LegacyRecoveryEntry]] = [:]
            var entryCount = 0, byteCount = 0
            for name in lockedNames.sorted() where name != ".fusion-agent-recovery-lock" {
                guard name == Self.recoveryArchiveName || Self.legacyJournalName(name) else {
                    throw NativeAgentMutationFailure.conflict
                }
                let inventory = try legacyInventory(name: name, archive: name == Self.recoveryArchiveName)
                entryCount += inventory.count
                byteCount += inventory.reduce(0) { $0 + ($1.sha256 == nil ? 0 : Int($1.size)) }
                guard entryCount <= 4096, byteCount <= 16 * 1024 * 1024 else { throw NativeAgentMutationFailure.recoveryMigrationLimit }
                inventories[name] = inventory
            }
            manifest = .init(version: 2, volumeID: volumeID, lock: try legacyLockEntry(lock), artifacts: inventories)
            let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
            manifestBytes = try encoder.encode(manifest)
            guard manifestBytes.count <= 2 * 1024 * 1024 else { throw NativeAgentMutationFailure.unavailable }
            let stagingName = ".fusion-agent-recovery-preparing-" + UUID().uuidString.lowercased()
            try authorization.performAuthorized(grantID: grantID) {
                try validate()
                try recovery.validatePrivateRecoveryDirectory(); try validateStore()
                guard mkdirat(recovery.descriptor.value, stagingName, 0o700) == 0 else { throw NativeAgentMutationFailure.unavailable }
            }
            let staging = try AgentWorkspaceRoot(url: recovery.url.appendingPathComponent(stagingName, isDirectory: true))
            try staging.validatePrivateRecoveryDirectory()
            _ = try staging.createMutationFile(parent: staging.descriptor.value, name: "migration.json", bytes: manifestBytes)
            guard fsync(staging.descriptor.value) == 0 else { throw NativeAgentMutationFailure.unavailable }
            try authorization.performAuthorized(grantID: grantID) {
                try recovery.validatePrivateRecoveryDirectory(); try validateStore()
                try staging.validatePrivateRecoveryDirectory()
                guard Set(try legacyRecoveryNames()) == Set(lockedNames) else { throw NativeAgentMutationFailure.conflict }
                try authenticateMutationDirectory(parent: descriptor.value, leaf: ".fusion-agent-recovery-lock", expected: lock.metadata())
                try recovery.authenticateMutationDirectory(parent: recovery.descriptor.value, leaf: stagingName, expected: staging.identity)
                guard renameatx_np(recovery.descriptor.value, stagingName, recovery.descriptor.value, batchName,
                    UInt32(RENAME_EXCL | RENAME_NOFOLLOW_ANY | RENAME_RESOLVE_BENEATH)) == 0,
                    fsync(recovery.descriptor.value) == 0 else { throw NativeAgentMutationFailure.unavailable }
            }
            batch = try AgentWorkspaceRoot(url: recovery.url.appendingPathComponent(batchName, isDirectory: true))
            guard batch.identity.sameIdentity(as: staging.identity) else { throw NativeAgentMutationFailure.conflict }
        }
        let markerName = "completed-" + mutationHash(manifestBytes)
        let completed = try batch.recoveryEntryExists(markerName)
        let allowed = Set(manifest.artifacts.keys).union([".fusion-agent-recovery-lock"])
        let sourceNames = Set(try legacyRecoveryNames())
        guard sourceNames.isSubset(of: allowed), !completed || sourceNames.isEmpty else {
            throw NativeAgentMutationFailure.conflict
        }
        let batchNames = Set(try batch.entries(path: ".", includeRecovery: true).map(\.name))
        guard batchNames.isSubset(of: allowed.union(["migration.json", markerName])) else {
            throw NativeAgentMutationFailure.conflict
        }
        if completed { guard try batch.readPrivateRecoveryRecord(markerName).isEmpty else { throw NativeAgentMutationFailure.conflict } }
        let flags = UInt32(RENAME_EXCL | RENAME_NOFOLLOW_ANY | RENAME_RESOLVE_BENEATH)
        for name in manifest.artifacts.keys.sorted() + [".fusion-agent-recovery-lock"] {
            try validate()
            try recovery.validatePrivateRecoveryDirectory(); try validateStore()
            try batch.validatePrivateRecoveryDirectory()
            let inSource = try recoveryEntryExists(name)
            let inBatch = try batch.recoveryEntryExists(name)
            guard inSource != inBatch, !completed || !inSource else { throw NativeAgentMutationFailure.conflict }
            let expected = manifest.artifacts[name]
            let owner = inSource ? self : batch
            if let expected {
                guard try manifest.matches(owner.legacyInventory(name: name, archive: name == Self.recoveryArchiveName), expected: expected, currentDevice: identity.device) else {
                    throw NativeAgentMutationFailure.conflict
                }
            } else {
                try owner.authenticateMutationDirectory(parent: owner.descriptor.value, leaf: name, expected: lock.metadata())
                guard try manifest.lock.matches(legacyLockEntry(lock), recordedDevice: manifest.lock.device, currentDevice: identity.device) else { throw NativeAgentMutationFailure.conflict }
            }
            if inSource {
                try authorization.performAuthorized(grantID: grantID) {
                    try validate()
                    try recovery.validatePrivateRecoveryDirectory(); try validateStore()
                    try batch.validatePrivateRecoveryDirectory()
                    try recovery.authenticateMutationDirectory(parent: recovery.descriptor.value, leaf: batchName, expected: batch.identity)
                    guard try batch.readPrivateRecoveryRecord("migration.json") == manifestBytes else { throw NativeAgentMutationFailure.conflict }
                    try authenticateMutationDirectory(parent: descriptor.value, leaf: ".fusion-agent-recovery-lock", expected: lock.metadata())
                    if let expected {
                        guard try manifest.matches(legacyInventory(name: name, archive: name == Self.recoveryArchiveName), expected: expected, currentDevice: identity.device) else {
                            throw NativeAgentMutationFailure.conflict
                        }
                    }
                    guard renameatx_np(descriptor.value, name, batch.descriptor.value, name, flags) == 0,
                          fsync(descriptor.value) == 0, fsync(batch.descriptor.value) == 0,
                          fsync(recovery.descriptor.value) == 0 else { throw NativeAgentMutationFailure.unavailable }
                }
                try checkpoint(name)
            }
            if let expected {
                guard try manifest.matches(batch.legacyInventory(name: name, archive: name == Self.recoveryArchiveName), expected: expected, currentDevice: identity.device) else {
                    throw NativeAgentMutationFailure.conflict
                }
            }
        }
        guard try legacyRecoveryNames().isEmpty else { throw NativeAgentMutationFailure.conflict }
        if !completed {
            try authorization.performAuthorized(grantID: grantID) {
                try recovery.validatePrivateRecoveryDirectory(); try validateStore()
                try batch.validatePrivateRecoveryDirectory()
                _ = try batch.createMutationFile(parent: batch.descriptor.value, name: markerName, bytes: Data())
                guard fsync(batch.descriptor.value) == 0, fsync(recovery.descriptor.value) == 0 else {
                    throw NativeAgentMutationFailure.unavailable
                }
            }
        }
        try batch.authenticateMutationDirectory(parent: batch.descriptor.value,
            leaf: ".fusion-agent-recovery-lock", expected: lock.metadata())
        return (batch, lock)
    }

    private func legacyRecoveryNames() throws -> [String] {
        do {
            return try entries(path: ".", includeRecovery: true).map(\.name).filter { $0.lowercased().hasPrefix(".fusion-agent-recovery-") }
        } catch AgentWorkspaceFailure.enumerationLimit {
            throw NativeAgentMutationFailure.recoveryMigrationLimit
        }
    }

    func recoveryEntryExists(_ name: String) throws -> Bool {
        var info = stat()
        if fstatat(descriptor.value, name, &info, AT_SYMLINK_NOFOLLOW) == 0 { return true }
        guard errno == ENOENT else { throw NativeAgentMutationFailure.unavailable }
        return false
    }

    private func lockExistingLegacyRecovery() throws -> AgentWorkspaceDescriptor {
        let lock = try AgentWorkspaceDescriptor(openat(descriptor.value, ".fusion-agent-recovery-lock",
            O_RDWR | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC))
        let info = try lock.metadata()
        guard info.kind == "file", info.links == 1, info.owner == geteuid(), info.mode & 0o7777 == 0o600,
              info.size == 0, flock(lock.value, LOCK_EX | LOCK_NB) == 0 else { throw NativeAgentMutationFailure.unavailable }
        _ = try requirePlainMetadata(lock)
        try authenticateMutationDirectory(parent: descriptor.value, leaf: ".fusion-agent-recovery-lock", expected: info)
        return lock
    }

    private func legacyLockEntry(_ lock: AgentWorkspaceDescriptor) throws -> LegacyRecoveryEntry {
        .init(path: ".fusion-agent-recovery-lock", metadata: try lock.metadata(), provenance: try requirePlainMetadata(lock), bytes: Data())
    }

    private func readPrivateRecoveryRecord(_ name: String) throws -> Data {
        try validatePrivateRecoveryDirectory()
        let file = try AgentWorkspaceDescriptor(openat(descriptor.value, name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC))
        let info = try file.metadata()
        guard info.kind == "file", info.links == 1, info.owner == geteuid(), info.mode & 0o7777 == 0o600,
              info.size >= 0, info.size <= 2 * 1024 * 1024 else { throw NativeAgentMutationFailure.metadata }
        let provenance = try requirePlainMetadata(file)
        var bytes = Data(), buffer = [UInt8](repeating: 0, count: 8192)
        while bytes.count <= Int(info.size) {
            let count = Darwin.read(file.value, &buffer, buffer.count)
            if count < 0, errno == EINTR { continue }
            guard count >= 0 else { throw NativeAgentMutationFailure.unavailable }
            if count == 0 { break }
            bytes.append(contentsOf: buffer.prefix(count))
        }
        guard bytes.count == Int(info.size), try file.metadata() == info,
              try requirePlainMetadata(file) == provenance else { throw NativeAgentMutationFailure.conflict }
        try authenticateMutationDirectory(parent: descriptor.value, leaf: name, expected: info)
        return bytes
    }

    func requireMigratedRecoveryCapacity() throws {
        let names = try entries(path: ".", includeRecovery: true).map(\.name)
        if names.contains(Self.recoveryArchiveName) { _ = try recoveryArchive(create: false) }
        var count = names.filter {
            $0.lowercased().hasPrefix(".fusion-agent-recovery-") && $0 != ".fusion-agent-recovery-lock"
                && $0 != Self.recoveryArchiveName && $0 != Self.legacyRecoveryBatchName
                && !$0.hasPrefix(".fusion-agent-recovery-preparing-")
        }.count
        if names.contains(Self.legacyRecoveryBatchName) {
            let batch = try AgentWorkspaceRoot(url: url.appendingPathComponent(Self.legacyRecoveryBatchName, isDirectory: true))
            try batch.validatePrivateRecoveryDirectory()
            try authenticateMutationDirectory(parent: descriptor.value, leaf: Self.legacyRecoveryBatchName, expected: batch.identity)
            count += try batch.entries(path: ".", includeRecovery: true).filter { Self.legacyJournalName($0.name) }.count
        }
        guard count < 32 else { throw NativeAgentMutationFailure.recoveryFull }
    }

    fileprivate static func legacyJournalName(_ name: String) -> Bool {
        let prefix = ".fusion-agent-recovery-"
        return name.hasPrefix(prefix) && UUID(uuidString: String(name.dropFirst(prefix.count))) != nil
    }

    private func legacyInventory(name: String, archive: Bool) throws -> [LegacyRecoveryEntry] {
        let directory = try AgentWorkspaceDescriptor(openat(descriptor.value, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC))
        try authenticateMutationDirectory(parent: descriptor.value, leaf: name, expected: directory.metadata())
        var result: [LegacyRecoveryEntry] = []
        try inventoryLegacyDirectory(directory, path: name, archive: archive, result: &result)
        return result
    }

    private func inventoryLegacyDirectory(_ directory: AgentWorkspaceDescriptor, path: String, archive: Bool,
                                          result: inout [LegacyRecoveryEntry], empty: Bool = false) throws {
        let metadata = try directory.metadata()
        guard metadata.kind == "directory", metadata.device == identity.device, metadata.owner == geteuid(),
              metadata.mode & 0o700 == 0o700, metadata.mode & 0o7022 == 0 else { throw NativeAgentMutationFailure.metadata }
        guard result.count < 4096 else { throw NativeAgentMutationFailure.recoveryMigrationLimit }
        let provenance = try requirePlainMetadata(directory)
        result.append(.init(path: path, metadata: metadata, provenance: provenance, bytes: nil))
        let fd = openat(directory.value, ".", O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw NativeAgentMutationFailure.unavailable }
        guard let stream = fdopendir(fd) else { close(fd); throw NativeAgentMutationFailure.unavailable }
        defer { closedir(stream) }
        var names: [String] = []
        while true {
            errno = 0
            guard let entry = readdir(stream) else {
                guard errno == 0 else { throw NativeAgentMutationFailure.unavailable }
                break
            }
            guard let name = withUnsafeBytes(of: entry.pointee.d_name, { String(bytes: $0.prefix(Int(entry.pointee.d_namlen)), encoding: .utf8) }) else {
                throw NativeAgentMutationFailure.conflict
            }
            if name == "." || name == ".." { continue }
            guard names.count < 4096 else { throw NativeAgentMutationFailure.recoveryMigrationLimit }
            names.append(name)
        }
        guard !empty || names.isEmpty else { throw NativeAgentMutationFailure.conflict }
        for name in names.sorted() {
            if archive {
                guard Self.legacyJournalName(name) else { throw NativeAgentMutationFailure.conflict }
                let child = try AgentWorkspaceDescriptor(openat(directory.value, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC))
                try inventoryLegacyDirectory(child, path: path + "/" + name, archive: false, result: &result)
            } else if name == "directory" {
                let child = try AgentWorkspaceDescriptor(openat(directory.value, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC))
                try inventoryLegacyDirectory(child, path: path + "/" + name, archive: false, result: &result, empty: true)
            } else {
                guard ["original", "proposed", "intent.json", "verified.json"].contains(name) else {
                    throw NativeAgentMutationFailure.conflict
                }
                let file = try AgentWorkspaceDescriptor(openat(directory.value, name, O_RDONLY | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC))
                let info = try file.metadata()
                guard info.kind == "file", info.links == 1, info.device == identity.device,
                      info.size >= 0, info.size <= 262144 else {
                    throw NativeAgentMutationFailure.metadata
                }
                let provenance = try requirePlainMetadata(file)
                let bytes = try readMutationBytes(file)
                try authenticateMutationFile(parent: directory.value, leaf: name, expected: info, bytes: bytes, provenance: provenance)
                guard result.count < 4096,
                      result.reduce(bytes.count, { $0 + ($1.sha256 == nil ? 0 : Int($1.size)) }) <= 16 * 1024 * 1024 else {
                    throw NativeAgentMutationFailure.recoveryMigrationLimit
                }
                guard fsync(file.value) == 0 else { throw NativeAgentMutationFailure.unavailable }
                result.append(.init(path: path + "/" + name, metadata: info, provenance: provenance, bytes: bytes))
            }
        }
        guard fsync(directory.value) == 0, metadata == (try directory.metadata()) else { throw NativeAgentMutationFailure.conflict }
    }
}

private struct LegacyRecoveryEntry: Codable, Equatable {
    let path: String
    let device: dev_t
    let inode: ino_t
    let generation: UInt32?
    let birthSeconds: Int?
    let birthNanos: Int?
    let mode: mode_t
    let owner: uid_t
    let group: gid_t
    let links: nlink_t
    let size: off_t
    let provenance: Data?
    let sha256: String?
    func matches(_ current: Self, recordedDevice: dev_t, currentDevice: dev_t) -> Bool {
        device == recordedDevice && current.device == currentDevice && path == current.path && inode == current.inode
            && mode == current.mode && owner == current.owner && group == current.group && links == current.links
            && size == current.size && provenance == current.provenance && sha256 == current.sha256
            && (generation == nil || generation == current.generation)
            && (birthSeconds == nil || birthSeconds == current.birthSeconds)
            && (birthNanos == nil || birthNanos == current.birthNanos)
    }

    init(path: String, metadata: AgentWorkspaceMetadata, provenance: Data?, bytes: Data?) {
        self.path = path; device = metadata.device; inode = metadata.inode; mode = metadata.mode
        generation = metadata.generation; birthSeconds = metadata.birthSeconds; birthNanos = metadata.birthNanos
        owner = metadata.owner; group = metadata.group; links = metadata.links; size = metadata.size
        self.provenance = provenance
        sha256 = bytes.map { SHA256.hash(data: $0).map { String(format: "%02x", $0) }.joined() }
    }
}

private struct LegacyRecoveryManifest: Codable {
    let version: Int
    let volumeID: UUID?
    let lock: LegacyRecoveryEntry
    let artifacts: [String: [LegacyRecoveryEntry]]

    func matches(_ current: [LegacyRecoveryEntry], expected: [LegacyRecoveryEntry], currentDevice: dev_t) -> Bool {
        current.count == expected.count && zip(expected, current).allSatisfy {
            $0.matches($1, recordedDevice: lock.device, currentDevice: currentDevice)
                && (version == 1 || ($0.generation != nil && $0.birthSeconds != nil && $0.birthNanos != nil))
        }
    }
}
