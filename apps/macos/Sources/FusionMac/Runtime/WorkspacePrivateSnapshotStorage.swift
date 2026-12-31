import Darwin
import Foundation
import FusionCore

/// Closed private snapshot namespace. Names and byte bounds never come from persisted paths.
enum WorkspaceSnapshotName: Equatable, Sendable {
    case presentation, drafts, agentTabs, damaged(UUID), composerAttachments(UUID)
    var value: String {
        switch self {
        case .presentation: "workspace-presentation.json"
        case .drafts: "workspace-drafts.json"
        case .agentTabs: "workspace-agent-tabs.json"
        case .damaged(let id): "workspace-presentation-damaged-\(id.uuidString.lowercased()).json"
        case .composerAttachments(let id): "workspace-composer-attachments-\(id.uuidString.lowercased()).snapshot"
        }
    }
    var maximumBytes: Int {
        if case .composerAttachments = self { return 2 * 1_024 * 1_024 }
        if case .agentTabs = self { return 512 * 1_024 }
        return WorkspacePresentationDocument.maximumBytes
    }

    static func composerAttachmentID(_ name: String) -> UUID? {
        let prefix = "workspace-composer-attachments-", suffix = ".snapshot"
        guard name.hasPrefix(prefix), name.hasSuffix(suffix),
              let id = UUID(uuidString: String(name.dropFirst(prefix.count).dropLast(suffix.count))),
              composerAttachments(id).value == name else { return nil }
        return id
    }
}

struct WorkspacePrivateSnapshotStorage: Sendable {
    enum Checkpoint: Sendable { case coordinationMissing, temporarySynced, renamed, directorySynced }
    let rootURL: URL
    let budget: ProjectResourceBudget
    let checkpoint: @Sendable (Checkpoint) throws -> Void
    private let lockName = ".workspace-presentation.lock"

    func transaction<T>(create: Bool,
        _ body: (PresentationDescriptor?, PresentationDescriptor?) throws -> T) throws -> T {
        try Task.checkCancellation()
        guard let directory = try openRoot(create: create) else { return try body(nil, nil) }
        defer { directory.close() }
        guard let lock = try openLock(directory.fd, create: create) else { return try body(nil, nil) }
        defer { lock.close() }
        let clock = ContinuousClock(), deadline = ContinuousClock.now + .seconds(2)
        while flock(lock.fd, LOCK_EX | LOCK_NB) != 0 {
            let failure = errno
            try Task.checkCancellation()
            guard failure == EWOULDBLOCK || failure == EINTR else { throw WorkspacePresentationStorageError.unavailable }
            guard clock.now < deadline else { throw WorkspacePresentationStorageError.lockTimedOut }
            usleep(10_000)
        }
        defer { _ = flock(lock.fd, LOCK_UN) }
        try Task.checkCancellation()
        try validateBinding(directory: directory, lock: lock)
        return try body(directory, lock)
    }

    func read(_ name: WorkspaceSnapshotName, directory: PresentationDescriptor?) throws -> Data? {
        guard let directory, let file = try openFile(directory.fd, name.value, flags: O_RDONLY, absentAllowed: true) else { return nil }
        defer { file.close() }
        try validateFile(file.fd, maximumBytes: name.maximumBytes)
        var before = stat()
        guard fstat(file.fd, &before) == 0 else { throw WorkspacePresentationStorageError.unsafeStorage }
        var data = Data(), buffer = [UInt8](repeating: 0, count: 8192)
        while true {
            try Task.checkCancellation()
            let count = Darwin.read(file.fd, &buffer, buffer.count)
            if count < 0 && errno == EINTR { continue }
            guard count >= 0 else { throw WorkspacePresentationStorageError.unavailable }
            if count == 0 { break }
            guard count <= name.maximumBytes - data.count else { throw WorkspacePresentationStorageError.unsafeStorage }
            data.append(contentsOf: buffer.prefix(count))
        }
        var after = stat(), named = stat()
        guard fstat(file.fd, &after) == 0,
              fstatat(directory.fd, name.value, &named, AT_SYMLINK_NOFOLLOW) == 0,
              sameFile(before, after), sameFile(after, named), data.count == after.st_size else {
            throw WorkspacePresentationStorageError.unsafeStorage
        }
        try validateFile(file.fd, maximumBytes: name.maximumBytes)
        return data
    }

    func commit(_ data: Data, to target: WorkspaceSnapshotName, prior: Data?,
                directory: PresentationDescriptor, lock: PresentationDescriptor,
                revalidate: () throws -> Void = {}) throws {
        guard data.count <= target.maximumBytes else { throw WorkspacePresentationStorageError.unsafeStorage }
        let temporary = ".workspace-presentation-\(UUID().uuidString).tmp"
        guard let file = try openFile(directory.fd, temporary, flags: O_WRONLY | O_CREAT | O_EXCL, absentAllowed: false) else {
            throw WorkspacePresentationStorageError.unavailable
        }
        defer { file.close(); _ = unlinkat(directory.fd, temporary, 0) }
        guard fchmod(file.fd, mode_t(0o600)) == 0 else { throw WorkspacePresentationStorageError.unavailable }
        try validateFile(file.fd, maximumBytes: target.maximumBytes)
        try data.withUnsafeBytes { raw in
            var offset = 0
            while offset < raw.count {
                try Task.checkCancellation()
                let count = Darwin.write(file.fd, raw.baseAddress!.advanced(by: offset), raw.count - offset)
                if count < 0 && errno == EINTR { continue }
                guard count > 0 else { throw WorkspacePresentationStorageError.unavailable }
                offset += count
            }
        }
        guard fsync(file.fd) == 0 else { throw WorkspacePresentationStorageError.unavailable }
        try checkpoint(.temporarySynced)
        try Task.checkCancellation()
        try validateBinding(directory: directory, lock: lock)
        try revalidate()
        guard try read(target, directory: directory) == prior else { throw WorkspacePresentationStorageError.unavailable }
        var held = stat(), named = stat()
        guard fstat(file.fd, &held) == 0,
              fstatat(directory.fd, temporary, &named, AT_SYMLINK_NOFOLLOW) == 0,
              sameFile(held, named) else { throw WorkspacePresentationStorageError.unsafeStorage }
        // A new snapshot or damage backup must never displace another entry.
        let result = prior == nil
            ? renameatx_np(directory.fd, temporary, directory.fd, target.value, UInt32(RENAME_EXCL))
            : renameat(directory.fd, temporary, directory.fd, target.value)
        guard result == 0 else { throw WorkspacePresentationStorageError.unavailable }
        do {
            try checkpoint(.renamed)
            try synchronize(directory: directory, lock: lock)
            guard try read(target, directory: directory) == data else { throw WorkspacePresentationStorageError.commitUncertain }
        } catch { throw WorkspacePresentationStorageError.commitUncertain }
    }

    func synchronize(directory: PresentationDescriptor, lock: PresentationDescriptor) throws {
        try validateBinding(directory: directory, lock: lock)
        guard fsync(directory.fd) == 0 else { throw WorkspacePresentationStorageError.commitUncertain }
        try checkpoint(.directorySynced)
        try validateBinding(directory: directory, lock: lock)
    }

    /// Best-effort garbage collection is called only after both reference documents
    /// are verified. A noncanonical name or unsafe entry is never removed.
    func pruneComposerAttachments(keeping retained: Set<UUID>, directory: PresentationDescriptor,
        lock: PresentationDescriptor) throws {
        var removed = false
        try enumerate(directory.fd) { name in
            guard let id = WorkspaceSnapshotName.composerAttachmentID(name), !retained.contains(id) else { return }
            try Task.checkCancellation()
            try validateBinding(directory: directory, lock: lock)
            guard let file = try? openFile(directory.fd, name, flags: O_RDONLY, absentAllowed: true) else { return }
            defer { file.close() }
            guard (try? validateFile(file.fd, maximumBytes: WorkspaceSnapshotName.composerAttachments(id).maximumBytes)) != nil else { return }
            var held = stat(), named = stat()
            guard fstat(file.fd, &held) == 0,
                  fstatat(directory.fd, name, &named, AT_SYMLINK_NOFOLLOW) == 0,
                  sameFile(held, named) else { return }
            guard unlinkat(directory.fd, name, 0) == 0 else { throw WorkspacePresentationStorageError.unavailable }
            removed = true
        }
        if removed { try synchronize(directory: directory, lock: lock) }
    }

    private func hasKnownState(_ directory: Int32) throws -> Bool {
        var found = false
        try enumerate(directory) { name in
            if name == WorkspaceSnapshotName.presentation.value || name == WorkspaceSnapshotName.drafts.value ||
                name == WorkspaceSnapshotName.agentTabs.value ||
                name.hasPrefix("workspace-presentation-damaged-") || name.hasPrefix(".workspace-presentation-") ||
                WorkspaceSnapshotName.composerAttachmentID(name) != nil { found = true }
        }
        return found
    }

    private func enumerate(_ directory: Int32, body: (String) throws -> Void) throws {
        let slot = try budget.reserve([.init(.fileDescriptor)])
        let fd = openat(directory, ".", O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { slot.release(); throw WorkspacePresentationStorageError.unavailable }
        guard let stream = fdopendir(fd) else { Darwin.close(fd); slot.release(); throw WorkspacePresentationStorageError.unavailable }
        defer { closedir(stream); slot.release() }
        while true {
            try Task.checkCancellation()
            errno = 0
            guard let entry = readdir(stream) else {
                guard errno == 0 else { throw WorkspacePresentationStorageError.unavailable }; break
            }
            let name = withUnsafePointer(to: &entry.pointee.d_name) { pointer in
                pointer.withMemoryRebound(to: CChar.self, capacity: Int(entry.pointee.d_namlen) + 1) { String(cString: $0) }
            }
            try body(name)
        }
    }

    private func sameFile(_ a: stat, _ b: stat) -> Bool {
        a.st_dev == b.st_dev && a.st_ino == b.st_ino && a.st_size == b.st_size &&
            a.st_uid == b.st_uid && a.st_mode == b.st_mode && a.st_nlink == b.st_nlink &&
            a.st_mtimespec.tv_sec == b.st_mtimespec.tv_sec && a.st_mtimespec.tv_nsec == b.st_mtimespec.tv_nsec &&
            a.st_ctimespec.tv_sec == b.st_ctimespec.tv_sec && a.st_ctimespec.tv_nsec == b.st_ctimespec.tv_nsec
    }

    private func openLock(_ directory: Int32, create: Bool) throws -> PresentationDescriptor? {
        var file = try openFile(directory, lockName, flags: O_RDWR, absentAllowed: true)
        if file == nil {
            try checkpoint(.coordinationMissing)
            if try hasKnownState(directory) {
                file = try openFile(directory, lockName, flags: O_RDWR, absentAllowed: true)
                guard file != nil else { throw WorkspacePresentationStorageError.unsafeStorage }
            } else if create {
                do { file = try openFile(directory, lockName, flags: O_RDWR | O_CREAT | O_EXCL, absentAllowed: false) }
                catch PresentationOpenError.alreadyExists {
                    file = try openFile(directory, lockName, flags: O_RDWR, absentAllowed: false)
                }
            }
        }
        if let file {
            do { try validateFile(file.fd, maximumBytes: 0) } catch { file.close(); throw error }
        }
        return file
    }

    /// Reopening the no-follow namespace also detects a renamed leaf or replaced
    /// coordination file. Cooperating writers always hold this exact lock.
    func validateBinding(directory: PresentationDescriptor, lock: PresentationDescriptor) throws {
        guard let current = try openRoot(create: false) else { throw WorkspacePresentationStorageError.unsafeStorage }
        defer { current.close() }
        var held = stat(), named = stat(), heldLock = stat(), namedLock = stat()
        guard fstat(directory.fd, &held) == 0, fstat(current.fd, &named) == 0,
              held.st_dev == named.st_dev, held.st_ino == named.st_ino,
              fstat(lock.fd, &heldLock) == 0,
              fstatat(current.fd, lockName, &namedLock, AT_SYMLINK_NOFOLLOW) == 0,
              heldLock.st_dev == namedLock.st_dev, heldLock.st_ino == namedLock.st_ino else {
            throw WorkspacePresentationStorageError.unsafeStorage
        }
        try validateFile(lock.fd, maximumBytes: 0)
    }

    private func validateFile(_ fd: Int32, maximumBytes: Int) throws {
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
              info.st_uid == geteuid(), info.st_nlink == 1, info.st_mode & 0o7777 == 0o600,
              info.st_size >= 0, info.st_size <= maximumBytes else {
            throw WorkspacePresentationStorageError.unsafeStorage
        }
    }

    private func openFile(_ directory: Int32, _ name: String, flags: Int32,
                          absentAllowed: Bool) throws -> PresentationDescriptor? {
        let slot = try budget.reserve([.init(.fileDescriptor)])
        let fd = openat(directory, name, flags | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK, mode_t(0o600))
        guard fd >= 0 else {
            let failure = errno; slot.release()
            if absentAllowed && failure == ENOENT { return nil }
            if flags & O_EXCL != 0 && failure == EEXIST { throw PresentationOpenError.alreadyExists }
            throw WorkspacePresentationStorageError.unavailable
        }
        return PresentationDescriptor(fd: fd, slot: slot)
    }

    private func openRoot(create: Bool) throws -> PresentationDescriptor? {
        guard rootURL.isFileURL, (rootURL.host ?? "").isEmpty, rootURL.query == nil, rootURL.fragment == nil,
              rootURL.path.hasPrefix("/"), rootURL.path.utf8.count <= ProjectLimits.maximumRelativePathBytes else {
            throw WorkspacePresentationStorageError.unsafeStorage
        }
        let components = rootURL.path.split(separator: "/").map(String.init)
        guard components.count >= 2, components.count <= ProjectLimits.maximumPathDepth,
              !components.contains("."), !components.contains(".."),
              components.allSatisfy({ !$0.contains("\0") }) else { throw WorkspacePresentationStorageError.unsafeStorage }
        var directory = try openDirectory(parent: AT_FDCWD, name: "/")
        do {
            for (index, component) in components.enumerated() {
                let leaf = index == components.count - 1
                let next: PresentationDescriptor
                do { next = try openDirectory(parent: directory.fd, name: component) }
                catch PresentationOpenError.missing where leaf {
                    if !create { directory.close(); return nil }
                    guard mkdirat(directory.fd, component, mode_t(0o700)) == 0 || errno == EEXIST else {
                        throw WorkspacePresentationStorageError.unavailable
                    }
                    // Persist the newly created directory entry as well as its
                    // eventual contents. Parent paths are never created here.
                    guard fsync(directory.fd) == 0 else { throw WorkspacePresentationStorageError.unavailable }
                    next = try openDirectory(parent: directory.fd, name: component)
                }
                directory.close(); directory = next
                if leaf {
                    var info = stat()
                    guard fstat(directory.fd, &info) == 0, info.st_uid == geteuid(),
                          info.st_mode & 0o7777 == 0o700 else { throw WorkspacePresentationStorageError.unsafeStorage }
                }
            }
            return directory
        } catch { directory.close(); throw error }
    }

    private func openDirectory(parent: Int32, name: String) throws -> PresentationDescriptor {
        let slot = try budget.reserve([.init(.fileDescriptor)])
        let fd = openat(parent, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else {
            let failure = errno; slot.release()
            if failure == ENOENT { throw PresentationOpenError.missing }
            throw WorkspacePresentationStorageError.unavailable
        }
        return PresentationDescriptor(fd: fd, slot: slot)
    }
}

private enum PresentationOpenError: Error { case missing, alreadyExists }

final class PresentationDescriptor {
    let fd: Int32
    private let slot: ProjectResourceBudget.Reservation
    private var closed = false
    init(fd: Int32, slot: ProjectResourceBudget.Reservation) { self.fd = fd; self.slot = slot }
    func close() { if !closed { closed = true; Darwin.close(fd); slot.release() } }
    deinit { close() }
}
