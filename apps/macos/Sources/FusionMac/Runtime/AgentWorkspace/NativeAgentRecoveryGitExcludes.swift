import Darwin
import Foundation

extension AgentWorkspaceRoot {
    /// Git must discover the ignore rules before it stats the recovery lock or
    /// descends into a journal. Keep this housekeeping inside the selected
    /// repository with no Git subprocess, and never follow an admin redirect.
    func installGitRecoveryExcludes(onlyIfRecoveryExists: Bool, authorized: () -> Bool) throws {
        guard authorized(), let (git, gitChain) = try? open(path: ".git", directory: true),
              Self.isOwnedGitDirectory(try git.metadata()) else { return }
        var named = stat()
        guard fstatat(git.value, "commondir", &named, AT_SYMLINK_NOFOLLOW) != 0, errno == ENOENT,
              fstatat(git.value, "HEAD", &named, AT_SYMLINK_NOFOLLOW) == 0,
              named.st_mode & S_IFMT == S_IFREG,
              fstatat(git.value, "objects", &named, AT_SYMLINK_NOFOLLOW) == 0,
              named.st_mode & S_IFMT == S_IFDIR else { return }
        if onlyIfRecoveryExists {
            guard try entries(path: ".", includeRecovery: true).contains(where: {
                ($0.kind == "directory" && $0.name.hasPrefix(".fusion-agent-recovery-"))
                    || ($0.kind == "file" && $0.name == ".fusion-agent-recovery-lock")
            }) else { return }
        }

        try verify(path: ".git", directory: true, chain: gitChain)
        guard authorized() else { return }
        let infoPath = ".git/info"
        if fstatat(git.value, "info", &named, AT_SYMLINK_NOFOLLOW) != 0, errno == ENOENT {
            guard mkdirat(git.value, "info", 0o700) == 0 || errno == EEXIST else {
                throw AgentWorkspaceFailure.unavailable
            }
        }
        let (info, chain) = try open(path: infoPath, directory: true)
        guard chain[1].sameIdentity(as: gitChain[1]),
              Self.isOwnedGitDirectory(try info.metadata()), authorized() else { return }

        let flags = O_RDWR | O_APPEND | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC
        let file: AgentWorkspaceDescriptor
        if fstatat(info.value, "exclude", &named, AT_SYMLINK_NOFOLLOW) == 0 {
            guard isOwnedGitExclude(named) else { return }
            file = try AgentWorkspaceDescriptor(openat(info.value, "exclude", flags))
            guard try file.metadata().sameIdentity(as: AgentWorkspaceMetadata(named)) else {
                throw AgentWorkspaceFailure.changed
            }
        } else {
            guard errno == ENOENT else { throw AgentWorkspaceFailure.unavailable }
            file = try AgentWorkspaceDescriptor(openat(info.value, "exclude", flags | O_CREAT | O_EXCL, 0o600))
        }
        guard flock(file.value, LOCK_EX | LOCK_NB) == 0 else { throw AgentWorkspaceFailure.unavailable }
        defer { _ = flock(file.value, LOCK_UN) }
        let original = try file.metadata()
        guard fstatat(info.value, "exclude", &named, AT_SYMLINK_NOFOLLOW) == 0,
              isOwnedGitExclude(named), AgentWorkspaceMetadata(named) == original else {
            throw AgentWorkspaceFailure.changed
        }
        let bytes = try readMutationBytes(file)
        let lines = bytes.split(separator: 10).map { $0.last == 13 ? $0.dropLast() : $0[...] }
        let rules = ["/.fusion-agent-recovery-*/", "/.fusion-agent-recovery-lock"]
        let missing = rules.filter { rule in !lines.contains { $0.elementsEqual(rule.utf8) } }
        guard !missing.isEmpty else { return }
        let separator = bytes.isEmpty || bytes.last == 10 ? "" : "\n"
        let addition = Data((separator + missing.joined(separator: "\n") + "\n").utf8)

        try verify(path: infoPath, directory: true, chain: chain)
        guard fstatat(info.value, "exclude", &named, AT_SYMLINK_NOFOLLOW) == 0,
              AgentWorkspaceMetadata(named) == original, authorized() else { return }
        // Append under the file lock. Replacing the file from a captured copy
        // could discard user changes made concurrently by an external editor.
        let count = addition.withUnsafeBytes { Darwin.write(file.value, $0.baseAddress, $0.count) }
        guard count == addition.count, fsync(file.value) == 0 else { throw AgentWorkspaceFailure.unavailable }
        try verify(path: infoPath, directory: true, chain: chain)
        guard fstatat(info.value, "exclude", &named, AT_SYMLINK_NOFOLLOW) == 0,
              AgentWorkspaceMetadata(named).sameIdentity(as: original) else { throw AgentWorkspaceFailure.changed }
    }

    private static func isOwnedGitDirectory(_ metadata: AgentWorkspaceMetadata) -> Bool {
        metadata.kind == "directory" && metadata.owner == geteuid() && metadata.mode & 0o022 == 0
    }

    private func isOwnedGitExclude(_ metadata: stat) -> Bool {
        metadata.st_mode & S_IFMT == S_IFREG && metadata.st_dev == identity.device
            && metadata.st_uid == geteuid() && metadata.st_mode & 0o7022 == 0
            && metadata.st_nlink == 1 && metadata.st_flags & UInt32(SF_DATALESS) == 0
    }
}
