import Darwin
import Foundation
import XCTest
import FusionCore
@testable import FusionMac

/// Test-only capability over a newly minted disposable root; no bookmark or OS
/// permission grant, and deliberately not a production metadata-lease adapter.
final class ContentTestLease: ProjectContentReadLease, @unchecked Sendable {
    let root: ReaderTestLease
    let source: EditorSourceBinding
    var descriptor: Int32 { root.descriptor }
    private let lock = NSLock()
    private var claimed = false
    private var closes = 0
    private var validations = 0
    var rejectValidation: Int?
    var validationGate: ContentAsyncGate?
    var gatedValidation: Int?
    var closeGate: ContentAsyncGate?
    var beforeClose: (@Sendable () -> Void)?
    var closeCount: Int { lock.lock(); defer { lock.unlock() }; return closes }
    var validationCount: Int { lock.lock(); defer { lock.unlock() }; return validations }

    init(rootURL: URL, path: [Data], budget: ProjectResourceBudget, windowID: UUID = UUID(),
         expectedFileIdentity: ProjectFileIdentity? = nil, expectedRootIdentity: ProjectFileIdentity? = nil,
         syntheticSourcePath: ProjectRelativePath? = nil) throws {
        root = try ReaderTestLease(url: rootURL, budget: budget, windowID: windowID)
        let components = try path.map { try ProjectRawName(bytes: $0) }
        var full = Data(rootURL.path.utf8)
        for component in path { full.append(47); full.append(component) }
        var metadata = Darwin.stat()
        let terminated = full.map { CChar(bitPattern: $0) } + [0]
        guard terminated.withUnsafeBufferPointer({ Darwin.lstat($0.baseAddress!, &metadata) }) == 0 else {
            throw ProjectFileContentError.readFailed
        }
        source = try EditorSourceBinding(profileID: root.profileID, windowID: windowID, paneID: UUID(),
            grantID: root.grantID, grantRevision: 1, authorityEpoch: UUID(),
            rootIdentity: expectedRootIdentity ?? root.rootIdentity,
            relativePath: syntheticSourcePath ?? ProjectRelativePath(components: components),
            fileIdentity: expectedFileIdentity ?? ProjectDescriptorIdentity(metadata: metadata).fileIdentity)
    }

    func claim() async throws { try claimNow() }
    private func claimNow() throws {
        lock.lock(); defer { lock.unlock() }
        guard !claimed, closes == 0 else { throw ProjectError.permissionLost }
        claimed = true
    }
    func validate() async throws {
        let count = nextValidation()
        if let validationGate, gatedValidation == nil || gatedValidation == count { await validationGate.enter() }
        if count == rejectValidation { throw ProjectError.permissionLost }
        try await root.validate()
    }
    private func nextValidation() -> Int {
        lock.lock(); defer { lock.unlock() }; validations += 1; return validations
    }
    func close() async {
        beforeClose?()
        if let closeGate { await closeGate.enter() }
        countClose()
        await root.close()
    }
    private func countClose() { lock.lock(); closes += 1; lock.unlock() }
}

actor ContentAsyncGate {
    private var entered = false
    private var released = false
    private var entryWaiters: [CheckedContinuation<Void, Never>] = []
    private var releaseWaiters: [CheckedContinuation<Void, Never>] = []
    func enter() async {
        entered = true
        entryWaiters.forEach { $0.resume() }; entryWaiters.removeAll()
        if !released { await withCheckedContinuation { releaseWaiters.append($0) } }
    }
    func waitForEntry() async {
        if !entered { await withCheckedContinuation { entryWaiters.append($0) } }
    }
    func release() {
        released = true
        releaseWaiters.forEach { $0.resume() }; releaseWaiters.removeAll()
    }
}

final class ContentBlockingGate: @unchecked Sendable {
    let entered = XCTestExpectation(description: "content worker entered controlled syscall")
    private let semaphore = DispatchSemaphore(value: 0)
    private let once = ReaderOneShot()
    func enter() {
        once.run {
            entered.fulfill()
            _ = semaphore.wait(timeout: .now() + 10)
        }
    }
    func release() { semaphore.signal() }
}

final class ContentObservedFileSystem: ProjectContentFileSystem, @unchecked Sendable {
    private let base = ProjectContentPOSIXFileSystem()
    private let lock = NSLock()
    private var fileOpens = 0
    private var directoryOpens = 0
    private var liveDescriptors = Set<Int32>()
    private var requests: [(Int, Int)] = []
    private var offMain = true
    var beforeOpenFile: (@Sendable (Data, Int32) throws -> Void)?
    var beforeOpenDirectory: (@Sendable (Data, Int32) throws -> Void)?
    var beforeRead: (@Sendable () throws -> Void)?
    var afterRead: (@Sendable () throws -> Void)?
    var adjustMetadata: (@Sendable (Darwin.stat) -> Darwin.stat)?
    var localAPFS = true
    var maximumChunk: Int?
    var suppliedRead: (@Sendable (Int, Int) throws -> Data)?
    var openedFiles: Int { lock.lock(); defer { lock.unlock() }; return fileOpens }
    var openedDirectories: Int { lock.lock(); defer { lock.unlock() }; return directoryOpens }
    var liveCount: Int { lock.lock(); defer { lock.unlock() }; return liveDescriptors.count }
    var readRequests: [(Int, Int)] { lock.lock(); defer { lock.unlock() }; return requests }
    var allOffMain: Bool { lock.lock(); defer { lock.unlock() }; return offMain }

    private func observe() { lock.lock(); offMain = offMain && !Thread.isMainThread; lock.unlock() }
    func metadata(of descriptor: Int32) throws -> ProjectContentMetadata {
        observe()
        var value = Darwin.stat()
        guard Darwin.fstat(descriptor, &value) == 0 else { throw ProjectFileContentError.readFailed }
        return try ProjectContentMetadata(adjustMetadata?(value) ?? value)
    }
    func metadata(at name: Data, in descriptor: Int32) throws -> ProjectContentMetadata {
        observe()
        var value = Darwin.stat()
        let terminated = name.map { CChar(bitPattern: $0) } + [0]
        guard terminated.withUnsafeBufferPointer({ Darwin.fstatat(descriptor, $0.baseAddress!, &value, AT_SYMLINK_NOFOLLOW) }) == 0 else {
            throw ProjectFileContentError.changed
        }
        return try ProjectContentMetadata(adjustMetadata?(value) ?? value)
    }
    func isLocalAPFS(_ descriptor: Int32) throws -> Bool { observe(); return try localAPFS && base.isLocalAPFS(descriptor) }
    func openDirectory(at name: Data, in descriptor: Int32) throws -> Int32 {
        observe(); try beforeOpenDirectory?(name, descriptor)
        let fd = try base.openDirectory(at: name, in: descriptor)
        lock.lock(); directoryOpens += 1; liveDescriptors.insert(fd); lock.unlock()
        return fd
    }
    func openFile(at name: Data, in descriptor: Int32) throws -> Int32 {
        observe(); try beforeOpenFile?(name, descriptor)
        let fd = try base.openFile(at: name, in: descriptor)
        lock.lock(); fileOpens += 1; liveDescriptors.insert(fd); lock.unlock()
        return fd
    }
    func read(_ descriptor: Int32, offset: Int, count: Int) throws -> Data {
        observe()
        lock.lock(); requests.append((offset, count)); lock.unlock()
        try beforeRead?()
        let bytes = try suppliedRead?(offset, count) ?? base.read(descriptor, offset: offset, count: min(count, maximumChunk ?? count))
        try afterRead?()
        return bytes
    }
    func close(_ descriptor: Int32) {
        observe(); base.close(descriptor)
        lock.lock(); liveDescriptors.remove(descriptor); lock.unlock()
    }
}

extension XCTestCase {
    func expectContentError<E: Error & Equatable>(_ expected: E, file: StaticString = #filePath, line: UInt = #line,
                                                _ body: () async throws -> EditorDocument) async {
        do { _ = try await body(); XCTFail("Expected a content-read failure", file: file, line: line) }
        catch { XCTAssertEqual(error as? E, expected, file: file, line: line) }
    }
}
