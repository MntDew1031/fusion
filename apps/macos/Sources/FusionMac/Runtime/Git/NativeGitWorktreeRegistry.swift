import CryptoKit
import Darwin
import Foundation
import FusionCore

/// Observes only metadata beneath the already-authorized main `.git` directory.
/// Administrative gitdir strings are hashed but never opened as authority.
enum NativeGitWorktreeRegistry {
    enum Failure: Error { case unsupported, changed, tooLarge }

    static func capture(git: Int32, budget: ProjectResourceBudget, excluding: String? = nil,
                        check: () throws -> Void) throws -> Data? {
        var named = stat()
        guard fstatat(git, "worktrees", &named, AT_SYMLINK_NOFOLLOW) == 0 else {
            if errno == ENOENT { return nil }
            throw Failure.changed
        }
        guard named.st_mode & S_IFMT == S_IFDIR else { throw Failure.unsupported }
        var hash = SHA256(), total = 0, count = 0
        try visit(parent: git, name: "worktrees", depth: 0, budget: budget, hash: &hash,
                  total: &total, count: &count, excluding: excluding, check: check)
        return Data(hash.finalize())
    }

    private static func visit(parent: Int32, name: String, depth: Int,
                              budget: ProjectResourceBudget, hash: inout SHA256,
                              total: inout Int, count: inout Int, excluding: String?,
                              check: () throws -> Void) throws {
        try check(); count += 1
        guard depth <= 4, count <= 16_384 else { throw Failure.tooLarge }
        var named = stat()
        guard fstatat(parent, name, &named, AT_SYMLINK_NOFOLLOW) == 0 else { throw Failure.changed }
        let original = try ProjectContentMetadata(named)
        guard original.flags & UInt32(SF_DATALESS) == 0 else { throw Failure.unsupported }
        let isDirectory = original.identity.isDirectory
        guard isDirectory || (original.identity.fileType == S_IFREG && original.linkCount == 1),
              depth < 2 || (name != "config.worktree" && name != "objects"),
              depth < 2 || name != "refs" || (depth == 2 && isDirectory) else { throw Failure.unsupported }
        let reservation = try budget.reserve([.init(.fileDescriptor)])
        defer { reservation.release() }
        let fd = openat(parent, name, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK | (isDirectory ? O_DIRECTORY : 0))
        guard fd >= 0 else { throw Failure.changed }
        var stream: UnsafeMutablePointer<DIR>?
        defer { if let stream { closedir(stream) } else { Darwin.close(fd) } }
        guard try metadata(fd) == original else { throw Failure.changed }
        hash.update(data: Data(name.utf8)); hash.update(data: Data([0]))
        hash.update(data: original.identity.fileIdentity.bytes)
        if isDirectory {
            guard let opened = fdopendir(fd) else { throw Failure.changed }
            stream = opened
            var names: [String] = []
            while true {
                try check(); errno = 0
                guard let entry = readdir(opened) else {
                    guard errno == 0 else { throw Failure.changed }
                    break
                }
                let bytes = withUnsafePointer(to: &entry.pointee.d_name) {
                    $0.withMemoryRebound(to: UInt8.self, capacity: Int(MAXNAMLEN) + 1) {
                        Data(bytes: $0, count: Int(entry.pointee.d_namlen))
                    }
                }
                guard let child = String(data: bytes, encoding: .utf8), Data(child.utf8) == bytes else { throw Failure.unsupported }
                if child == "." || child == ".." { continue }
                names.append(child)
                guard names.count <= 4096 else { throw Failure.tooLarge }
            }
            // Git creates an empty per-worktree refs directory. Populated
            // per-worktree reference namespaces remain outside this contract.
            if depth == 2 && name == "refs" && !names.isEmpty { throw Failure.unsupported }
            for child in names.sorted() where depth != 0 || child != excluding {
                try visit(parent: fd, name: child, depth: depth + 1, budget: budget,
                          hash: &hash, total: &total, count: &count, excluding: excluding, check: check)
            }
        } else {
            guard original.byteCount >= 0, original.byteCount <= 64 * 1_048_576 else { throw Failure.tooLarge }
            var offset = 0, special = Data(), bytes = [UInt8](repeating: 0, count: 65_536)
            while true {
                try check()
                let amount = bytes.withUnsafeMutableBytes { pread(fd, $0.baseAddress, $0.count, off_t(offset)) }
                guard amount >= 0 else { throw Failure.changed }
                if amount == 0 { break }
                offset += amount; total += amount
                guard total <= 64 * 1_048_576 else { throw Failure.tooLarge }
                let chunk = Data(bytes.prefix(amount)); hash.update(data: chunk)
                if name == "commondir" || name == "gitdir" {
                    guard offset <= 4096 else { throw Failure.tooLarge }
                    special.append(chunk)
                }
            }
            guard offset == original.byteCount else { throw Failure.changed }
            if name == "commondir", special != Data("../..\n".utf8) { throw Failure.unsupported }
            if name == "gitdir" {
                guard special.first == 47, special.suffix(6) == Data("/.git\n".utf8),
                      !special.contains(0), !special.dropLast().contains(10) else { throw Failure.unsupported }
            }
        }
        try check()
        guard try metadata(fd) == original,
              fstatat(parent, name, &named, AT_SYMLINK_NOFOLLOW) == 0,
              try ProjectContentMetadata(named) == original else { throw Failure.changed }
    }

    private static func metadata(_ fd: Int32) throws -> ProjectContentMetadata {
        var value = stat()
        guard fstat(fd, &value) == 0 else { throw Failure.changed }
        return try ProjectContentMetadata(value)
    }
}
