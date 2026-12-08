import Darwin
import Foundation
import FusionCore
import XCTest
@testable import FusionMac

@_silgen_name("mbr_uid_to_uuid")
private func writerUIDToUUID(_ id: uid_t, _ value: UnsafeMutablePointer<UInt8>) -> Int32

@MainActor
final class ProjectFileWriterTests: XCTestCase {
    func testCancelledCallerBeforeStartDoesNotBeginOrReachCoordinatorOrWorker() async throws {
        let h = try await WriteAccessHarness(); defer { try? h.fixture.remove() }
        let operation = try await makeOperation(h)
        let factory = WriterCoordinatorFactory { WriterPassThroughCoordinator() }
        let worker = WriterRecordingWorker()
        let writer = ProjectFileWriter(coordinatorFactory: factory, worker: worker)

        let execution = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await writer.execute(operation)
        }
        do {
            _ = try await execution.value
            XCTFail("Expected caller cancellation")
        } catch {
            XCTAssertTrue(error is CancellationError)
        }

        let terminal = await operation.terminalObservation()
        XCTAssertEqual(terminal.resolution, .cancelledBeforeCommit)
        XCTAssertTrue(terminal.cancellationRequested)
        XCTAssertEqual(factory.makeCount, 0)
        XCTAssertEqual(worker.snapshot().calls, 0)
        try await h.service.closeWindow(h.windowID)
        assertBalanced(h)
    }

    func testCallerCancellationDuringCoordinatorWaitRelaysAndDrainsBeforeReturning() async throws {
        let h = try await WriteAccessHarness(); defer { try? h.fixture.remove() }
        let operation = try await makeOperation(h)
        let coordinator = WriterHeldCoordinator()
        let worker = WriterRecordingWorker()
        let writer = ProjectFileWriter(
            coordinatorFactory: WriterCoordinatorFactory { coordinator }, worker: worker)
        let execution = Task { try await writer.execute(operation) }
        let entered = await Task.detached { coordinator.waitUntilEntered() }.value
        XCTAssertEqual(entered, .success)

        execution.cancel()
        coordinator.release()
        do {
            _ = try await execution.value
            XCTFail("Expected caller cancellation")
        } catch {
            XCTAssertTrue(error is CancellationError)
        }

        let terminal = await operation.terminalObservation()
        XCTAssertEqual(terminal.resolution, .cancelledBeforeCommit)
        XCTAssertTrue(terminal.cancellationRequested)
        XCTAssertEqual(worker.snapshot().calls, 0)
        try await h.service.closeWindow(h.windowID)
        assertBalanced(h)
    }

    func testCallerCancellationAfterAdmissionReturnsOnlyAfterCommitRiskDrain() async throws {
        let h = try await WriteAccessHarness(); defer { try? h.fixture.remove() }
        let operation = try await makeOperation(h)
        let entered = DispatchSemaphore(value: 0), release = DispatchSemaphore(value: 0)
        let worker = WriterRecordingWorker(mode: .block(entered: entered, release: release))
        let writer = ProjectFileWriter(
            coordinatorFactory: WriterCoordinatorFactory { WriterPassThroughCoordinator() },
            worker: worker)
        let before = try WriterPathObservation(sourceURL: h.sourceURL)
        let execution = Task { try await writer.execute(operation) }
        let admitted = await Task.detached { WriterSemaphore.wait(entered) }.value
        XCTAssertEqual(admitted, .success)

        execution.cancel()
        release.signal()
        let delivered = try await execution.value
        let terminal = await operation.terminalObservation()
        XCTAssertEqual(delivered, terminal)
        XCTAssertEqual(terminal.resolution, .commitRisk)
        XCTAssertTrue(terminal.cancellationRequested)
        XCTAssertTrue(terminal.commitMayHaveHappened)
        XCTAssertEqual(worker.snapshot().admissions, 1)
        XCTAssertEqual(try WriterPathObservation(sourceURL: h.sourceURL), before)
        try await h.service.closeWindow(h.windowID)
        assertBalanced(h)
    }

    func testEscapedConcurrentAdmissionKeepsAccessorOpenUntilBodyReturns() async throws {
        let h = try await WriteAccessHarness(); defer { try? h.fixture.remove() }
        let operation = try await makeOperation(h)
        let bodyEntered = DispatchSemaphore(value: 0)
        let releaseBody = DispatchSemaphore(value: 0)
        let bodyFinished = DispatchSemaphore(value: 0)
        let workerReturned = DispatchSemaphore(value: 0)
        let accessorReturned = DispatchSemaphore(value: 0)
        let order = WriterLockedValue<[String]>([])
        let worker = WriterRecordingWorker(mode: .escapeAdmission(
            bodyEntered: bodyEntered, releaseBody: releaseBody,
            bodyFinished: bodyFinished, workerReturned: workerReturned,
            attemptSecondAdmission: false, throwAfterLaunch: false, order: order))
        let coordinator = WriterObservedPassThroughCoordinator(
            accessorReturned: accessorReturned, order: order)
        let writer = ProjectFileWriter(
            coordinatorFactory: WriterCoordinatorFactory { coordinator }, worker: worker)
        let execution = Task { try await writer.execute(operation) }

        let entered = await Task.detached { WriterSemaphore.wait(bodyEntered) }.value
        let returned = await Task.detached { WriterSemaphore.wait(workerReturned) }.value
        let accessorFinishedEarly = await Task.detached {
            WriterSemaphore.wait(accessorReturned, timeout: .milliseconds(50))
        }.value
        XCTAssertEqual(entered, .success)
        XCTAssertEqual(returned, .success)
        XCTAssertEqual(accessorFinishedEarly, .timedOut)
        releaseBody.signal()
        let bodyDidFinish = await Task.detached { WriterSemaphore.wait(bodyFinished) }.value
        XCTAssertEqual(bodyDidFinish, .success)
        let terminal = try await execution.value

        XCTAssertEqual(terminal.resolution, .commitRisk)
        XCTAssertEqual(order.value, ["body", "accessor"])
        XCTAssertEqual(worker.snapshot().admissions, 1)
        let retained = try XCTUnwrap(worker.snapshot().retainedCapability)
        XCTAssertThrowsError(try retained.admitCommit {}) {
            XCTAssertEqual($0 as? ProjectFileWriteOperationError, .staleOperation)
        }
        try await h.service.closeWindow(h.windowID)
        assertBalanced(h)
    }

    func testErrorInvalidationJoinsEscapedAdmissionBeforeAccessorAndTerminalReturn() async throws {
        let h = try await WriteAccessHarness(); defer { try? h.fixture.remove() }
        let operation = try await makeOperation(h)
        let bodyEntered = DispatchSemaphore(value: 0)
        let releaseBody = DispatchSemaphore(value: 0)
        let bodyFinished = DispatchSemaphore(value: 0)
        let workerReturned = DispatchSemaphore(value: 0)
        let accessorReturned = DispatchSemaphore(value: 0)
        let order = WriterLockedValue<[String]>([])
        let worker = WriterRecordingWorker(mode: .escapeAdmission(
            bodyEntered: bodyEntered, releaseBody: releaseBody,
            bodyFinished: bodyFinished, workerReturned: workerReturned,
            attemptSecondAdmission: false, throwAfterLaunch: true, order: order))
        let coordinator = WriterObservedPassThroughCoordinator(
            accessorReturned: accessorReturned, order: order)
        let writer = ProjectFileWriter(
            coordinatorFactory: WriterCoordinatorFactory { coordinator }, worker: worker)
        let execution = Task { try await writer.execute(operation) }

        let entered = await Task.detached { WriterSemaphore.wait(bodyEntered) }.value
        let returned = await Task.detached { WriterSemaphore.wait(workerReturned) }.value
        let accessorFinishedEarly = await Task.detached {
            WriterSemaphore.wait(accessorReturned, timeout: .milliseconds(50))
        }.value
        XCTAssertEqual(entered, .success)
        XCTAssertEqual(returned, .success)
        XCTAssertEqual(accessorFinishedEarly, .timedOut)
        releaseBody.signal()
        let bodyDidFinish = await Task.detached { WriterSemaphore.wait(bodyFinished) }.value
        XCTAssertEqual(bodyDidFinish, .success)
        await XCTAssertThrowsErrorAsync(
            try await execution.value, ProjectFileWriteOperationError.coordinationFailed)

        XCTAssertEqual(order.value, ["body", "accessor"])
        let terminal = await operation.terminalObservation()
        XCTAssertEqual(terminal.resolution, .commitRisk)
        XCTAssertEqual(worker.snapshot().admissions, 1)
        try await h.service.closeWindow(h.windowID)
        assertBalanced(h)
    }

    func testConcurrentSecondAdmissionPoisonsAttemptWithoutEscapingAccessor() async throws {
        let h = try await WriteAccessHarness(); defer { try? h.fixture.remove() }
        let operation = try await makeOperation(h)
        let bodyEntered = DispatchSemaphore(value: 0)
        let releaseBody = DispatchSemaphore(value: 0)
        let bodyFinished = DispatchSemaphore(value: 0)
        let workerReturned = DispatchSemaphore(value: 0)
        let accessorReturned = DispatchSemaphore(value: 0)
        let order = WriterLockedValue<[String]>([])
        let worker = WriterRecordingWorker(mode: .escapeAdmission(
            bodyEntered: bodyEntered, releaseBody: releaseBody,
            bodyFinished: bodyFinished, workerReturned: workerReturned,
            attemptSecondAdmission: true, throwAfterLaunch: false, order: order))
        let coordinator = WriterObservedPassThroughCoordinator(
            accessorReturned: accessorReturned, order: order)
        let writer = ProjectFileWriter(
            coordinatorFactory: WriterCoordinatorFactory { coordinator }, worker: worker)
        let execution = Task { try await writer.execute(operation) }

        let entered = await Task.detached { WriterSemaphore.wait(bodyEntered) }.value
        let secondReturned = await Task.detached {
            WriterSemaphore.wait(workerReturned, timeout: .milliseconds(250))
        }.value
        XCTAssertEqual(entered, .success)
        XCTAssertEqual(secondReturned, .success)
        let accessorFinishedEarly = await Task.detached {
            WriterSemaphore.wait(accessorReturned, timeout: .milliseconds(50))
        }.value
        XCTAssertEqual(accessorFinishedEarly, .timedOut)
        releaseBody.signal()
        let bodyDidFinish = await Task.detached { WriterSemaphore.wait(bodyFinished) }.value
        XCTAssertEqual(bodyDidFinish, .success)
        await XCTAssertThrowsErrorAsync(
            try await execution.value, ProjectFileWriteOperationError.coordinationFailed)

        XCTAssertEqual(order.value, ["body", "accessor"])
        XCTAssertEqual(worker.snapshot().admissions, 1)
        let retained = try XCTUnwrap(worker.snapshot().retainedCapability)
        XCTAssertThrowsError(try retained.admitCommit {}) {
            XCTAssertEqual($0 as? ProjectFileWriteOperationError, .staleOperation)
        }
        let terminal = await operation.terminalObservation()
        XCTAssertEqual(terminal.resolution, .commitRisk)
        try await h.service.closeWindow(h.windowID)
        assertBalanced(h)
    }

    func testRealCoordinatorFactoryIsFreshSynchronousExactAndNonmutating() throws {
        let fixture = try ProjectDirectoryFixture()
        defer { try? fixture.remove() }
        let parent = try fixture.makeDirectory("coordinator")
        let sourceURL = parent.appendingPathComponent("source.swift")
        try Data("source\n".utf8).write(to: sourceURL, options: .withoutOverwriting)
        let before = try WriterPathObservation(sourceURL: sourceURL)
        let factory = ProjectFileWriteCoordinatorFactory()
        let first = factory.makeCoordinator()
        let second = factory.makeCoordinator()

        XCTAssertFalse((first as AnyObject) === (second as AnyObject))
        var firstCalls = 0
        var insideCall = true
        try first.coordinate(writingItemAt: sourceURL) { coordinatedURL in
            firstCalls += 1
            XCTAssertTrue(insideCall)
            XCTAssertEqual(coordinatedURL.standardizedFileURL, sourceURL.standardizedFileURL)
        }
        insideCall = false
        XCTAssertEqual(firstCalls, 1)
        XCTAssertEqual(try WriterPathObservation(sourceURL: sourceURL), before)

        XCTAssertThrowsError(try second.coordinate(writingItemAt: sourceURL) { _ in
            throw WriterTestFailure.injected
        }) {
            XCTAssertEqual($0 as? WriterTestFailure, .injected)
        }
        XCTAssertEqual(try WriterPathObservation(sourceURL: sourceURL), before)
    }

    func testLegacyCommitGateCannotBypassSourceOrServiceLiveOwnerChain() async throws {
        do {
            let h = try await WriteAccessHarness(); defer { try? h.fixture.remove() }
            let operation = try await makeOperation(h)
            XCTAssertTrue(operation.begin(expecting: operation.key))
            let coordinator = WriterHeldCoordinator()
            let bodyCalls = WriterLockedValue(0)
            let admitted = WriterLockedValue(true)
            let execution = Task.detached {
                try await operation.coordinate(
                    expecting: operation.key, using: coordinator
                ) { gate in
                    bodyCalls.withValue { $0 += 1 }
                    admitted.withValue { $0 = gate.admitCommit() }
                }
            }
            let coordinatorEntered = await Task.detached {
                coordinator.waitUntilEntered()
            }.value
            XCTAssertEqual(coordinatorEntered, .success)
            h.store.detachSource()
            coordinator.release()
            await XCTAssertThrowsErrorAsync(
                try await execution.value, ProjectFileWriteOperationError.coordinationFailed)
            XCTAssertEqual(bodyCalls.value, 1)
            XCTAssertFalse(admitted.value)
            let terminal = await operation.terminalObservation()
            XCTAssertEqual(terminal.resolution, .failedBeforeCommit)
            try await h.service.closeWindow(h.windowID)
            assertBalanced(h)
        }

        do {
            let invalidationStarted = DispatchSemaphore(value: 0)
            let h = try await WriteAccessHarness(fileWriteLivenessFactory: {
                ProjectFileWriteLivenessLeaf {
                    invalidationStarted.signal()
                }
            })
            defer { try? h.fixture.remove() }
            let operation = try await makeOperation(h)
            XCTAssertTrue(operation.begin(expecting: operation.key))
            let coordinator = WriterHeldCoordinator()
            let bodyCalls = WriterLockedValue(0)
            let admitted = WriterLockedValue(true)
            let execution = Task.detached {
                try await operation.coordinate(
                    expecting: operation.key, using: coordinator
                ) { gate in
                    bodyCalls.withValue { $0 += 1 }
                    admitted.withValue { $0 = gate.admitCommit() }
                }
            }
            let coordinatorEntered = await Task.detached {
                coordinator.waitUntilEntered()
            }.value
            XCTAssertEqual(coordinatorEntered, .success)
            let closing = Task { try await h.service.closeWindow(h.windowID) }
            let invalidated = await Task.detached {
                WriterSemaphore.wait(invalidationStarted)
            }.value
            XCTAssertEqual(invalidated, .success)
            coordinator.release()
            await XCTAssertThrowsErrorAsync(
                try await execution.value, ProjectFileWriteOperationError.coordinationFailed)
            try await closing.value
            XCTAssertEqual(bodyCalls.value, 1)
            XCTAssertFalse(admitted.value)
            let terminal = await operation.terminalObservation()
            XCTAssertEqual(terminal.resolution, .failedBeforeCommit)
            assertBalanced(h)
        }
    }

    func testWriterConsumesOneOperationAndRejectsReplayBeforeCoordinatorOrWorker() async throws {
        let h = try await WriteAccessHarness(); defer { try? h.fixture.remove() }
        let operation = try await makeOperation(h)
        let factory = WriterCoordinatorFactory { WriterPassThroughCoordinator() }
        let worker = WriterRecordingWorker()
        let writer = ProjectFileWriter(coordinatorFactory: factory, worker: worker)
        let before = try WriterPathObservation(sourceURL: h.sourceURL)

        let terminal = try await writer.execute(operation)
        XCTAssertEqual(terminal.resolution, .commitRisk)
        XCTAssertEqual(factory.makeCount, 1)
        XCTAssertEqual(worker.snapshot().calls, 1)
        XCTAssertEqual(worker.snapshot().admissions, 1)
        XCTAssertEqual(try WriterPathObservation(sourceURL: h.sourceURL), before)

        await XCTAssertThrowsErrorAsync(try await writer.execute(operation),
                                        ProjectFileWriteOperationError.invalidState)
        XCTAssertEqual(factory.makeCount, 1)
        XCTAssertEqual(worker.snapshot().calls, 1)
        try await h.service.closeWindow(h.windowID)
        assertBalanced(h)
    }

    func testCancellationAndDropBeforeStartMakeNoCoordinatorOrWorkerCallsAndDrain() async throws {
        let factory = WriterCoordinatorFactory { WriterPassThroughCoordinator() }
        let worker = WriterRecordingWorker()
        let writer = ProjectFileWriter(coordinatorFactory: factory, worker: worker)

        let cancelled = try await WriteAccessHarness(); defer { try? cancelled.fixture.remove() }
        let cancelledOperation = try await makeOperation(cancelled)
        XCTAssertTrue(cancelledOperation.requestCancellation(expecting: cancelledOperation.key))
        await XCTAssertThrowsErrorAsync(
            try await writer.execute(cancelledOperation),
            ProjectFileWriteOperationError.invalidState)
        let cancelledTerminal = await cancelledOperation.terminalObservation()
        XCTAssertEqual(cancelledTerminal.resolution, .cancelledBeforeCommit)
        try await cancelled.service.closeWindow(cancelled.windowID)
        await waitUntilBalanced(cancelled)

        let dropped = try await WriteAccessHarness(); defer { try? dropped.fixture.remove() }
        var droppedOperation: ProjectFileWriteOperation? = try await makeOperation(dropped)
        _ = droppedOperation?.key
        droppedOperation = nil
        await waitForOnlyRoot(dropped)
        try await dropped.service.closeWindow(dropped.windowID)
        await waitUntilBalanced(dropped)

        XCTAssertEqual(factory.makeCount, 0)
        XCTAssertEqual(worker.snapshot().calls, 0)
    }

    func testWriterCreatesFreshCoordinatorForEveryDistinctOperation() async throws {
        let factory = WriterCoordinatorFactory { WriterPassThroughCoordinator() }
        let worker = WriterRecordingWorker()
        let writer = ProjectFileWriter(coordinatorFactory: factory, worker: worker)

        for _ in 0..<2 {
            let h = try await WriteAccessHarness(); defer { try? h.fixture.remove() }
            let operation = try await makeOperation(h)
            _ = try await writer.execute(operation)
            try await h.service.closeWindow(h.windowID)
            assertBalanced(h)
        }
        XCTAssertEqual(factory.makeCount, 2)
        XCTAssertEqual(Set(factory.coordinatorIDs).count, 2)
        XCTAssertEqual(worker.snapshot().calls, 2)
    }

    func testMissingCommitAdmissionFailsAndCapabilityReplayIsRejected() async throws {
        let h = try await WriteAccessHarness(); defer { try? h.fixture.remove() }
        let operation = try await makeOperation(h)
        let worker = WriterRecordingWorker(mode: .omitAdmission)
        let writer = ProjectFileWriter(
            coordinatorFactory: WriterCoordinatorFactory { WriterPassThroughCoordinator() },
            worker: worker)

        await XCTAssertThrowsErrorAsync(try await writer.execute(operation),
                                        ProjectFileWriteOperationError.coordinationFailed)
        let terminal = await operation.terminalObservation()
        XCTAssertEqual(terminal.resolution, .failedBeforeCommit)
        XCTAssertEqual(worker.snapshot().calls, 1)
        XCTAssertEqual(worker.snapshot().admissions, 0)
        try await h.service.closeWindow(h.windowID)
        assertBalanced(h)

        let second = try await WriteAccessHarness(); defer { try? second.fixture.remove() }
        let replayWorker = WriterRecordingWorker(mode: .retainAfterAdmission)
        let secondOperation = try await makeOperation(second)
        let secondWriter = ProjectFileWriter(
            coordinatorFactory: WriterCoordinatorFactory { WriterPassThroughCoordinator() },
            worker: replayWorker)
        _ = try await secondWriter.execute(secondOperation)
        let retained = try XCTUnwrap(replayWorker.snapshot().retainedCapability)
        XCTAssertEqual(String(describing: retained),
                       "ProjectFileWriteExecutionCapability([redacted])")
        XCTAssertFalse(String(reflecting: retained).contains(second.sourceURL.path))
        XCTAssertFalse(String(reflecting: retained).contains("new source"))
        XCTAssertThrowsError(try retained.admitCommit {}) {
            XCTAssertEqual($0 as? ProjectFileWriteOperationError, .staleOperation)
        }
        XCTAssertEqual(replayWorker.snapshot().admissions, 1)
        try await second.service.closeWindow(second.windowID)
        assertBalanced(second)
    }

    func testMissingSubstitutedRepeatedAndSwallowedAccessorsCannotAddWorkerCalls() async throws {
        for row in WriterAccessorMisuse.allCases {
            let h = try await WriteAccessHarness(); defer { try? h.fixture.remove() }
            let operation = try await makeOperation(h)
            let worker = WriterRecordingWorker()
            let coordinator = WriterAdversarialCoordinator(mode: row)
            let writer = ProjectFileWriter(
                coordinatorFactory: WriterCoordinatorFactory { coordinator },
                worker: worker)

            await XCTAssertThrowsErrorAsync(
                try await writer.execute(operation),
                ProjectFileWriteOperationError.coordinationFailed)
            XCTAssertEqual(worker.snapshot().calls, row.expectedWorkerCalls, row.rawValue)
            XCTAssertEqual(worker.snapshot().admissions, row.expectedAdmissions, row.rawValue)
            let terminal = await operation.terminalObservation()
            XCTAssertEqual(terminal.resolution, row.expectedResolution, row.rawValue)
            try await h.service.closeWindow(h.windowID)
            assertBalanced(h, row.rawValue)
        }
    }

    func testRepeatedCapabilityAdmissionPoisonsOperationEvenWhenWorkerSwallowsError() async throws {
        let h = try await WriteAccessHarness(); defer { try? h.fixture.remove() }
        let operation = try await makeOperation(h)
        let worker = WriterRecordingWorker(mode: .repeatAdmissionSwallowingError)
        let writer = ProjectFileWriter(
            coordinatorFactory: WriterCoordinatorFactory { WriterPassThroughCoordinator() },
            worker: worker)

        await XCTAssertThrowsErrorAsync(
            try await writer.execute(operation),
            ProjectFileWriteOperationError.coordinationFailed)
        XCTAssertEqual(worker.snapshot().calls, 1)
        XCTAssertEqual(worker.snapshot().admissions, 1)
        let terminal = await operation.terminalObservation()
        XCTAssertEqual(terminal.resolution, .commitRisk)
        try await h.service.closeWindow(h.windowID)
        assertBalanced(h)
    }

    func testRepeatedSourceObservationPoisonsOperationBeforeAdmission() async throws {
        let h = try await WriteAccessHarness(); defer { try? h.fixture.remove() }
        let operation = try await makeOperation(h)
        let worker = WriterRecordingWorker(mode: .repeatObservationSwallowingError)
        let writer = ProjectFileWriter(
            coordinatorFactory: WriterCoordinatorFactory { WriterPassThroughCoordinator() },
            worker: worker)

        await XCTAssertThrowsErrorAsync(
            try await writer.execute(operation),
            ProjectFileWriteOperationError.coordinationFailed)

        XCTAssertEqual(worker.snapshot().calls, 1)
        XCTAssertEqual(worker.snapshot().admissions, 0)
        let terminal = await operation.terminalObservation()
        XCTAssertEqual(terminal.resolution, .failedBeforeCommit)
        try await h.service.closeWindow(h.windowID)
        assertBalanced(h)
    }

    func testCapabilityRevalidatesAncestorAndLeafAfterCoordinatorWait() async throws {
        for mutation in WriterNamespaceMutation.allCases {
            let h = try await WriteAccessHarness(nested: true); defer { try? h.fixture.remove() }
            let operation = try await makeOperation(h)
            let coordinator = WriterHeldCoordinator()
            let worker = WriterRecordingWorker()
            let writer = ProjectFileWriter(
                coordinatorFactory: WriterCoordinatorFactory { coordinator }, worker: worker)
            let execution = Task { try await writer.execute(operation) }
            let entered = await Task.detached { coordinator.waitUntilEntered() }.value
            XCTAssertEqual(entered, .success, mutation.rawValue)
            try mutation.apply(to: h)
            coordinator.release()
            await XCTAssertThrowsErrorAsync(try await execution.value,
                                            ProjectFileWriteOperationError.coordinationFailed)
            // T2 observes through the exact capability before invoking the
            // worker, so a stale rewalk now fails one boundary earlier.
            XCTAssertEqual(worker.snapshot().calls, 0, mutation.rawValue)
            XCTAssertEqual(worker.snapshot().admissions, 0, mutation.rawValue)
            let terminal = await operation.terminalObservation()
            XCTAssertEqual(terminal.resolution, .failedBeforeCommit, mutation.rawValue)
            try await h.service.closeWindow(h.windowID)
            assertBalanced(h, mutation.rawValue)
        }
    }

    func testDetachAndDirectSessionDisposeInvalidateBeforeCommitAdmission() async throws {
        for disposal in WriterSourceInvalidation.allCases {
            let h = try await WriteAccessHarness(); defer { try? h.fixture.remove() }
            let operation = try await makeOperation(h)
            let coordinator = WriterHeldCoordinator()
            let worker = WriterRecordingWorker()
            let writer = ProjectFileWriter(
                coordinatorFactory: WriterCoordinatorFactory { coordinator }, worker: worker)
            let execution = Task { try await writer.execute(operation) }
            let entered = await Task.detached { coordinator.waitUntilEntered() }.value
            XCTAssertEqual(entered, .success, disposal.rawValue)
            disposal.apply(to: h)
            coordinator.release()
            await XCTAssertThrowsErrorAsync(try await execution.value,
                                            ProjectFileWriteOperationError.coordinationFailed)
            XCTAssertEqual(worker.snapshot().admissions, 0, disposal.rawValue)
            let terminal = await operation.terminalObservation()
            XCTAssertEqual(terminal.resolution, .failedBeforeCommit, disposal.rawValue)
            try await h.service.closeWindow(h.windowID)
            assertBalanced(h, disposal.rawValue)
        }
    }

    func testWindowReplacementCloseRootRevocationAndProfileRecoveryInvalidateBeforeCommit() async throws {
        for invalidation in WriterServiceInvalidation.allCases {
            let h = try await WriteAccessHarness(persistence: invalidation.persistence)
            defer { try? h.fixture.remove() }
            let operation = try await makeOperation(h)
            let coordinator = WriterHeldCoordinator()
            let worker = WriterRecordingWorker()
            let writer = ProjectFileWriter(
                coordinatorFactory: WriterCoordinatorFactory { coordinator }, worker: worker)
            let execution = Task { try await writer.execute(operation) }
            let entered = await Task.detached { coordinator.waitUntilEntered() }.value
            XCTAssertEqual(entered, .success, invalidation.rawValue)
            let recoveryID = try await invalidation.apply(to: h)
            coordinator.release()
            await XCTAssertThrowsErrorAsync(try await execution.value,
                                            ProjectFileWriteOperationError.coordinationFailed)
            XCTAssertEqual(worker.snapshot().admissions, 0, invalidation.rawValue)
            if let recoveryID {
                _ = try await h.service.drainProfileRecovery(recoveryID: recoveryID)
            }
            if invalidation.needsWindowCleanup {
                try await h.service.closeWindow(h.windowID)
            }
            assertBalanced(h, invalidation.rawValue)
        }
    }

    func testMissingRootAtSelectionTransitionFailsClosedAndDrainsClaimedMarker() async throws {
        let h = try await WriteAccessHarness(); defer { try? h.fixture.remove() }
        let callback = try await h.callback(authorization: h.authorization())
        try await h.service.closeWindow(h.windowID)

        await XCTAssertThrowsErrorAsync(
            try await h.service.fileWriteLease(selection: callback),
            ProjectAccessError.staleSelection)
        let recoveryID = UUID()
        try await h.service.beginProfileRecovery(recoveryID: recoveryID)
        _ = try await h.service.drainProfileRecovery(recoveryID: recoveryID)
        await waitUntilBalanced(h)
    }

    func testBarrieredWorkerRunsOffMainAndRetainsCompleteOperationEnvelope() async throws {
        let h = try await WriteAccessHarness(); defer { try? h.fixture.remove() }
        let operation = try await makeOperation(h)
        let entered = DispatchSemaphore(value: 0), release = DispatchSemaphore(value: 0)
        let worker = WriterRecordingWorker(mode: .block(entered: entered, release: release))
        let writer = ProjectFileWriter(
            coordinatorFactory: WriterCoordinatorFactory { WriterPassThroughCoordinator() },
            worker: worker)
        let execution = Task { try await writer.execute(operation) }
        let workerEntered = await Task.detached {
            WriterSemaphore.wait(entered)
        }.value
        XCTAssertEqual(workerEntered, .success)
        XCTAssertFalse(worker.snapshot().ranOnMainThread)
        XCTAssertEqual(h.budget.snapshot().count(.activeSourceSave), 1)
        XCTAssertEqual(h.budget.snapshot().count(.retainedSourceSaveByte), 3_571_712)
        XCTAssertEqual(h.budget.snapshot().count(.fileDescriptor), 4)
        XCTAssertEqual(h.writeScopes.snapshot().stops, 0)
        release.signal()
        _ = try await execution.value
        try await h.service.closeWindow(h.windowID)
        assertBalanced(h)
    }

    func testAdmittedSourceGateJoinsDetachAndDirectDisposeBeforeReturning() async throws {
        for disposal in WriterSourceInvalidation.allCases {
            let invalidationStarted = DispatchSemaphore(value: 0)
            let workerRelease = DispatchSemaphore(value: 0)
            let sourceLeaf = ProjectFileWriteLivenessLeaf {
                invalidationStarted.signal()
            }
            let h = try await WriteAccessHarness(sourceLiveness: sourceLeaf)
            defer { try? h.fixture.remove() }
            let operation = try await makeOperation(h)
            let workerEntered = DispatchSemaphore(value: 0)
            let worker = WriterRecordingWorker(
                mode: .block(entered: workerEntered, release: workerRelease))
            let writer = ProjectFileWriter(
                coordinatorFactory: WriterCoordinatorFactory { WriterPassThroughCoordinator() },
                worker: worker)
            let before = try WriterPathObservation(sourceURL: h.sourceURL)
            let execution = Task { try await writer.execute(operation) }
            let entered = await Task.detached {
                WriterSemaphore.wait(workerEntered)
            }.value
            XCTAssertEqual(entered, .success, disposal.rawValue)

            let releaser = Task.detached {
                let started = WriterSemaphore.wait(invalidationStarted)
                workerRelease.signal()
                return started
            }
            disposal.apply(to: h)
            let invalidationBegan = await releaser.value
            XCTAssertEqual(invalidationBegan, .success, disposal.rawValue)

            let terminal = try await execution.value
            XCTAssertEqual(terminal.resolution, .commitRisk, disposal.rawValue)
            XCTAssertEqual(worker.snapshot().admissions, 1, disposal.rawValue)
            XCTAssertEqual(try WriterPathObservation(sourceURL: h.sourceURL), before,
                           disposal.rawValue)
            try await h.service.closeWindow(h.windowID)
            assertBalanced(h, disposal.rawValue)
        }
    }

    func testAdmittedServiceGateJoinsEveryServiceInvalidationBeforeReturning() async throws {
        for invalidation in WriterServiceInvalidation.allCases {
            let invalidationStarted = DispatchSemaphore(value: 0)
            let workerRelease = DispatchSemaphore(value: 0)
            let h = try await WriteAccessHarness(
                persistence: invalidation.persistence,
                fileWriteLivenessFactory: {
                    ProjectFileWriteLivenessLeaf {
                        invalidationStarted.signal()
                    }
                })
            defer { try? h.fixture.remove() }
            let operation = try await makeOperation(h)
            let workerEntered = DispatchSemaphore(value: 0)
            let worker = WriterRecordingWorker(
                mode: .block(entered: workerEntered, release: workerRelease))
            let writer = ProjectFileWriter(
                coordinatorFactory: WriterCoordinatorFactory { WriterPassThroughCoordinator() },
                worker: worker)
            let before = try WriterPathObservation(sourceURL: h.sourceURL)
            let execution = Task { try await writer.execute(operation) }
            let entered = await Task.detached {
                WriterSemaphore.wait(workerEntered)
            }.value
            XCTAssertEqual(entered, .success, invalidation.rawValue)

            let invalidationTask = Task { try await invalidation.apply(to: h) }
            let releaser = Task.detached {
                let started = WriterSemaphore.wait(invalidationStarted)
                workerRelease.signal()
                return started
            }
            let invalidationBegan = await releaser.value
            XCTAssertEqual(invalidationBegan, .success, invalidation.rawValue)
            let terminal = try await execution.value
            let recoveryID = try await invalidationTask.value

            XCTAssertEqual(terminal.resolution, .commitRisk, invalidation.rawValue)
            XCTAssertEqual(worker.snapshot().admissions, 1, invalidation.rawValue)
            XCTAssertEqual(try WriterPathObservation(sourceURL: h.sourceURL), before,
                           invalidation.rawValue)
            if let recoveryID {
                _ = try await h.service.drainProfileRecovery(recoveryID: recoveryID)
            }
            if invalidation.needsWindowCleanup {
                try await h.service.closeWindow(h.windowID)
            }
            assertBalanced(h, invalidation.rawValue)
        }
    }

    func testSourceThenServiceLocksStayHeldThroughConstantAdmissionUnderConcurrentInvalidation() async throws {
        let source = ProjectFileWriteLivenessLeaf()
        let service = ProjectFileWriteLivenessLeaf()
        let serviceHeld = DispatchSemaphore(value: 0)
        let releaseService = DispatchSemaphore(value: 0)
        let sourceHeld = DispatchSemaphore(value: 0)
        let invalidationStarted = DispatchSemaphore(value: 0)
        let releaseInvalidator = DispatchSemaphore(value: 0)
        let admitted = WriterLockedValue(0)

        let blocker = Task.detached {
            try service.withAdmission {
                serviceHeld.signal()
                guard WriterSemaphore.wait(releaseService) == .success else {
                    throw ProjectFileWriteOperationError.coordinationFailed
                }
            }
        }
        let firstHeld = await Task.detached { WriterSemaphore.wait(serviceHeld) }.value
        XCTAssertEqual(firstHeld, .success)

        let ordered = Task.detached {
            try source.withAdmission {
                sourceHeld.signal()
                try service.withAdmission {
                    admitted.withValue { $0 += 1 }
                }
            }
        }
        let secondHeld = await Task.detached { WriterSemaphore.wait(sourceHeld) }.value
        XCTAssertEqual(secondHeld, .success)

        let invalidator = Task.detached {
            invalidationStarted.signal()
            source.invalidateAndWait()
            releaseInvalidator.signal()
        }
        let began = await Task.detached { WriterSemaphore.wait(invalidationStarted) }.value
        XCTAssertEqual(began, .success)
        let completedEarly = await Task.detached {
            WriterSemaphore.wait(releaseInvalidator, timeout: .milliseconds(50))
        }.value
        XCTAssertEqual(completedEarly, .timedOut)
        releaseService.signal()
        try await blocker.value
        try await ordered.value
        let invalidationFinished = await Task.detached {
            WriterSemaphore.wait(releaseInvalidator)
        }.value
        XCTAssertEqual(invalidationFinished, .success)
        await invalidator.value
        XCTAssertEqual(admitted.value, 1)
        XCTAssertThrowsError(try source.validate())
    }

    func testConcurrentCancellationAndServiceInvalidationAfterAdmissionDrainWithoutMutation() async throws {
        let invalidationStarted = DispatchSemaphore(value: 0)
        let workerRelease = DispatchSemaphore(value: 0)
        let h = try await WriteAccessHarness(fileWriteLivenessFactory: {
            ProjectFileWriteLivenessLeaf { invalidationStarted.signal() }
        })
        defer { try? h.fixture.remove() }
        let operation = try await makeOperation(h)
        let workerEntered = DispatchSemaphore(value: 0)
        let worker = WriterRecordingWorker(
            mode: .block(entered: workerEntered, release: workerRelease))
        let writer = ProjectFileWriter(
            coordinatorFactory: WriterCoordinatorFactory { WriterPassThroughCoordinator() },
            worker: worker)
        let before = try WriterPathObservation(sourceURL: h.sourceURL)
        let execution = Task { try await writer.execute(operation) }
        let entered = await Task.detached { WriterSemaphore.wait(workerEntered) }.value
        XCTAssertEqual(entered, .success)

        let close = Task { try await h.service.closeWindow(h.windowID) }
        let releaser = Task.detached {
            let started = WriterSemaphore.wait(invalidationStarted)
            workerRelease.signal()
            return started
        }
        XCTAssertTrue(operation.requestCancellation(expecting: operation.key))
        let invalidationBegan = await releaser.value
        XCTAssertEqual(invalidationBegan, .success)
        let terminal = try await execution.value
        try await close.value

        XCTAssertEqual(terminal.resolution, .commitRisk)
        XCTAssertTrue(terminal.cancellationRequested)
        XCTAssertTrue(terminal.commitMayHaveHappened)
        XCTAssertEqual(try WriterPathObservation(sourceURL: h.sourceURL), before)
        assertBalanced(h)
    }

    func testRejectedSourceObservationNeverReachesWorkerOrCommitAdmission() async throws {
        let h = try await WriteAccessHarness(); defer { try? h.fixture.remove() }
        let operation = try await makeOperation(h)
        let worker = WriterRecordingWorker()
        let writer = ProjectFileWriter(
            coordinatorFactory: WriterCoordinatorFactory { WriterPassThroughCoordinator() },
            sourceObserver: WriterRejectingSourceObserver(.xattrListLimit),
            worker: worker)
        let before = try WriterPathObservation(sourceURL: h.sourceURL)

        await XCTAssertThrowsErrorAsync(
            try await writer.execute(operation), ProjectFileWriteOperationError.coordinationFailed)

        let terminal = await operation.terminalObservation()
        XCTAssertEqual(terminal.resolution, .failedBeforeCommit)
        XCTAssertFalse(terminal.commitMayHaveHappened)
        XCTAssertEqual(worker.snapshot().calls, 0)
        XCTAssertEqual(worker.snapshot().admissions, 0)
        XCTAssertEqual(try WriterPathObservation(sourceURL: h.sourceURL), before)
        try await h.service.closeWindow(h.windowID)
        assertBalanced(h)
    }

    func testSourceInvalidationJoinsActiveObservationAndPreventsWorkerAdmission() async throws {
        let invalidationStarted = DispatchSemaphore(value: 0)
        let invalidationFinished = DispatchSemaphore(value: 0)
        let sourceLeaf = ProjectFileWriteLivenessLeaf {
            invalidationStarted.signal()
        }
        let h = try await WriteAccessHarness(sourceLiveness: sourceLeaf)
        defer { try? h.fixture.remove() }
        let operation = try await makeOperation(h)
        let heldObserver = WriterHeldSourceObserver()
        let worker = WriterRecordingWorker()
        let writer = ProjectFileWriter(
            coordinatorFactory: WriterCoordinatorFactory { WriterPassThroughCoordinator() },
            sourceObserver: heldObserver,
            worker: worker)
        let execution = Task { try await writer.execute(operation) }
        let observerEntered = await Task.detached {
            heldObserver.waitUntilEntered()
        }.value
        XCTAssertEqual(observerEntered, .success)
        let invalidation = Task.detached {
            sourceLeaf.invalidateAndWait()
            invalidationFinished.signal()
        }
        let invalidationDidStart = await Task.detached {
            WriterSemaphore.wait(invalidationStarted)
        }.value
        XCTAssertEqual(invalidationDidStart, .success)
        let invalidationFinishedEarly = await Task.detached {
            WriterSemaphore.wait(invalidationFinished, timeout: .milliseconds(50))
        }.value
        XCTAssertEqual(invalidationFinishedEarly, .timedOut)

        heldObserver.release()
        let invalidationDidFinish = await Task.detached {
            WriterSemaphore.wait(invalidationFinished)
        }.value
        XCTAssertEqual(invalidationDidFinish, .success)
        await invalidation.value
        await XCTAssertThrowsErrorAsync(
            try await execution.value, ProjectFileWriteOperationError.coordinationFailed)

        XCTAssertEqual(worker.snapshot().calls, 0)
        XCTAssertEqual(worker.snapshot().admissions, 0)
        let terminal = await operation.terminalObservation()
        XCTAssertEqual(terminal.resolution, .failedBeforeCommit)
        try await h.service.closeWindow(h.windowID)
        assertBalanced(h)
    }

    func testRealCapabilityObservationAcceptsOrdinaryModesAndAbsentACL() async throws {
        for mode: mode_t in [0o644, 0o755] {
            let h = try await WriteAccessHarness()
            defer { try? h.fixture.remove() }
            try requireLocalAPFS(h.sourceURL)
            guard Darwin.chmod(h.sourceURL.path, mode) == 0 else {
                throw WriterTestFailure.system(errno)
            }
            let operation = try await makeOperation(h)
            let worker = WriterRecordingWorker()
            let writer = ProjectFileWriter(
                coordinatorFactory: WriterCoordinatorFactory { WriterPassThroughCoordinator() },
                worker: worker)
            let before = try WriterPathObservation(sourceURL: h.sourceURL)

            let terminal = try await writer.execute(operation)

            XCTAssertEqual(terminal.resolution, .commitRisk)
            XCTAssertEqual(worker.snapshot().source?.metadata.mode, UInt16(mode))
            XCTAssertEqual(worker.snapshot().source?.metadata.acl, .absent)
            XCTAssertEqual(try WriterPathObservation(sourceURL: h.sourceURL), before)
            try await h.service.closeWindow(h.windowID)
            assertBalanced(h, "mode \(mode)")
        }
    }

    func testRealCapabilityObservationAcceptsBoundedXattr() async throws {
        let h = try await WriteAccessHarness(); defer { try? h.fixture.remove() }
        try requireLocalAPFS(h.sourceURL)
        let name = "com.fusion.s2.observation"
        let value = Data("bounded-value".utf8)
        let result = value.withUnsafeBytes { bytes in
            name.withCString {
                Darwin.setxattr(h.sourceURL.path, $0, bytes.baseAddress, bytes.count, 0, 0)
            }
        }
        guard result == 0 else {
            if errno == ENOTSUP || errno == EPERM || errno == EACCES {
                throw XCTSkip("Disposable APFS fixture does not permit user xattrs")
            }
            throw WriterTestFailure.system(errno)
        }
        let operation = try await makeOperation(h)
        let worker = WriterRecordingWorker()
        let writer = ProjectFileWriter(
            coordinatorFactory: WriterCoordinatorFactory { WriterPassThroughCoordinator() },
            worker: worker)
        let before = try WriterPathObservation(sourceURL: h.sourceURL)

        _ = try await writer.execute(operation)

        XCTAssertEqual(worker.snapshot().source?.metadata.xattrs[Data(name.utf8)], value)
        XCTAssertEqual(try WriterPathObservation(sourceURL: h.sourceURL), before)
        try await h.service.closeWindow(h.windowID)
        assertBalanced(h)
    }

    func testRealCapabilityObservationAcceptsSupportedNonemptyACL() async throws {
        let h = try await WriteAccessHarness(); defer { try? h.fixture.remove() }
        try requireLocalAPFS(h.sourceURL)
        try installWriterACL(h.sourceURL)
        let operation = try await makeOperation(h)
        let worker = WriterRecordingWorker()
        let writer = ProjectFileWriter(
            coordinatorFactory: WriterCoordinatorFactory { WriterPassThroughCoordinator() },
            worker: worker)
        let before = try WriterPathObservation(sourceURL: h.sourceURL)

        _ = try await writer.execute(operation)

        guard case .present(_, let entries, _) = worker.snapshot().source?.metadata.acl else {
            return XCTFail("Expected a reproduced nonempty ACL")
        }
        XCTAssertEqual(entries.count, 1)
        XCTAssertEqual(entries.first?.permissions, UInt64(ACL_READ_DATA.rawValue))
        XCTAssertEqual(try WriterPathObservation(sourceURL: h.sourceURL), before)
        try await h.service.closeWindow(h.windowID)
        assertBalanced(h)
    }

    func testRealCapabilityObservationRefusalsAreNonmutatingAndPreAdmission() async throws {
        enum Refusal: String, CaseIterable {
            case setUserID, setGroupID, sticky, flags, resourceFork
            case xattrNameCount, xattrValueLimit, xattrAggregateLimit
        }
        for refusal in Refusal.allCases {
            let h = try await WriteAccessHarness(); defer { try? h.fixture.remove() }
            try requireLocalAPFS(h.sourceURL)
            switch refusal {
            case .setUserID:
                guard Darwin.chmod(h.sourceURL.path, 0o4644) == 0 else {
                    throw WriterTestFailure.system(errno)
                }
            case .setGroupID:
                guard Darwin.chmod(h.sourceURL.path, 0o2644) == 0 else {
                    throw WriterTestFailure.system(errno)
                }
            case .sticky:
                guard Darwin.chmod(h.sourceURL.path, 0o1644) == 0 else {
                    throw WriterTestFailure.system(errno)
                }
            case .flags:
                guard Darwin.chflags(h.sourceURL.path, UInt32(UF_NODUMP)) == 0 else {
                    throw WriterTestFailure.system(errno)
                }
            case .resourceFork:
                let value = Data("fork".utf8)
                let result = value.withUnsafeBytes { bytes in
                    "com.apple.ResourceFork".withCString {
                        Darwin.setxattr(h.sourceURL.path, $0, bytes.baseAddress,
                                       bytes.count, 0, 0)
                    }
                }
                guard result == 0 else {
                    if errno == ENOTSUP || errno == EPERM || errno == EACCES {
                        try await h.service.closeWindow(h.windowID)
                        assertBalanced(h, refusal.rawValue)
                        continue
                    }
                    throw WriterTestFailure.system(errno)
                }
            case .xattrNameCount:
                for index in 0..<65 {
                    try setWriterXattr(
                        h.sourceURL, name: "com.fusion.s2.name.\(index)",
                        value: Data([UInt8(index)]))
                }
            case .xattrValueLimit:
                do {
                    try setWriterXattr(
                        h.sourceURL, name: "com.fusion.s2.oversized",
                        value: Data(repeating: 1, count: 65_537))
                } catch WriterTestFailure.system(let code)
                    where code == E2BIG || code == ENOSPC {
                    // The local filesystem refused construction earlier than
                    // Fusion; this policy row is covered by the injected seam.
                    try await h.service.closeWindow(h.windowID)
                    assertBalanced(h, refusal.rawValue)
                    continue
                }
            case .xattrAggregateLimit:
                do {
                    for index in 0..<5 {
                        try setWriterXattr(
                            h.sourceURL, name: "com.fusion.s2.aggregate.\(index)",
                            value: Data(repeating: UInt8(index), count: 65_536))
                    }
                } catch WriterTestFailure.system(let code)
                    where code == E2BIG || code == ENOSPC {
                    try await h.service.closeWindow(h.windowID)
                    assertBalanced(h, refusal.rawValue)
                    continue
                }
            }
            let operation = try await makeOperation(h)
            let worker = WriterRecordingWorker()
            let writer = ProjectFileWriter(
                coordinatorFactory: WriterCoordinatorFactory { WriterPassThroughCoordinator() },
                worker: worker)
            let before = try WriterPathObservation(sourceURL: h.sourceURL)

            await XCTAssertThrowsErrorAsync(
                try await writer.execute(operation),
                ProjectFileWriteOperationError.coordinationFailed)

            let terminal = await operation.terminalObservation()
            XCTAssertEqual(terminal.resolution, .failedBeforeCommit, refusal.rawValue)
            XCTAssertEqual(worker.snapshot().calls, 0, refusal.rawValue)
            XCTAssertEqual(worker.snapshot().admissions, 0, refusal.rawValue)
            XCTAssertEqual(try WriterPathObservation(sourceURL: h.sourceURL), before,
                           refusal.rawValue)
            try await h.service.closeWindow(h.windowID)
            assertBalanced(h, refusal.rawValue)
        }
    }

    func testRealHardLinkRefusalOccursBeforeOperationAndDoesNotChangeFixture() async throws {
        let h = try await WriteAccessHarness(); defer { try? h.fixture.remove() }
        try requireLocalAPFS(h.sourceURL)
        let linked = h.sourceURL.deletingLastPathComponent()
            .appendingPathComponent("source-link.swift")
        guard Darwin.link(h.sourceURL.path, linked.path) == 0 else {
            throw WriterTestFailure.system(errno)
        }
        let before = try WriterPathObservation(sourceURL: h.sourceURL)
        let authorization = try h.authorization()

        do {
            _ = try await h.lease(authorization: authorization)
            XCTFail("Expected the S1b single-link boundary to reject the source")
        } catch {
            XCTAssertEqual(error as? ProjectFileWriteAccessError, .hardLink)
        }

        XCTAssertEqual(try WriterPathObservation(sourceURL: h.sourceURL), before)
        try await h.service.closeWindow(h.windowID)
        assertBalanced(h)
    }

    private func makeOperation(_ h: WriteAccessHarness) async throws -> ProjectFileWriteOperation {
        let lease = try await h.lease(authorization: h.authorization())
        return try await lease.claimOperation(expecting: lease.key)
    }

    private func assertBalanced(_ h: WriteAccessHarness, _ label: String = "",
                                file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(h.budget.snapshot().reservations, 0, label, file: file, line: line)
        XCTAssertEqual(h.bookmarks.snapshot().starts, h.bookmarks.snapshot().stops,
                       label, file: file, line: line)
        XCTAssertEqual(h.writeScopes.snapshot().starts, h.writeScopes.snapshot().stops,
                       label, file: file, line: line)
    }
}

private enum WriterNamespaceMutation: String, CaseIterable {
    case ancestor, parent, leaf

    @MainActor
    func apply(to h: WriteAccessHarness) throws {
        switch self {
        case .ancestor:
            let ancestor = h.rootURL.appendingPathComponent("ancestor")
            try FileManager.default.moveItem(
                at: ancestor, to: h.rootURL.appendingPathComponent("moved-ancestor"))
            try FileManager.default.createDirectory(at: ancestor, withIntermediateDirectories: true)
        case .parent:
            let parent = h.rootURL.appendingPathComponent("ancestor/inner")
            try FileManager.default.moveItem(
                at: parent, to: h.rootURL.appendingPathComponent("moved-inner"))
            try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
        case .leaf:
            let moved = h.rootURL.appendingPathComponent("moved-source.swift")
            try FileManager.default.moveItem(at: h.sourceURL, to: moved)
            try Data("substituted source\n".utf8).write(
                to: h.sourceURL, options: .withoutOverwriting)
        }
    }
}

private enum WriterSourceInvalidation: String, CaseIterable {
    case detach, dispose

    @MainActor
    func apply(to h: WriteAccessHarness) {
        switch self {
        case .detach: h.store.detachSource()
        case .dispose: h.store.session.dispose()
        }
    }
}

private enum WriterServiceInvalidation: String, CaseIterable {
    case windowReplacement, closeWindow, rootRevocation, profileRecovery

    var persistence: ProjectGrantPersistence {
        self == .rootRevocation ? .remembered : .sessionOnly
    }

    var needsWindowCleanup: Bool {
        self == .windowReplacement || self == .rootRevocation
    }

    @MainActor
    func apply(to h: WriteAccessHarness) async throws -> UUID? {
        switch self {
        case .windowReplacement:
            let replacement = try h.fixture.makeDirectory("replacement-root")
            let prepared = try await h.service.prepareSelection(
                pickerURL: replacement, windowID: h.windowID,
                requestID: UUID())
            let published = try await h.service.publishSelection(prepared)
            try await h.service.acknowledgeSelection(published)
            return nil
        case .closeWindow:
            try await h.service.closeWindow(h.windowID)
            return nil
        case .rootRevocation:
            guard let record = try await h.service.rememberedGrants().first else {
                throw ProjectAccessError.staleSelection
            }
            try await h.service.forget(record)
            return nil
        case .profileRecovery:
            let id = UUID()
            try await h.service.beginProfileRecovery(recoveryID: id)
            return id
        }
    }
}

private enum WriterAccessorMisuse: String, CaseIterable {
    case missing, substituted, repeated, swallowedSubstitution

    var expectedWorkerCalls: Int { self == .repeated ? 1 : 0 }
    var expectedAdmissions: Int { self == .repeated ? 1 : 0 }
    var expectedResolution: ProjectFileWriteOperation.TerminalObservation.Resolution {
        self == .repeated ? .commitRisk : .failedBeforeCommit
    }
}

private final class WriterCoordinatorFactory: ProjectFileWriteCoordinatorMaking,
    @unchecked Sendable {
    private let lock = NSLock()
    private let build: @Sendable () -> any ProjectFileWriteCoordinating
    private var count = 0
    private var coordinators: [AnyObject] = []

    init(_ build: @escaping @Sendable () -> any ProjectFileWriteCoordinating) {
        self.build = build
    }

    func makeCoordinator() -> any ProjectFileWriteCoordinating {
        let coordinator = build()
        lock.lock(); count += 1
        coordinators.append(coordinator as AnyObject)
        lock.unlock()
        return coordinator
    }

    var makeCount: Int { lock.lock(); defer { lock.unlock() }; return count }
    var coordinatorIDs: [ObjectIdentifier] {
        lock.lock(); defer { lock.unlock() }
        return coordinators.map(ObjectIdentifier.init)
    }
}

private final class WriterPassThroughCoordinator: ProjectFileWriteCoordinating,
    @unchecked Sendable {
    func coordinate(writingItemAt selectedURL: URL,
                    accessor: (_ coordinatedURL: URL) throws -> Void) throws {
        try accessor(selectedURL)
    }
}

private final class WriterObservedPassThroughCoordinator: ProjectFileWriteCoordinating,
    @unchecked Sendable {
    private let accessorReturned: DispatchSemaphore
    private let order: WriterLockedValue<[String]>

    init(accessorReturned: DispatchSemaphore, order: WriterLockedValue<[String]>) {
        self.accessorReturned = accessorReturned
        self.order = order
    }

    func coordinate(writingItemAt selectedURL: URL,
                    accessor: (_ coordinatedURL: URL) throws -> Void) throws {
        defer {
            order.withValue { $0.append("accessor") }
            accessorReturned.signal()
        }
        try accessor(selectedURL)
    }
}

private final class WriterAdversarialCoordinator: ProjectFileWriteCoordinating,
    @unchecked Sendable {
    private let mode: WriterAccessorMisuse
    init(mode: WriterAccessorMisuse) { self.mode = mode }

    func coordinate(writingItemAt selectedURL: URL,
                    accessor: (_ coordinatedURL: URL) throws -> Void) throws {
        let substituted = selectedURL.deletingLastPathComponent()
            .appendingPathComponent("substituted.swift")
        switch mode {
        case .missing:
            return
        case .substituted:
            try accessor(substituted)
        case .repeated:
            try accessor(selectedURL)
            do { try accessor(selectedURL) } catch { }
        case .swallowedSubstitution:
            do { try accessor(substituted) } catch { }
        }
    }
}

private final class WriterHeldCoordinator: ProjectFileWriteCoordinating,
    @unchecked Sendable {
    private let entered = DispatchSemaphore(value: 0)
    private let released = DispatchSemaphore(value: 0)
    func coordinate(writingItemAt selectedURL: URL,
                    accessor: (_ coordinatedURL: URL) throws -> Void) throws {
        entered.signal()
        guard released.wait(timeout: .now() + 3) == .success else {
            throw ProjectFileWriteOperationError.coordinationFailed
        }
        try accessor(selectedURL)
    }
    func waitUntilEntered() -> DispatchTimeoutResult { entered.wait(timeout: .now() + 3) }
    func release() { released.signal() }
}

private final class WriterRecordingWorker: ProjectFileWriteWorking,
    @unchecked Sendable {
    enum Mode {
        case admit
        case omitAdmission
        case retainAfterAdmission
        case repeatAdmissionSwallowingError
        case repeatObservationSwallowingError
        case block(entered: DispatchSemaphore, release: DispatchSemaphore)
        case escapeAdmission(
            bodyEntered: DispatchSemaphore,
            releaseBody: DispatchSemaphore,
            bodyFinished: DispatchSemaphore,
            workerReturned: DispatchSemaphore,
            attemptSecondAdmission: Bool,
            throwAfterLaunch: Bool,
            order: WriterLockedValue<[String]>
        )
    }
    struct Snapshot {
        let calls: Int
        let admissions: Int
        let ranOnMainThread: Bool
        let retainedCapability: ProjectFileWriteExecutionCapability?
        let source: ProjectFileWriteSourceObservation?
    }
    private let lock = NSLock()
    private let mode: Mode
    private var calls = 0
    private var admissions = 0
    private var mainThread = false
    private var retained: ProjectFileWriteExecutionCapability?
    private var observedSource: ProjectFileWriteSourceObservation?

    init(mode: Mode = .admit) { self.mode = mode }

    func execute(capability: ProjectFileWriteExecutionCapability,
                 source: ProjectFileWriteSourceObservation,
                 baseline: UnsafeRawBufferPointer,
                 proposed: UnsafeRawBufferPointer) throws {
        _ = source; _ = baseline; _ = proposed
        lock.lock()
        calls += 1
        mainThread = Thread.isMainThread
        observedSource = source
        lock.unlock()
        switch mode {
        case .omitAdmission:
            return
        case .retainAfterAdmission:
            try capability.admitCommit { recordAdmission() }
            lock.lock(); retained = capability; lock.unlock()
        case .repeatAdmissionSwallowingError:
            try capability.admitCommit { recordAdmission() }
            do { try capability.admitCommit { recordAdmission() } }
            catch { }
        case .repeatObservationSwallowingError:
            do { _ = try capability.observeSource(matching: baseline) }
            catch { }
            try capability.admitCommit { recordAdmission() }
        case .block(let entered, let release):
            try capability.admitCommit {
                recordAdmission(); entered.signal()
                guard release.wait(timeout: .now() + 3) == .success else {
                    throw ProjectFileWriteOperationError.coordinationFailed
                }
            }
        case .escapeAdmission(
            let bodyEntered, let releaseBody, let bodyFinished,
            let workerReturned, let attemptSecondAdmission,
            let throwAfterLaunch, let order
        ):
            lock.lock(); retained = capability; lock.unlock()
            Thread.detachNewThread { [self] in
                defer { bodyFinished.signal() }
                try? capability.admitCommit {
                    recordAdmission()
                    // One signal proves the detached body entered to the
                    // synchronous worker; the second proves it to the test.
                    bodyEntered.signal()
                    bodyEntered.signal()
                    guard releaseBody.wait(timeout: .now() + 3) == .success else {
                        throw ProjectFileWriteOperationError.coordinationFailed
                    }
                    order.withValue { $0.append("body") }
                }
            }
            guard bodyEntered.wait(timeout: .now() + 3) == .success else {
                throw ProjectFileWriteOperationError.coordinationFailed
            }
            if attemptSecondAdmission {
                do { try capability.admitCommit { recordAdmission() } }
                catch { }
            }
            workerReturned.signal()
            if throwAfterLaunch { throw WriterTestFailure.injected }
        case .admit:
            try capability.admitCommit { recordAdmission() }
        }
    }

    func snapshot() -> Snapshot {
        lock.lock(); defer { lock.unlock() }
        return Snapshot(calls: calls, admissions: admissions,
                        ranOnMainThread: mainThread, retainedCapability: retained,
                        source: observedSource)
    }

    private func recordAdmission() {
        lock.lock(); admissions += 1; lock.unlock()
    }
}

private enum WriterTestFailure: Error, Equatable {
    case injected
    case system(Int32)
}

private struct WriterRejectingSourceObserver: ProjectFileWriteSourceObserving {
    let error: ProjectFileWriteObservationError
    init(_ error: ProjectFileWriteObservationError) { self.error = error }
    func observe(descriptor: Int32, expectedIdentity: ProjectDescriptorIdentity,
                 baseline: UnsafeRawBufferPointer) throws -> ProjectFileWriteSourceObservation {
        _ = descriptor; _ = expectedIdentity; _ = baseline
        throw error
    }
}

private final class WriterHeldSourceObserver: ProjectFileWriteSourceObserving,
    @unchecked Sendable {
    private let entered = DispatchSemaphore(value: 0)
    private let released = DispatchSemaphore(value: 0)
    func observe(descriptor: Int32, expectedIdentity: ProjectDescriptorIdentity,
                 baseline: UnsafeRawBufferPointer) throws -> ProjectFileWriteSourceObservation {
        entered.signal()
        guard released.wait(timeout: .now() + 3) == .success else {
            throw WriterTestFailure.injected
        }
        return try ProjectFileWriteSourceObserver().observe(
            descriptor: descriptor, expectedIdentity: expectedIdentity,
            baseline: baseline)
    }
    func waitUntilEntered() -> DispatchTimeoutResult {
        entered.wait(timeout: .now() + 3)
    }
    func release() { released.signal() }
}

private struct WriterPathObservation: Equatable {
    let bytes: Data
    let file: WriterStatObservation
    let parent: WriterStatObservation
    let namespace: [String]
    let acl: Data?
    let xattrs: [Data: Data]

    init(sourceURL: URL) throws {
        bytes = try Data(contentsOf: sourceURL)
        file = try WriterStatObservation(url: sourceURL)
        let parentURL = sourceURL.deletingLastPathComponent()
        parent = try WriterStatObservation(url: parentURL)
        namespace = try FileManager.default.contentsOfDirectory(atPath: parentURL.path).sorted()
        let descriptor = Darwin.open(sourceURL.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard descriptor >= 0 else { throw WriterTestFailure.system(errno) }
        defer { Darwin.close(descriptor) }
        acl = try Self.readACL(descriptor)
        xattrs = try Self.readXattrs(descriptor)
    }

    private static func readACL(_ descriptor: Int32) throws -> Data? {
        errno = 0
        guard let acl = Darwin.acl_get_fd_np(descriptor, ACL_TYPE_EXTENDED) else {
            if errno == ENOENT { return nil }
            throw WriterTestFailure.system(errno == 0 ? EIO : errno)
        }
        defer { Darwin.acl_free(UnsafeMutableRawPointer(acl)) }
        let size = Darwin.acl_size(acl)
        guard size > 0, size <= 65_536 else { throw WriterTestFailure.injected }
        var data = Data(count: Int(size))
        guard data.withUnsafeMutableBytes({
            Darwin.acl_copy_ext_native($0.baseAddress, acl, size)
        }) == size else { throw WriterTestFailure.injected }
        return data
    }

    private static func readXattrs(_ descriptor: Int32) throws -> [Data: Data] {
        let size = Darwin.flistxattr(descriptor, nil, 0, 0)
        guard size >= 0, size <= 8_192 else { throw WriterTestFailure.injected }
        guard size > 0 else { return [:] }
        var list = Data(count: size)
        guard list.withUnsafeMutableBytes({
            Darwin.flistxattr(descriptor, $0.bindMemory(to: CChar.self).baseAddress, size, 0)
        }) == size, list.last == 0 else { throw WriterTestFailure.injected }
        var result = [Data: Data]()
        var start = list.startIndex
        for index in list.indices where list[index] == 0 {
            let name = Data(list[start..<index])
            // Refusal fixtures deliberately include the 65th name, so this
            // independent nonmutation observer has a slightly wider test cap.
            guard !name.isEmpty, result.count < 128 else { throw WriterTestFailure.injected }
            let terminated = name.map { CChar(bitPattern: $0) } + [0]
            let value = try terminated.withUnsafeBufferPointer { pointer -> Data in
                let valueSize = Darwin.fgetxattr(descriptor, pointer.baseAddress!, nil, 0, 0, 0)
                // Refusal fixtures include one just-over-policy value. Keep
                // this independent test observer bounded by the 1 MiB source cap.
                guard valueSize >= 0, valueSize <= EditorTextLimits.maximumFileBytes else {
                    throw WriterTestFailure.system(errno)
                }
                var data = Data(count: valueSize)
                guard data.withUnsafeMutableBytes({
                    Darwin.fgetxattr(descriptor, pointer.baseAddress!, $0.baseAddress,
                                     valueSize, 0, 0)
                }) == valueSize else { throw WriterTestFailure.system(errno) }
                return data
            }
            result[name] = value
            start = list.index(after: index)
        }
        guard start == list.endIndex else { throw WriterTestFailure.injected }
        return result
    }
}

private func requireLocalAPFS(_ url: URL) throws {
    let descriptor = Darwin.open(url.path, O_RDWR | O_NOFOLLOW | O_CLOEXEC)
    guard descriptor >= 0 else { throw WriterTestFailure.system(errno) }
    defer { Darwin.close(descriptor) }
    var value = statfs()
    guard Darwin.fstatfs(descriptor, &value) == 0 else {
        throw WriterTestFailure.system(errno)
    }
    let type = withUnsafeBytes(of: value.f_fstypename) {
        Data($0.prefix { $0 != 0 })
    }
    guard type == Data("apfs".utf8), value.f_flags & UInt32(MNT_LOCAL) != 0 else {
        throw XCTSkip("Real T2 observation rows require a local APFS fixture")
    }
}

private func installWriterACL(_ url: URL) throws {
    let descriptor = Darwin.open(url.path, O_RDWR | O_NOFOLLOW | O_CLOEXEC)
    guard descriptor >= 0 else { throw WriterTestFailure.system(errno) }
    defer { Darwin.close(descriptor) }
    guard let initial = Darwin.acl_init(1) else {
        throw WriterTestFailure.system(errno == 0 ? ENOMEM : errno)
    }
    var acl: acl_t? = initial
    defer { if let acl { Darwin.acl_free(UnsafeMutableRawPointer(acl)) } }
    var entry: acl_entry_t?
    guard Darwin.acl_create_entry(&acl, &entry) == 0, let entry,
          Darwin.acl_set_tag_type(entry, ACL_EXTENDED_ALLOW) == 0 else {
        throw WriterTestFailure.system(errno)
    }
    var principal = UUID().uuid
    let principalResult = withUnsafeMutableBytes(of: &principal) { raw -> Int32 in
        guard let pointer = raw.bindMemory(to: UInt8.self).baseAddress else { return EINVAL }
        return writerUIDToUUID(Darwin.geteuid(), pointer)
    }
    guard principalResult == 0 else {
        if principalResult == ENOENT || principalResult == ESRCH {
            throw XCTSkip("Current-user ACL principal is unavailable")
        }
        throw WriterTestFailure.system(principalResult)
    }
    guard withUnsafeBytes(of: &principal, {
        Darwin.acl_set_qualifier(entry, $0.baseAddress)
    }) == 0,
    Darwin.acl_set_permset_mask_np(
        entry, acl_permset_mask_t(ACL_READ_DATA.rawValue)) == 0,
    let acl, Darwin.acl_valid(acl) == 0 else {
        throw WriterTestFailure.system(errno)
    }
    guard Darwin.acl_set_fd_np(descriptor, acl, ACL_TYPE_EXTENDED) == 0 else {
        if errno == ENOTSUP || errno == EOPNOTSUPP {
            throw XCTSkip("Disposable APFS fixture does not support extended ACLs")
        }
        throw WriterTestFailure.system(errno)
    }
}

private func setWriterXattr(_ url: URL, name: String, value: Data) throws {
    let result = value.withUnsafeBytes { bytes in
        name.withCString {
            Darwin.setxattr(url.path, $0, bytes.baseAddress, bytes.count, 0, 0)
        }
    }
    guard result == 0 else { throw WriterTestFailure.system(errno) }
}

private struct WriterStatObservation: Equatable {
    let device: UInt64
    let inode: UInt64
    let mode: UInt32
    let links: UInt64
    let owner: UInt32
    let group: UInt32
    let size: Int64
    let modifiedSeconds: Int64
    let modifiedNanoseconds: Int64
    let changedSeconds: Int64
    let changedNanoseconds: Int64
    let flags: UInt32

    init(url: URL) throws {
        var value = Darwin.stat()
        guard Darwin.lstat(url.path, &value) == 0 else {
            throw ProjectFileWriteAccessError.changed
        }
        device = UInt64(value.st_dev)
        inode = UInt64(value.st_ino)
        mode = UInt32(value.st_mode)
        links = UInt64(value.st_nlink)
        owner = value.st_uid
        group = value.st_gid
        size = Int64(value.st_size)
        modifiedSeconds = Int64(value.st_mtimespec.tv_sec)
        modifiedNanoseconds = Int64(value.st_mtimespec.tv_nsec)
        changedSeconds = Int64(value.st_ctimespec.tv_sec)
        changedNanoseconds = Int64(value.st_ctimespec.tv_nsec)
        flags = value.st_flags
    }
}

private final class WriterLockedValue<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: Value
    init(_ value: Value) { storage = value }
    var value: Value { lock.lock(); defer { lock.unlock() }; return storage }
    func withValue(_ body: (inout Value) -> Void) {
        lock.lock(); body(&storage); lock.unlock()
    }
}

private enum WriterSemaphore {
    static func wait(
        _ semaphore: DispatchSemaphore,
        timeout: DispatchTimeInterval = .seconds(3)
    ) -> DispatchTimeoutResult {
        semaphore.wait(timeout: .now() + timeout)
    }
}

private extension XCTestCase {
    func XCTAssertThrowsErrorAsync<E: Error & Equatable>(
        _ expression: @autoclosure () async throws -> Any, _ expected: E,
        file: StaticString = #filePath, line: UInt = #line
    ) async {
        do { _ = try await expression(); XCTFail("Expected error", file: file, line: line) }
        catch { XCTAssertEqual(error as? E, expected, file: file, line: line) }
    }

    @MainActor
    func waitForOnlyRoot(
        _ h: WriteAccessHarness,
        file: StaticString = #filePath, line: UInt = #line
    ) async {
        for _ in 0..<1_000 {
            let snapshot = h.budget.snapshot()
            if snapshot.count(.activeSourceSave) == 0,
               snapshot.count(.retainedSourceSaveByte) == 0,
               snapshot.count(.rootScope) == 1,
               snapshot.count(.fileDescriptor) == 1 {
                return
            }
            await Task.yield()
        }
        XCTFail("Operation ownership did not drain to the live root", file: file, line: line)
    }

    @MainActor
    func waitUntilBalanced(
        _ h: WriteAccessHarness,
        file: StaticString = #filePath, line: UInt = #line
    ) async {
        for _ in 0..<1_000 {
            if h.budget.snapshot().reservations == 0 { return }
            await Task.yield()
        }
        XCTAssertEqual(h.budget.snapshot().reservations, 0, file: file, line: line)
    }
}
extension ProjectFileWriterTests {
    func testKnownSourceConflictIsPreservedOnlyBeforeAdmissionAfterFullDrain() async throws {
        for failure in [ProjectFileWriteObservationError.sourceChanged, .filesystemFailure, .xattrListLimit] {
            let h = try await WriteAccessHarness(); defer { try? h.fixture.remove() }
            let operation = try await makeOperation(h)
            let worker = WriterRecordingWorker()
            let writer = ProjectFileWriter(coordinatorFactory: WriterCoordinatorFactory { WriterPassThroughCoordinator() },
                sourceObserver: WriterRejectingSourceObserver(failure), worker: worker)
            do { _ = try await writer.execute(operation); XCTFail("Expected known observation refusal") }
            catch {
                XCTAssertEqual(error as? ProjectFileWriteOperationError,
                    failure == .sourceChanged ? .sourceChanged : .coordinationFailed)
            }
            let terminal = await operation.terminalObservation()
            XCTAssertFalse(terminal.commitMayHaveHappened)
            XCTAssertEqual(worker.snapshot().calls, 0)
            XCTAssertEqual(h.budget.snapshot().count(.retainedSourceSaveByte), 0)
            XCTAssertNil(operation.takeVerifiedResult(expecting: operation.key))
            try await h.service.closeWindow(h.windowID)
            assertBalanced(h)
        }
    }

    func testSourceChangedErrorAfterAdmissionCannotBePresentedAsSafeConflict() async throws {
        let h = try await WriteAccessHarness(); defer { try? h.fixture.remove() }
        let operation = try await makeOperation(h)
        let writer = ProjectFileWriter(coordinatorFactory: WriterCoordinatorFactory { WriterPassThroughCoordinator() },
            worker: WriterConflictAfterAdmission())
        do { _ = try await writer.execute(operation); XCTFail("Expected admitted failure") }
        catch { XCTAssertEqual(error as? ProjectFileWriteOperationError, .coordinationFailed) }
        let terminal = await operation.terminalObservation()
        XCTAssertTrue(terminal.commitMayHaveHappened)
        XCTAssertNil(operation.takeVerifiedResult(expecting: operation.key))
        try await h.service.closeWindow(h.windowID)
        assertBalanced(h)
    }
}

private struct WriterConflictAfterAdmission: ProjectFileWriteWorking {
    func execute(capability: ProjectFileWriteExecutionCapability, source: ProjectFileWriteSourceObservation,
                 baseline: UnsafeRawBufferPointer, proposed: UnsafeRawBufferPointer) throws {
        try capability.admitCommit { throw ProjectFileWriteObservationError.sourceChanged }
    }
}
