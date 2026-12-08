import Foundation
import FusionCore
import XCTest
@testable import FusionMac

/// Real descriptor/stream work uses only newly minted, empty test directories.
/// The gates suspend an actual reader boundary, never a user folder or app UI.
@MainActor
final class LocalDirectoryReaderQuiescenceTests: XCTestCase {
    func testScopedBarrierJoinsWorkerPreviouslyCancelledByLightweightAPI() async throws {
        let fixture = try ProjectDirectoryFixture(), budget = ProjectResourceBudget()
        let fs = ReaderObservedFileSystem(), gate = ReaderGate()
        defer { gate.release() }
        fs.beforeRead = { gate.enter() }
        let reader = LocalDirectoryReader(budget: budget, fileSystem: fs)
        let lease = try ReaderTestLease(url: fixture.root, budget: budget), binding = try lease.binding()
        let work = Task { try await reader.start(root: lease, binding: binding) }
        try await quiescenceEventually { gate.arrivals == 1 }
        await reader.cancel(windowID: binding.windowID, paneID: binding.paneID)
        XCTAssertFalse(lease.isClosed)
        var completed = false
        let began = QuiescenceSignal()
        let barrier = Task {
            await began.signal()
            await reader.quiesce(windowID: binding.windowID, paneID: binding.paneID)
            XCTAssertTrue(lease.isClosed, "A successful barrier must follow actual lease disposal")
            XCTAssertEqual(budget.snapshot().reservations, 0)
            completed = true
        }
        await began.wait()
        await Task.yield()
        XCTAssertFalse(completed)
        XCTAssertEqual(budget.snapshot().count(.activeEnumeration), 1)
        XCTAssertEqual(budget.snapshot().count(.rootScope), 1)
        XCTAssertEqual(fs.liveStreams, 1)
        gate.release()
        await barrier.value
        do { _ = try await work.value; XCTFail("Cancelled work cannot publish") }
        catch { XCTAssertEqual(error as? ProjectError, .cancelled) }
        XCTAssertTrue(completed)
    }

    func testScopedBarrierIncludesWholeCursorBatchAlreadyRetiredByEarlierCancel() async throws {
        let fixture = try ProjectDirectoryFixture(), budget = ProjectResourceBudget()
        let fs = partialFileSystem(), gate = ReaderGate(), once = ReaderOneShot()
        defer { gate.release() }
        let reader = LocalDirectoryReader(budget: budget, fileSystem: fs, clock: ReaderFrozenClock())
        let windowID = UUID(), paneID = UUID()
        var leases: [ReaderTestLease] = []
        for _ in 0..<2 {
            let lease = try ReaderTestLease(url: fixture.root, budget: budget, windowID: windowID)
            lease.beforeClose = { once.run { gate.enter() } }
            leases.append(lease)
            let page = try await reader.start(root: lease, binding: lease.binding(paneID: paneID))
            XCTAssertNotNil(page.nextCursor)
        }
        let cancellation = Task { await reader.cancel(windowID: windowID, paneID: paneID) }
        try await quiescenceEventually { gate.arrivals == 1 }
        var completed = false
        let began = QuiescenceSignal()
        let barrier = Task {
            await began.signal()
            await reader.quiesce(windowID: windowID, paneID: paneID)
            XCTAssertTrue(leases.allSatisfy(\.isClosed))
            XCTAssertEqual(budget.snapshot().reservations, 0)
            completed = true
        }
        await began.wait(); await Task.yield()
        XCTAssertFalse(completed)
        XCTAssertEqual(budget.snapshot().count(.rootScope), 2)
        gate.release()
        await cancellation.value; await barrier.value
        XCTAssertTrue(completed)
    }

    func testScopedSnapshotDoesNotCancelNewerSamePaneListingDuringOldDisposal() async throws {
        let fixture = try ProjectDirectoryFixture(), budget = ProjectResourceBudget()
        let fs = partialFileSystem(), gate = ReaderGate()
        defer { gate.release() }
        let reader = LocalDirectoryReader(budget: budget, fileSystem: fs, clock: ReaderFrozenClock())
        let old = try ReaderTestLease(url: fixture.root, budget: budget), paneID = UUID()
        old.beforeClose = { gate.enter() }
        let page = try await reader.start(root: old, binding: old.binding(paneID: paneID))
        XCTAssertNotNil(page.nextCursor)
        let barrier = Task { await reader.quiesce(windowID: old.windowID, paneID: paneID) }
        // This is inside quiesce's owned disposal, so membership was captured.
        try await quiescenceEventually { gate.arrivals == 1 }
        let newer = try ReaderTestLease(url: fixture.root, budget: budget, windowID: old.windowID)
        let binding = try newer.binding(paneID: paneID, generation: 2)
        let nextPage = try await reader.start(root: newer, binding: binding)
        let cursor = try XCTUnwrap(nextPage.nextCursor)
        gate.release(); await barrier.value
        XCTAssertTrue(old.isClosed); XCTAssertFalse(newer.isClosed)
        let finalPage = try await reader.next(cursor, expecting: binding)
        XCTAssertEqual(finalPage.entries.count, 44)
        XCTAssertEqual(finalPage.completeness, .complete)
        XCTAssertEqual(budget.snapshot().reservations, 0)
    }

    func testQuiescingDifferentScopeDoesNotCancelUnrelatedHeldWorker() async throws {
        let fixture = try ProjectDirectoryFixture(), budget = ProjectResourceBudget()
        let fs = ReaderObservedFileSystem(), gate = ReaderGate()
        defer { gate.release() }
        fs.beforeRead = { gate.enter() }
        let reader = LocalDirectoryReader(budget: budget, fileSystem: fs)
        let lease = try ReaderTestLease(url: fixture.root, budget: budget), binding = try lease.binding()
        let work = Task { try await reader.start(root: lease, binding: binding) }
        try await quiescenceEventually { gate.arrivals == 1 }
        await reader.quiesce(windowID: binding.windowID, paneID: UUID())
        await reader.quiesce(windowID: UUID(), paneID: binding.paneID)
        XCTAssertFalse(lease.isClosed); XCTAssertEqual(fs.liveStreams, 1)
        gate.release()
        let page = try await work.value
        XCTAssertEqual(page.completeness, .complete)
        XCTAssertEqual(budget.snapshot().reservations, 0)
    }
}

@MainActor
final class ProjectTreeQuiescenceTests: XCTestCase {
    func testCloseJoinsRealWorkerAfterEscapeRemovedPresentationTask() async throws {
        try await closeHeldWorker(cancelWithEscape: true)
    }

    func testCloseJoinsRealWorkerAfterCollapseRemovedPresentationTask() async throws {
        try await closeHeldWorker(cancelWithEscape: false)
    }

    func testCloseWaitsForPreSubmitLeaseAcquisitionAndLateLeaseDisposal() async throws {
        let fixture = try ProjectDirectoryFixture(), budget = ProjectResourceBudget()
        let lease = try ReaderTestLease(url: fixture.root, budget: budget)
        let provider = QuiescenceHold(), disposal = QuiescenceHold()
        let reader = QuiescenceReaderProbe(LocalDirectoryReader(budget: budget))
        let tree = ProjectTreeStore(windowID: lease.windowID, paneID: UUID(), reader: reader, budget: budget)
        await tree.setContext(context(lease), leaseProvider: {
            await provider.enter()
            return QuiescenceLateLease(base: lease, closeGate: disposal)
        })
        tree.openRoot(); await provider.waitUntilEntered()
        XCTAssertTrue(tree.cancelKeyboardLoading())
        var completed = false
        let closing = Task { await tree.close(); completed = true }
        await reader.quiescenceReturned.wait()
        XCTAssertFalse(completed, "No reader job exists yet, but the tree still owns its lease provider")
        await provider.release(); await disposal.waitUntilEntered()
        XCTAssertFalse(completed); XCTAssertFalse(lease.isClosed)
        XCTAssertEqual(budget.snapshot().count(.rootScope), 1)
        await disposal.release(); await closing.value
        XCTAssertTrue(lease.isClosed); XCTAssertNil(tree.context)
        XCTAssertEqual(budget.snapshot().reservations, 0)
    }

    func testSupersededCloseStillJoinsOldProviderWithoutRetiringNewGeneration() async throws {
        let fixture = try ProjectDirectoryFixture(), budget = ProjectResourceBudget()
        let old = try ReaderTestLease(url: fixture.root, budget: budget)
        let provider = QuiescenceHold()
        let reader = QuiescenceReaderProbe(LocalDirectoryReader(budget: budget,
            fileSystem: partialFileSystem(), clock: ReaderFrozenClock()))
        let tree = ProjectTreeStore(windowID: old.windowID, paneID: UUID(), reader: reader, budget: budget)
        await tree.setContext(context(old), leaseProvider: { await provider.enter(); return old })
        tree.openRoot(); await provider.waitUntilEntered()
        var completed = false
        let closing = Task { await tree.close(); completed = true }
        await reader.quiescenceReturned.wait()
        let newer = try ReaderTestLease(url: fixture.root, budget: budget, windowID: old.windowID)
        let next = context(newer)
        await tree.setContext(next, leaseProvider: { newer })
        tree.openRoot(); await tree.waitForPendingRequests()
        XCTAssertEqual(tree.directories[.root]?.phase, .partial)
        XCTAssertFalse(completed)
        await provider.release(); await closing.value
        XCTAssertTrue(old.isClosed); XCTAssertFalse(newer.isClosed)
        XCTAssertEqual(tree.context, next)
        XCTAssertEqual(tree.visibleRows.count, 256)
        await tree.close()
        XCTAssertTrue(newer.isClosed); XCTAssertEqual(budget.snapshot().reservations, 0)
    }

    func testCloseJoinsCursorCleanupBeforeUnderlyingReaderActorAdmission() async throws {
        for refresh in [false, true] {
            let fixture = try ProjectDirectoryFixture(), budget = ProjectResourceBudget()
            let lease = try ReaderTestLease(url: fixture.root, budget: budget)
            let closeGate = QuiescenceHold()
            let reader = QuiescenceReaderProbe(LocalDirectoryReader(budget: budget,
                fileSystem: partialFileSystem(), clock: ReaderFrozenClock()), closeGate: closeGate)
            let tree = ProjectTreeStore(windowID: lease.windowID, paneID: UUID(), reader: reader, budget: budget)
            await tree.setContext(context(lease), leaseProvider: { lease })
            tree.openRoot(); await tree.waitForPendingRequests()
            let cleanup = Task {
                if refresh { await tree.refresh(.root) } else { await tree.collapse(.root) }
            }
            await closeGate.waitUntilEntered()
            var completed = false
            let closing = Task { await tree.close(); completed = true }
            await reader.quiescenceReturned.wait()
            XCTAssertTrue(lease.isClosed, "The real reader is drained independently")
            XCTAssertFalse(completed, "The captured cleanup caller must also finish")
            await closeGate.release(); await cleanup.value; await closing.value
            XCTAssertNil(tree.context); XCTAssertEqual(budget.snapshot().reservations, 0)
        }
    }

    private func closeHeldWorker(cancelWithEscape: Bool) async throws {
        let fixture = try ProjectDirectoryFixture(), budget = ProjectResourceBudget()
        let lease = try ReaderTestLease(url: fixture.root, budget: budget)
        let fs = ReaderObservedFileSystem(), gate = ReaderGate()
        defer { gate.release() }
        fs.beforeRead = { gate.enter() }
        let reader = QuiescenceReaderProbe(LocalDirectoryReader(budget: budget, fileSystem: fs))
        let tree = ProjectTreeStore(windowID: lease.windowID, paneID: UUID(), reader: reader, budget: budget)
        await tree.setContext(context(lease), leaseProvider: { lease })
        tree.openRoot()
        try await quiescenceEventually { gate.arrivals == 1 }
        if cancelWithEscape { XCTAssertTrue(tree.cancelKeyboardLoading()) }
        else { await tree.collapse(.root) }
        var completed = false
        let closing = Task {
            await tree.close()
            XCTAssertTrue(lease.isClosed)
            XCTAssertEqual(budget.snapshot().reservations, 0)
            completed = true
        }
        await reader.quiescenceEntered.wait()
        XCTAssertFalse(completed)
        XCTAssertFalse(lease.isClosed); XCTAssertEqual(fs.liveStreams, 1)
        XCTAssertEqual(budget.snapshot().count(.activeEnumeration), 1)
        gate.release(); await closing.value
        XCTAssertTrue(completed); XCTAssertNil(tree.context)
    }
}

private func context(_ lease: ReaderTestLease) -> ProjectTreeStore.Context {
    ProjectTreeStore.Context(profileID: lease.profileID, grantID: lease.grantID,
        grantRevision: lease.grantRevision, rootIdentity: lease.rootIdentity)
}

private func partialFileSystem() -> ReaderObservedFileSystem {
    let fs = ReaderObservedFileSystem()
    fs.orderedNames = (0..<300).map { Data("file-\($0)".utf8) }; fs.syntheticEntries = true
    return fs
}

private func quiescenceEventually(_ condition: @Sendable () -> Bool) async throws {
    let deadline = ContinuousClock.now.advanced(by: .seconds(3))
    while !condition() {
        guard ContinuousClock.now < deadline else { XCTFail("Held reader boundary was not reached"); throw ProjectError.cancelled }
        try await Task.sleep(for: .milliseconds(1))
    }
}

private actor QuiescenceSignal {
    private var signalled = false
    private var waiters: [CheckedContinuation<Void, Never>] = []
    func signal() { signalled = true; let old = waiters; waiters.removeAll(); old.forEach { $0.resume() } }
    func wait() async { if !signalled { await withCheckedContinuation { waiters.append($0) } } }
}

private actor QuiescenceHold {
    private var entered = false, released = false
    private var entryWaiters: [CheckedContinuation<Void, Never>] = []
    private var releaseWaiters: [CheckedContinuation<Void, Never>] = []
    func enter() async {
        entered = true
        let old = entryWaiters; entryWaiters.removeAll(); old.forEach { $0.resume() }
        if !released { await withCheckedContinuation { releaseWaiters.append($0) } }
    }
    func waitUntilEntered() async {
        if !entered { await withCheckedContinuation { entryWaiters.append($0) } }
    }
    func release() { released = true; let old = releaseWaiters; releaseWaiters.removeAll(); old.forEach { $0.resume() } }
}

private struct QuiescenceLateLease: ProjectReaderRootLease {
    let base: ReaderTestLease
    let closeGate: QuiescenceHold
    var profileID: LocalProfileID { base.profileID }
    var grantID: ProjectGrantID { base.grantID }
    var grantRevision: UInt64 { base.grantRevision }
    var windowID: UUID { base.windowID }
    var rootIdentity: ProjectFileIdentity { base.rootIdentity }
    var descriptor: Int32 { base.descriptor }
    func validate() async throws { try await base.validate() }
    func close() async { await closeGate.enter(); await base.close() }
}

private actor QuiescenceReaderProbe: ProjectDirectoryReading {
    let base: LocalDirectoryReader
    let closeGate: QuiescenceHold?
    nonisolated let quiescenceEntered = QuiescenceSignal()
    nonisolated let quiescenceReturned = QuiescenceSignal()
    init(_ base: LocalDirectoryReader, closeGate: QuiescenceHold? = nil) { self.base = base; self.closeGate = closeGate }
    func start(root: any ProjectReaderRootLease, binding: ProjectCursorBinding) async throws -> DirectoryPage {
        try await base.start(root: root, binding: binding)
    }
    func next(_ cursor: DirectoryCursor, expecting binding: ProjectCursorBinding) async throws -> DirectoryPage {
        try await base.next(cursor, expecting: binding)
    }
    func close(_ cursor: DirectoryCursor) async { await closeGate?.enter(); await base.close(cursor) }
    func cancel(windowID: UUID, paneID: UUID) async { await base.cancel(windowID: windowID, paneID: paneID) }
    func quiesce(windowID: UUID, paneID: UUID) async {
        await quiescenceEntered.signal()
        await base.quiesce(windowID: windowID, paneID: paneID)
        await quiescenceReturned.signal()
    }
    func shutdown() async { await base.shutdown() }
}
