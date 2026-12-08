import Darwin
import Foundation
import XCTest
import FusionCore
@testable import FusionMac

final class LocalDirectoryReaderResourceTests: XCTestCase {
    func testWindowCursorCapacityIsReservedBeforeOpeningNinthStream() async throws {
        try await checkCursorAdmission(windowLimited: true)
    }

    func testGlobalCursorCapacityIsReservedBeforeOpeningThirtyThirdStream() async throws {
        try await checkCursorAdmission(windowLimited: false)
    }

    func testOldCancellationCannotCloseNewerSamePaneCursorWhileDisposalWaits() async throws {
        let fixture = try ProjectDirectoryFixture()
        let budget = ProjectResourceBudget()
        let original = try ReaderTestLease(url: fixture.root, budget: budget)
        let fs = ReaderObservedFileSystem()
        fs.orderedNames = (0..<300).map { Data("file-\($0)".utf8) }; fs.syntheticEntries = true
        let readGate = ReaderGate()
        let closeGate = ReaderGate()
        defer { readGate.release(); closeGate.release() }
        fs.beforeRead = { readGate.enter() }
        let reader = LocalDirectoryReader(budget: budget, fileSystem: fs, clock: ReaderFrozenClock())
        var active: [Task<DirectoryPage, Error>] = []
        for index in 0..<2 {
            let lease = ReaderTestLease(borrowing: original)
            let binding = try lease.binding()
            active.append(Task { try await reader.start(root: lease, binding: binding) })
            try await eventually { readGate.arrivals == index + 1 }
        }
        let paneID = UUID()
        let old = ReaderTestLease(borrowing: original)
        old.beforeClose = { closeGate.enter() }
        let oldBinding = try old.binding(paneID: paneID)
        let oldTask = Task { try await reader.start(root: old, binding: oldBinding) }
        try await eventually { budget.snapshot().count(.queuedEnumeration) == 1 }
        let cancellation = Task { await reader.cancel(windowID: original.windowID, paneID: paneID) }
        try await eventually { closeGate.arrivals == 1 }
        readGate.release()
        for task in active { _ = try await task.value }
        let newer = ReaderTestLease(borrowing: original)
        let newerBinding = try newer.binding(paneID: paneID, generation: 2)
        let page = try await reader.start(root: newer, binding: newerBinding)
        let cursor = try XCTUnwrap(page.nextCursor)
        closeGate.release()
        await cancellation.value
        await expect(.cancelled) { try await oldTask.value }
        XCTAssertFalse(newer.isClosed)
        let continuation = try await reader.next(cursor, expecting: newerBinding)
        XCTAssertEqual(continuation.entries.count, 44)
        XCTAssertEqual(continuation.completeness, .complete)
        await reader.shutdown()
        await original.close()
        XCTAssertEqual(budget.snapshot().reservations, 0)
    }

    func testCancelFlagsWholeCapturedWorkerBatchBeforeAwaitingQueuedDisposal() async throws {
        let fixture = try ProjectDirectoryFixture()
        let budget = ProjectResourceBudget()
        let original = try ReaderTestLease(url: fixture.root, budget: budget)
        let fs = ReaderObservedFileSystem()
        let readGate = ReaderGate()
        let closeGate = ReaderGate()
        defer { readGate.release(); closeGate.release() }
        fs.beforeRead = { readGate.enter() }
        let reader = LocalDirectoryReader(budget: budget, fileSystem: fs)
        let paneID = UUID()
        var active: [Task<DirectoryPage, Error>] = []
        for index in 0..<2 {
            let lease = ReaderTestLease(borrowing: original)
            let binding = try lease.binding(paneID: paneID)
            active.append(Task { try await reader.start(root: lease, binding: binding) })
            try await eventually { readGate.arrivals == index + 1 }
        }
        let queuedLease = ReaderTestLease(borrowing: original)
        queuedLease.beforeClose = { closeGate.enter() }
        let binding = try queuedLease.binding(paneID: paneID)
        let queued = Task { try await reader.start(root: queuedLease, binding: binding) }
        try await eventually { budget.snapshot().count(.queuedEnumeration) == 1 }
        let cancellation = Task { await reader.cancel(windowID: original.windowID, paneID: paneID) }
        try await eventually { closeGate.arrivals == 1 }
        readGate.release()
        for task in active { await expect(.cancelled) { try await task.value } }
        XCTAssertEqual(fs.liveStreams, 0)
        XCTAssertEqual(budget.snapshot().count(.activeEnumeration), 0)
        closeGate.release()
        await cancellation.value
        await expect(.cancelled) { try await queued.value }
        await reader.shutdown()
        await original.close()
        XCTAssertEqual(budget.snapshot().reservations, 0)
    }

    func testDirectorySyscallsRunOnDedicatedBlockingExecutor() async throws {
        let fixture = try ProjectDirectoryFixture()
        let budget = ProjectResourceBudget()
        let fs = ReaderObservedFileSystem()
        let operations = ReaderMaximum()
        fs.beforeOpen = { _ in
            XCTAssertTrue(ReaderBlockingExecutor.isExecuting)
            XCTAssertFalse(Thread.isMainThread)
            operations.observe(1)
        }
        fs.beforeRead = {
            XCTAssertTrue(ReaderBlockingExecutor.isExecuting)
            XCTAssertFalse(Thread.isMainThread)
            operations.observe(2)
        }
        fs.afterMetadata = { _ in XCTAssertTrue(ReaderBlockingExecutor.isExecuting) }
        let lease = try ReaderTestLease(url: fixture.root, budget: budget)
        let reader = LocalDirectoryReader(budget: budget, fileSystem: fs)
        let page = try await reader.start(root: lease, binding: lease.binding())
        XCTAssertEqual(page.completeness, .complete)
        XCTAssertEqual(operations.value, 2)
        XCTAssertEqual(budget.snapshot().reservations, 0)
    }

    func testConcurrentShutdownWaitsForEntireRetiredCursorBatch() async throws {
        let fixture = try ProjectDirectoryFixture()
        let budget = ProjectResourceBudget()
        let fs = ReaderObservedFileSystem()
        fs.orderedNames = (0..<300).map { Data("file-\($0)".utf8) }; fs.syntheticEntries = true
        let reader = LocalDirectoryReader(budget: budget, fileSystem: fs, clock: ReaderFrozenClock())
        let gate = ReaderGate()
        let once = ReaderOneShot()
        defer { gate.release() }
        for _ in 0..<2 {
            let lease = try ReaderTestLease(url: fixture.root, budget: budget)
            lease.beforeClose = { once.run { gate.enter() } }
            let page = try await reader.start(root: lease, binding: lease.binding())
            XCTAssertNotNil(page.nextCursor)
        }
        let first = Task { await reader.shutdown() }
        try await eventually { gate.arrivals == 1 }
        let started = ReaderMaximum()
        let returned = ReaderMaximum()
        let second = Task { started.observe(1); await reader.shutdown(); returned.observe(1) }
        try await eventually { started.value == 1 }
        try await Task.sleep(for: .milliseconds(10))
        XCTAssertEqual(returned.value, 0)
        XCTAssertGreaterThan(budget.snapshot().count(.rootScope), 0)
        gate.release()
        await first.value
        await second.value
        XCTAssertEqual(budget.snapshot().reservations, 0)
    }

    func testCancellationRetainsActualKernelResourcesUntilCallReturns() async throws {
        let fixture = try ProjectDirectoryFixture()
        let budget = ProjectResourceBudget()
        let fs = ReaderObservedFileSystem()
        let gate = ReaderGate()
        defer { gate.release() }
        fs.beforeRead = { gate.enter() }
        let reader = LocalDirectoryReader(budget: budget, fileSystem: fs)
        let lease = try ReaderTestLease(url: fixture.root, budget: budget)
        let binding = try lease.binding()
        let task = Task { try await reader.start(root: lease, binding: binding) }
        try await eventually { gate.arrivals == 1 }
        task.cancel()
        await reader.cancel(windowID: binding.windowID, paneID: binding.paneID)
        XCTAssertFalse(lease.isClosed)
        XCTAssertEqual(budget.snapshot().count(.activeEnumeration), 1)
        XCTAssertEqual(budget.snapshot().count(.fileDescriptor), 2)
        XCTAssertEqual(budget.snapshot().count(.rootScope), 1)
        XCTAssertEqual(budget.snapshot().count(.cursor), 1, "A first-page stream is charged before its first read")
        gate.release()
        await expect(.cancelled) { try await task.value }
        XCTAssertTrue(lease.isClosed)
        XCTAssertEqual(budget.snapshot().reservations, 0)
    }

    func testRevocationDuringKernelWorkDiscardsOutputAndKeepsLeaseUntilReturn() async throws {
        let fixture = try ProjectDirectoryFixture()
        let budget = ProjectResourceBudget()
        let fs = ReaderObservedFileSystem()
        let gate = ReaderGate()
        defer { gate.release() }
        fs.beforeRead = { gate.enter() }
        let reader = LocalDirectoryReader(budget: budget, fileSystem: fs)
        let lease = try ReaderTestLease(url: fixture.root, budget: budget)
        let binding = try lease.binding()
        let task = Task { try await reader.start(root: lease, binding: binding) }
        try await eventually { gate.arrivals == 1 }
        lease.revoke()
        XCTAssertFalse(lease.isClosed)
        XCTAssertEqual(budget.snapshot().count(.fileDescriptor), 2)
        gate.release()
        await expect(.permissionLost) { try await task.value }
        XCTAssertTrue(lease.isClosed)
        XCTAssertEqual(budget.snapshot().reservations, 0)
    }

    func testPerWindowAdmissionAndQueueLimitAndQueuedCancellation() async throws {
        let fixture = try ProjectDirectoryFixture()
        let budget = ProjectResourceBudget()
        let original = try ReaderTestLease(url: fixture.root, budget: budget)
        let fs = ReaderObservedFileSystem()
        let gate = ReaderGate()
        defer { gate.release() }
        fs.beforeRead = { gate.enter() }
        let reader = LocalDirectoryReader(budget: budget, fileSystem: fs)
        var requests: [(ReaderTestLease, Task<DirectoryPage, Error>)] = []
        for index in 0..<10 {
            let lease = ReaderTestLease(borrowing: original)
            let binding = try lease.binding()
            requests.append((lease, Task { try await reader.start(root: lease, binding: binding) }))
            if index < 2 { try await eventually { gate.arrivals == index + 1 } }
            else { try await eventually { budget.snapshot().count(.queuedEnumeration) == index - 1 } }
        }
        XCTAssertEqual(budget.snapshot().count(.activeEnumeration), 2)
        XCTAssertEqual(budget.snapshot().count(.queuedEnumeration), 8)
        XCTAssertEqual(fs.streams, 2)
        let rejected = ReaderTestLease(borrowing: original)
        await expect(.windowQueueLimit) { try await reader.start(root: rejected, binding: rejected.binding()) }
        XCTAssertTrue(rejected.isClosed)
        let queued = requests[2]
        queued.1.cancel()
        await expect(.cancelled) { try await queued.1.value }
        XCTAssertTrue(queued.0.isClosed)
        XCTAssertEqual(budget.snapshot().count(.queuedEnumeration), 7)
        XCTAssertEqual(fs.streams, 2, "A cancelled queued operation never starts a stream")
        let shutdown = Task { await reader.shutdown() }
        try await eventually { budget.snapshot().count(.queuedEnumeration) == 0 }
        XCTAssertEqual(budget.snapshot().count(.activeEnumeration), 2)
        XCTAssertFalse(requests[0].0.isClosed)
        gate.release()
        await shutdown.value
        for (_, task) in requests { await expect(.cancelled) { try await task.value } }
        await original.close()
        XCTAssertEqual(budget.snapshot().reservations, 0)
    }

    func testGlobalAdmissionAndQueueLimitAcrossWindows() async throws {
        let fixture = try ProjectDirectoryFixture()
        let budget = ProjectResourceBudget()
        let original = try ReaderTestLease(url: fixture.root, budget: budget)
        let fs = ReaderObservedFileSystem()
        let gate = ReaderGate()
        defer { gate.release() }
        fs.beforeRead = { gate.enter() }
        let reader = LocalDirectoryReader(budget: budget, fileSystem: fs)
        let windows = (0..<5).map { _ in UUID() }
        var tasks: [Task<DirectoryPage, Error>] = []
        for index in 0..<4 {
            let lease = ReaderTestLease(borrowing: original, windowID: windows[index / 2])
            let binding = try lease.binding()
            tasks.append(Task { try await reader.start(root: lease, binding: binding) })
            try await eventually { gate.arrivals == index + 1 }
        }
        for index in 0..<32 {
            let lease = ReaderTestLease(borrowing: original, windowID: windows[index / 8])
            let binding = try lease.binding()
            tasks.append(Task { try await reader.start(root: lease, binding: binding) })
            try await eventually { budget.snapshot().count(.queuedEnumeration) == index + 1 }
        }
        XCTAssertEqual(budget.snapshot().count(.activeEnumeration), 4)
        XCTAssertEqual(fs.streams, 4)
        let rejected = ReaderTestLease(borrowing: original, windowID: windows[4])
        await expect(.globalQueueLimit) { try await reader.start(root: rejected, binding: rejected.binding()) }
        XCTAssertTrue(rejected.isClosed)
        let shutdown = Task { await reader.shutdown() }
        try await eventually { budget.snapshot().count(.queuedEnumeration) == 0 }
        XCTAssertEqual(budget.snapshot().count(.activeEnumeration), 4)
        gate.release()
        await shutdown.value
        for task in tasks { await expect(.cancelled) { try await task.value } }
        await original.close()
        XCTAssertEqual(budget.snapshot().reservations, 0)
    }

    func testCursorLRUEvictsOldestInactiveInWindowWithoutAffectingNewerCursor() async throws {
        let fixture = try ProjectDirectoryFixture()
        let budget = ProjectResourceBudget()
        let original = try ReaderTestLease(url: fixture.root, budget: budget)
        let fs = ReaderObservedFileSystem()
        fs.orderedNames = (0..<300).map { Data("file-\($0)".utf8) }; fs.syntheticEntries = true
        let reader = LocalDirectoryReader(budget: budget, fileSystem: fs, clock: ReaderFrozenClock())
        var cursors: [DirectoryCursor] = []
        var leases: [ReaderTestLease] = []
        for _ in 0..<9 {
            let lease = ReaderTestLease(borrowing: original)
            leases.append(lease)
            let page = try await reader.start(root: lease, binding: lease.binding())
            cursors.append(try XCTUnwrap(page.nextCursor))
        }
        XCTAssertEqual(budget.snapshot().count(.cursor), 8)
        XCTAssertTrue(leases[0].isClosed)
        XCTAssertFalse(leases[1].isClosed)
        await expect(.invalidCursor) { try await reader.next(cursors[0], expecting: cursors[0].binding) }
        let next = try await reader.next(cursors[1], expecting: cursors[1].binding)
        XCTAssertEqual(next.entries.count, 44)
        XCTAssertEqual(next.completeness, .complete)
        await reader.shutdown()
        await original.close()
        XCTAssertEqual(budget.snapshot().reservations, 0)
    }

    func testGlobalCursorLimitEvictsInactiveAcrossWindows() async throws {
        let fixture = try ProjectDirectoryFixture()
        let budget = ProjectResourceBudget()
        let original = try ReaderTestLease(url: fixture.root, budget: budget)
        let fs = ReaderObservedFileSystem()
        fs.orderedNames = (0..<300).map { Data("file-\($0)".utf8) }; fs.syntheticEntries = true
        let reader = LocalDirectoryReader(budget: budget, fileSystem: fs, clock: ReaderFrozenClock())
        let windows = (0..<5).map { _ in UUID() }
        var first: DirectoryCursor?
        for index in 0..<33 {
            let lease = ReaderTestLease(borrowing: original, windowID: windows[index / 8])
            let page = try await reader.start(root: lease, binding: lease.binding())
            if index == 0 { first = page.nextCursor }
        }
        XCTAssertEqual(budget.snapshot().count(.cursor), 32)
        XCTAssertEqual(budget.snapshot().count(.fileDescriptor), 33)
        let evicted = try XCTUnwrap(first)
        await expect(.invalidCursor) { try await reader.next(evicted, expecting: evicted.binding) }
        await reader.shutdown()
        await original.close()
        XCTAssertEqual(budget.snapshot().reservations, 0)
    }

    func testDescriptorBudgetReservationPrecedesOpenAndFailureConsumesRoot() async throws {
        let fixture = try ProjectDirectoryFixture()
        let budget = ProjectResourceBudget()
        let lease = try ReaderTestLease(url: fixture.root, budget: budget)
        let held = try budget.reserve([.init(.fileDescriptor, 95)])
        let fs = ReaderObservedFileSystem()
        let reader = LocalDirectoryReader(budget: budget, fileSystem: fs)
        await expect(.fileDescriptorLimit) { try await reader.start(root: lease, binding: lease.binding()) }
        XCTAssertTrue(fs.opens.isEmpty)
        XCTAssertTrue(lease.isClosed)
        XCTAssertEqual(budget.snapshot().count(.fileDescriptor), 95)
        held.release()
        XCTAssertEqual(budget.snapshot().reservations, 0)
    }

    func testCooperativeTimeBudgetChecksAtSixtyFourRawEntries() async throws {
        let fixture = try ProjectDirectoryFixture()
        let budget = ProjectResourceBudget()
        let fs = ReaderObservedFileSystem()
        fs.orderedNames = (0..<200).map { Data(".hidden-\($0)".utf8) }
        let lease = try ReaderTestLease(url: fixture.root, budget: budget)
        let reader = LocalDirectoryReader(budget: budget, fileSystem: fs, clock: ReaderAdvancingClock())
        let page = try await reader.start(root: lease, binding: lease.binding())
        XCTAssertEqual(fs.reads, 64)
        XCTAssertTrue(page.entries.isEmpty)
        XCTAssertEqual(page.completeness, .partial)
        await reader.shutdown()
        XCTAssertEqual(budget.snapshot().reservations, 0)
    }

    func testInvalidRawComponentFailsClosedAndDoesNotBecomeCStringPrefix() async throws {
        let fixture = try ProjectDirectoryFixture()
        let budget = ProjectResourceBudget()
        let fs = ReaderObservedFileSystem()
        fs.orderedNames = [Data([97, 0, 98])]
        let lease = try ReaderTestLease(url: fixture.root, budget: budget)
        let reader = LocalDirectoryReader(budget: budget, fileSystem: fs)
        await expect(.invalidName) { try await reader.start(root: lease, binding: lease.binding()) }
        XCTAssertEqual(budget.snapshot().reservations, 0)
    }

    func testDepthSixtyFourUsesBoundedTemporaryDescriptors() async throws {
        let fixture = try ProjectDirectoryFixture()
        var target = fixture.root
        var components: [ProjectRawName] = []
        for _ in 0..<64 {
            target.appendPathComponent("d", isDirectory: true)
            try FileManager.default.createDirectory(at: target, withIntermediateDirectories: false)
            components.append(try ProjectRawName(bytes: Data([100])))
        }
        let budget = ProjectResourceBudget()
        let lease = try ReaderTestLease(url: fixture.root, budget: budget)
        let fs = ReaderObservedFileSystem()
        let maximum = ReaderMaximum()
        fs.beforeOpen = { _ in maximum.observe(budget.snapshot().count(.fileDescriptor)) }
        let fd = target.path.withCString { Darwin.open($0, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC) }
        let identity = try ProjectDescriptorIdentity.read(fd).fileIdentity
        Darwin.close(fd)
        let binding = try lease.binding(path: ProjectRelativePath(components: components), identity: identity)
        let reader = LocalDirectoryReader(budget: budget, fileSystem: fs)
        let page = try await reader.start(root: lease, binding: binding)
        XCTAssertEqual(page.completeness, .complete)
        XCTAssertEqual(maximum.value, 4, "Root + cursor + current/next temporary descriptors, not all ancestors")
        XCTAssertEqual(budget.snapshot().reservations, 0)
    }

    private func eventually(_ condition: () -> Bool, file: StaticString = #filePath, line: UInt = #line) async throws {
        let deadline = ContinuousClock.now + .seconds(3)
        while !condition() {
            guard ContinuousClock.now < deadline else {
                XCTFail("Condition did not settle", file: file, line: line)
                throw ProjectError.workBudgetExceeded
            }
            try await Task.sleep(for: .milliseconds(1))
        }
    }

    private func checkCursorAdmission(windowLimited: Bool) async throws {
        let fixture = try ProjectDirectoryFixture()
        let budget = ProjectResourceBudget()
        let original = try ReaderTestLease(url: fixture.root, budget: budget)
        let fs = ReaderObservedFileSystem()
        fs.orderedNames = (0..<300).map { Data("file-\($0)".utf8) }; fs.syntheticEntries = true
        let reader = LocalDirectoryReader(budget: budget, fileSystem: fs, clock: ReaderFrozenClock())
        let windows = (0..<5).map { _ in UUID() }
        let limit = windowLimited ? 8 : 32
        var leases: [ReaderTestLease] = []
        for index in 0..<limit {
            let lease = ReaderTestLease(borrowing: original, windowID: windows[windowLimited ? 0 : index / 8])
            leases.append(lease)
            let page = try await reader.start(root: lease, binding: lease.binding())
            XCTAssertNotNil(page.nextCursor)
        }
        XCTAssertEqual(fs.liveStreams, limit)
        let gate = ReaderGate()
        defer { gate.release() }
        fs.beforeRead = { gate.enter() }
        let nextLease = ReaderTestLease(borrowing: original, windowID: windows[windowLimited ? 0 : 4])
        let binding = try nextLease.binding()
        let task = Task { try await reader.start(root: nextLease, binding: binding) }
        try await eventually { gate.arrivals == 1 }
        XCTAssertEqual(fs.liveStreams, limit, "No speculative stream may open above the live-cursor ceiling")
        XCTAssertEqual(budget.snapshot().count(.cursor), limit)
        XCTAssertTrue(leases[0].isClosed, "LRU disposal must finish before opening the new stream")
        task.cancel()
        gate.release()
        await expect(.cancelled) { try await task.value }
        await reader.shutdown()
        await original.close()
        XCTAssertEqual(fs.liveStreams, 0)
        XCTAssertEqual(budget.snapshot().reservations, 0)
    }

    private func expect(_ expected: ProjectError, _ operation: () async throws -> DirectoryPage,
                        file: StaticString = #filePath, line: UInt = #line) async {
        do { _ = try await operation(); XCTFail("Expected \(expected)", file: file, line: line) }
        catch { XCTAssertEqual(error as? ProjectError, expected, file: file, line: line) }
    }
}
