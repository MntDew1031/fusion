import CryptoKit
import Darwin
import Foundation
import FusionCore

/// Fixed-name native syscall layer. Neither this seam nor its borrowed parent
/// descriptor grants authority. The mutation operation must own the claimed
/// write lease and repository reservation before acquisition, and a durable
/// prepared journal plus the live commit gate before publish(). No model tool
/// or UI calls this primitive directly.
protocol NativeGitIndexLockFileSystem: Sendable {
    func create(parent: Int32) throws -> Int32
    func status(_ descriptor: Int32) throws -> ProjectContentMetadata
    func lockStatus(parent: Int32) throws -> ProjectContentMetadata?
    func isLocalAPFS(_ descriptor: Int32) throws -> Bool
    func write(_ descriptor: Int32, bytes: Data, offset: Int) throws -> Int
    func read(_ descriptor: Int32, count: Int, offset: Int) throws -> Data
    func syncFile(_ descriptor: Int32) throws
    func syncDirectory(_ descriptor: Int32) throws
    func fullSync(_ descriptor: Int32) throws
    func publish(parent: Int32, originalAbsent: Bool) throws
    func removeLock(parent: Int32) throws
    func close(_ descriptor: Int32)
}

enum NativeGitIndexLockError: Error, Equatable {
    case busy, stale, invalidState, byteLimit, io, unsupported
}

struct NativeGitIndexLockPOSIXFileSystem: NativeGitIndexLockFileSystem {
    private let reader = ProjectContentPOSIXFileSystem()
    func create(parent: Int32) throws -> Int32 {
        let fd = Darwin.openat(parent, "index.lock", O_RDWR | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else {
            if errno == EEXIST { throw NativeGitIndexLockError.busy }
            throw NativeGitIndexLockError.io
        }
        return fd
    }
    func status(_ fd: Int32) throws -> ProjectContentMetadata { try reader.metadata(of: fd) }
    func lockStatus(parent: Int32) throws -> ProjectContentMetadata? {
        try reader.metadataIfPresent(at: Data("index.lock".utf8), in: parent)
    }
    func isLocalAPFS(_ fd: Int32) throws -> Bool { try reader.isLocalAPFS(fd) }
    func write(_ fd: Int32, bytes: Data, offset: Int) throws -> Int {
        guard offset >= 0, !bytes.isEmpty, bytes.count <= NativeGitIndexLock.chunkBytes else { throw NativeGitIndexLockError.byteLimit }
        let count = bytes.withUnsafeBytes { Darwin.pwrite(fd, $0.baseAddress, bytes.count, off_t(offset)) }
        guard count >= 0 else { throw NativeGitIndexLockError.io }
        return count
    }
    func read(_ fd: Int32, count: Int, offset: Int) throws -> Data {
        try reader.read(fd, offset: offset, count: count)
    }
    func syncFile(_ fd: Int32) throws { guard Darwin.fsync(fd) == 0 else { throw NativeGitIndexLockError.io } }
    func syncDirectory(_ fd: Int32) throws { try syncFile(fd) }
    func fullSync(_ fd: Int32) throws { guard Darwin.fcntl(fd, F_FULLFSYNC) == 0 else { throw NativeGitIndexLockError.io } }
    func publish(parent: Int32, originalAbsent: Bool) throws {
        let flags = UInt32(RENAME_NOFOLLOW_ANY | RENAME_RESOLVE_BENEATH) | (originalAbsent ? UInt32(RENAME_EXCL) : 0)
        guard Darwin.renameatx_np(parent, "index.lock", parent, "index", flags) == 0 else { throw NativeGitIndexLockError.io }
    }
    func removeLock(parent: Int32) throws {
        guard Darwin.unlinkat(parent, "index.lock", 0) == 0 else { throw NativeGitIndexLockError.io }
    }
    // Never retry close: an interrupted close may already have released the FD.
    func close(_ fd: Int32) { _ = Darwin.close(fd) }
}

/// Serial, worker-owned resource. Deliberately not Sendable: the retained native
/// operation serializes every call and keeps its parent lease alive through
/// closeAfterDrain(). No detached work or automatic unlink/rename in deinit.
final class NativeGitIndexLock {
    static let chunkBytes = 16_384
    enum Phase: Equatable { case acquired, preparing, prepared, failed, publicationUnknown, committed, closed }
    enum Cleanup: Equatable { case removedOwnedLock, publicationConsumedLock, retainedForInspection }
    struct Prepared: Equatable, Sendable {
        let parentIdentity: ProjectDescriptorIdentity
        let identity: ProjectDescriptorIdentity
        let byteCount: Int
        let sha256: Data
        fileprivate init(parentIdentity: ProjectDescriptorIdentity, identity: ProjectDescriptorIdentity, byteCount: Int, sha256: Data) {
            self.parentIdentity = parentIdentity
            self.identity = identity; self.byteCount = byteCount; self.sha256 = sha256
        }
    }
    struct Published: Equatable, Sendable {
        let candidate: Prepared
        fileprivate init(candidate: Prepared) { self.candidate = candidate }
    }
    private(set) var phase: Phase = .acquired
    private let parent: Int32
    private let parentIdentity: ProjectDescriptorIdentity
    private let descriptor: Int32
    private let fs: any NativeGitIndexLockFileSystem
    private var reservation: ProjectResourceBudget.Reservation?
    private var identity: ProjectDescriptorIdentity?
    private var preparedMetadata: ProjectContentMetadata?
    private var prepared: Prepared?

    /// Serial caller only. A receipt is present only while this exact lock is
    /// ready for publication; it cannot restore a failed/consumed owner.
    var preparedReceipt: Prepared? { phase == .prepared ? prepared : nil }
    private var cleanup: Cleanup?

    /// No fallible operation after exclusive creation: the caller always receives
    /// ownership of a newly created lock, even if later metadata reads fail.
    static func acquire(parent: Int32, expectedParent: ProjectDescriptorIdentity,
                        budget: ProjectResourceBudget,
                        fileSystem: any NativeGitIndexLockFileSystem = NativeGitIndexLockPOSIXFileSystem()) throws -> NativeGitIndexLock {
        let metadata = try fileSystem.status(parent)
        guard metadata.identity == expectedParent, expectedParent.isDirectory,
              metadata.flags & UInt32(SF_DATALESS) == 0,
              try fileSystem.isLocalAPFS(parent) else { throw NativeGitIndexLockError.stale }
        let slot = try budget.reserve([.init(.fileDescriptor)])
        do {
            let fd = try fileSystem.create(parent: parent)
            return NativeGitIndexLock(parent: parent, identity: expectedParent, descriptor: fd, fs: fileSystem, slot: slot)
        } catch { slot.release(); throw error }
    }
    private init(parent: Int32, identity: ProjectDescriptorIdentity, descriptor: Int32,
                 fs: any NativeGitIndexLockFileSystem, slot: ProjectResourceBudget.Reservation) {
        self.parent = parent; parentIdentity = identity; self.descriptor = descriptor
        self.fs = fs; reservation = slot
    }

    /// Takes already semantically validated candidate bytes. Checksum/format is
    /// checked again here, but object availability and the selected-entry delta
    /// remain the preparer's responsibility. Any failed preparation is terminal.
    func prepare(candidate: Data, check: () throws -> Void) throws -> Prepared {
        guard phase == .acquired else { throw NativeGitIndexLockError.invalidState }
        phase = .preparing
        do { return try prepareBytes(candidate: candidate, check: check) }
        catch { phase = .failed; throw error }
    }

    private func prepareBytes(candidate: Data, check: () throws -> Void) throws -> Prepared {
        guard candidate.count <= GitIndexValidation.maximumBytes else { throw NativeGitIndexLockError.byteLimit }
        _ = try GitIndexValidation.validate(candidate, check: check)
        try check()
        let initial = try validateOwned()
        guard initial.byteCount == 0 else { throw NativeGitIndexLockError.stale }
        var offset = 0
        while offset < candidate.count {
            try check()
            let chunk = chunk(candidate, offset: offset, count: min(Self.chunkBytes, candidate.count - offset))
            let count = try fs.write(descriptor, bytes: chunk, offset: offset)
            guard count > 0, count <= chunk.count else { throw NativeGitIndexLockError.io }
            offset += count
        }
        try check()
        let before = try validateOwned()
        guard before.byteCount == candidate.count else { throw NativeGitIndexLockError.stale }
        var hash = SHA256(); offset = 0
        while offset < candidate.count {
            try check()
            let count = min(Self.chunkBytes, candidate.count - offset)
            let bytes = try fs.read(descriptor, count: count, offset: offset)
            guard bytes.count == count, bytes == chunk(candidate, offset: offset, count: count) else { throw NativeGitIndexLockError.io }
            hash.update(data: bytes); offset += count
        }
        guard try validateOwned() == before else { throw NativeGitIndexLockError.stale }
        try check(); try fs.syncFile(descriptor)
        try check(); try fs.syncDirectory(parent)
        try check(); try fs.fullSync(descriptor)
        try check()
        guard try validateOwned() == before else { throw NativeGitIndexLockError.stale }
        let result = Prepared(parentIdentity: parentIdentity, identity: before.identity,
            byteCount: candidate.count, sha256: Data(hash.finalize()))
        preparedMetadata = before; prepared = result; phase = .prepared
        return result
    }

    /// Bounded synchronous rename primitive, called INSIDE the future operation's
    /// action -> service -> commit gate after journal durability and fresh index/
    /// controls checks. It must not perform hashing, fsync, callbacks or awaits.
    /// Any attempted syscall error is conservatively unknown, never no-change.
    func publish(originalAbsent: Bool) throws -> Published {
        guard phase == .prepared, let prepared, let metadata = preparedMetadata else { throw NativeGitIndexLockError.invalidState }
        do {
            guard try validateOwned() == metadata else { throw NativeGitIndexLockError.stale }
        } catch { phase = .failed; throw error }
        phase = .publicationUnknown
        try fs.publish(parent: parent, originalAbsent: originalAbsent)
        phase = .committed // Before any further fallible work or notification.
        return Published(candidate: prepared)
    }

    /// Runs outside the commit gate. Failure leaves phase committed; the caller
    /// reports committedNeedsAttention and preserves its journal, never rollback.
    func synchronizePublishedNamespace() throws {
        guard phase == .committed else { throw NativeGitIndexLockError.invalidState }
        try validateParent()
        try fs.syncDirectory(parent)
        try fs.fullSync(descriptor)
    }

    /// Caller invokes only after actual work drains and records the disposition.
    /// A foreign/replaced/missing lock is never unlinked. Unknown publication
    /// preserves every name for explicit recovery inspection, with no replay.
    @discardableResult func closeAfterDrain() -> Cleanup {
        if let cleanup { return cleanup }
        let result: Cleanup
        if phase == .committed { result = .publicationConsumedLock }
        else if phase == .publicationUnknown { result = .retainedForInspection }
        else {
            do { _ = try validateOwned(); try fs.removeLock(parent: parent); result = .removedOwnedLock }
            catch { result = .retainedForInspection }
        }
        cleanup = result; phase = .closed
        closeDescriptor()
        return result
    }

    private func chunk(_ bytes: Data, offset: Int, count: Int) -> Data {
        let start = bytes.index(bytes.startIndex, offsetBy: offset)
        let end = bytes.index(start, offsetBy: count)
        return bytes.subdata(in: start..<end)
    }

    private func validateParent() throws {
        let current = try fs.status(parent)
        guard current.identity == parentIdentity, current.flags & UInt32(SF_DATALESS) == 0 else { throw NativeGitIndexLockError.stale }
    }
    private func validateOwned() throws -> ProjectContentMetadata {
        try validateParent()
        let current = try fs.status(descriptor)
        guard current.identity.fileType == mode_t(S_IFREG), current.identity.device == parentIdentity.device,
              current.linkCount == 1, current.flags == 0, current.byteCount >= 0,
              current.byteCount <= GitIndexValidation.maximumBytes else { throw NativeGitIndexLockError.unsupported }
        if let identity { guard current.identity == identity else { throw NativeGitIndexLockError.stale } }
        else { identity = current.identity }
        guard try fs.lockStatus(parent: parent) == current else { throw NativeGitIndexLockError.stale }
        return current
    }
    private func closeDescriptor() {
        guard let reservation else { return }
        self.reservation = nil; fs.close(descriptor); reservation.release()
    }
    deinit { closeDescriptor() } // Leaked ownership leaves the lock visible, never deletes it.
}
