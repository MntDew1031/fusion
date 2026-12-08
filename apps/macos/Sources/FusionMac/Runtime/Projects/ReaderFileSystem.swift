import Darwin
import Foundation
import FusionCore

/// Metadata only. Neither this interface nor its POSIX implementation can open
/// regular-file contents, resolve aliases, or execute a project program.
protocol ReaderFileSystem: Sendable {
    func metadata(of descriptor: Int32) throws -> ReaderMetadata
    func metadata(at name: Data, in descriptor: Int32) throws -> ReaderMetadata
    func openDirectory(at name: Data, in descriptor: Int32) throws -> Int32
    /// On success the stream owns the descriptor; on failure the caller owns it.
    func makeStream(owning descriptor: Int32) throws -> any ReaderDirectoryStream
    func close(_ descriptor: Int32)
}

protocol ReaderDirectoryStream: Sendable {
    var descriptor: Int32 { get }
    func nextName() throws -> Data?
    func close()
}

protocol ReaderClock: Sendable { func now() -> UInt64 }
struct ReaderSystemClock: ReaderClock {
    func now() -> UInt64 { DispatchTime.now().uptimeNanoseconds }
}

struct ReaderMetadata: Equatable, Sendable {
    let identity: ProjectDescriptorIdentity
    let modificationSeconds: Int64
    let modificationNanoseconds: Int64
    let changeSeconds: Int64
    let changeNanoseconds: Int64

    init(_ metadata: Darwin.stat) throws {
        identity = try ProjectDescriptorIdentity(metadata: metadata)
        modificationSeconds = Int64(metadata.st_mtimespec.tv_sec)
        modificationNanoseconds = Int64(metadata.st_mtimespec.tv_nsec)
        changeSeconds = Int64(metadata.st_ctimespec.tv_sec)
        changeNanoseconds = Int64(metadata.st_ctimespec.tv_nsec)
    }
}

struct ReaderPOSIXFileSystem: ReaderFileSystem {
    func metadata(of descriptor: Int32) throws -> ReaderMetadata {
        var value = Darwin.stat()
        guard Darwin.fstat(descriptor, &value) == 0 else { throw Self.failure() }
        return try ReaderMetadata(value)
    }

    func metadata(at name: Data, in descriptor: Int32) throws -> ReaderMetadata {
        var value = Darwin.stat()
        let result = try Self.withName(name) {
            Darwin.fstatat(descriptor, $0, &value, AT_SYMLINK_NOFOLLOW)
        }
        guard result == 0 else { throw Self.failure() }
        return try ReaderMetadata(value)
    }

    func openDirectory(at name: Data, in descriptor: Int32) throws -> Int32 {
        let result = try Self.withName(name) {
            Darwin.openat(descriptor, $0, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        }
        guard result >= 0 else { throw Self.failure() }
        return result
    }

    func makeStream(owning descriptor: Int32) throws -> any ReaderDirectoryStream {
        guard let stream = Darwin.fdopendir(descriptor) else { throw Self.failure() }
        return ReaderPOSIXDirectoryStream(stream, descriptor: descriptor)
    }

    func close(_ descriptor: Int32) { _ = Darwin.close(descriptor) }

    private static func withName<T>(_ name: Data, _ body: (UnsafePointer<CChar>) -> T) throws -> T {
        // The sole special component is our own "." when creating a new open
        // file description. User names otherwise use the Core byte validator.
        if name != Data([46]) { _ = try ProjectRawName(bytes: name) }
        let terminated = name.map { CChar(bitPattern: $0) } + [0]
        return terminated.withUnsafeBufferPointer { body($0.baseAddress!) }
    }

    fileprivate static func failure() -> ProjectError {
        switch errno {
        case ENOENT, ESTALE: .directoryChanged
        case ELOOP, ENOTDIR: .invalidPath
        case EMFILE, ENFILE: .fileDescriptorLimit
        default: .permissionLost
        }
    }
}

/// A stream is used by exactly one admitted worker at a time. The reader actor
/// never closes it while a worker is in a kernel call; ownership transfers only
/// after that worker returns. close is idempotent for final disposal/deinit.
private final class ReaderPOSIXDirectoryStream: ReaderDirectoryStream, @unchecked Sendable {
    let descriptor: Int32
    private var stream: UnsafeMutablePointer<DIR>?

    init(_ stream: UnsafeMutablePointer<DIR>, descriptor: Int32) {
        self.stream = stream
        self.descriptor = descriptor
    }

    func nextName() throws -> Data? {
        guard let stream else { throw ProjectError.invalidCursor }
        errno = 0
        guard let entry = Darwin.readdir(stream) else {
            if errno != 0 { throw ReaderPOSIXFileSystem.failure() }
            return nil
        }
        let length = Int(entry.pointee.d_namlen)
        guard length > 0, length <= ProjectLimits.maximumNameBytes,
              length <= MemoryLayout.size(ofValue: entry.pointee.d_name) else {
            throw ProjectError.nameByteLimit
        }
        return withUnsafeBytes(of: entry.pointee.d_name) { Data($0.prefix(length)) }
    }

    func close() {
        guard let stream else { return }
        self.stream = nil
        _ = Darwin.closedir(stream)
    }

    deinit { close() }
}
