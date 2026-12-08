import Darwin
import Foundation

/// Owns an exact private scratch tree for trusted Local Worker Git discovery and evidence capture.
/// It is removed only descriptor-relatively after every retained child is physically settled.
final class NativeLocalWorkerGitScratch: @unchecked Sendable {
    enum Failure: Error { case unavailable, cleanupIncomplete }

    let root: URL
    let locator: URL
    let home: URL
    let locatorDescriptor: Int32
    private let rootDescriptor: Int32
    private let tmpDescriptor: Int32
    private let rootName: String
    private let rootIdentity: NativeLocalWorkerTaskSnapshot.Identity

    init() throws {
        let tmp = URL(fileURLWithPath: "/private/tmp", isDirectory: true)
        let parent = Darwin.open(tmp.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard parent >= 0 else { throw Failure.unavailable }
        var retainedParent = false
        defer { if !retainedParent { Darwin.close(parent) } }

        var template = Array("/private/tmp/FusionLocalWorker-XXXXXXXX".utf8CString)
        guard mkdtemp(&template) != nil else { throw Failure.unavailable }
        let value = URL(fileURLWithPath: String(cString: template), isDirectory: true)
        let name = value.lastPathComponent
        guard !name.isEmpty, chmod(value.path, 0o700) == 0 else {
            _ = unlinkat(parent, name, AT_REMOVEDIR)
            throw Failure.unavailable
        }
        let descriptor = openat(parent, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard descriptor >= 0 else {
            _ = unlinkat(parent, name, AT_REMOVEDIR)
            throw Failure.unavailable
        }
        var retainedRoot = false
        defer { if !retainedRoot { Darwin.close(descriptor) } }
        let identity = try NativeLocalWorkerTaskSnapshot.directoryIdentity(value, privateToUser: true)
        guard mkdirat(descriptor, "locator", 0o700) == 0,
              mkdirat(descriptor, "home", 0o700) == 0 else {
            _ = unlinkat(descriptor, "home", AT_REMOVEDIR)
            _ = unlinkat(descriptor, "locator", AT_REMOVEDIR)
            _ = unlinkat(parent, name, AT_REMOVEDIR)
            throw Failure.unavailable
        }
        let locatorDescriptor = openat(descriptor, "locator", O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard locatorDescriptor >= 0 else {
            _ = unlinkat(descriptor, "home", AT_REMOVEDIR)
            _ = unlinkat(descriptor, "locator", AT_REMOVEDIR)
            _ = unlinkat(parent, name, AT_REMOVEDIR)
            throw Failure.unavailable
        }

        root = value
        locator = value.appendingPathComponent("locator", isDirectory: true)
        home = value.appendingPathComponent("home", isDirectory: true)
        tmpDescriptor = parent
        rootDescriptor = descriptor
        self.locatorDescriptor = locatorDescriptor
        rootName = name
        rootIdentity = identity
        retainedParent = true
        retainedRoot = true
    }

    func remove() throws {
        try validateRoot()
        for path in [
            "capability-repository/.git/config",
            "capability-repository/.git/HEAD",
            "capability-repository/probe.txt",
        ] {
            try removeFixed(path, directory: false, base: locatorDescriptor)
        }
        for path in [
            "capability-repository/.git/objects",
            "capability-repository/.git/refs",
            "capability-repository/.git",
            "capability-repository",
            "capability-home",
        ] {
            try removeFixed(path, directory: true, base: locatorDescriptor)
        }
        guard unlinkat(rootDescriptor, "home", AT_REMOVEDIR) == 0 || errno == ENOENT,
              unlinkat(rootDescriptor, "locator", AT_REMOVEDIR) == 0 || errno == ENOENT else {
            throw Failure.cleanupIncomplete
        }
        try validateRoot()
        guard unlinkat(tmpDescriptor, rootName, AT_REMOVEDIR) == 0 else {
            throw Failure.cleanupIncomplete
        }
    }

    private func validateRoot() throws {
        var held = stat(), mapped = stat()
        guard fstat(rootDescriptor, &held) == 0,
              fstatat(tmpDescriptor, rootName, &mapped, AT_SYMLINK_NOFOLLOW) == 0,
              NativeLocalWorkerTaskSnapshot.Identity(held).matchesDirectoryAnchor(rootIdentity),
              NativeLocalWorkerTaskSnapshot.Identity(mapped).matchesDirectoryAnchor(rootIdentity),
              try NativeLocalWorkerTaskSnapshot.directoryIdentity(root, privateToUser: true).matchesDirectoryAnchor(rootIdentity) else {
            throw Failure.cleanupIncomplete
        }
    }

    private func removeFixed(_ path: String, directory: Bool, base: Int32) throws {
        let components = path.split(separator: "/").map(String.init)
        guard let name = components.last else { throw Failure.cleanupIncomplete }
        var parent = fcntl(base, F_DUPFD_CLOEXEC, 3)
        guard parent >= 3 else { throw Failure.cleanupIncomplete }
        defer { Darwin.close(parent) }
        for component in components.dropLast() {
            let next = openat(parent, component, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            if next < 0 {
                if errno == ENOENT { return }
                throw Failure.cleanupIncomplete
            }
            Darwin.close(parent)
            parent = next
        }
        var metadata = stat()
        if fstatat(parent, name, &metadata, AT_SYMLINK_NOFOLLOW) != 0 {
            if errno == ENOENT { return }
            throw Failure.cleanupIncomplete
        }
        guard metadata.st_uid == getuid(),
              metadata.st_mode & S_IFMT == (directory ? S_IFDIR : S_IFREG),
              directory || metadata.st_nlink == 1,
              unlinkat(parent, name, directory ? AT_REMOVEDIR : 0) == 0 else {
            throw Failure.cleanupIncomplete
        }
    }

    deinit {
        Darwin.close(locatorDescriptor)
        Darwin.close(rootDescriptor)
        Darwin.close(tmpDescriptor)
    }
}
