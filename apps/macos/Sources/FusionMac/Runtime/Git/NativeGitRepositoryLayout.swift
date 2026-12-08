import Darwin
import Foundation
import FusionCore

/// A linked Git directory gains authority only from the separately picked
/// primary checkout. The three Git pointers must agree with retained opens.
final class NativeGitRepositoryLayout: @unchecked Sendable {
    let repository: URL
    let gitDirectory: URL
    let commonDirectory: URL
    let gitDescriptor: Int32
    let commonDescriptor: Int32
    let isLinked = true
    private let checkout: Int32
    private let primary: ProjectOpenedRoot
    private let pickerURL: URL
    private let stopScope: @Sendable (URL) -> Void
    private let registry: Int32
    let entry: String
    private let budget: ProjectResourceBudget
    private let slots: ProjectResourceBudget.Reservation
    private let lock = NSLock()
    private var closed = false

    private init(repository: URL, checkout: Int32, primary: ProjectOpenedRoot, pickerURL: URL,
                 stopScope: @escaping @Sendable (URL) -> Void, common: Int32, registry: Int32, admin: Int32, entry: String,
                 budget: ProjectResourceBudget, slots: ProjectResourceBudget.Reservation) {
        self.repository = repository; self.checkout = checkout; self.primary = primary; self.pickerURL = pickerURL
        self.stopScope = stopScope; commonDescriptor = common; self.registry = registry; gitDescriptor = admin
        self.entry = entry; self.budget = budget; self.slots = slots
        commonDirectory = pickerURL.appendingPathComponent(".git", isDirectory: true)
        gitDirectory = commonDirectory.appendingPathComponent("worktrees", isDirectory: true)
            .appendingPathComponent(entry, isDirectory: true)
    }

    static func open(repository: URL, checkout: Int32, primaryURL: URL, budget: ProjectResourceBudget,
                     startScope: @Sendable (URL) -> Bool = { $0.startAccessingSecurityScopedResource() },
                     stopScope: @escaping @Sendable (URL) -> Void = { $0.stopAccessingSecurityScopedResource() })
        throws -> NativeGitRepositoryLayout {
        let rejected = NativeGitRepositoryControls.Failure.linkedWorktreeGitfile
        guard [repository, primaryURL].allSatisfy({ !$0.path.utf8.contains(10) && !$0.path.utf8.contains(13) }) else {
            throw rejected
        }
        let slots = try budget.reserve([.init(.rootScope), .init(.fileDescriptor, 3)])
        guard startScope(primaryURL) else {
            slots.release(); throw rejected
        }
        var owner: ProjectOpenedRoot?
        var handedOff = false
        var common: Int32 = -1, registry: Int32 = -1, admin: Int32 = -1
        do {
            let base = primaryURL.appendingPathComponent(".git/worktrees", isDirectory: true).path + "/"
            let prefix = Data(("gitdir: " + base).utf8)
            let link = try pointer(".git", at: checkout, budget: budget)
            guard link.starts(with: prefix), link.last == 10 else { throw rejected }
            let raw = link.dropFirst(prefix.count).dropLast()
            guard !raw.isEmpty, raw.count <= Int(MAXNAMLEN), !raw.contains(47), !raw.contains(13), !raw.contains(10),
                  let entry = String(data: raw, encoding: .utf8), Data(entry.utf8) == raw,
                  entry != ".", entry != ".." else { throw rejected }
            try NativeGitReadSandbox.validateDirectory(primaryURL)
            let primary = try ProjectSelectedRootOpener().open(primaryURL, budget: budget)
            owner = primary
            guard !primaryURL.path.hasPrefix(repository.path + "/") else { throw rejected }
            common = try directory(".git", at: primary.descriptor)
            registry = try directory("worktrees", at: common)
            admin = try directory(entry, at: registry)
            let root = try ProjectDescriptorIdentity.read(checkout)
            guard root != primary.identity, root.device == primary.identity.device,
                  try ProjectDescriptorIdentity.read(common).device == root.device,
                  try ProjectDescriptorIdentity.read(registry).device == root.device,
                  try ProjectDescriptorIdentity.read(admin).device == root.device else { throw rejected }
            let result = NativeGitRepositoryLayout(repository: repository, checkout: checkout, primary: primary,
                pickerURL: primaryURL, stopScope: stopScope, common: common, registry: registry, admin: admin, entry: entry,
                budget: budget, slots: slots)
            handedOff = true
            try result.revalidate()
            return result
        } catch {
            if !handedOff {
                for fd in [admin, registry, common] where fd >= 0 { close(fd) }
                owner?.close()
                stopScope(primaryURL)
                slots.release()
            }
            throw rejected
        }
    }

    func revalidate() throws {
        try lock.withLock { try validateOpenLayout() }
    }

    private func validateOpenLayout() throws {
        let changed = NativeGitRepositoryControls.Failure.changed
        guard !closed else { throw changed }
        try NativeGitReadSandbox.validateDirectory(repository)
        try NativeGitReadSandbox.validateDirectory(pickerURL)
        guard try Self.namedIdentity(repository) == ProjectDescriptorIdentity.read(checkout),
              try Self.namedIdentity(pickerURL) == primary.identity,
              try Self.linkIdentity(".git", at: primary.descriptor) == ProjectDescriptorIdentity.read(commonDescriptor),
              try Self.linkIdentity("worktrees", at: commonDescriptor) == ProjectDescriptorIdentity.read(registry),
              try Self.linkIdentity(entry, at: registry) == ProjectDescriptorIdentity.read(gitDescriptor),
              try Self.pointer(".git", at: checkout, budget: budget) == Data(("gitdir: " + gitDirectory.path + "\n").utf8),
              try Self.pointer("commondir", at: gitDescriptor, budget: budget) == Data("../..\n".utf8),
              try Self.pointer("gitdir", at: gitDescriptor, budget: budget) ==
                Data((repository.appendingPathComponent(".git").path + "\n").utf8) else { throw changed }
    }

    private static func directory(_ name: String, at parent: Int32) throws -> Int32 {
        let fd = openat(parent, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw NativeGitRepositoryControls.Failure.linkedWorktreeGitfile }
        return fd
    }

    private static func namedIdentity(_ url: URL) throws -> ProjectDescriptorIdentity {
        try linkIdentity(url.path, at: AT_FDCWD)
    }

    private static func linkIdentity(_ name: String, at parent: Int32) throws -> ProjectDescriptorIdentity {
        var info = stat()
        guard fstatat(parent, name, &info, AT_SYMLINK_NOFOLLOW) == 0,
              info.st_mode & S_IFMT == S_IFDIR, info.st_flags & UInt32(SF_DATALESS) == 0 else {
            throw NativeGitRepositoryControls.Failure.changed
        }
        return try ProjectDescriptorIdentity(metadata: info)
    }

    private static func pointer(_ name: String, at parent: Int32, budget: ProjectResourceBudget) throws -> Data {
        let invalid = NativeGitRepositoryControls.Failure.linkedWorktreeGitfile
        let slot = try budget.reserve([.init(.fileDescriptor)])
        defer { slot.release() }
        let fd = openat(parent, name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { throw invalid }
        defer { close(fd) }
        var before = stat(), after = stat(), named = stat()
        guard fstat(fd, &before) == 0, before.st_mode & S_IFMT == S_IFREG, before.st_nlink == 1,
              before.st_size > 0, before.st_size <= 4096, before.st_flags & UInt32(SF_DATALESS) == 0 else { throw invalid }
        let expected = try ProjectContentMetadata(before)
        var data = Data(count: Int(before.st_size))
        let length = data.count
        let count = data.withUnsafeMutableBytes { pread(fd, $0.baseAddress, length, 0) }
        guard count == length, fstat(fd, &after) == 0,
              fstatat(parent, name, &named, AT_SYMLINK_NOFOLLOW) == 0,
              try ProjectContentMetadata(after) == expected,
              try ProjectContentMetadata(named) == expected, !data.contains(0) else { throw invalid }
        return data
    }

    func closeAfterDrain() {
        lock.withLock {
            guard !closed else { return }
            closed = true
            close(gitDescriptor); close(registry); close(commonDescriptor); primary.close()
            stopScope(pickerURL); slots.release()
        }
    }

    deinit { closeAfterDrain() }
}
