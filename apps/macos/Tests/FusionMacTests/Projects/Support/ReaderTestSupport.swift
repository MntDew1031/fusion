import Darwin
import Foundation
import FusionCore
@testable import FusionMac

struct ReaderFrozenClock: ReaderClock { func now() -> UInt64 { 0 } }

final class ReaderTestLease: ProjectReaderRootLease, @unchecked Sendable {
    let profileID: LocalProfileID
    let grantID: ProjectGrantID
    let grantRevision: UInt64 = 1
    let windowID: UUID
    let rootIdentity: ProjectFileIdentity
    let descriptor: Int32
    private let lock = NSLock()
    private var closed = false
    private var revoked = false
    private var reservation: ProjectResourceBudget.Reservation?
    private let ownsDescriptor: Bool
    var beforeClose: (@Sendable () -> Void)?

    init(url: URL, budget: ProjectResourceBudget, windowID: UUID = UUID(),
         profileID: LocalProfileID = LocalProfileID(), grantID: ProjectGrantID = ProjectGrantID()) throws {
        self.windowID = windowID; self.profileID = profileID; self.grantID = grantID
        let allocation = try budget.reserve([.init(.fileDescriptor), .init(.rootScope)])
        let fd = url.withUnsafeFileSystemRepresentation {
            $0.map { Darwin.open($0, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC) } ?? -1
        }
        guard fd >= 0 else { allocation.release(); throw ProjectError.rootMissing }
        descriptor = fd
        rootIdentity = try ProjectDescriptorIdentity.read(fd).fileIdentity
        reservation = allocation
        ownsDescriptor = true
    }

    /// A distinct borrowed test lease, used only while its explicitly retained
    /// original lease is alive, proves panes never mutate a shared stream offset.
    init(borrowing original: ReaderTestLease, windowID: UUID? = nil) {
        profileID = original.profileID; grantID = original.grantID
        self.windowID = windowID ?? original.windowID; rootIdentity = original.rootIdentity
        descriptor = original.descriptor; ownsDescriptor = false
    }

    func binding(path: ProjectRelativePath = .root, identity: ProjectFileIdentity? = nil,
                 paneID: UUID = UUID(), filter: ProjectDirectoryFilter = ProjectDirectoryFilter(),
                 generation: UInt64 = 1) throws -> ProjectCursorBinding {
        try ProjectCursorBinding(profileID: profileID, windowID: windowID, paneID: paneID,
                                 grantID: grantID, grantRevision: grantRevision, relativePath: path,
                                 directoryIdentity: identity ?? rootIdentity, filter: filter, generation: generation)
    }

    func validate() async throws {
        try check()
    }
    private func check() throws {
        lock.lock(); defer { lock.unlock() }
        if closed || revoked { throw ProjectError.permissionLost }
    }
    func revoke() { lock.lock(); revoked = true; lock.unlock() }
    var isClosed: Bool { lock.lock(); defer { lock.unlock() }; return closed }
    func close() async { beforeClose?(); closeNow() }
    private func closeNow() {
        lock.lock(); defer { lock.unlock() }
        guard !closed else { return }
        closed = true
        if ownsDescriptor { _ = Darwin.close(descriptor) }
        reservation?.release(); reservation = nil
    }
    deinit { closeNow() }
}

/// All delegates use directory-only opens. Hook and counters are test-only;
/// callbacks may rename a fixture or block a simulated kernel call deterministically.
final class ReaderObservedFileSystem: ReaderFileSystem, @unchecked Sendable {
    private let base = ReaderPOSIXFileSystem()
    private let lock = NSLock()
    private var openedNames: [Data] = []
    private var streamCount = 0
    private var liveStreamCount = 0
    private var readCount = 0
    var beforeRead: (@Sendable () throws -> Void)?
    var beforeOpen: (@Sendable (Data) throws -> Void)?
    var afterMetadata: (@Sendable (Int32) throws -> Void)?
    var orderedNames: [Data]?
    var syntheticEntries = false
    var spoofDeviceForEntries = false

    var opens: [Data] { lock.lock(); defer { lock.unlock() }; return openedNames }
    var streams: Int { lock.lock(); defer { lock.unlock() }; return streamCount }
    var liveStreams: Int { lock.lock(); defer { lock.unlock() }; return liveStreamCount }
    var reads: Int { lock.lock(); defer { lock.unlock() }; return readCount }
    func metadata(of descriptor: Int32) throws -> ReaderMetadata {
        let value = try base.metadata(of: descriptor)
        try afterMetadata?(descriptor)
        return value
    }
    func metadata(at name: Data, in descriptor: Int32) throws -> ReaderMetadata {
        if syntheticEntries {
            var value = Darwin.stat()
            value.st_dev = try base.metadata(of: descriptor).identity.device + (spoofDeviceForEntries ? 1 : 0)
            value.st_ino = 77
            value.st_mode = mode_t(S_IFREG)
            return try ReaderMetadata(value)
        }
        return try base.metadata(at: name, in: descriptor)
    }
    func openDirectory(at name: Data, in descriptor: Int32) throws -> Int32 {
        lock.lock(); openedNames.append(name); lock.unlock()
        try beforeOpen?(name)
        return try base.openDirectory(at: name, in: descriptor)
    }
    func makeStream(owning descriptor: Int32) throws -> any ReaderDirectoryStream {
        let stream = try base.makeStream(owning: descriptor)
        lock.lock(); streamCount += 1; liveStreamCount += 1; lock.unlock()
        return ReaderObservedStream(base: stream, owner: self, orderedNames: orderedNames)
    }
    func close(_ descriptor: Int32) { base.close(descriptor) }
    fileprivate func willRead() throws {
        lock.lock(); readCount += 1; lock.unlock()
        try beforeRead?()
    }
    fileprivate func didCloseStream() { lock.lock(); liveStreamCount -= 1; lock.unlock() }
}

private final class ReaderObservedStream: ReaderDirectoryStream, @unchecked Sendable {
    let base: any ReaderDirectoryStream
    let owner: ReaderObservedFileSystem
    let orderedNames: [Data]?
    var index = 0
    var closed = false
    var descriptor: Int32 { base.descriptor }
    init(base: any ReaderDirectoryStream, owner: ReaderObservedFileSystem, orderedNames: [Data]?) {
        self.base = base; self.owner = owner; self.orderedNames = orderedNames
    }
    func nextName() throws -> Data? {
        try owner.willRead()
        if let orderedNames {
            guard index < orderedNames.count else { return nil }
            defer { index += 1 }
            return orderedNames[index]
        }
        return try base.nextName()
    }
    func close() {
        guard !closed else { return }
        closed = true
        base.close()
        owner.didCloseStream()
    }
    deinit { close() }
}

final class ReaderOneShot: @unchecked Sendable {
    private let lock = NSLock()
    private var used = false
    func run(_ body: () throws -> Void) rethrows {
        lock.lock(); let shouldRun = !used; used = true; lock.unlock()
        if shouldRun { try body() }
    }
}

final class ReaderGate: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    private var released = false
    private let semaphore = DispatchSemaphore(value: 0)
    var arrivals: Int { lock.lock(); defer { lock.unlock() }; return count }
    func enter() {
        lock.lock()
        if released { lock.unlock(); return }
        count += 1
        lock.unlock()
        // Test failure cannot strand the entire Swift test process forever.
        _ = semaphore.wait(timeout: .now() + 10)
    }
    func release() {
        lock.lock(); released = true; let waiting = count; lock.unlock()
        for _ in 0..<waiting { semaphore.signal() }
    }
}

final class ReaderAdvancingClock: ReaderClock, @unchecked Sendable {
    private let lock = NSLock()
    private var time: UInt64 = 0
    func now() -> UInt64 {
        lock.lock(); defer { lock.unlock() }
        defer { time += 50_000_000 }
        return time
    }
}

final class ReaderMaximum: @unchecked Sendable {
    private let lock = NSLock()
    private var stored = 0
    func observe(_ value: Int) { lock.lock(); stored = max(stored, value); lock.unlock() }
    var value: Int { lock.lock(); defer { lock.unlock() }; return stored }
}
