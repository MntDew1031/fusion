import Darwin
import Foundation
import XCTest
@testable import FusionMac

final class NativeChatGPTNamespaceLeaseTests: XCTestCase {
    func testReadOnlyAdmissionDoesNotCreateMissingRootOrLock() throws {
        let parent = try fixture()
        let missing = parent.appendingPathComponent("missing")
        XCTAssertThrowsError(try NativeChatGPTNamespaceLease(rootURL: missing, createRoot: false))
        XCTAssertFalse(FileManager.default.fileExists(atPath: missing.path))
        XCTAssertThrowsError(try NativeChatGPTNamespaceLease(rootURL: parent, createRoot: false))
        XCTAssertFalse(FileManager.default.fileExists(atPath: parent.appendingPathComponent(".siwc-owner").path))
        let created = try NativeChatGPTNamespaceLease(rootURL: missing)
        XCTAssertEqual(created.releaseAfterOwnedDrain(), .settled)
        let restored = try NativeChatGPTNamespaceLease(rootURL: missing, createRoot: false)
        XCTAssertEqual(restored.releaseAfterOwnedDrain(), .settled)
    }

    func testExclusiveNamespaceLeaseCanBeReopenedOnlyAfterRelease() throws {
        let root = try fixture()
        let owner = try NativeChatGPTNamespaceLease(rootURL: root)
        try owner.checkCurrent()
        XCTAssertThrowsError(try NativeChatGPTNamespaceLease(rootURL: root)) {
            XCTAssertEqual($0 as? NativeChatGPTNamespaceError, .busy)
        }
        XCTAssertEqual(owner.releaseAfterOwnedDrain(), .settled)
        XCTAssertThrowsError(try owner.checkCurrent())
        let successor = try NativeChatGPTNamespaceLease(rootURL: root)
        XCTAssertEqual(successor.releaseAfterOwnedDrain(), .settled)
        XCTAssertEqual(owner.releaseAfterOwnedDrain(), .settled)
    }

    func testSymlinkRootAndLockAndHardlinkedLockAreRefused() throws {
        let parent = try fixture()
        let real = parent.appendingPathComponent("real")
        try FileManager.default.createDirectory(at: real, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        let link = parent.appendingPathComponent("linked")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: real)
        XCTAssertThrowsError(try NativeChatGPTNamespaceLease(rootURL: link))
        let foreign = parent.appendingPathComponent("foreign")
        XCTAssertTrue(FileManager.default.createFile(atPath: foreign.path, contents: Data(), attributes: [.posixPermissions: 0o600]))
        try FileManager.default.createSymbolicLink(at: real.appendingPathComponent(".siwc-owner"), withDestinationURL: foreign)
        XCTAssertThrowsError(try NativeChatGPTNamespaceLease(rootURL: real))
        let hard = parent.appendingPathComponent("hard")
        try FileManager.default.createDirectory(at: hard, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        XCTAssertEqual(Darwin.link(foreign.path, hard.appendingPathComponent(".siwc-owner").path), 0)
        XCTAssertThrowsError(try NativeChatGPTNamespaceLease(rootURL: hard))
    }

    func testReplacementOfRootOrLockInvalidatesTheOriginalOwner() throws {
        let parent = try fixture()
        let root = parent.appendingPathComponent("account")
        let owner = try NativeChatGPTNamespaceLease(rootURL: root)
        let retained = parent.appendingPathComponent("retained")
        try FileManager.default.moveItem(at: root, to: retained)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        XCTAssertThrowsError(try owner.checkCurrent())
        XCTAssertEqual(owner.releaseAfterOwnedDrain(), .settled)
        let next = try NativeChatGPTNamespaceLease(rootURL: root)
        let lock = root.appendingPathComponent(".siwc-owner")
        try FileManager.default.moveItem(at: lock, to: root.appendingPathComponent("retained-lock"))
        XCTAssertTrue(FileManager.default.createFile(atPath: lock.path, contents: Data(), attributes: [.posixPermissions: 0o600]))
        XCTAssertThrowsError(try next.checkCurrent())
        XCTAssertEqual(next.releaseAfterOwnedDrain(), .settled)
    }

    func testUnsafeExistingModesAndNonemptyLockAreNotRepaired() throws {
        let parent = try fixture()
        let unsafe = parent.appendingPathComponent("unsafe")
        try FileManager.default.createDirectory(at: unsafe, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o755])
        XCTAssertThrowsError(try NativeChatGPTNamespaceLease(rootURL: unsafe))
        var info = stat()
        XCTAssertEqual(lstat(unsafe.path, &info), 0)
        XCTAssertEqual(info.st_mode & 0o777, 0o755)
        let root = parent.appendingPathComponent("nonempty")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        let lock = root.appendingPathComponent(".siwc-owner")
        let bytes = Data("preserve fixture".utf8)
        XCTAssertTrue(FileManager.default.createFile(atPath: lock.path, contents: bytes, attributes: [.posixPermissions: 0o600]))
        XCTAssertThrowsError(try NativeChatGPTNamespaceLease(rootURL: root))
        XCTAssertEqual(try Data(contentsOf: lock), bytes)
    }

    func testTemporaryRootCloseUncertaintyStaysPoisonedWithoutRetryingReusedDescriptor() throws {
        try verifyCloseUncertainty(duringTraversal: false)
    }

    func testTraversalCloseUncertaintyStaysPoisonedWithoutRetryingReusedDescriptor() throws {
        try verifyCloseUncertainty(duringTraversal: true)
    }

    private func verifyCloseUncertainty(duringTraversal: Bool) throws {
        let root = try fixture(), probe = NamespaceCloseProbe()
        let owner = try NativeChatGPTNamespaceLease(rootURL: root, closeDescriptor: { probe.close($0) })
        // Each component closes its parent, then checkCurrent closes the named root.
        let target = duringTraversal ? 1 : root.path.split(separator: "/").count + 1
        probe.arm(after: target)
        XCTAssertThrowsError(try owner.checkCurrent()) {
            XCTAssertEqual($0 as? NativeChatGPTNamespaceError, .cleanupIncomplete)
        }
        let callsAfterFailure = probe.calls
        XCTAssertThrowsError(try owner.checkCurrent()) {
            XCTAssertEqual($0 as? NativeChatGPTNamespaceError, .cleanupIncomplete)
        }
        XCTAssertEqual(probe.calls, callsAfterFailure, "Poisoned check must not touch descriptors again")
        let reused = try XCTUnwrap(probe.reused)
        XCTAssertGreaterThanOrEqual(fcntl(reused, F_GETFD), 0)
        XCTAssertEqual(owner.releaseAfterOwnedDrain(), .ownershipUnknown)
        let callsAfterRelease = probe.calls
        XCTAssertEqual(owner.releaseAfterOwnedDrain(), .ownershipUnknown)
        XCTAssertEqual(probe.calls, callsAfterRelease)
        XCTAssertGreaterThanOrEqual(fcntl(reused, F_GETFD), 0, "Uncertain descriptor number must never be retried")
        _ = Darwin.close(reused)
    }

    private func fixture() throws -> URL {
        let root = try disposablePath("fusion-siwc-namespace")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        return root
    }
}

private final class NamespaceCloseProbe: @unchecked Sendable {
    private let lock = NSLock()
    private var remaining: Int?
    private var count = 0
    private var replacement: Int32?
    var calls: Int { lock.withLock { count } }
    var reused: Int32? { lock.withLock { replacement } }
    func arm(after count: Int) { lock.withLock { remaining = count } }
    func close(_ fd: Int32) -> Int32 {
        let fail = lock.withLock { () -> Bool in
            count += 1
            guard let prior = remaining else { return false }
            remaining = prior - 1
            if prior == 1 { remaining = nil; return true }
            return false
        }
        let result = Darwin.close(fd)
        if fail {
            let reused = Darwin.open("/dev/null", O_RDONLY | O_CLOEXEC)
            lock.withLock { replacement = reused >= 0 ? reused : nil }
            errno = EINTR
            return -1
        }
        return result
    }
}
