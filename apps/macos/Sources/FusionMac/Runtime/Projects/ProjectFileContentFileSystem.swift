import Darwin
import Foundation
import FusionCore

/// Synchronous, worker-only seam. Unlike the metadata reader this can open and
/// read a regular-file candidate; it is reachable only behind a content lease.
protocol ProjectContentFileSystem: Sendable {
    func metadata(of descriptor: Int32) throws -> ProjectContentMetadata
    func metadata(at name: Data, in descriptor: Int32) throws -> ProjectContentMetadata
    /// Only a confirmed ENOENT may return nil. Other traversal/read failures
    /// must remain errors, rather than becoming a deleted-file observation.
    func metadataIfPresent(at name: Data, in descriptor: Int32) throws -> ProjectContentMetadata?
    func isLocalAPFS(_ descriptor: Int32) throws -> Bool
    func openDirectory(at name: Data, in descriptor: Int32) throws -> Int32
    func openFile(at name: Data, in descriptor: Int32) throws -> Int32
    func read(_ descriptor: Int32, offset: Int, count: Int) throws -> Data
    func close(_ descriptor: Int32)
}

extension ProjectContentFileSystem {
    // Existing injected readers need not model absence; their errors remain
    // failures. No ambient errno is interpreted after a protocol call.
    func metadataIfPresent(at name: Data, in descriptor: Int32) throws -> ProjectContentMetadata? {
        try metadata(at: name, in: descriptor)
    }
}

struct ProjectContentMetadata: Equatable, Sendable {
    let identity: ProjectDescriptorIdentity
    /// Includes the executable bit used when staging captured saved bytes.
    let mode: mode_t
    let byteCount: Int64
    let linkCount: UInt64
    let flags: UInt32
    let modificationSeconds: Int64
    let modificationNanoseconds: Int64
    let changeSeconds: Int64
    let changeNanoseconds: Int64

    init(_ metadata: Darwin.stat) throws {
        identity = try ProjectDescriptorIdentity(metadata: metadata)
        mode = metadata.st_mode
        byteCount = Int64(metadata.st_size)
        linkCount = UInt64(metadata.st_nlink)
        flags = metadata.st_flags
        modificationSeconds = Int64(metadata.st_mtimespec.tv_sec)
        modificationNanoseconds = Int64(metadata.st_mtimespec.tv_nsec)
        changeSeconds = Int64(metadata.st_ctimespec.tv_sec)
        changeNanoseconds = Int64(metadata.st_ctimespec.tv_nsec)
    }
}

struct ProjectContentPOSIXFileSystem: ProjectContentFileSystem {
    func metadata(of descriptor: Int32) throws -> ProjectContentMetadata {
        var value = Darwin.stat()
        guard Darwin.fstat(descriptor, &value) == 0 else { throw Self.failure() }
        return try ProjectContentMetadata(value)
    }

    func metadata(at name: Data, in descriptor: Int32) throws -> ProjectContentMetadata {
        guard let value = try metadataIfPresent(at: name, in: descriptor) else {
            throw ProjectFileContentError.changed
        }
        return value
    }

    func metadataIfPresent(at name: Data, in descriptor: Int32) throws -> ProjectContentMetadata? {
        var value = Darwin.stat()
        let result = try Self.withName(name) { Darwin.fstatat(descriptor, $0, &value, AT_SYMLINK_NOFOLLOW) }
        if result != 0 {
            if errno == ENOENT { return nil }
            throw Self.failure()
        }
        return try ProjectContentMetadata(value)
    }

    func isLocalAPFS(_ descriptor: Int32) throws -> Bool {
        var value = statfs()
        guard Darwin.fstatfs(descriptor, &value) == 0 else { throw Self.failure() }
        let type = withUnsafeBytes(of: value.f_fstypename) { Data($0.prefix { $0 != 0 }) }
        return type == Data("apfs".utf8) && value.f_flags & UInt32(MNT_LOCAL) != 0
    }

    func openDirectory(at name: Data, in descriptor: Int32) throws -> Int32 {
        let result = try Self.withName(name) { Darwin.openat(descriptor, $0, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC) }
        guard result >= 0 else { throw Self.failure() }
        return result
    }

    func openFile(at name: Data, in descriptor: Int32) throws -> Int32 {
        // No POSIX regular-only open exists. NOFOLLOW blocks links; NONBLOCK
        // prevents a raced FIFO from waiting for a writer. Re-fstat before read.
        let result = try Self.withName(name) { Darwin.openat(descriptor, $0, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC) }
        guard result >= 0 else { throw Self.failure() }
        return result
    }

    func read(_ descriptor: Int32, offset: Int, count: Int) throws -> Data {
        guard offset >= 0, count > 0, count <= ProjectFileContentWorker.chunkBytes else {
            throw ProjectFileContentError.readFailed
        }
        var bytes = [UInt8](repeating: 0, count: count)
        let length = bytes.withUnsafeMutableBytes { Darwin.pread(descriptor, $0.baseAddress, count, off_t(offset)) }
        // Fail closed on every syscall error, including EINTR: no unbounded
        // retry loop can retain a cancelled capability without making progress.
        guard length >= 0 else { throw Self.failure() }
        return Data(bytes.prefix(length))
    }

    func close(_ descriptor: Int32) { _ = Darwin.close(descriptor) }

    private static func withName<T>(_ name: Data, _ body: (UnsafePointer<CChar>) -> T) throws -> T {
        _ = try ProjectRawName(bytes: name)
        let terminated = name.map { CChar(bitPattern: $0) } + [0]
        return terminated.withUnsafeBufferPointer { body($0.baseAddress!) }
    }

    private static func failure() -> ProjectFileContentError {
        switch errno {
        case ENOENT, ESTALE, ELOOP, ENOTDIR: .changed
        case EMFILE, ENFILE: .fileDescriptorLimit
        default: .readFailed
        }
    }
}
