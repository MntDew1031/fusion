import CryptoKit
import Darwin
import Foundation
import FusionCore

/// Production writers use private app-owned storage on the project volume.
/// The project option exists only for legacy writer fixtures.
enum NativeAgentRecoveryLocation: Sendable {
    case project
    case applicationSupport
    case custom(URL)

    static var applicationSupportRoot: URL {
#if FUSION_QA_PROFILE
        NativeQAProfile.configuration.root.appendingPathComponent("agent-recovery", isDirectory: true)
#else
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("com.obsidian-raven.fusion.mac.dev.agent-recovery", isDirectory: true)
#endif
    }

    fileprivate var supportRoot: URL? {
        switch self {
        case .project: nil
        case .applicationSupport: Self.applicationSupportRoot
        case .custom(let url): url
        }
    }
}

/// Locks outlive publication and all verification. Never unlink a lock inode:
/// an older process may still hold it. Migration relocates the locked inode intact.
final class NativeAgentRecoverySession {
    let root: AgentWorkspaceRoot
    private let source: AgentWorkspaceRoot
    private let locks: [(AgentWorkspaceRoot, AgentWorkspaceDescriptor)]
    private let requiresAbsentLegacyLock: Bool
    private let privateRoots: [AgentWorkspaceRoot]
    private let validateNamespace: () throws -> Void

    init(root: AgentWorkspaceRoot, source: AgentWorkspaceRoot,
         locks: [(AgentWorkspaceRoot, AgentWorkspaceDescriptor)], requiresAbsentLegacyLock: Bool,
         privateRoots: [AgentWorkspaceRoot] = [], validateNamespace: @escaping () throws -> Void = {}) {
        self.root = root; self.source = source; self.locks = locks
        self.requiresAbsentLegacyLock = requiresAbsentLegacyLock
        self.privateRoots = privateRoots
        self.validateNamespace = validateNamespace
    }

    func revalidate() throws {
        try source.validate()
        try root.validate()
        for directory in privateRoots { try directory.validatePrivateRecoveryDirectory() }
        try validateNamespace()
        for (owner, lock) in locks {
            try owner.authenticateMutationDirectory(parent: owner.descriptor.value,
                leaf: ".fusion-agent-recovery-lock", expected: lock.metadata())
        }
        if requiresAbsentLegacyLock {
            try source.requireAbsent(source.descriptor.value, ".fusion-agent-recovery-lock")
        }
    }

}

extension AgentWorkspaceRoot {
    func cleanLegacyRecovery(authorization: NativeWorkspacePublicationFence, grantID: String,
                             recycle: (URL) throws -> Void) throws {
        guard recoveryLocation.supportRoot != nil else { throw NativeAgentMutationFailure.unavailable }
        let session = try beginRecovery(authorization: authorization, grantID: grantID, projectOpening: true)
        try session.revalidate()
        try withExtendedLifetime(session) {
            try session.root.recycleStagedLegacyTrash(authorization: authorization, grantID: grantID, recycle: recycle)
        }
    }

    func beginRecovery(authorization: NativeWorkspacePublicationFence, grantID: String,
                       migrationCheckpoint: (String) throws -> Void = { _ in },
                       projectOpening: Bool = false) throws -> NativeAgentRecoverySession {
        try validate()
        guard authorization.authorize(grantID: grantID) else { throw CancellationError() }
        guard let requestedSupportURL = recoveryLocation.supportRoot else {
            let lock = try acquireRecoveryLock(authorization: authorization, grantID: grantID)
            try requireRecoveryCapacity()
            return .init(root: self, source: self, locks: [(self, lock)], requiresAbsentLegacyLock: false)
        }
        let supportURL = try recoverySupportURL(preferred: requestedSupportURL)
        let support = try ProjectFileWriteRecoveryBootstrap(appRoot: supportURL, budget: ProjectResourceBudget()).prepare()
        let supportRoot = try AgentWorkspaceRoot(url: support)
        try supportRoot.validatePrivateRecoveryDirectory()
        guard supportRoot.identity.device == identity.device,
              support.path != url.path, !support.path.hasPrefix(url.path + "/") else {
            throw NativeAgentMutationFailure.unavailable
        }
        let binding = try NativeAgentRecoveryBinding(project: self, support: supportRoot)
        let (recovery, lock, legacyDevice) = try supportRoot.withRecoveryNamespaceLock {
            try openBoundRecovery(in: supportRoot, binding: binding,
                authorization: authorization, grantID: grantID, checkpoint: migrationCheckpoint)
        }
        if projectOpening, try !recovery.recoveryEntryExists(Self.legacyRecoveryBatchName) {
            try stageLegacyGitInitTrash(to: recovery, authorization: authorization, grantID: grantID) {
                try binding.validateVolume(project: self, support: supportRoot)
            }
        }
        let migratedLock = try migrateLegacyRecovery(to: recovery, authorization: authorization, grantID: grantID, checkpoint: migrationCheckpoint,
            volumeID: binding.volumeID, legacyDevice: legacyDevice,
            validateStore: { try binding.validateVolume(project: self, support: supportRoot) })
        if !projectOpening { try recovery.requireMigratedRecoveryCapacity() }
        let session = NativeAgentRecoverySession(root: recovery, source: self, locks: [(recovery, lock)] + (migratedLock.map { [$0] } ?? []),
            requiresAbsentLegacyLock: true, privateRoots: [supportRoot, recovery] + (migratedLock.map { [$0.0] } ?? []),
            validateNamespace: {
                // Downgrading and concurrently launching an older writer is
                // unsupported. Refuse any observed recreation of its old alias.
                for device in Set([binding.identity.device] + (legacyDevice.map { [$0] } ?? [])) {
                    try supportRoot.requireAbsent(supportRoot.descriptor.value, binding.legacyKey(device: device))
                }
            })
        try session.revalidate()
        return session
    }

    /// Prefer Application Support. For another local APFS volume, provision only
    /// an exact app-owned private suffix at that authenticated volume's root.
    /// A whole-volume project or unwritable volume fails before touching the project.
    private func recoverySupportURL(preferred: URL) throws -> URL {
        guard preferred.path != url.path, !preferred.path.hasPrefix(url.path + "/") else {
            throw NativeAgentMutationFailure.unavailable
        }
        let prepared = try ProjectFileWriteRecoveryBootstrap(appRoot: preferred, budget: ProjectResourceBudget()).prepare()
        let preferredRoot = try AgentWorkspaceRoot(url: prepared)
        try preferredRoot.validatePrivateRecoveryDirectory()
        if preferredRoot.identity.device == identity.device { return prepared }
        var volume = statfs()
        guard fstatfs(descriptor.value, &volume) == 0,
              volume.f_flags & UInt32(MNT_LOCAL) != 0 else { throw NativeAgentMutationFailure.unavailable }
        let type = withUnsafeBytes(of: volume.f_fstypename) { Data($0.prefix { $0 != 0 }) }
        guard type == Data("apfs".utf8) else { throw NativeAgentMutationFailure.unavailable }
        let mountPath = withUnsafeBytes(of: volume.f_mntonname) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
        let mount = try Self.openAbsoluteDirectory(mountPath)
        guard try mount.metadata().device == identity.device else { throw NativeAgentMutationFailure.conflict }
        let location = URL(fileURLWithPath: mountPath, isDirectory: true)
            .appendingPathComponent(".fusion-agent-recovery-store-\(geteuid())", isDirectory: true)
        guard location.path != url.path, !location.path.hasPrefix(url.path + "/") else {
            throw NativeAgentMutationFailure.unavailable
        }
        _ = try ProjectFileWriteRecoveryBootstrap(appRoot: location, budget: ProjectResourceBudget()).prepare()
        let reopenedMount = try Self.openAbsoluteDirectory(mountPath)
        guard try reopenedMount.metadata().sameIdentity(as: mount.metadata()) else { throw NativeAgentMutationFailure.conflict }
        return location
    }

    func validatePrivateRecoveryDirectory() throws {
        try validate()
        let current = try descriptor.metadata()
        guard current.kind == "directory", current.device == identity.device,
              current.owner == geteuid(), current.mode & 0o7777 == 0o700 else {
            throw NativeAgentMutationFailure.metadata
        }
        _ = try requirePlainMetadata(descriptor)
    }
}
