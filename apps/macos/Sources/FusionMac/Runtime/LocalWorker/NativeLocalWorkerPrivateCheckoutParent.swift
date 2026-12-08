import Darwin
import Foundation

/// Fusion-owned parent for disposable Local Worker checkouts. The selected
/// project is never used as a destination; snapshots receive only this retained
/// directory descriptor. Artifacts are intentionally retained for later native
/// recovery rather than deleted by a pathname after a failed admission.
final class NativeLocalWorkerPrivateCheckoutParent: @unchecked Sendable {
    enum Failure: Error, Equatable, Sendable {
        case invalidRoot
        case inaccessible
    }

    static var applicationRoot: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/Fusion/LocalWorker/Checkouts", isDirectory: true)
    }

    let root: URL
    let descriptor: Int32
    private let identity: NativeLocalWorkerTaskSnapshot.Identity

    static func open(root: URL = applicationRoot) throws -> NativeLocalWorkerPrivateCheckoutParent {
        guard root.isFileURL, root.path.hasPrefix("/"), !root.path.utf8.contains(0) else {
            throw Failure.invalidRoot
        }
        var current = Darwin.open("/", O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard current >= 0 else { throw Failure.inaccessible }
        var retained = false
        defer { if !retained { Darwin.close(current) } }

        for component in root.pathComponents.dropFirst() {
            guard !component.isEmpty, component != ".", component != ".." else {
                throw Failure.invalidRoot
            }
            var next = openat(current, component, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            if next < 0, errno == ENOENT {
                guard mkdirat(current, component, 0o700) == 0 || errno == EEXIST else {
                    throw Failure.inaccessible
                }
                next = openat(current, component, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            }
            guard next >= 0 else { throw Failure.inaccessible }
            Darwin.close(current)
            current = next
        }

        var metadata = stat()
        guard fstat(current, &metadata) == 0,
              metadata.st_mode & S_IFMT == S_IFDIR,
              metadata.st_uid == getuid(),
              metadata.st_mode & 0o077 == 0,
              metadata.st_flags == 0 else {
            throw Failure.invalidRoot
        }
        var path = [CChar](repeating: 0, count: Int(MAXPATHLEN))
        guard fcntl(current, F_GETPATH, &path) == 0 else { throw Failure.inaccessible }
        let result = NativeLocalWorkerPrivateCheckoutParent(
            root: URL(fileURLWithPath: String(cString: path), isDirectory: true),
            descriptor: current,
            identity: .init(metadata)
        )
        retained = true
        return result
    }

    private init(root: URL, descriptor: Int32, identity: NativeLocalWorkerTaskSnapshot.Identity) {
        self.root = root
        self.descriptor = descriptor
        self.identity = identity
    }

    func validate() throws {
        var metadata = stat()
        guard fstat(descriptor, &metadata) == 0 else {
            throw Failure.invalidRoot
        }
        let retained = NativeLocalWorkerTaskSnapshot.Identity(metadata)
        let mapped = try NativeLocalWorkerTaskSnapshot.directoryIdentity(root, privateToUser: true)
        guard retained.matchesDirectoryAnchor(identity),
              mapped.matchesDirectoryAnchor(identity),
              metadata.st_mode & S_IFMT == S_IFDIR,
              metadata.st_uid == getuid(),
              metadata.st_mode & 0o077 == 0, metadata.st_nlink >= 1,
              metadata.st_flags == 0 else {
            throw Failure.invalidRoot
        }
    }

    deinit { Darwin.close(descriptor) }
}

/// Retains one exact task checkout below a `NativeLocalWorkerPrivateCheckoutParent`.
/// The durable task snapshot is only an inert witness: this owner reopens its
/// expected child below the already-open private parent and compares both the
/// pathname mapping and the retained descriptor before a process is admitted.
/// A copied or replaced journal/snapshot therefore cannot grant a process a
/// different checkout merely by reusing a task UUID or a former path.
final class NativeLocalWorkerPrivateCheckout: @unchecked Sendable {
    enum Failure: Error, Equatable, Sendable {
        case invalidSnapshot
        case unavailable
        case replaced
    }

    let snapshot: NativeLocalWorkerTaskSnapshot.Snapshot
    let root: URL
    let descriptor: Int32
    private let parent: NativeLocalWorkerPrivateCheckoutParent
    private let deviceRebind: NativeLocalWorkerTaskStore.DeviceRebindAuthorization?

    static func open(parent: NativeLocalWorkerPrivateCheckoutParent,
                     snapshot: NativeLocalWorkerTaskSnapshot.Snapshot,
                     requiresInitialHead: Bool = true,
                     deviceRebind: NativeLocalWorkerTaskStore.DeviceRebindAuthorization? = nil) throws -> NativeLocalWorkerPrivateCheckout {
        try parent.validate()
        let name = Self.name(for: snapshot.taskID)
        let expectedPath = parent.root.appendingPathComponent(name, isDirectory: true)
        guard snapshot.root.standardizedFileURL.path == expectedPath.standardizedFileURL.path else {
            throw Failure.invalidSnapshot
        }
        let descriptor = openat(parent.descriptor, name, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW)
        guard descriptor >= 0 else { throw Failure.unavailable }
        let result = NativeLocalWorkerPrivateCheckout(
            parent: parent,
            snapshot: snapshot,
            root: expectedPath,
            descriptor: descriptor,
            deviceRebind: deviceRebind
        )
        do {
            try result.validate(initialHead: requiresInitialHead)
            return result
        } catch {
            Darwin.close(descriptor)
            throw error
        }
    }

    /// Reopens a previously provisioned task only from its persisted exact
    /// private inode witnesses. This still has no source-project capability;
    /// callers must separately obtain and validate a fresh selection before
    /// admitting any run. The original HEAD is expected to have changed when
    /// the task branch was created, so reopening validates root and `.git`, not
    /// the historical HEAD file identity.
    static func reopen(parent: NativeLocalWorkerPrivateCheckoutParent, taskID: UUID,
                       witness: NativeLocalWorkerTaskStore.WorktreeSnapshot.CheckoutWitness,
                       deviceRebind: NativeLocalWorkerTaskStore.DeviceRebindAuthorization? = nil) throws -> NativeLocalWorkerPrivateCheckout {
        try witness.validate()
        let root = parent.root.appendingPathComponent(name(for: taskID), isDirectory: true)
        let snapshot = NativeLocalWorkerTaskSnapshot.Snapshot(
            taskID: taskID,
            root: root,
            rootIdentity: witness.root,
            gitIdentity: witness.git,
            headIdentity: witness.initialHead
        )
        return try open(parent: parent, snapshot: snapshot, requiresInitialHead: false,
                        deviceRebind: deviceRebind)
    }

    private init(parent: NativeLocalWorkerPrivateCheckoutParent,
                 snapshot: NativeLocalWorkerTaskSnapshot.Snapshot,
                 root: URL, descriptor: Int32,
                 deviceRebind: NativeLocalWorkerTaskStore.DeviceRebindAuthorization?) {
        self.parent = parent
        self.snapshot = snapshot
        self.root = root
        self.descriptor = descriptor
        self.deviceRebind = deviceRebind
    }

    /// The branch creation path requires the copied `HEAD` to remain exact.
    /// Later evidence commands deliberately allow Git to update it, but retain
    /// the private parent, task-root, and `.git` identities.
    func validate(initialHead: Bool = false) throws {
        try parent.validate()
        let name = Self.name(for: snapshot.taskID)
        let current = openat(parent.descriptor, name, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW)
        guard current >= 0 else { throw Failure.replaced }
        defer { Darwin.close(current) }

        var held = stat(), mapped = stat()
        guard fstat(descriptor, &held) == 0,
              fstat(current, &mapped) == 0,
              // A private checkout is writable. Fusion's own recovery folders
              // legitimately change a directory's link count, so bind the
              // writable root by its stable object/security anchor rather than
              // the full bookkeeping identity. The live descriptor and the
              // parent mapping must still agree exactly below.
              try matchesPersistedDirectory(
                NativeLocalWorkerTaskSnapshot.Identity(held), snapshot.rootIdentity,
                descriptor: descriptor
              ),
              try matchesPersistedDirectory(
                NativeLocalWorkerTaskSnapshot.Identity(mapped), snapshot.rootIdentity,
                descriptor: current
              ),
              NativeLocalWorkerTaskSnapshot.Identity(held) == NativeLocalWorkerTaskSnapshot.Identity(mapped),
              held.st_mode & S_IFMT == S_IFDIR,
              held.st_uid == getuid(), held.st_mode & 0o077 == 0, held.st_flags == 0 else {
            throw Failure.replaced
        }

        let gitDescriptor = openat(descriptor, ".git", O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW)
        guard gitDescriptor >= 0 else { throw Failure.replaced }
        defer { Darwin.close(gitDescriptor) }
        var git = stat(), mappedGit = stat()
        guard fstat(gitDescriptor, &git) == 0,
              fstatat(descriptor, ".git", &mappedGit, AT_SYMLINK_NOFOLLOW) == 0,
              try matchesPersistedObject(
                NativeLocalWorkerTaskSnapshot.Identity(git), snapshot.gitIdentity,
                descriptor: gitDescriptor
              ),
              NativeLocalWorkerTaskSnapshot.Identity(git) == NativeLocalWorkerTaskSnapshot.Identity(mappedGit),
              git.st_mode & S_IFMT == S_IFDIR,
              git.st_uid == getuid(), git.st_mode & 0o077 == 0, git.st_flags == 0 else {
            throw Failure.replaced
        }
        guard initialHead else { return }
        var head = stat()
        guard fstatat(gitDescriptor, "HEAD", &head, AT_SYMLINK_NOFOLLOW) == 0,
              NativeLocalWorkerTaskSnapshot.Identity(head) == snapshot.headIdentity,
              head.st_mode & S_IFMT == S_IFREG,
              head.st_uid == getuid(), head.st_nlink == 1, head.st_flags == 0 else {
            throw Failure.replaced
        }
    }

    private static func name(for taskID: UUID) -> String {
        "task-" + taskID.uuidString.lowercased()
    }

    private func matchesPersistedDirectory(
        _ current: NativeLocalWorkerTaskSnapshot.Identity,
        _ persisted: NativeLocalWorkerTaskSnapshot.Identity,
        descriptor: Int32
    ) throws -> Bool {
        if current.matchesDirectoryAnchor(persisted) { return true }
        guard let deviceRebind,
              persisted.device == deviceRebind.priorDevice,
              current.inode == persisted.inode,
              current.generation == persisted.generation,
              current.mode == persisted.mode,
              current.owner == persisted.owner,
              current.flags == persisted.flags else { return false }
        return try NativeLocalWorkerVolumeIdentity.read(from: descriptor)
            == deviceRebind.currentHomeVolumeUUID
    }

    private func matchesPersistedObject(
        _ current: NativeLocalWorkerTaskSnapshot.Identity,
        _ persisted: NativeLocalWorkerTaskSnapshot.Identity,
        descriptor: Int32
    ) throws -> Bool {
        try matchesPersistedDirectory(current, persisted, descriptor: descriptor) &&
            current.links == persisted.links
    }

    deinit { Darwin.close(descriptor) }
}
