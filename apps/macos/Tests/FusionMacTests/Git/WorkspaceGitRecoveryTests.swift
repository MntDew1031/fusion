import Foundation
import XCTest
@testable import FusionMac

@MainActor
final class WorkspaceGitRecoveryTests: XCTestCase {
    func testResumeRequiresCurrentlyDisplayedVerifiedManifest() {
        let store = WorkspaceGitStore(), worker = ControlledOperation()
        var constructed = false
        XCTAssertFalse(store.recover(request: .resume(operationID: UUID(), manifestSHA256: Data(repeating: 0, count: 32))) {
            constructed = true; return worker
        })
        XCTAssertFalse(constructed)
        XCTAssertFalse(store.isRecovering)
    }
    func testQuitReceiptIncludesRecoveryAndCannotDrainBlockedOwner() async {
        let store = WorkspaceGitStore(), worker = ControlledOperation()
        let before = store.capture()
        XCTAssertTrue(store.recover(request: .inspect) { worker })
        XCTAssertFalse(store.matches(before))
        XCTAssertFalse(store.canRead)
        XCTAssertFalse(store.canRecover)
        let current = store.capture(), attempt = UUID()
        XCTAssertTrue(current.requiresDrain)
        XCTAssertTrue(store.freeze(current, attemptID: attempt))
        let firstDrain = await store.drain(current, attemptID: attempt)
        XCTAssertFalse(firstDrain)
        XCTAssertTrue(store.isRecovering)
        XCTAssertTrue(worker.wasCancelled)
        worker.finish()
        await store.waitForRecovery()
        XCTAssertTrue(store.matches(current))
        let finalDrain = await store.drain(current, attemptID: attempt)
        XCTAssertTrue(finalDrain)
        XCTAssertFalse(store.canRecover, "Quit hold must survive completion")
        store.thaw(attemptID: attempt)
        XCTAssertTrue(store.canRecover)
    }

    func testPaneScopedCloseAlsoRetainsAppPrivateRecovery() async {
        let store = WorkspaceGitStore(), worker = ControlledOperation()
        XCTAssertTrue(store.recover(request: .inspect) { worker })
        let pane = UUID(), receipt = store.capture(paneIDs: [pane]), attempt = UUID()
        XCTAssertTrue(receipt.requiresDrain)
        XCTAssertTrue(store.freeze(receipt, attemptID: attempt))
        store.retire(paneIDs: [pane])
        XCTAssertTrue(store.isRecovering)
        let drained = await store.drain(receipt, attemptID: attempt)
        XCTAssertFalse(drained)
        worker.finish()
        await store.waitForRecovery()
        XCTAssertTrue(store.matches(receipt))
        store.thaw(attemptID: attempt)
    }

    func testClosedWindowKeepsWorkerUntilPhysicalSettlement() async {
        let store = WorkspaceGitStore(), worker = ControlledOperation()
        XCTAssertTrue(store.recover(request: .inspect) { worker })
        let first = await store.finishClosedWindow()
        XCTAssertFalse(first)
        XCTAssertTrue(store.isRecovering)
        XCTAssertTrue(worker.wasCancelled)
        XCTAssertFalse(store.canRecover)
        worker.finish()
        await store.waitForRecovery()
        let second = await store.finishClosedWindow()
        XCTAssertTrue(second)
        XCTAssertFalse(store.isRecovering)
        XCTAssertFalse(store.canRead, "A retired window never reopens admission")
    }

    func testConcurrentAdmissionAndFactoryReentrancyAreRejected() async {
        let store = WorkspaceGitStore(), worker = ControlledOperation()
        var nestedFactoryCalls = 0
        XCTAssertTrue(store.recover(request: .inspect) {
            let duringAdmission = store.capture()
            XCTAssertFalse(store.freeze(duringAdmission, attemptID: UUID()))
            XCTAssertFalse(store.recover(request: .inspect) { nestedFactoryCalls += 1; return worker })
            return worker
        })
        XCTAssertFalse(store.recover(request: .inspect) { nestedFactoryCalls += 1; return worker })
        XCTAssertEqual(nestedFactoryCalls, 0)
        worker.finish()
        await store.waitForRecovery()
        XCTAssertTrue(store.canRecover)
    }

    func testRealInventoryUsesWindowOwnedWorkerAndPublishesAfterClosure() async throws {
        let base = URL(fileURLWithPath: "/private/tmp/fusion-recovery-window-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: base) }
        let store = WorkspaceGitStore(), budget = ProjectResourceBudget()
        XCTAssertTrue(store.recover(request: .inspect) {
            NativeGitRecoveryOperation(rootURL: base.appendingPathComponent("recovery"), request: .inspect, budget: budget)
        })
        await store.waitForRecovery()
        XCTAssertEqual(store.recoverySnapshot?.entries.count, 0)
        let inventory = try XCTUnwrap(store.recoverySnapshot)
        let root = base.appendingPathComponent("recovery")
        var located: [URL] = []
        let request = NativeGitRecoveryOperation.Request.locateFolder(inventory)
        XCTAssertTrue(store.recover(request: request, onFolderLocated: { located.append($0) }) {
            NativeGitRecoveryOperation(rootURL: root, request: request, budget: budget)
        })
        await store.waitForRecovery()
        XCTAssertEqual(located.map(\.path), [root.path])
        XCTAssertNil(store.recoveryMessage)
        XCTAssertFalse(store.isRecovering)
        XCTAssertFalse(store.capture().requiresDrain)
        try FileManager.default.moveItem(at: root, to: base.appendingPathComponent("other-recovery"))
        XCTAssertTrue(store.recover(request: request, onFolderLocated: { located.append($0) }) {
            NativeGitRecoveryOperation(rootURL: root, request: request, budget: budget)
        })
        await store.waitForRecovery()
        XCTAssertEqual(located.map(\.path), [root.path], "Do not reveal a replacement folder.")
        XCTAssertNil(store.recoverySnapshot)
        XCTAssertEqual(budget.snapshot().count(.fileDescriptor), 0)
    }

    func testPreparationActionRejectsChangedDiskThenClearsFreshSelection() async throws {
        let base = URL(fileURLWithPath: "/private/tmp/fusion-preparation-window-" + UUID().uuidString)
        let root = base.appendingPathComponent("recovery"), metadata = root.appendingPathComponent(".retention")
        try FileManager.default.createDirectory(at: metadata, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: base) }
        let file = metadata.appendingPathComponent(UUID().uuidString.lowercased() + ".pending")
        try Data("original preparation".utf8).write(to: file)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
        let store = WorkspaceGitStore(), budget = ProjectResourceBudget()
        func run(_ request: NativeGitRecoveryOperation.Request) async {
            XCTAssertTrue(store.recover(request: request) {
                NativeGitRecoveryOperation(rootURL: root, request: request, budget: budget)
            })
            await store.waitForRecovery()
        }
        await run(.inspect)
        let old = try XCTUnwrap(store.recoverySnapshot), preparation = try XCTUnwrap(old.preparations.first)
        try Data("changed preparation".utf8).write(to: file)
        await run(.removePreparation(old, preparation))
        XCTAssertEqual(try Data(contentsOf: file), Data("changed preparation".utf8))
        XCTAssertNil(store.recoverySnapshot)
        XCTAssertTrue(store.recoveryMessage?.contains("changed") == true)
        await run(.inspect)
        let fresh = try XCTUnwrap(store.recoverySnapshot), current = try XCTUnwrap(fresh.preparations.first)
        await run(.removePreparation(fresh, current))
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
        XCTAssertTrue(store.recoveryMessage?.contains("preparation cleared") == true)
        XCTAssertFalse(store.isRecovering)
        XCTAssertEqual(budget.snapshot().count(.fileDescriptor), 0)
    }
}

private final class ControlledOperation: NativeGitRecoveryOperating, @unchecked Sendable {
    let operationID = UUID()
    private let lock = NSLock()
    private var settled = false, cancelled = false
    private var continuation: CheckedContinuation<NativeGitRecoveryOperation.Outcome, Never>?
    var isSettled: Bool { lock.withLock { settled } }
    var wasCancelled: Bool { lock.withLock { cancelled } }
    func result() async -> NativeGitRecoveryOperation.Outcome {
        await withCheckedContinuation { value in
            let ready = lock.withLock { () -> Bool in
                if settled { return true }
                continuation = value
                return false
            }
            if ready { value.resume(returning: .failed(.cancelled, requiresInspection: false)) }
        }
    }
    func cancel() { lock.withLock { cancelled = true } }
    func drain() async -> Bool { cancel(); return isSettled }
    func finish() {
        let pending = lock.withLock { () -> CheckedContinuation<NativeGitRecoveryOperation.Outcome, Never>? in
            settled = true
            let result = continuation; continuation = nil
            return result
        }
        pending?.resume(returning: .failed(.cancelled, requiresInspection: false))
    }
}
