import CryptoKit
import Darwin
import Foundation
import FusionCore

/// Persisted identity survives APFS remounts. Live descriptor checks continue to
/// include st_dev; only authenticated persisted records may rebind that number.
struct NativeAgentRecoveryBinding {
    let volumeID: UUID
    let identity: AgentWorkspaceMetadata
    let projectPath: String

    init(project: AgentWorkspaceRoot, support: AgentWorkspaceRoot) throws {
        identity = try project.descriptor.metadata()
        projectPath = project.url.path
        volumeID = try NativeLocalWorkerVolumeIdentity.read(from: project.descriptor.value)
        try validateVolume(project: project, support: support)
    }

    func validateVolume(project: AgentWorkspaceRoot, support: AgentWorkspaceRoot) throws {
        try project.validate()
        try support.validatePrivateRecoveryDirectory()
        guard try project.descriptor.metadata().sameIdentity(as: identity),
              support.identity.device == identity.device,
              try NativeLocalWorkerVolumeIdentity.read(from: project.descriptor.value) == volumeID,
              try NativeLocalWorkerVolumeIdentity.read(from: support.descriptor.value) == volumeID else {
            throw NativeAgentMutationFailure.conflict
        }
    }

    var tuple: String {
        "\(identity.inode):\(identity.generation):\(identity.birthSeconds):\(identity.birthNanos)"
    }
    func legacyKey(device: dev_t) -> String { Self.hash("\(device):\(tuple)") }
    var key: String { Self.hash("\(volumeID.uuidString.lowercased()):\(tuple)") }
    static func hash(_ value: String) -> String {
        SHA256.hash(data: Data(value.utf8)).map { String(format: "%02x", $0) }.joined()
    }
    var fields: [String: String] {
        ["version": "2", "projectPath": projectPath, "volumeUUID": volumeID.uuidString.lowercased(),
         "inode": String(identity.inode), "generation": String(identity.generation),
         "birthSeconds": String(identity.birthSeconds), "birthNanos": String(identity.birthNanos)]
    }

    func matchesProject(_ fields: [String: String]) -> Bool {
        ["inode", "generation", "birthSeconds", "birthNanos"].allSatisfy { fields[$0] == self.fields[$0] }
    }

    /// v1 was written only beneath a private store on the project's own device.
    /// Its validated directory location supplies the missing volume evidence;
    /// the pathname in the record is only a hint and is never followed.
    func validate(_ recorded: [String: String], directoryName: String) throws -> dev_t? {
        guard let path = recorded["projectPath"], path.hasPrefix("/"), !path.contains("\0"),
              matchesProject(recorded) else { throw NativeAgentMutationFailure.conflict }
        if recorded["version"] == "1" {
            guard let device = recorded["device"].flatMap({ dev_t($0) }), recorded["device"] == String(device),
                  Set(recorded.keys) == Set(["version", "projectPath", "device", "inode", "generation", "birthSeconds", "birthNanos"]),
                  directoryName == key || directoryName == Self.hash("\(device):\(tuple)") else {
                throw NativeAgentMutationFailure.conflict
            }
            return device
        }
        var expected = fields
        expected["projectPath"] = path
        guard directoryName == key, recorded == expected else { throw NativeAgentMutationFailure.conflict }
        return nil
    }
}

extension AgentWorkspaceRoot {
    /// Caller holds the support directory flock through discovery, adoption and
    /// binding publication. Legacy migration retains only the project locks. Existing project lock ownership is never
    /// replaced, including when the directory name changes during an upgrade.
    func openBoundRecovery(in support: AgentWorkspaceRoot, binding: NativeAgentRecoveryBinding,
                           authorization: NativeWorkspacePublicationFence, grantID: String,
                           checkpoint: (String) throws -> Void) throws
        -> (AgentWorkspaceRoot, AgentWorkspaceDescriptor, dev_t?) {
        try binding.validateVolume(project: self, support: support)
        let names = try support.entries(path: ".", includeRecovery: true)
        var candidates: [(AgentWorkspaceRoot, [String: String])] = []
        for entry in names where entry.name.count == 64 && entry.name.allSatisfy({ $0.isHexDigit && !$0.isUppercase }) {
            let candidate = try AgentWorkspaceRoot(url: support.url.appendingPathComponent(entry.name, isDirectory: true))
            try candidate.validatePrivateRecoveryDirectory()
            guard candidate.identity.device == identity.device,
                  try NativeLocalWorkerVolumeIdentity.read(from: candidate.descriptor.value) == binding.volumeID else {
                throw NativeAgentMutationFailure.conflict
            }
            let fields: [String: String]
            if try candidate.recoveryEntryExists("project.json") {
                fields = try candidate.readRecoveryBinding("project.json")
            } else {
                // An interrupted first creation is resumable only at this key
                // and only before any recovery data was written.
                try candidate.validateUnboundRecoveryContents()
                if entry.name != binding.key { continue }
                fields = binding.fields
            }
            if entry.name == binding.key || binding.matchesProject(fields) {
                _ = try binding.validate(fields, directoryName: entry.name)
                try candidate.validateRecoveryVolumePin(binding, recorded: fields)
                candidates.append((candidate, fields))
            }
        }
        guard candidates.count <= 1 else { throw NativeAgentMutationFailure.conflict }
        let recovery: AgentWorkspaceRoot
        let lock: AgentWorkspaceDescriptor
        let recorded: [String: String]
        if let (candidate, fields) = candidates.first {
            recorded = fields
            lock = try candidate.acquireRecoveryLock(authorization: authorization, grantID: grantID)
            _ = try candidate.requirePlainMetadata(lock)
            try candidate.authenticateMutationDirectory(parent: candidate.descriptor.value,
                leaf: ".fusion-agent-recovery-lock", expected: lock.metadata())
            if try candidate.recoveryEntryExists("project.json") {
                guard try candidate.readRecoveryBinding("project.json") == fields else { throw NativeAgentMutationFailure.conflict }
            }
            try candidate.validateRecoveryVolumePin(binding, recorded: fields)
            if candidate.url.lastPathComponent != binding.key {
                try checkpoint("@beforeRecoveryAdoption")
                try authorization.performAuthorized(grantID: grantID) {
                    try binding.validateVolume(project: self, support: support)
                    try candidate.validatePrivateRecoveryDirectory()
                    guard try candidate.readRecoveryBinding("project.json") == fields else { throw NativeAgentMutationFailure.conflict }
                    try candidate.validateRecoveryVolumePin(binding, recorded: fields)
                    try support.authenticateMutationDirectory(parent: support.descriptor.value,
                        leaf: candidate.url.lastPathComponent, expected: candidate.identity)
                    guard renameatx_np(support.descriptor.value, candidate.url.lastPathComponent,
                        support.descriptor.value, binding.key,
                        UInt32(RENAME_EXCL | RENAME_NOFOLLOW_ANY | RENAME_RESOLVE_BENEATH)) == 0,
                          fsync(support.descriptor.value) == 0 else { throw NativeAgentMutationFailure.unavailable }
                }
                try checkpoint("@afterRecoveryAdoption")
            }
            recovery = try AgentWorkspaceRoot(url: support.url.appendingPathComponent(binding.key, isDirectory: true))
            guard recovery.identity.sameIdentity(as: candidate.identity) else { throw NativeAgentMutationFailure.conflict }
        } else {
            let location = support.url.appendingPathComponent(binding.key, isDirectory: true)
            _ = try ProjectFileWriteRecoveryBootstrap(appRoot: location, budget: ProjectResourceBudget()).prepare()
            recovery = try AgentWorkspaceRoot(url: location)
            try recovery.validatePrivateRecoveryDirectory()
            lock = try recovery.acquireRecoveryLock(authorization: authorization, grantID: grantID)
            recorded = binding.fields
        }
        try recovery.validatePrivateRecoveryDirectory()
        try binding.validateVolume(project: self, support: support)
        if try !recovery.recoveryEntryExists("project.json") {
            let bytes = try JSONSerialization.data(withJSONObject: recorded, options: [.sortedKeys])
            try recovery.publishRecoveryBinding(name: "project.json", bytes: bytes, tag: "ProjectBinding",
                authorization: authorization, grantID: grantID, checkpoint: checkpoint)
        }
        guard try recovery.readRecoveryBinding("project.json") == recorded else { throw NativeAgentMutationFailure.conflict }
        let legacyDevice = try binding.validate(recorded, directoryName: binding.key)
        if legacyDevice != nil {
            // Keep the old binding immutable for its v1 migration manifest. The
            // new volume pin is durable before any more project changes occur.
            var pin = binding.fields
            pin["projectPath"] = recorded["projectPath"]
            if try !recovery.recoveryEntryExists("volume.json") {
                try recovery.publishRecoveryBinding(name: "volume.json",
                    bytes: JSONSerialization.data(withJSONObject: pin, options: [.sortedKeys]), tag: "VolumePin",
                    authorization: authorization, grantID: grantID, checkpoint: checkpoint)
            }
            guard try recovery.readRecoveryBinding("volume.json") == pin else { throw NativeAgentMutationFailure.conflict }
        }
        return (recovery, lock, legacyDevice)
    }

    func withRecoveryNamespaceLock<T>(_ body: () throws -> T) throws -> T {
        try validatePrivateRecoveryDirectory()
        guard flock(descriptor.value, LOCK_EX | LOCK_NB) == 0 else { throw NativeAgentMutationFailure.unavailable }
        defer { flock(descriptor.value, LOCK_UN) }
        return try body()
    }

    private static func isRecoveryBindingStage(_ name: String) -> Bool {
        ["project.json", "volume.json"].contains { file in
            let prefix = ".fusion-recovery-binding-" + file + "-"
            return name.hasPrefix(prefix) && UUID(uuidString: String(name.dropFirst(prefix.count))) != nil
        }
    }

    private func validateUnboundRecoveryContents() throws {
        for entry in try entries(path: ".", includeRecovery: true) {
            let isLock = entry.name == ".fusion-agent-recovery-lock"
            guard isLock || Self.isRecoveryBindingStage(entry.name) else { throw NativeAgentMutationFailure.conflict }
            let file = try AgentWorkspaceDescriptor(openat(descriptor.value, entry.name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC))
            let info = try file.metadata()
            guard info.kind == "file", info.owner == geteuid(), info.links == 1, info.mode & 0o7777 == 0o600,
                  info.size >= 0, info.size <= (isLock ? 0 : 8192) else { throw NativeAgentMutationFailure.metadata }
            _ = try requirePlainMetadata(file)
            try authenticateMutationDirectory(parent: descriptor.value, leaf: entry.name, expected: info)
        }
    }

    /// A stop after O_EXCL may leave only this owned staging file. Its bytes
    /// never become binding authority until the authenticated no-replace rename.
    /// Retain abandoned stages, but permit a bounded retry around them.
    private func publishRecoveryBinding(name: String, bytes: Data, tag: String,
                                        authorization: NativeWorkspacePublicationFence, grantID: String,
                                        checkpoint: (String) throws -> Void) throws {
        guard bytes.count <= 8192 else { throw NativeAgentMutationFailure.metadata }
        try validatePrivateRecoveryDirectory()
        let stageName = ".fusion-recovery-binding-" + name + "-" + UUID().uuidString.lowercased()
        let file = try createMutationFile(parent: descriptor.value, name: stageName, bytes: Data())
        try checkpoint("@" + tag + "Created")
        try bytes.withUnsafeBytes { raw in
            var offset = 0
            while offset < raw.count {
                try Task.checkCancellation()
                let count = Darwin.write(file.value, raw.baseAddress!.advanced(by: offset), raw.count - offset)
                if count < 0, errno == EINTR { continue }
                guard count > 0 else { throw NativeAgentMutationFailure.unavailable }
                offset += count
            }
        }
        guard fsync(file.value) == 0 else { throw NativeAgentMutationFailure.unavailable }
        let metadata = try file.metadata()
        let provenance = try requirePlainMetadata(file)
        try checkpoint("@before" + tag + "Publish")
        try authorization.performAuthorized(grantID: grantID) {
            try validatePrivateRecoveryDirectory()
            try authenticateMutationFile(parent: descriptor.value, leaf: stageName,
                expected: metadata, bytes: bytes, provenance: provenance)
            guard renameatx_np(descriptor.value, stageName, descriptor.value, name,
                UInt32(RENAME_EXCL | RENAME_NOFOLLOW_ANY | RENAME_RESOLVE_BENEATH)) == 0,
                  fsync(descriptor.value) == 0 else { throw NativeAgentMutationFailure.unavailable }
        }
        try checkpoint("@after" + tag + "Publish")
    }

    private func validateRecoveryVolumePin(_ binding: NativeAgentRecoveryBinding, recorded: [String: String]) throws {
        if try recoveryEntryExists("volume.json") {
            var expected = binding.fields
            expected["projectPath"] = recorded["projectPath"]
            guard recorded["version"] == "1", try readRecoveryBinding("volume.json") == expected else {
                throw NativeAgentMutationFailure.conflict
            }
        }
    }

    private func readRecoveryBinding(_ name: String) throws -> [String: String] {
        let file = try AgentWorkspaceDescriptor(openat(descriptor.value, name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC))
        let metadata = try file.metadata()
        let provenance = try requirePlainMetadata(file)
        guard metadata.kind == "file", metadata.owner == geteuid(), metadata.mode & 0o7777 == 0o600,
              metadata.links == 1, metadata.size <= 8192 else { throw NativeAgentMutationFailure.metadata }
        let bytes = try readMutationBytes(file)
        guard let fields = try JSONSerialization.jsonObject(with: bytes) as? [String: String] else {
            throw NativeAgentMutationFailure.conflict
        }
        try authenticateMutationFile(parent: descriptor.value, leaf: name, expected: metadata, bytes: bytes, provenance: provenance)
        return fields
    }
}
