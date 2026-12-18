import Darwin
import Foundation

/// Builds Git metadata privately on the selected volume. The only public
/// mutation is a no-replace, descriptor-relative publication of the completed
/// `.git` directory. Failure leaves the private stage for inspection rather
/// than deleting a pathname another same-user process might have replaced.
final class NativeAgentGitInitStaging {
    enum PublicationFailure: Error { case afterPublication }
    let root: AgentWorkspaceRoot
    let name: String
    private let recovery: NativeAgentRecoverySession
    let directory: AgentWorkspaceDescriptor
    let path: String
    private let identity: ProjectDescriptorIdentity

    static func requireAbsent(root: AgentWorkspaceRoot) throws {
        var metadata = stat()
        if fstatat(root.descriptor.value, ".git", &metadata, AT_SYMLINK_NOFOLLOW) == 0 {
            throw NativeAgentCommandFailure.gitRepositoryAlreadyExists
        }
        guard errno == ENOENT else { throw NativeAgentCommandFailure.unavailable }
    }

    init(root: AgentWorkspaceRoot, authorization: NativeWorkspacePublicationFence, grantID: String) throws {
        try Self.requireAbsent(root: root)
        self.root = root
        let session = try root.beginRecovery(authorization: authorization, grantID: grantID)
        recovery = session
        let store = session.root
        let stageName = "git-init-" + UUID().uuidString.lowercased()
        name = stageName
        let created = try authorization.performAuthorized(grantID: grantID) {
            try session.revalidate()
            return mkdirat(store.descriptor.value, stageName, 0o700)
        }
        guard created == 0 else {
            throw NativeAgentCommandFailure.unavailable
        }
        directory = try AgentWorkspaceDescriptor(Darwin.openat(store.descriptor.value, name,
            O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC))
        identity = try ProjectDescriptorIdentity.read(directory.value)
        path = store.url.appendingPathComponent(name, isDirectory: true).path
        try validate()
        guard fsync(directory.value) == 0, fsync(store.descriptor.value) == 0 else {
            throw NativeAgentCommandFailure.unavailable
        }
    }

    func validate() throws {
        try recovery.revalidate()
        guard try ProjectDescriptorIdentity.read(directory.value) == identity else {
            throw AgentWorkspaceFailure.changed
        }
        var named = stat()
        guard fstatat(recovery.root.descriptor.value, name, &named, AT_SYMLINK_NOFOLLOW) == 0,
              try ProjectDescriptorIdentity(metadata: named) == identity else {
            throw AgentWorkspaceFailure.changed
        }
    }

    func publish(prepared: NativeAgentPreparedCommand, grantID: String,
                 authorization: NativeWorkspacePublicationFence,
                 cancellation: NativeAgentCommandCancellation) throws {
        try validate()
        try prepared.validate()
        try Self.requireAbsent(root: root)
        let gitDirectory = try AgentWorkspaceDescriptor(Darwin.openat(directory.value, ".git",
            O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC))
        let completedIdentity = try ProjectDescriptorIdentity.read(gitDirectory.value)
        guard fsync(gitDirectory.value) == 0, fsync(directory.value) == 0 else {
            throw NativeAgentCommandFailure.unavailable
        }
        let flags = UInt32(RENAME_EXCL | RENAME_NOFOLLOW_ANY | RENAME_RESOLVE_BENEATH)
        let renamed = try authorization.performAuthorized(grantID: grantID) {
            guard !cancellation.isCancelled else { throw NativeAgentCommandFailure.inactive }
            try validate()
            try prepared.validate()
            try prepared.validateRestrictedBoundary()
            try Self.requireAbsent(root: root)
            var namedGit = stat()
            guard fstatat(directory.value, ".git", &namedGit, AT_SYMLINK_NOFOLLOW) == 0,
                  try ProjectDescriptorIdentity(metadata: namedGit) == completedIdentity else {
                throw AgentWorkspaceFailure.changed
            }
            return Darwin.renameatx_np(directory.value, ".git", root.descriptor.value, ".git", flags)
        }
        guard renamed == 0 else { throw NativeAgentCommandFailure.gitRepositoryAlreadyExists }
        // Publication has happened. Any failed final observation is uncertain;
        // a caller must report it without retrying this init automatically.
        var published = stat()
        guard fstatat(root.descriptor.value, ".git", &published, AT_SYMLINK_NOFOLLOW) == 0,
              try ProjectDescriptorIdentity(metadata: published) == completedIdentity,
              fsync(root.descriptor.value) == 0 else { throw PublicationFailure.afterPublication }
        // Remove only our now-empty stage, and only if its public name still
        // identifies the descriptor we created. A changed path is left alone.
        if (try? validate()) != nil {
            _ = unlinkat(recovery.root.descriptor.value, name, AT_REMOVEDIR)
        }
    }
}
