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
    let archive: AgentWorkspaceDescriptor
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

    init(root: AgentWorkspaceRoot) throws {
        try Self.requireAbsent(root: root)
        self.root = root
        archive = try root.recoveryArchive(create: true)
        name = "git-init-" + UUID().uuidString.lowercased()
        guard mkdirat(archive.value, name, 0o700) == 0 else {
            throw NativeAgentCommandFailure.unavailable
        }
        directory = try AgentWorkspaceDescriptor(Darwin.openat(archive.value, name,
            O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC))
        identity = try ProjectDescriptorIdentity.read(directory.value)
        path = root.url.appendingPathComponent(AgentWorkspaceRoot.recoveryArchiveName, isDirectory: true)
            .appendingPathComponent(name, isDirectory: true).path
    }

    func validate() throws {
        try root.validate()
        _ = try root.authenticateRecoveryArchive(archive)
        guard try ProjectDescriptorIdentity.read(directory.value) == identity else {
            throw AgentWorkspaceFailure.changed
        }
        var named = stat()
        guard fstatat(archive.value, name, &named, AT_SYMLINK_NOFOLLOW) == 0,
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
            _ = unlinkat(archive.value, name, AT_REMOVEDIR)
        }
    }
}
