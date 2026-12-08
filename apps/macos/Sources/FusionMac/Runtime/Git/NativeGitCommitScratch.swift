import Darwin
import Foundation
import FusionCore

/// Private preparation only; its descriptor tree remains owned until all hook
/// descendants and pipe readers settle. No deinit or pathname recursive removal.
final class NativeGitCommitScratch {
    enum Failure: Error { case invalid, changed, limit, io }
    let storage: NativeGitIndexMutationScratch
    let locations: NativeGitIndexMutationScratch.Locations
    let repository: URL
    private let budget: ProjectResourceBudget
    private var snapshotFD: Int32 = -1
    private var snapshotIdentity: ProjectDescriptorIdentity?
    private var slot: ProjectResourceBudget.Reservation?

    init(budget: ProjectResourceBudget, storage: NativeGitIndexMutationScratch,
         locations: NativeGitIndexMutationScratch.Locations) {
        self.budget = budget; self.storage = storage; self.locations = locations
        repository = locations.home.appendingPathComponent("snapshot", isDirectory: true)
    }

    func prepare(index: Data, head: String, branch: String, objects: URL,
                 check: () throws -> Void) throws {
        try check()
        guard mkdirat(locations.homeDescriptor, "snapshot", 0o700) == 0 else { throw Failure.io }
        slot = try budget.reserve([.init(.fileDescriptor)])
        snapshotFD = openat(locations.homeDescriptor, "snapshot", O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard snapshotFD >= 0 else { throw Failure.io }
        snapshotIdentity = try ProjectDescriptorIdentity.read(snapshotFD)
        for path in [".git", ".git/objects", ".git/objects/info", ".git/objects/pack", ".git/refs", ".git/refs/heads"] {
            try check()
            try FileManager.default.createDirectory(at: repository.appendingPathComponent(path),
                withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        }
        let git = repository.appendingPathComponent(".git")
        try index.write(to: git.appendingPathComponent("index"), options: .withoutOverwriting)
        try Data(("ref: refs/heads/" + branch + "\n").utf8).write(to: git.appendingPathComponent("HEAD"), options: .withoutOverwriting)
        guard NativeGitCommitOperation.validBranch(branch) else { throw Failure.invalid }
        let branchPath = git.appendingPathComponent("refs/heads/" + branch)
        // Every component is validated before native creation; hooks have not run.
        try FileManager.default.createDirectory(at: branchPath.deletingLastPathComponent(),
            withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        if !head.isEmpty {
            try Data((head + "\n").utf8).write(to: branchPath, options: .withoutOverwriting)
        }
        try Data((objects.path + "\n").utf8).write(to: git.appendingPathComponent("objects/info/alternates"), options: .withoutOverwriting)
    }

    func replaceInput(_ bytes: Data) throws -> URL {
        let url = locations.home.appendingPathComponent("commit-input")
        let inputSlot = try budget.reserve([.init(.fileDescriptor)]); defer { inputSlot.release() }
        let fd = openat(locations.homeDescriptor, "commit-input", O_WRONLY | O_CREAT | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw Failure.io }
        defer { close(fd) }
        var value = stat()
        guard fstat(fd, &value) == 0, value.st_mode & S_IFMT == S_IFREG,
              value.st_nlink == 1, value.st_uid == getuid(), value.st_flags == 0 else { throw Failure.changed }
        guard ftruncate(fd, 0) == 0 else { throw Failure.io }
        var offset = 0
        while offset < bytes.count {
            let amount = bytes.withUnsafeBytes { pwrite(fd, $0.baseAddress!.advanced(by: offset), bytes.count - offset, off_t(offset)) }
            guard amount > 0 else { throw Failure.io }; offset += amount
        }
        return url
    }

    /// The private Git process creates only bounded loose tree/commit objects.
    /// Unexpected pack files or object names fail closed before live publication.
    func readHead() throws -> Data {
        try withDirectory([".git"]) { parent in
            let fileSlot = try budget.reserve([.init(.fileDescriptor)]); defer { fileSlot.release() }
            let fd = openat(parent, "HEAD", O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
            guard fd >= 0 else { throw Failure.changed }; defer { close(fd) }
            var value = stat()
            guard fstat(fd, &value) == 0, value.st_mode & S_IFMT == S_IFREG,
                  value.st_nlink == 1, value.st_size >= 0, value.st_size <= 4096 else { throw Failure.changed }
            var bytes = Data(count: Int(value.st_size))
            let count = bytes.withUnsafeMutableBytes { pread(fd, $0.baseAddress, $0.count, 0) }
            guard count == bytes.count else { throw Failure.io }
            return bytes
        }
    }

    func objectIDs() throws -> [String] {
        try withDirectory([".git", "objects"]) { objects in
            var result: [String] = []
            for name in try names(objects) {
                if name == "info" || name == "pack" { continue }
                guard name.utf8.count == 2, name.utf8.allSatisfy(Self.hex) else { throw Failure.invalid }
                let directorySlot = try budget.reserve([.init(.fileDescriptor)]); defer { directorySlot.release() }
                let directory = openat(objects, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
                guard directory >= 0 else { throw Failure.changed }; defer { close(directory) }
                for leaf in try names(directory) {
                    guard leaf.utf8.count == 38, leaf.utf8.allSatisfy(Self.hex), result.count < 20_000 else { throw Failure.limit }
                    var metadata = stat()
                    guard fstatat(directory, leaf, &metadata, AT_SYMLINK_NOFOLLOW) == 0,
                          metadata.st_mode & S_IFMT == S_IFREG, metadata.st_nlink == 1 else { throw Failure.changed }
                    result.append(name + leaf)
                }
            }
            let packSlot = try budget.reserve([.init(.fileDescriptor)]); defer { packSlot.release() }
            let pack = openat(objects, "pack", O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            guard pack >= 0 else { throw Failure.changed }; defer { close(pack) }
            guard try names(pack).isEmpty else { throw Failure.invalid }
            return result.sorted()
        }
    }

    private func withDirectory<T>(_ names: [String], body: (Int32) throws -> T) throws -> T {
        guard snapshotFD >= 0, let snapshotIdentity,
              try ProjectDescriptorIdentity.read(snapshotFD) == snapshotIdentity else { throw Failure.changed }
        try requireLink(parent: locations.homeDescriptor, name: "snapshot", identity: snapshotIdentity)
        let directorySlots = try budget.reserve([.init(.fileDescriptor, names.count)])
        defer { directorySlots.release() }
        var parent = snapshotFD, held: [Int32] = []
        defer { held.reversed().forEach { close($0) } }
        for name in names {
            let fd = openat(parent, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            guard fd >= 0 else { throw Failure.changed }
            held.append(fd); parent = fd
        }
        return try body(parent)
    }

    private func names(_ fd: Int32) throws -> [String] {
        let directorySlot = try budget.reserve([.init(.fileDescriptor)]); defer { directorySlot.release() }
        let duplicate = fcntl(fd, F_DUPFD_CLOEXEC, 3)
        guard duplicate >= 0 else { throw Failure.io }
        guard let stream = fdopendir(duplicate) else { close(duplicate); throw Failure.io }
        defer { closedir(stream) }
        var result: [String] = []
        while let entry = readdir(stream) {
            let name = withUnsafePointer(to: &entry.pointee.d_name) {
                $0.withMemoryRebound(to: CChar.self, capacity: Int(entry.pointee.d_namlen) + 1) { String(cString: $0) }
            }
            if name == "." || name == ".." { continue }
            guard name.utf8.count == Int(entry.pointee.d_namlen), result.count < 20_000 else { throw Failure.limit }
            result.append(name)
        }
        return result.sorted()
    }

    func closeAfterDrain() -> Bool {
        var removed = true
        if snapshotFD >= 0 {
            do {
                guard let snapshotIdentity,
                      try ProjectDescriptorIdentity.read(snapshotFD) == snapshotIdentity else { throw Failure.changed }
                try requireLink(parent: locations.homeDescriptor, name: "snapshot", identity: snapshotIdentity)
                var remaining = 30_000
                try removeChildren(snapshotFD, depth: 0, remaining: &remaining)
                try requireLink(parent: locations.homeDescriptor, name: "snapshot", identity: snapshotIdentity)
                guard unlinkat(locations.homeDescriptor, "snapshot", AT_REMOVEDIR) == 0 else { throw Failure.io }
            } catch { removed = false }
            close(snapshotFD); snapshotFD = -1
        }
        slot?.release(); slot = nil
        var input = stat()
        if fstatat(locations.homeDescriptor, "commit-input", &input, AT_SYMLINK_NOFOLLOW) == 0 {
            if input.st_mode & S_IFMT == S_IFREG, input.st_nlink == 1, input.st_uid == getuid(),
               unlinkat(locations.homeDescriptor, "commit-input", 0) == 0 {} else { removed = false }
        } else if errno != ENOENT { removed = false }
        if storage.closeAfterDrain() != .removed { removed = false }
        return removed
    }

    private func removeChildren(_ parent: Int32, depth: Int, remaining: inout Int) throws {
        guard depth < 32 else { throw Failure.limit }
        let reservation = try budget.reserve([.init(.fileDescriptor)])
        defer { reservation.release() }
        let duplicate = fcntl(parent, F_DUPFD_CLOEXEC, 3)
        guard duplicate >= 0 else { throw Failure.io }
        guard let stream = fdopendir(duplicate) else { close(duplicate); throw Failure.io }
        defer { closedir(stream) }
        while let entry = readdir(stream) {
            let name = withUnsafePointer(to: &entry.pointee.d_name) {
                $0.withMemoryRebound(to: CChar.self, capacity: Int(entry.pointee.d_namlen) + 1) { String(cString: $0) }
            }
            if name == "." || name == ".." { continue }
            guard name.utf8.count == Int(entry.pointee.d_namlen), remaining > 0 else { throw Failure.limit }
            remaining -= 1
            var before = stat()
            guard fstatat(parent, name, &before, AT_SYMLINK_NOFOLLOW) == 0,
                  before.st_uid == getuid(), before.st_flags == 0 else { throw Failure.changed }
            let identity = try ProjectDescriptorIdentity(metadata: before)
            if identity.isDirectory {
                let childSlot = try budget.reserve([.init(.fileDescriptor)])
                defer { childSlot.release() }
                let child = openat(parent, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
                guard child >= 0 else { throw Failure.io }
                defer { close(child) }
                guard try ProjectDescriptorIdentity.read(child) == identity else { throw Failure.changed }
                try removeChildren(child, depth: depth + 1, remaining: &remaining)
                try requireLink(parent: parent, name: name, identity: identity)
                guard unlinkat(parent, name, AT_REMOVEDIR) == 0 else { throw Failure.io }
            } else {
                guard before.st_mode & S_IFMT == S_IFREG, before.st_nlink == 1 else { throw Failure.changed }
                try requireLink(parent: parent, name: name, identity: identity)
                guard unlinkat(parent, name, 0) == 0 else { throw Failure.io }
            }
        }
    }
    private func requireLink(parent: Int32, name: String, identity: ProjectDescriptorIdentity) throws {
        var current = stat()
        guard fstatat(parent, name, &current, AT_SYMLINK_NOFOLLOW) == 0,
              try ProjectDescriptorIdentity(metadata: current) == identity else { throw Failure.changed }
    }
    private static func hex(_ byte: UInt8) -> Bool { (48...57).contains(byte) || (97...102).contains(byte) }
}
