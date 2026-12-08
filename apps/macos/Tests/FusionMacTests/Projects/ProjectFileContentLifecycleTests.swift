import Foundation
import XCTest
import FusionCore
@testable import FusionMac

final class ProjectFileContentLifecycleTests: XCTestCase {
    func testDuplicateClaimDoesNotCloseOrInvalidateFirstReader() async throws {
        let fixture = try ProjectDirectoryFixture()
        try Data("text".utf8).write(to: fixture.root.appendingPathComponent("file"))
        let budget = ProjectResourceBudget(), fs = ContentObservedFileSystem(), gate = ContentAsyncGate()
        let lease = try ContentTestLease(rootURL: fixture.root, path: [Data("file".utf8)], budget: budget)
        lease.validationGate = gate; lease.gatedValidation = 1
        let reader = LocalProjectFileContentReader(budget: budget, fileSystem: fs)
        let first = Task { try await reader.read(consuming: lease) }
        await gate.waitForEntry()
        await expectContentError(ProjectError.permissionLost) { try await reader.read(consuming: lease) }
        XCTAssertEqual(lease.closeCount, 0)
        XCTAssertFalse(lease.root.isClosed)
        await gate.release()
        let result = try await first.value
        XCTAssertEqual(result.text, "text")
        XCTAssertEqual(lease.closeCount, 1)
        XCTAssertEqual(budget.snapshot().reservations, 0)
    }

    func testCancellationBeforeDispatchStillClosesSuccessfullyClaimedLease() async throws {
        let fixture = try ProjectDirectoryFixture()
        try Data("text".utf8).write(to: fixture.root.appendingPathComponent("file"))
        let budget = ProjectResourceBudget(), fs = ContentObservedFileSystem()
        let lease = try ContentTestLease(rootURL: fixture.root, path: [Data("file".utf8)], budget: budget)
        let reader = LocalProjectFileContentReader(budget: budget, fileSystem: fs)
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await reader.read(consuming: lease)
        }
        await expectContentError(ProjectFileContentError.cancelled) { try await task.value }
        XCTAssertEqual(lease.closeCount, 1)
        XCTAssertEqual(lease.validationCount, 0)
        XCTAssertEqual(fs.openedFiles, 0)
        XCTAssertEqual(budget.snapshot().reservations, 0)
    }

    func testCancellationWhileReadBlockedRetainsAllResourcesUntilActualReturn() async throws {
        let fixture = try ProjectDirectoryFixture()
        try Data("text".utf8).write(to: fixture.root.appendingPathComponent("file"))
        let budget = ProjectResourceBudget(), fs = ContentObservedFileSystem(), gate = ContentBlockingGate()
        fs.beforeRead = { gate.enter() }
        let lease = try ContentTestLease(rootURL: fixture.root, path: [Data("file".utf8)], budget: budget)
        let task = Task { try await LocalProjectFileContentReader(budget: budget, fileSystem: fs).read(consuming: lease) }
        await fulfillment(of: [gate.entered], timeout: 3)
        task.cancel()
        XCTAssertEqual(lease.closeCount, 0)
        XCTAssertEqual(fs.liveCount, 1)
        XCTAssertEqual(budget.snapshot().count(.activeContentRead), 1)
        XCTAssertEqual(budget.snapshot().count(.fileDescriptor), 2)
        XCTAssertEqual(budget.snapshot().count(.rootScope), 1)
        gate.release()
        await expectContentError(ProjectFileContentError.cancelled) { try await task.value }
        XCTAssertEqual(lease.closeCount, 1)
        XCTAssertEqual(fs.liveCount, 0)
        XCTAssertEqual(budget.snapshot().reservations, 0)
    }

    func testWholeLeaseCloseBarrierFinishesBeforeDocumentReturnAndSlotRelease() async throws {
        let fixture = try ProjectDirectoryFixture()
        try Data("text".utf8).write(to: fixture.root.appendingPathComponent("file"))
        let budget = ProjectResourceBudget(), fs = ContentObservedFileSystem(), gate = ContentAsyncGate()
        let lease = try ContentTestLease(rootURL: fixture.root, path: [Data("file".utf8)], budget: budget)
        lease.closeGate = gate
        let task = Task { try await LocalProjectFileContentReader(budget: budget, fileSystem: fs).read(consuming: lease) }
        await gate.waitForEntry()
        XCTAssertEqual(fs.liveCount, 0)
        XCTAssertEqual(lease.validationCount, 2)
        XCTAssertEqual(lease.closeCount, 0)
        XCTAssertEqual(budget.snapshot().count(.activeContentRead), 1)
        XCTAssertEqual(budget.snapshot().count(.rootScope), 1)
        await gate.release()
        let result = try await task.value
        XCTAssertEqual(result.text, "text")
        XCTAssertEqual(lease.closeCount, 1)
        XCTAssertEqual(budget.snapshot().reservations, 0)
    }

    func testPreAndPostLiveValidationFailuresCloseAndNeverPublish() async throws {
        let fixture = try ProjectDirectoryFixture()
        try Data("text".utf8).write(to: fixture.root.appendingPathComponent("file"))
        for rejection in [1, 2] {
            let budget = ProjectResourceBudget(), fs = ContentObservedFileSystem()
            let lease = try ContentTestLease(rootURL: fixture.root, path: [Data("file".utf8)], budget: budget)
            lease.rejectValidation = rejection
            await expectContentError(ProjectError.permissionLost) {
                try await LocalProjectFileContentReader(budget: budget, fileSystem: fs).read(consuming: lease)
            }
            XCTAssertEqual(fs.openedFiles, rejection == 1 ? 0 : 1)
            XCTAssertEqual(lease.closeCount, 1)
            XCTAssertEqual(fs.liveCount, 0)
            XCTAssertEqual(budget.snapshot().reservations, 0)
        }
    }

    func testCancellationDuringPostValidationDiscardsAlreadyReadSnapshot() async throws {
        let fixture = try ProjectDirectoryFixture()
        try Data("text".utf8).write(to: fixture.root.appendingPathComponent("file"))
        let budget = ProjectResourceBudget(), fs = ContentObservedFileSystem(), gate = ContentAsyncGate()
        let lease = try ContentTestLease(rootURL: fixture.root, path: [Data("file".utf8)], budget: budget)
        lease.validationGate = gate; lease.gatedValidation = 2
        let task = Task { try await LocalProjectFileContentReader(budget: budget, fileSystem: fs).read(consuming: lease) }
        await gate.waitForEntry()
        task.cancel()
        XCTAssertEqual(fs.liveCount, 0)
        XCTAssertEqual(lease.closeCount, 0)
        XCTAssertEqual(budget.snapshot().count(.activeContentRead), 1)
        await gate.release()
        await expectContentError(ProjectFileContentError.cancelled) { try await task.value }
        XCTAssertEqual(lease.closeCount, 1)
        XCTAssertEqual(budget.snapshot().reservations, 0)
    }

    func testGlobalAndPerWindowReadCapacityFailImmediatelyWithoutQueueing() async throws {
        let fixture = try ProjectDirectoryFixture()
        try Data("text".utf8).write(to: fixture.root.appendingPathComponent("file"))
        for sameWindow in [false, true] {
            let budget = ProjectResourceBudget(), fs = ContentObservedFileSystem()
            let window = UUID()
            let first = try budget.reserve([.init(.activeContentRead)], windowID: sameWindow ? window : UUID())
            let second = sameWindow ? nil : try budget.reserve([.init(.activeContentRead)], windowID: UUID())
            let lease = try ContentTestLease(rootURL: fixture.root, path: [Data("file".utf8)], budget: budget, windowID: window)
            await expectContentError(ProjectFileContentError.busy) {
                try await LocalProjectFileContentReader(budget: budget, fileSystem: fs).read(consuming: lease)
            }
            XCTAssertEqual(fs.openedFiles, 0)
            XCTAssertEqual(lease.closeCount, 1)
            XCTAssertEqual(budget.snapshot().count(.activeContentRead), sameWindow ? 1 : 2)
            first.release(); second?.release()
            XCTAssertEqual(budget.snapshot().reservations, 0)
        }
    }

    func testDescriptorCapacityCheckedBeforeOpeningAndReadSlotReleased() async throws {
        let fixture = try ProjectDirectoryFixture()
        try Data("text".utf8).write(to: fixture.root.appendingPathComponent("file"))
        let budget = ProjectResourceBudget(), fs = ContentObservedFileSystem()
        let lease = try ContentTestLease(rootURL: fixture.root, path: [Data("file".utf8)], budget: budget)
        let held = try budget.reserve([.init(.fileDescriptor, ProjectLimits.maximumFileDescriptors - 1)])
        await expectContentError(ProjectFileContentError.fileDescriptorLimit) {
            try await LocalProjectFileContentReader(budget: budget, fileSystem: fs).read(consuming: lease)
        }
        XCTAssertEqual(fs.openedFiles, 0)
        XCTAssertEqual(fs.liveCount, 0)
        XCTAssertEqual(lease.closeCount, 1)
        XCTAssertEqual(budget.snapshot().count(.activeContentRead), 0)
        held.release()
        XCTAssertEqual(budget.snapshot().reservations, 0)
    }

    func testReadSyscallFailureClosesAllResourcesWithoutRetry() async throws {
        let fixture = try ProjectDirectoryFixture()
        try Data("text".utf8).write(to: fixture.root.appendingPathComponent("file"))
        let budget = ProjectResourceBudget(), fs = ContentObservedFileSystem()
        fs.suppliedRead = { _, _ in throw ProjectFileContentError.readFailed }
        let lease = try ContentTestLease(rootURL: fixture.root, path: [Data("file".utf8)], budget: budget)
        await expectContentError(ProjectFileContentError.readFailed) {
            try await LocalProjectFileContentReader(budget: budget, fileSystem: fs).read(consuming: lease)
        }
        XCTAssertEqual(fs.readRequests.count, 1)
        XCTAssertEqual(fs.liveCount, 0)
        XCTAssertEqual(lease.closeCount, 1)
        XCTAssertEqual(budget.snapshot().reservations, 0)
    }
}
