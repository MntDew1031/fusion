import Darwin
import Foundation
import FusionCore

/// Internal syscall seam, not path authority. Production names come only from
/// the verifier's SHA-1 or the retained attempt's private temporary basename.
protocol NativeGitBlobInstallationFileSystem: ProjectContentFileSystem {
    func createFanout(_ name: Data, parent: Int32) throws -> Bool
    func createTemporary(_ name: Data, parent: Int32) throws -> Int32
    func write(_ descriptor: Int32, bytes: Data, offset: Int) throws -> Int
    func makeReadOnly(_ descriptor: Int32) throws
    func sync(_ descriptor: Int32) throws
    func fullSync(_ descriptor: Int32) throws
    /// false is only a definite EEXIST refusal; any other error is uncertain.
    func publish(_ temporary: Data, as name: Data, parent: Int32) throws -> Bool
    func removeTemporary(_ name: Data, parent: Int32) throws
}

struct NativeGitBlobInstallationPOSIXFileSystem: NativeGitBlobInstallationFileSystem {
    private let base = ProjectContentPOSIXFileSystem()
    func metadata(of fd: Int32) throws -> ProjectContentMetadata { try base.metadata(of: fd) }
    func metadata(at name: Data, in fd: Int32) throws -> ProjectContentMetadata { try base.metadata(at: name, in: fd) }
    func metadataIfPresent(at name: Data, in fd: Int32) throws -> ProjectContentMetadata? { try base.metadataIfPresent(at: name, in: fd) }
    func isLocalAPFS(_ fd: Int32) throws -> Bool { try base.isLocalAPFS(fd) }
    func openDirectory(at name: Data, in fd: Int32) throws -> Int32 { try base.openDirectory(at: name, in: fd) }
    func openFile(at name: Data, in fd: Int32) throws -> Int32 { try base.openFile(at: name, in: fd) }
    func read(_ fd: Int32, offset: Int, count: Int) throws -> Data { try base.read(fd, offset: offset, count: count) }
    func close(_ fd: Int32) { base.close(fd) }
    func createFanout(_ name: Data, parent: Int32) throws -> Bool {
        let result = try withName(name) { mkdirat(parent, $0, 0o700) }
        if result == 0 { return true }
        if errno == EEXIST { return false }
        throw NativeGitBlobInstallation.Failure.io
    }
    func createTemporary(_ name: Data, parent: Int32) throws -> Int32 {
        let fd = try withName(name) { openat(parent, $0, O_RDWR | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600) }
        guard fd >= 0 else { throw NativeGitBlobInstallation.Failure.io }
        return fd
    }
    func write(_ fd: Int32, bytes: Data, offset: Int) throws -> Int {
        guard offset >= 0, !bytes.isEmpty, bytes.count <= NativeGitLooseBlobVerification.chunkBytes else {
            throw NativeGitBlobInstallation.Failure.unsupported
        }
        let result = bytes.withUnsafeBytes { pwrite(fd, $0.baseAddress, $0.count, off_t(offset)) }
        guard result >= 0 else { throw NativeGitBlobInstallation.Failure.io }
        return result
    }
    func makeReadOnly(_ fd: Int32) throws {
        guard fchmod(fd, 0o444) == 0 else { throw NativeGitBlobInstallation.Failure.io }
    }
    func sync(_ fd: Int32) throws { guard fsync(fd) == 0 else { throw NativeGitBlobInstallation.Failure.io } }
    func fullSync(_ fd: Int32) throws { guard fcntl(fd, F_FULLFSYNC) == 0 else { throw NativeGitBlobInstallation.Failure.io } }
    func publish(_ temporary: Data, as name: Data, parent: Int32) throws -> Bool {
        let result = try withName(temporary) { source in try withName(name) { destination in
            renameatx_np(parent, source, parent, destination, UInt32(RENAME_EXCL | RENAME_NOFOLLOW_ANY | RENAME_RESOLVE_BENEATH))
        } }
        if result == 0 { return true }
        if errno == EEXIST { return false }
        throw NativeGitBlobInstallation.Failure.io
    }
    func removeTemporary(_ name: Data, parent: Int32) throws {
        guard try withName(name, { unlinkat(parent, $0, 0) }) == 0 else { throw NativeGitBlobInstallation.Failure.io }
    }
    private func withName<T>(_ name: Data, _ body: (UnsafePointer<CChar>) throws -> T) throws -> T {
        _ = try ProjectRawName(bytes: name)
        let terminated = name.map { CChar(bitPattern: $0) } + [0]
        return try terminated.withUnsafeBufferPointer { try body($0.baseAddress!) }
    }
}

/// Serial retained worker resource, deliberately not Sendable. Construct BEFORE
/// any partial filesystem work. Caller owns the borrowed original objects FD,
/// write lease, repository reservation and original deadline through actual drain.
/// No method mints authority, updates an index, deletes a published blob/fanout,
/// or proves atomic containment against a hostile same-user directory writer.
final class NativeGitBlobInstallation {
    enum Failure: Error, Equatable { case invalidState, stale, unsupported, io }
    enum Phase: Equatable { case idle, working, failed, publicationUnknown, installed, reused, closed }
    enum Disposition: Equatable, Sendable { case installedNew, reusedExisting }
    enum Cleanup: Equatable { case noTemporary, removedOwnedTemporary, retainedForInspection }
    struct Receipt: Equatable, Sendable {
        let disposition: Disposition
        let identity: ProjectDescriptorIdentity
        let verification: NativeGitLooseBlobVerification.Verified
    }
    private(set) var phase: Phase = .idle
    /// Survives post-publication errors and close. It describes an observed
    /// additive outcome, never index commitment or indefinite object currentness.
    private(set) var receipt: Receipt?
    private(set) var namespaceSynchronized = false
    private(set) var createdFanout = false
    private(set) var temporaryName: Data?
    private let objects: Int32, expectedObjects: ProjectDescriptorIdentity
    private let budget: ProjectResourceBudget
    private let fs: any NativeGitBlobInstallationFileSystem
    private var fanoutName: Data?, objectName: Data?
    private var fanout: OwnedDescriptor?, temporary: OwnedDescriptor?
    private var fanoutIdentity: ProjectDescriptorIdentity?, temporaryIdentity: ProjectDescriptorIdentity?
    private var cleanup: Cleanup?

    init(objects: Int32, expectedObjects: ProjectDescriptorIdentity, budget: ProjectResourceBudget,
         fileSystem: any NativeGitBlobInstallationFileSystem = NativeGitBlobInstallationPOSIXFileSystem()) {
        self.objects = objects; self.expectedObjects = expectedObjects; self.budget = budget; fs = fileSystem
    }

    func install(compressed: Data, capturedBytes: Data, expectedGitSHA1: Data, expectedNativeSHA256: Data,
                 check: () throws -> Void = {}) throws -> Receipt {
        guard phase == .idle else { throw Failure.invalidState }
        phase = .working
        do {
            let verified = try NativeGitLooseBlobVerification.verify(compressed: compressed, capturedBytes: capturedBytes,
                expectedGitSHA1: expectedGitSHA1, expectedNativeSHA256: expectedNativeSHA256, check: check)
            let hex = verified.gitSHA1.map { String(format: "%02x", $0) }.joined()
            let fanoutName = Data(hex.prefix(2).utf8), objectName = Data(hex.dropFirst(2).utf8)
            self.fanoutName = fanoutName; self.objectName = objectName
            try validateDirectories(); guard try fs.isLocalAPFS(objects) else { throw Failure.unsupported }
            try check()
            let slot = try budget.reserve([.init(.fileDescriptor)])
            do {
                createdFanout = try fs.createFanout(fanoutName, parent: objects)
                // Adopt the successful open before any metadata read can fail.
                fanout = OwnedDescriptor(fd: try fs.openDirectory(at: fanoutName, in: objects), slot: slot, fs: fs)
            } catch { slot.release(); throw error }
            try validateDirectories()
            guard let fanout else { throw Failure.invalidState }
            if try fs.metadataIfPresent(at: objectName, in: fanout.fd) != nil {
                return try reuse(captured: capturedBytes, expected: verified, check: check)
            }
            try check()
            temporaryName = Data((".fusion-blob-" + UUID().uuidString.lowercased() + ".tmp").utf8)
            let tempSlot = try budget.reserve([.init(.fileDescriptor)])
            do {
                temporary = OwnedDescriptor(fd: try fs.createTemporary(temporaryName!, parent: fanout.fd), slot: tempSlot, fs: fs)
            } catch { tempSlot.release(); throw error }
            let initial = try validateTemporary()
            guard initial.byteCount == 0, let temporary else { throw Failure.stale }
            var offset = 0
            while offset < compressed.count {
                try check()
                let start = compressed.index(compressed.startIndex, offsetBy: offset)
                let end = compressed.index(start, offsetBy: min(NativeGitLooseBlobVerification.chunkBytes, compressed.count - offset))
                let bytes = compressed.subdata(in: start..<end)
                let count = try fs.write(temporary.fd, bytes: bytes, offset: offset)
                guard count > 0, count <= bytes.count else { throw Failure.io }
                offset += count
            }
            try check(); try fs.makeReadOnly(temporary.fd)
            let written = try verifyObject(fd: temporary.fd, name: temporaryName!, captured: capturedBytes, expected: verified, check: check)
            guard written.verification.compressedSHA256 == verified.compressedSHA256,
                  written.verification.compressedByteCount == verified.compressedByteCount else { throw Failure.stale }
            try check(); try fs.sync(temporary.fd)
            try check(); try fs.sync(fanout.fd)
            try check(); try fs.sync(objects)
            try check(); try fs.fullSync(temporary.fd)
            try check()
            guard try validateTemporary() == written.metadata else { throw Failure.stale }
            phase = .publicationUnknown
            let installed = try fs.publish(temporaryName!, as: objectName, parent: fanout.fd)
            if installed {
                phase = .installed
                receipt = Receipt(disposition: .installedNew, identity: written.metadata.identity, verification: verified)
                // Record the observed installation before any callback, sync or
                // verification can throw. Never remove the resulting OID.
                let published = try verifyObject(fd: temporary.fd, name: objectName, captured: capturedBytes, expected: verified, check: check)
                guard published.metadata.identity == written.metadata.identity,
                      published.verification.compressedSHA256 == verified.compressedSHA256 else { throw Failure.stale }
                try synchronizeObject(fd: temporary.fd, name: objectName, expectedMetadata: published.metadata, check: check)
                return receipt!
            }
            phase = .working // EEXIST proves our temporary was not published.
            return try reuse(captured: capturedBytes, expected: verified, check: check)
        } catch {
            if phase == .working { phase = .failed }
            throw error
        }
    }

    /// Recheck the exact installed/reused receipt before index publication.
    /// Bounded observation only; no filesystem snapshot or new write authority.
    func revalidateInstalledObject(capturedBytes: Data, check: () throws -> Void = {}) throws {
        guard (phase == .installed || phase == .reused), let receipt, let fanout, let objectName else {
            throw Failure.invalidState
        }
        try check(); try validateDirectories()
        let before = try fs.metadata(at: objectName, in: fanout.fd)
        guard before.identity == receipt.identity else { throw Failure.stale }
        try validateRegular(before)
        let slot = try budget.reserve([.init(.fileDescriptor)])
        let opened: OwnedDescriptor
        do { opened = OwnedDescriptor(fd: try fs.openFile(at: objectName, in: fanout.fd), slot: slot, fs: fs) }
        catch { slot.release(); throw error }
        defer { opened.close() }
        guard try fs.metadata(of: opened.fd) == before else { throw Failure.stale }
        let observed = try verifyObject(fd: opened.fd, name: objectName, captured: capturedBytes,
            expected: receipt.verification, check: check)
        guard observed.metadata.identity == receipt.identity,
              observed.verification == receipt.verification else { throw Failure.stale }
    }

    private func reuse(captured: Data, expected: NativeGitLooseBlobVerification.Verified,
                       check: () throws -> Void) throws -> Receipt {
        try validateDirectories()
        guard let fanout, let objectName else { throw Failure.invalidState }
        let before = try fs.metadata(at: objectName, in: fanout.fd)
        try validateRegular(before)
        try check()
        let slot = try budget.reserve([.init(.fileDescriptor)])
        let existing: OwnedDescriptor
        do { existing = OwnedDescriptor(fd: try fs.openFile(at: objectName, in: fanout.fd), slot: slot, fs: fs) }
        catch { slot.release(); throw error }
        defer { existing.close() }
        guard try fs.metadata(of: existing.fd) == before else { throw Failure.stale }
        let result = try verifyObject(fd: existing.fd, name: objectName, captured: captured, expected: expected, check: check)
        // Equivalent valid zlib encoding is reusable; record its actual digest.
        receipt = Receipt(disposition: .reusedExisting, identity: result.metadata.identity, verification: result.verification)
        phase = .reused
        try synchronizeObject(fd: existing.fd, name: objectName, expectedMetadata: result.metadata, check: check)
        return receipt!
    }

    private func verifyObject(fd: Int32, name: Data, captured: Data,
                              expected: NativeGitLooseBlobVerification.Verified, check: () throws -> Void)
        throws -> (metadata: ProjectContentMetadata, verification: NativeGitLooseBlobVerification.Verified) {
        try validateDirectories()
        guard let fanout else { throw Failure.invalidState }
        let before = try fs.metadata(of: fd); try validateRegular(before)
        guard try fs.metadata(at: name, in: fanout.fd) == before else { throw Failure.stale }
        var bytes = Data(); bytes.reserveCapacity(Int(before.byteCount))
        while bytes.count < before.byteCount {
            try check()
            let count = min(NativeGitLooseBlobVerification.chunkBytes, Int(before.byteCount) - bytes.count)
            let next = try fs.read(fd, offset: bytes.count, count: count)
            guard !next.isEmpty, next.count <= count else { throw Failure.io }
            bytes.append(next)
        }
        let verified = try NativeGitLooseBlobVerification.verify(compressed: bytes, capturedBytes: captured,
            expectedGitSHA1: expected.gitSHA1, expectedNativeSHA256: expected.nativeSHA256, check: check)
        try validateDirectories()
        guard try fs.metadata(of: fd) == before, try fs.metadata(at: name, in: fanout.fd) == before else { throw Failure.stale }
        return (before, verified)
    }
    private func synchronizeObject(fd: Int32, name: Data, expectedMetadata: ProjectContentMetadata,
                                   check: () throws -> Void) throws {
        try check(); try validateDirectories()
        guard let fanout else { throw Failure.invalidState }
        let before = try fs.metadata(of: fd)
        guard before == expectedMetadata, try fs.metadata(at: name, in: fanout.fd) == before else { throw Failure.stale }
        try check(); try fs.sync(fd)
        try check(); try fs.sync(fanout.fd)
        try check(); try fs.sync(objects)
        try check(); try fs.fullSync(fd)
        try check(); try validateDirectories()
        guard try fs.metadata(of: fd) == before, try fs.metadata(at: name, in: fanout.fd) == before else { throw Failure.stale }
        namespaceSynchronized = true
    }
    private func validateRegular(_ metadata: ProjectContentMetadata) throws {
        guard metadata.identity.fileType == mode_t(S_IFREG), metadata.identity.device == expectedObjects.device,
              metadata.flags == 0, metadata.byteCount > 0,
              metadata.byteCount <= NativeGitLooseBlobVerification.maximumCompressedBytes else { throw Failure.unsupported }
    }
    private func validateDirectories() throws {
        let root = try fs.metadata(of: objects)
        guard root.identity == expectedObjects, root.identity.isDirectory, root.flags & UInt32(SF_DATALESS) == 0 else { throw Failure.stale }
        if let fanout {
            let current = try fs.metadata(of: fanout.fd)
            guard current.identity.isDirectory, current.identity.device == expectedObjects.device,
                  current.flags & UInt32(SF_DATALESS) == 0 else { throw Failure.unsupported }
            if let fanoutIdentity { guard current.identity == fanoutIdentity else { throw Failure.stale } }
            else { fanoutIdentity = current.identity }
            guard let fanoutName, try fs.metadata(at: fanoutName, in: objects).identity == current.identity else { throw Failure.stale }
        }
    }
    private func validateTemporary() throws -> ProjectContentMetadata {
        try validateDirectories()
        guard let fanout, let temporary, let temporaryName else { throw Failure.invalidState }
        let value = try fs.metadata(of: temporary.fd)
        guard value.identity.fileType == mode_t(S_IFREG), value.identity.device == expectedObjects.device,
              value.linkCount == 1, value.flags == 0, value.byteCount >= 0,
              value.byteCount <= NativeGitLooseBlobVerification.maximumCompressedBytes else { throw Failure.stale }
        if let temporaryIdentity { guard value.identity == temporaryIdentity else { throw Failure.stale } }
        else { temporaryIdentity = value.identity }
        guard try fs.metadata(at: temporaryName, in: fanout.fd) == value else { throw Failure.stale }
        return value
    }

    /// Only after actual serial work has returned. Unknown publication and lost
    /// identity retain names. Never prune an OID or fanout, even after cancellation.
    @discardableResult func closeAfterDrain() -> Cleanup {
        if let cleanup { return cleanup }
        let result: Cleanup
        if phase == .publicationUnknown { result = .retainedForInspection }
        else if phase == .installed || temporary == nil { result = .noTemporary }
        else {
            do {
                _ = try validateTemporary()
                try fs.removeTemporary(temporaryName!, parent: fanout!.fd)
                try fs.sync(fanout!.fd)
                result = .removedOwnedTemporary
            } catch { result = .retainedForInspection }
        }
        cleanup = result; phase = .closed
        temporary?.close(); fanout?.close()
        return result
    }
    private final class OwnedDescriptor {
        let fd: Int32
        private var slot: ProjectResourceBudget.Reservation?
        private let fs: any NativeGitBlobInstallationFileSystem
        init(fd: Int32, slot: ProjectResourceBudget.Reservation, fs: any NativeGitBlobInstallationFileSystem) {
            self.fd = fd; self.slot = slot; self.fs = fs
        }
        func close() { guard let slot else { return }; self.slot = nil; fs.close(fd); slot.release() }
        deinit { close() }
    }
    // No automatic namespace cleanup: descriptor owners close on destruction.
}
