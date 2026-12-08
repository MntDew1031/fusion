import Darwin
import Foundation
import FusionCore

/// Deliberately separate from hosted account metadata. Every project-owned open
/// reserves a shared descriptor slot before entering the kernel.
struct ProjectGrantStorageFiles: Sendable {
    private let rootURL: URL
    private let creatableSuffixCount: Int
    private let budget: ProjectResourceBudget
    private let commitCheckpoint: @Sendable (ProjectGrantStorageCheckpoint) throws -> Void
    private let fileName = "grants.json"

    init(rootURL: URL?, budget: ProjectResourceBudget,
         commitCheckpoint: @escaping @Sendable (ProjectGrantStorageCheckpoint) throws -> Void) {
        self.rootURL = rootURL ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("com.obsidian-raven.fusion.mac.dev", isDirectory: true)
            .appendingPathComponent("projects", isDirectory: true)
        creatableSuffixCount = rootURL == nil ? 2 : 1
        self.budget = budget; self.commitCheckpoint = commitCheckpoint
    }

    func transaction<T>(create: Bool, _ body: (ProjectGrantDocument?) throws -> (T, ProjectGrantDocument?)) throws -> T {
        try Task.checkCancellation()
        guard let directory = try openRoot(create: create) else { return try body(nil).0 }
        defer { directory.close() }
        guard let lock = try openLock(directory.fd, create: create) else {
            // openLock observed both coordination and document absent. This is
            // a valid absent snapshot even if a writer creates them immediately after.
            return try body(nil).0
        }
        defer { lock.close() }
        let deadline = ProcessInfo.processInfo.systemUptime + 2
        while flock(lock.fd, LOCK_EX | LOCK_NB) != 0 {
            try Task.checkCancellation()
            guard errno == EWOULDBLOCK || errno == EINTR else { throw ProjectGrantStorageError.unavailable }
            guard ProcessInfo.processInfo.systemUptime < deadline else { throw ProjectGrantStorageError.lockTimeout }
            usleep(10_000)
        }
        defer { _ = flock(lock.fd, LOCK_UN) }
        try Task.checkCancellation()
        let document = try read(directory.fd)
        let (result, replacement) = try body(document)
        if let replacement { try commit(replacement, directory: directory.fd) }
        return result
    }

    private func read(_ directory: Int32) throws -> ProjectGrantDocument? {
        guard let file = try openFile(directory, fileName, flags: O_RDONLY, absentAllowed: true) else { return nil }
        defer { file.close() }
        try validateFile(file.fd)
        var data = Data(), buffer = [UInt8](repeating: 0, count: 8192)
        while true {
            try Task.checkCancellation()
            let count = Darwin.read(file.fd, &buffer, buffer.count)
            if count < 0 && errno == EINTR { continue }
            guard count >= 0 else { throw ProjectGrantStorageError.unavailable }
            if count == 0 { break }
            guard count <= ProjectLimits.maximumDocumentBytes - data.count else { throw ProjectError.documentByteLimit }
            data.append(contentsOf: buffer.prefix(count))
        }
        return try ProjectGrantDocument.decode(data)
    }

    private func commit(_ document: ProjectGrantDocument, directory: Int32) throws {
        let data = try document.encoded()
        let name = ".grants-\(UUID().uuidString).tmp"
        let file = try openFile(directory, name, flags: O_WRONLY | O_CREAT | O_EXCL, absentAllowed: false)!
        defer { file.close(); _ = unlinkat(directory, name, 0) }
        guard fchmod(file.fd, mode_t(0o600)) == 0 else { throw ProjectGrantStorageError.unavailable }
        try validateFile(file.fd)
        try data.withUnsafeBytes { raw in
            var offset = 0
            while offset < raw.count {
                try Task.checkCancellation()
                let count = Darwin.write(file.fd, raw.baseAddress!.advanced(by: offset), raw.count - offset)
                if count < 0 && errno == EINTR { continue }
                guard count > 0 else { throw ProjectGrantStorageError.unavailable }
                offset += count
            }
        }
        guard fsync(file.fd) == 0 else { throw ProjectGrantStorageError.unavailable }
        try commitCheckpoint(.temporarySynced)
        try Task.checkCancellation()
        guard renameat(directory, name, directory, fileName) == 0 else { throw ProjectGrantStorageError.unavailable }
        do {
            try commitCheckpoint(.renamed)
            guard fsync(directory) == 0 else { throw ProjectGrantStorageError.commitUncertain }
            try commitCheckpoint(.directorySynced)
        } catch { throw ProjectGrantStorageError.commitUncertain }
    }

    private func openLock(_ directory: Int32, create: Bool) throws -> ProjectStorageDescriptor? {
        var file = try openFile(directory, ".grants.lock", flags: O_RDWR, absentAllowed: true)
        if file == nil {
            try commitCheckpoint(.coordinationMissing)
            var info = stat()
            if fstatat(directory, fileName, &info, AT_SYMLINK_NOFOLLOW) == 0 {
                // A first writer may have created its lock and committed since
                // our initial miss. Retry that lock, but never repair a missing one.
                file = try openFile(directory, ".grants.lock", flags: O_RDWR, absentAllowed: true)
                guard file != nil else { throw ProjectGrantStorageError.unsafeMetadata }
            } else {
                guard errno == ENOENT else { throw ProjectGrantStorageError.unsafeMetadata }
                if create {
                    do { file = try openFile(directory, ".grants.lock", flags: O_RDWR | O_CREAT | O_EXCL, absentAllowed: false) }
                    catch ProjectStorageOpenError.alreadyExists {
                        file = try openFile(directory, ".grants.lock", flags: O_RDWR, absentAllowed: false)
                    }
                }
            }
        }
        if let file {
            do { try validateFile(file.fd) } catch { file.close(); throw error }
        }
        return file
    }

    private func openFile(_ directory: Int32, _ name: String, flags: Int32, absentAllowed: Bool) throws -> ProjectStorageDescriptor? {
        let slot = try budget.reserve([.init(.fileDescriptor)])
        let fd = openat(directory, name, flags | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK, mode_t(0o600))
        guard fd >= 0 else {
            let savedErrno = errno
            slot.release()
            if absentAllowed && savedErrno == ENOENT { return nil }
            if flags & O_EXCL != 0 && savedErrno == EEXIST { throw ProjectStorageOpenError.alreadyExists }
            throw ProjectGrantStorageError.unavailable
        }
        return ProjectStorageDescriptor(fd: fd, slot: slot)
    }

    private func validateFile(_ fd: Int32) throws {
        var info = stat()
        guard fstat(fd, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG, info.st_uid == geteuid(),
              info.st_nlink == 1, info.st_mode & 0o7777 == 0o600 else { throw ProjectGrantStorageError.unsafeMetadata }
        guard info.st_size >= 0, info.st_size <= ProjectLimits.maximumDocumentBytes else { throw ProjectError.documentByteLimit }
    }

    private func openRoot(create: Bool) throws -> ProjectStorageDescriptor? {
        guard rootURL.isFileURL, rootURL.host == nil || rootURL.host == "", rootURL.query == nil, rootURL.fragment == nil,
              rootURL.path.hasPrefix("/"), rootURL.path.utf8.count <= ProjectLimits.maximumRelativePathBytes else {
            throw ProjectGrantStorageError.unsafeMetadata
        }
        let components = rootURL.path.split(separator: "/").map(String.init)
        guard components.count >= 2, components.count <= ProjectLimits.maximumPathDepth,
              !components.contains("."), !components.contains(".."),
              components.allSatisfy({ !$0.contains("\0") }) else { throw ProjectGrantStorageError.unsafeMetadata }
        var directory = try openDirectory(parent: AT_FDCWD, name: "/")
        do {
            for (index, component) in components.enumerated() {
                let owned = index >= components.count - creatableSuffixCount
                var next: ProjectStorageDescriptor
                do { next = try openDirectory(parent: directory.fd, name: component) }
                catch ProjectStorageOpenError.missing where owned {
                    if !create { directory.close(); return nil }
                    guard mkdirat(directory.fd, component, mode_t(0o700)) == 0 || errno == EEXIST else {
                        throw ProjectGrantStorageError.unavailable
                    }
                    next = try openDirectory(parent: directory.fd, name: component)
                }
                directory.close(); directory = next
                if owned {
                    var info = stat()
                    guard fstat(directory.fd, &info) == 0, info.st_uid == geteuid(), info.st_mode & 0o7777 == 0o700 else {
                        throw ProjectGrantStorageError.unsafeMetadata
                    }
                }
            }
            return directory
        } catch ProjectStorageOpenError.missing { directory.close(); throw ProjectGrantStorageError.unavailable }
        catch { directory.close(); throw error }
    }

    private func openDirectory(parent: Int32, name: String) throws -> ProjectStorageDescriptor {
        let slot = try budget.reserve([.init(.fileDescriptor)])
        let fd = openat(parent, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else {
            let savedErrno = errno; slot.release()
            if savedErrno == ENOENT { throw ProjectStorageOpenError.missing }
            throw ProjectGrantStorageError.unavailable
        }
        return ProjectStorageDescriptor(fd: fd, slot: slot)
    }
}

private enum ProjectStorageOpenError: Error { case missing, alreadyExists }

private final class ProjectStorageDescriptor {
    let fd: Int32
    private let slot: ProjectResourceBudget.Reservation
    private var closed = false
    init(fd: Int32, slot: ProjectResourceBudget.Reservation) { self.fd = fd; self.slot = slot }
    func close() { if !closed { closed = true; Darwin.close(fd); slot.release() } }
    deinit { close() }
}
