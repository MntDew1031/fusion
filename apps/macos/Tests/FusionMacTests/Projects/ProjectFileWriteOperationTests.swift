import Foundation
import XCTest
@testable import FusionMac

@MainActor
final class ProjectFileWriteOperationTests: XCTestCase {
    func testOperationClaimTransfersExactKeyAndFrozenSnapshotOnce() async throws {
        let h = try await WriteAccessHarness(); defer { try? h.fixture.remove() }
        let authorization = try h.authorization()
        let frozenAttempt = authorization.attemptKey
        let lease = try await h.lease(authorization: authorization)
        try h.store.session.replaceText("newer unsaved source\n")

        let operation = try await lease.claimOperation(expecting: lease.key)
        XCTAssertEqual(operation.key.accessKey, lease.key)
        XCTAssertEqual(operation.key.accessKey.attemptKey, frozenAttempt)
        var baseline: Data?, proposed: Data?
        try operation.withSnapshot(expecting: operation.key) { baselineBytes, proposedBytes in
            baseline = Data(baselineBytes)
            proposed = Data(proposedBytes)
        }
        XCTAssertEqual(baseline, h.original)
        XCTAssertEqual(proposed, Data("new source\n".utf8))
        XCTAssertEqual(try Data(contentsOf: h.sourceURL), h.original)

        XCTAssertTrue(operation.begin(expecting: operation.key))
        let terminal = try await operation.coordinate(
            expecting: operation.key, using: OperationPassThroughCoordinator()) { _ in }
        XCTAssertEqual(terminal.resolution, .completedWithoutCommit)
        XCTAssertFalse(terminal.commitMayHaveHappened)
        XCTAssertFalse(terminal.cancellationRequested)
        try await h.service.closeWindow(h.windowID)
        assertBalanced(h)
    }

    func testForeignKeyDoesNotConsumeLeaseOrExposeSnapshot() async throws {
        let first = try await WriteAccessHarness()
        let second = try await WriteAccessHarness()
        defer { try? first.fixture.remove(); try? second.fixture.remove() }
        let lease = try await first.lease(authorization: first.authorization())
        let foreign = try await second.lease(authorization: second.authorization())

        await XCTAssertThrowsErrorAsync(
            try await lease.claimOperation(expecting: foreign.key),
            ProjectFileWriteOperationError.staleOperation)
        let operation = try await lease.claimOperation(expecting: lease.key)
        var inspected = false
        try operation.withSnapshot(expecting: operation.key) { _, _ in inspected = true }
        XCTAssertTrue(inspected)
        XCTAssertTrue(operation.begin(expecting: operation.key))
        _ = try await operation.coordinate(
            expecting: operation.key, using: OperationPassThroughCoordinator()) { _ in }
        let foreignCancelled = await foreign.cancelUnclaimed()
        XCTAssertTrue(foreignCancelled)
        try await first.service.closeWindow(first.windowID)
        try await second.service.closeWindow(second.windowID)
        assertBalanced(first); assertBalanced(second)
    }

    func testOperationTransferIsOneShotAndDisablesOrdinaryLeaseControl() async throws {
        let h = try await WriteAccessHarness(); defer { try? h.fixture.remove() }
        let lease = try await h.lease(authorization: h.authorization())
        let operation = try await lease.claimOperation(expecting: lease.key)
        await XCTAssertThrowsErrorAsync(
            try await lease.claimOperation(expecting: lease.key),
            ProjectFileWriteAccessError.alreadyClaimed)
        let cancelled = await lease.cancelUnclaimed()
        XCTAssertFalse(cancelled)
        XCTAssertTrue(operation.begin(expecting: operation.key))
        _ = try await operation.coordinate(
            expecting: operation.key, using: OperationPassThroughCoordinator()) { _ in }
        try await h.service.closeWindow(h.windowID)
        assertBalanced(h)
    }

    func testDroppingLeaseBeforeTransferClosesAccessAndBalances() async throws {
        let h = try await WriteAccessHarness(); defer { try? h.fixture.remove() }
        var lease: ProjectFileWriteAccessLease? = try await h.lease(authorization: h.authorization())
        _ = lease?.key
        lease = nil
        await waitForOnlyRoot(h)
        try await h.service.closeWindow(h.windowID)
        assertBalanced(h)
    }

    func testDroppingPreparedOperationRequestsCancellationAndDrains() async throws {
        let h = try await WriteAccessHarness(); defer { try? h.fixture.remove() }
        let lease = try await h.lease(authorization: h.authorization())
        var operation: ProjectFileWriteOperation? = try await lease.claimOperation(expecting: lease.key)
        _ = operation?.key
        operation = nil
        await waitForOnlyRoot(h)
        XCTAssertEqual(try Data(contentsOf: h.sourceURL), h.original)
        try await h.service.closeWindow(h.windowID)
        assertBalanced(h)
    }

    func testDuplicateAndForeignBeginDoNotAdvanceOperation() async throws {
        let h = try await WriteAccessHarness(); defer { try? h.fixture.remove() }
        let operation = try await makeOperation(h)
        let foreign = ProjectFileWriteOperationKey(
            accessKey: operation.key.accessKey, generation: UUID())
        XCTAssertFalse(operation.begin(expecting: foreign))
        XCTAssertTrue(operation.begin(expecting: operation.key))
        XCTAssertFalse(operation.begin(expecting: operation.key))
        _ = try await operation.coordinate(
            expecting: operation.key, using: OperationPassThroughCoordinator()) { _ in }
        try await h.service.closeWindow(h.windowID)
        assertBalanced(h)
    }

    func testCancellationBeforeCommitWinsAndRejectsGate() async throws {
        let h = try await WriteAccessHarness(); defer { try? h.fixture.remove() }
        let operation = try await makeOperation(h)
        XCTAssertTrue(operation.begin(expecting: operation.key))
        let entered = DispatchSemaphore(value: 0), release = DispatchSemaphore(value: 0)
        let admitted = OperationLockedValue(false)
        let task = Task.detached {
            try await operation.coordinate(
                expecting: operation.key, using: OperationPassThroughCoordinator()) { gate in
                    entered.signal(); release.wait()
                    admitted.set(gate.admitCommit())
                }
        }
        let enteredResult = await Task.detached {
            OperationSemaphore.wait(entered)
        }.value
        XCTAssertEqual(enteredResult, .success)
        XCTAssertTrue(operation.requestCancellation(expecting: operation.key))
        release.signal()
        let terminal = try await task.value
        XCTAssertFalse(admitted.value)
        XCTAssertEqual(terminal.resolution, .cancelledBeforeCommit)
        XCTAssertTrue(terminal.cancellationRequested)
        XCTAssertFalse(terminal.commitMayHaveHappened)
        try await h.service.closeWindow(h.windowID)
        assertBalanced(h)
    }

    func testCommitBeforeCancellationLatchesRiskAndDuplicateCommitIsRejected() async throws {
        let h = try await WriteAccessHarness(); defer { try? h.fixture.remove() }
        let operation = try await makeOperation(h)
        XCTAssertTrue(operation.begin(expecting: operation.key))
        let admitted = DispatchSemaphore(value: 0), release = DispatchSemaphore(value: 0)
        let results = OperationLockedValue<[Bool]>([])
        let task = Task.detached {
            try await operation.coordinate(
                expecting: operation.key, using: OperationPassThroughCoordinator()) { gate in
                    results.set([gate.admitCommit(), gate.admitCommit()])
                    admitted.signal(); release.wait()
                }
        }
        let admittedResult = await Task.detached {
            OperationSemaphore.wait(admitted)
        }.value
        XCTAssertEqual(admittedResult, .success)
        XCTAssertTrue(operation.requestCancellation(expecting: operation.key))
        release.signal()
        let terminal = try await task.value
        XCTAssertEqual(results.value, [true, false])
        XCTAssertEqual(terminal.resolution, .commitRisk)
        XCTAssertTrue(terminal.cancellationRequested)
        XCTAssertTrue(terminal.commitMayHaveHappened)
        try await h.service.closeWindow(h.windowID)
        assertBalanced(h)
    }

    func testLateCancellationAfterAccessorExitCannotDowngradeCommitRisk() async throws {
        let scopes = WriteAccessScopes(blockStop: true)
        let h = try await WriteAccessHarness(writeScopes: scopes); defer { try? h.fixture.remove() }
        let operation = try await makeOperation(h)
        XCTAssertTrue(operation.begin(expecting: operation.key))
        let run = Task.detached {
            try await operation.coordinate(
                expecting: operation.key, using: OperationPassThroughCoordinator()) { gate in
                    XCTAssertTrue(gate.admitCommit())
                }
        }
        let stopBlocked = await Task.detached { scopes.waitForBlockedStop() }.value
        XCTAssertTrue(stopBlocked)
        XCTAssertTrue(operation.requestCancellation(expecting: operation.key))
        scopes.releaseStop()
        let terminal = try await run.value
        XCTAssertEqual(terminal.resolution, .commitRisk)
        XCTAssertTrue(terminal.cancellationRequested)
        XCTAssertTrue(terminal.commitMayHaveHappened)
        XCTAssertFalse(operation.requestCancellation(expecting: operation.key))
        try await h.service.closeWindow(h.windowID)
        assertBalanced(h)
    }

    func testThrowBeforeAndAfterCommitGateProduceConservativeTerminalObservations() async throws {
        for afterGate in [false, true] {
            let h = try await WriteAccessHarness(); defer { try? h.fixture.remove() }
            let operation = try await makeOperation(h)
            XCTAssertTrue(operation.begin(expecting: operation.key))
            do {
                _ = try await operation.coordinate(
                    expecting: operation.key, using: OperationPassThroughCoordinator()) { gate in
                        if afterGate { XCTAssertTrue(gate.admitCommit()) }
                        throw OperationTestFailure.injected
                    }
                XCTFail("Injected coordinator body failure was accepted")
            } catch {
                XCTAssertEqual(error as? ProjectFileWriteOperationError, .coordinationFailed)
            }
            let terminal = await operation.terminalObservation()
            XCTAssertEqual(terminal.resolution, afterGate ? .commitRisk : .failedBeforeCommit)
            XCTAssertEqual(terminal.commitMayHaveHappened, afterGate)
            try await h.service.closeWindow(h.windowID)
            assertBalanced(h)
        }
    }

    func testTerminalObservationWaitsForLocalDrainAndIsPublishedOnce() async throws {
        let scopes = WriteAccessScopes(blockStop: true)
        let h = try await WriteAccessHarness(writeScopes: scopes); defer { try? h.fixture.remove() }
        let operation = try await makeOperation(h)
        XCTAssertTrue(operation.begin(expecting: operation.key))
        let run = Task.detached {
            try await operation.coordinate(
                expecting: operation.key, using: OperationPassThroughCoordinator()) { _ in }
        }
        let stopBlocked = await Task.detached { scopes.waitForBlockedStop() }.value
        XCTAssertTrue(stopBlocked)
        let firstFinished = OperationCompletionFlag(), secondFinished = OperationCompletionFlag()
        let first = Task.detached {
            let value = await operation.terminalObservation(); await firstFinished.finish(); return value
        }
        let second = Task.detached {
            let value = await operation.terminalObservation(); await secondFinished.finish(); return value
        }
        for _ in 0..<20 { await Task.yield() }
        let firstCompletedEarly = await firstFinished.isFinished()
        let secondCompletedEarly = await secondFinished.isFinished()
        XCTAssertFalse(firstCompletedEarly)
        XCTAssertFalse(secondCompletedEarly)
        XCTAssertEqual(h.budget.snapshot().count(.activeSourceSave), 1)
        scopes.releaseStop()
        let runValue = try await run.value
        let firstValue = await first.value, secondValue = await second.value
        XCTAssertEqual(firstValue, runValue)
        XCTAssertEqual(secondValue, runValue)
        XCTAssertFalse(operation.begin(expecting: operation.key))
        try await h.service.closeWindow(h.windowID)
        assertBalanced(h)
    }

    func testOperationReleasesSubmissionBeforeDeferredServiceMarkerAndPublication() async throws {
        let h = try await WriteAccessHarness(); defer { try? h.fixture.remove() }
        let retentionGate = OperationAsyncGate()
        let callback = try await h.callback(authorization: h.authorization())
        let lease = try await h.service.fileWriteLease(
            selection: callback,
            retentionReleaseCheckpoint: { await retentionGate.pause() })
        let operation = try await lease.claimOperation(expecting: lease.key)
        XCTAssertTrue(operation.begin(expecting: operation.key))
        let terminalFinished = OperationCompletionFlag()
        let run = Task.detached {
            let terminal = try await operation.coordinate(
                expecting: operation.key, using: OperationPassThroughCoordinator()) { _ in }
            await terminalFinished.finish()
            return terminal
        }
        await retentionGate.waitUntilPaused()
        XCTAssertEqual(h.budget.snapshot().count(.activeSourceSave), 0)
        XCTAssertEqual(h.budget.snapshot().count(.retainedSourceSaveByte), 0)
        let terminalPublishedBeforeRetentionRelease = await terminalFinished.isFinished()
        XCTAssertFalse(terminalPublishedBeforeRetentionRelease)

        let recoveryID = UUID()
        try await h.service.beginProfileRecovery(recoveryID: recoveryID)
        let recoveryFinished = OperationCompletionFlag()
        let recovery = Task {
            _ = try await h.service.drainProfileRecovery(recoveryID: recoveryID)
            await recoveryFinished.finish()
        }
        for _ in 0..<20 { await Task.yield() }
        let recoveryFinishedBeforeRetentionRelease = await recoveryFinished.isFinished()
        XCTAssertFalse(recoveryFinishedBeforeRetentionRelease)

        await retentionGate.release()
        _ = try await run.value
        try await recovery.value
        assertBalanced(h)
    }

    func testActiveAccessorAndRootChildCleanupBlockRecoveryAfterWindowClose() async throws {
        let recoveryID = UUID()
        let recoveryWaiting = DispatchSemaphore(value: 0)
        let bookmarks = WriteAccessBookmarks(blockStop: true)
        let h = try await WriteAccessHarness(
            bookmarks: bookmarks,
            checkpoint: { point in
                if case .profileRecoveryWaiting(recoveryID) = point {
                    recoveryWaiting.signal()
                }
            })
        defer { try? h.fixture.remove() }
        let operation = try await makeOperation(h)
        let entered = DispatchSemaphore(value: 0), releaseAccessor = DispatchSemaphore(value: 0)
        let terminalFinished = OperationCompletionFlag()
        let retainedGate = OperationLockedValue<ProjectFileWriteCommitGate?>(nil)
        XCTAssertTrue(operation.begin(expecting: operation.key))
        let run = Task.detached {
            let terminal = try await operation.coordinate(
                expecting: operation.key, using: OperationPassThroughCoordinator()) { gate in
                    retainedGate.set(gate)
                    entered.signal()
                    _ = OperationSemaphore.wait(releaseAccessor)
                }
            await terminalFinished.finish()
            return terminal
        }
        let enteredResult = await Task.detached { OperationSemaphore.wait(entered) }.value
        XCTAssertEqual(enteredResult, .success)
        assertFullOperationEnvelope(h)

        try await h.service.closeWindow(h.windowID)
        try await h.service.beginProfileRecovery(recoveryID: recoveryID)
        let recoveryFinished = OperationCompletionFlag()
        let recovery = Task {
            _ = try await h.service.drainProfileRecovery(recoveryID: recoveryID)
            await recoveryFinished.finish()
        }
        let recoveryReachedWait = await Task.detached {
            OperationSemaphore.wait(recoveryWaiting)
        }.value
        XCTAssertEqual(recoveryReachedWait, .success)
        let terminalWhileAccessorActive = await terminalFinished.isFinished()
        let recoveryWhileAccessorActive = await recoveryFinished.isFinished()
        XCTAssertFalse(terminalWhileAccessorActive)
        XCTAssertFalse(recoveryWhileAccessorActive)
        assertFullOperationEnvelope(h)

        releaseAccessor.signal()
        let rootStopBlocked = await Task.detached { bookmarks.waitForBlockedStop() }.value
        XCTAssertTrue(rootStopBlocked)
        XCTAssertEqual(h.budget.snapshot().count(.activeSourceSave), 1)
        XCTAssertEqual(h.budget.snapshot().count(.retainedSourceSaveByte), 3_571_712)
        XCTAssertEqual(h.budget.snapshot().count(.fileDescriptor), 0)
        XCTAssertEqual(h.budget.snapshot().count(.rootScope), 1)
        XCTAssertFalse(retainedGate.value?.admitCommit() ?? true)
        let terminalWhileRootCleanupBlocked = await terminalFinished.isFinished()
        let recoveryWhileRootCleanupBlocked = await recoveryFinished.isFinished()
        XCTAssertFalse(terminalWhileRootCleanupBlocked)
        XCTAssertFalse(recoveryWhileRootCleanupBlocked)

        bookmarks.releaseStop()
        let terminal = try await run.value
        try await recovery.value
        XCTAssertEqual(terminal.resolution, .completedWithoutCommit)
        await assertOperationIsFullyStale(operation, retainedGate: retainedGate.value)
        assertBalanced(h)
    }

    func testBlockedExactScopeCleanupRetainsSubmissionAndRecoveryMarker() async throws {
        let recoveryID = UUID()
        let recoveryWaiting = DispatchSemaphore(value: 0)
        let scopes = WriteAccessScopes(blockStop: true)
        let h = try await WriteAccessHarness(
            writeScopes: scopes,
            checkpoint: { point in
                if case .profileRecoveryWaiting(recoveryID) = point {
                    recoveryWaiting.signal()
                }
            })
        defer { try? h.fixture.remove() }
        let operation = try await makeOperation(h)
        let terminalFinished = OperationCompletionFlag()
        XCTAssertTrue(operation.begin(expecting: operation.key))
        let run = Task.detached {
            let terminal = try await operation.coordinate(
                expecting: operation.key, using: OperationPassThroughCoordinator()) { _ in }
            await terminalFinished.finish()
            return terminal
        }
        let scopeStopBlocked = await Task.detached { scopes.waitForBlockedStop() }.value
        XCTAssertTrue(scopeStopBlocked)
        XCTAssertEqual(h.budget.snapshot().count(.activeSourceSave), 1)
        XCTAssertEqual(h.budget.snapshot().count(.retainedSourceSaveByte), 3_571_712)
        XCTAssertEqual(h.budget.snapshot().count(.fileDescriptor), 1)
        XCTAssertEqual(h.budget.snapshot().count(.rootScope), 2)

        try await h.service.beginProfileRecovery(recoveryID: recoveryID)
        let recoveryFinished = OperationCompletionFlag()
        let recovery = Task {
            _ = try await h.service.drainProfileRecovery(recoveryID: recoveryID)
            await recoveryFinished.finish()
        }
        let recoveryReachedWait = await Task.detached {
            OperationSemaphore.wait(recoveryWaiting)
        }.value
        XCTAssertEqual(recoveryReachedWait, .success)
        let terminalWhileScopeBlocked = await terminalFinished.isFinished()
        let recoveryWhileScopeBlocked = await recoveryFinished.isFinished()
        XCTAssertFalse(terminalWhileScopeBlocked)
        XCTAssertFalse(recoveryWhileScopeBlocked)

        scopes.releaseStop()
        let terminal = try await run.value
        try await recovery.value
        XCTAssertEqual(terminal.resolution, .completedWithoutCommit)
        assertBalanced(h)
    }

    func testSnapshotDrainRetainsSubmissionAndBlocksProfileRecovery() async throws {
        let recoveryID = UUID()
        let recoveryWaiting = DispatchSemaphore(value: 0)
        let h = try await WriteAccessHarness(checkpoint: { point in
            if case .profileRecoveryWaiting(recoveryID) = point {
                recoveryWaiting.signal()
            }
        })
        defer { try? h.fixture.remove() }
        let operation = try await makeOperation(h)
        let snapshotEntered = DispatchSemaphore(value: 0)
        let releaseSnapshot = DispatchSemaphore(value: 0)
        let snapshot = Task.detached {
            try operation.withSnapshot(expecting: operation.key) { _, _ in
                snapshotEntered.signal()
                _ = OperationSemaphore.wait(releaseSnapshot)
            }
        }
        let enteredResult = await Task.detached { OperationSemaphore.wait(snapshotEntered) }.value
        XCTAssertEqual(enteredResult, .success)
        XCTAssertTrue(operation.requestCancellation(expecting: operation.key))
        await waitForLocalOperationAccessDrain(h)
        XCTAssertEqual(h.budget.snapshot().count(.activeSourceSave), 1)
        XCTAssertEqual(h.budget.snapshot().count(.retainedSourceSaveByte), 3_571_712)

        let terminalFinished = OperationCompletionFlag()
        let terminalTask = Task.detached {
            let terminal = await operation.terminalObservation()
            await terminalFinished.finish()
            return terminal
        }
        try await h.service.beginProfileRecovery(recoveryID: recoveryID)
        let recoveryFinished = OperationCompletionFlag()
        let recovery = Task {
            _ = try await h.service.drainProfileRecovery(recoveryID: recoveryID)
            await recoveryFinished.finish()
        }
        let recoveryReachedWait = await Task.detached {
            OperationSemaphore.wait(recoveryWaiting)
        }.value
        XCTAssertEqual(recoveryReachedWait, .success)
        let terminalWhileSnapshotActive = await terminalFinished.isFinished()
        let recoveryWhileSnapshotActive = await recoveryFinished.isFinished()
        XCTAssertFalse(terminalWhileSnapshotActive)
        XCTAssertFalse(recoveryWhileSnapshotActive)
        XCTAssertEqual(h.budget.snapshot().count(.activeSourceSave), 1)

        releaseSnapshot.signal()
        try await snapshot.value
        let terminal = await terminalTask.value
        try await recovery.value
        XCTAssertEqual(terminal.resolution, .cancelledBeforeCommit)
        assertBalanced(h)
    }

    func testCapturedTerminalSubmissionReleaseMarkerJoinAndPublicationAreOrdered() async throws {
        let recoveryID = UUID()
        let recoveryWaiting = DispatchSemaphore(value: 0)
        let h = try await WriteAccessHarness(checkpoint: { point in
            if case .profileRecoveryWaiting(recoveryID) = point {
                recoveryWaiting.signal()
            }
        })
        defer { try? h.fixture.remove() }
        let terminalCaptured = OperationAsyncGate()
        let retentionRelease = OperationAsyncGate()
        let callback = try await h.callback(authorization: h.authorization())
        let lease = try await h.service.fileWriteLease(
            selection: callback,
            retentionReleaseCheckpoint: { await retentionRelease.pause() })
        let operation = try await lease.claimOperation(
            expecting: lease.key,
            terminalCapturedCheckpoint: { await terminalCaptured.pause() })
        let retainedGate = OperationLockedValue<ProjectFileWriteCommitGate?>(nil)
        let terminalFinished = OperationCompletionFlag()
        XCTAssertTrue(operation.begin(expecting: operation.key))
        let run = Task.detached {
            let terminal = try await operation.coordinate(
                expecting: operation.key, using: OperationPassThroughCoordinator()) { gate in
                    retainedGate.set(gate)
                }
            await terminalFinished.finish()
            return terminal
        }

        await terminalCaptured.waitUntilPaused()
        XCTAssertEqual(h.budget.snapshot().count(.activeSourceSave), 1)
        XCTAssertEqual(h.budget.snapshot().count(.retainedSourceSaveByte), 3_571_712)
        XCTAssertEqual(h.budget.snapshot().count(.fileDescriptor), 1)
        XCTAssertEqual(h.budget.snapshot().count(.rootScope), 1)
        XCTAssertFalse(retainedGate.value?.admitCommit() ?? true)
        XCTAssertThrowsError(try operation.withSnapshot(expecting: operation.key) { _, _ in })
        await XCTAssertThrowsErrorAsync(
            try await operation.coordinate(
                expecting: operation.key, using: OperationPassThroughCoordinator()) { _ in },
            ProjectFileWriteOperationError.invalidState)
        let terminalBeforeSubmissionRelease = await terminalFinished.isFinished()
        XCTAssertFalse(terminalBeforeSubmissionRelease)

        try await h.service.beginProfileRecovery(recoveryID: recoveryID)
        let recoveryFinished = OperationCompletionFlag()
        let recovery = Task {
            _ = try await h.service.drainProfileRecovery(recoveryID: recoveryID)
            await recoveryFinished.finish()
        }
        let recoveryReachedWait = await Task.detached {
            OperationSemaphore.wait(recoveryWaiting)
        }.value
        XCTAssertEqual(recoveryReachedWait, .success)
        let recoveryBeforeSubmissionRelease = await recoveryFinished.isFinished()
        XCTAssertFalse(recoveryBeforeSubmissionRelease)

        await terminalCaptured.release()
        await retentionRelease.waitUntilPaused()
        XCTAssertEqual(h.budget.snapshot().count(.activeSourceSave), 0)
        XCTAssertEqual(h.budget.snapshot().count(.retainedSourceSaveByte), 0)
        XCTAssertEqual(h.budget.snapshot().count(.fileDescriptor), 0)
        XCTAssertEqual(h.budget.snapshot().count(.rootScope), 0)
        XCTAssertEqual(h.budget.snapshot().reservations, 0)
        let terminalBeforeMarkerRelease = await terminalFinished.isFinished()
        let recoveryBeforeMarkerRelease = await recoveryFinished.isFinished()
        XCTAssertFalse(terminalBeforeMarkerRelease)
        XCTAssertFalse(recoveryBeforeMarkerRelease)
        XCTAssertFalse(retainedGate.value?.admitCommit() ?? true)
        XCTAssertThrowsError(try operation.withSnapshot(expecting: operation.key) { _, _ in })

        await retentionRelease.release()
        let terminal = try await run.value
        try await recovery.value
        XCTAssertEqual(terminal.resolution, .completedWithoutCommit)
        await assertOperationIsFullyStale(operation, retainedGate: retainedGate.value)
        assertBalanced(h)
    }

    func testSnapshotAndRetainedCommitGateAreStaleAfterTerminal() async throws {
        let h = try await WriteAccessHarness(); defer { try? h.fixture.remove() }
        let operation = try await makeOperation(h)
        XCTAssertTrue(operation.begin(expecting: operation.key))
        let retainedGate = OperationLockedValue<ProjectFileWriteCommitGate?>(nil)
        _ = try await operation.coordinate(
            expecting: operation.key, using: OperationPassThroughCoordinator()) { gate in
                retainedGate.set(gate)
            }
        XCTAssertFalse(retainedGate.value?.admitCommit() ?? true)
        XCTAssertThrowsError(try operation.withSnapshot(expecting: operation.key) { _, _ in }) {
            XCTAssertEqual($0 as? ProjectFileWriteOperationError, .staleOperation)
        }
        try await h.service.closeWindow(h.windowID)
        assertBalanced(h)
    }

    func testOperationSurfaceDescriptionsAreContentAndPathRedacted() async throws {
        let h = try await WriteAccessHarness(); defer { try? h.fixture.remove() }
        let operation = try await makeOperation(h)
        XCTAssertTrue(operation.begin(expecting: operation.key))
        let retainedGate = OperationLockedValue<ProjectFileWriteCommitGate?>(nil)
        let terminal = try await operation.coordinate(
            expecting: operation.key, using: OperationPassThroughCoordinator()) { gate in
                retainedGate.set(gate)
            }
        let descriptions = [
            operation.description,
            operation.debugDescription,
            operation.key.description,
            operation.key.debugDescription,
            retainedGate.value?.description ?? "",
            retainedGate.value?.debugDescription ?? "",
            terminal.description,
            terminal.debugDescription,
        ]
        for description in descriptions {
            XCTAssertTrue(description.contains("[redacted]"))
            XCTAssertFalse(description.contains(h.sourceURL.path))
            XCTAssertFalse(description.contains(operation.key.generation.uuidString))
            XCTAssertFalse(description.contains(operation.key.accessKey.authorizationID.uuidString))
        }
        try await h.service.closeWindow(h.windowID)
        assertBalanced(h)
    }

    func testSnapshotCallbackAllowsBoundedReentrantSnapshotBeginAndCancel() async throws {
        let h = try await WriteAccessHarness(); defer { try? h.fixture.remove() }
        let operation = try await makeOperation(h)
        let serial = DispatchQueue(label: "ProjectFileWriteOperationTests.snapshot-reentry")
        let results = OperationLockedValue<[DispatchTimeoutResult]>([])
        let nestedSnapshot = OperationLockedValue(false)
        let began = OperationLockedValue(false)
        let cancelled = OperationLockedValue(false)
        let queuedWorkFinished = DispatchSemaphore(value: 0)

        try operation.withSnapshot(expecting: operation.key) { _, _ in
            let nestedFinished = DispatchSemaphore(value: 0)
            serial.async {
                nestedSnapshot.set((try? operation.withSnapshot(
                    expecting: operation.key) { _, _ in }) != nil)
                nestedFinished.signal()
            }
            results.set(results.value + [OperationSemaphore.wait(nestedFinished, timeout: 0.2)])

            let beginFinished = DispatchSemaphore(value: 0)
            serial.async {
                began.set(operation.begin(expecting: operation.key))
                beginFinished.signal()
            }
            results.set(results.value + [OperationSemaphore.wait(beginFinished, timeout: 0.2)])

            let cancelFinished = DispatchSemaphore(value: 0)
            serial.async {
                cancelled.set(operation.requestCancellation(expecting: operation.key))
                cancelFinished.signal()
                queuedWorkFinished.signal()
            }
            results.set(results.value + [OperationSemaphore.wait(cancelFinished, timeout: 0.2)])
        }

        XCTAssertEqual(OperationSemaphore.wait(queuedWorkFinished), .success)
        XCTAssertEqual(results.value, [.success, .success, .success])
        XCTAssertTrue(nestedSnapshot.value)
        XCTAssertTrue(began.value)
        XCTAssertTrue(cancelled.value)
        let terminal = await operation.terminalObservation()
        XCTAssertEqual(terminal.resolution, .cancelledBeforeCommit)
        try await h.service.closeWindow(h.windowID)
        assertBalanced(h)
    }

    func testConcurrentCancellationReturnsWhileSnapshotCallbackRemainsActive() async throws {
        let h = try await WriteAccessHarness(); defer { try? h.fixture.remove() }
        let operation = try await makeOperation(h)
        let entered = DispatchSemaphore(value: 0), release = DispatchSemaphore(value: 0)
        let snapshot = Task.detached {
            try operation.withSnapshot(expecting: operation.key) { _, _ in
                entered.signal()
                _ = OperationSemaphore.wait(release)
            }
        }
        let enteredResult = await Task.detached { OperationSemaphore.wait(entered) }.value
        XCTAssertEqual(enteredResult, .success)
        let cancellationReturned = DispatchSemaphore(value: 0)
        let accepted = OperationLockedValue(false)
        let cancellation = Task.detached {
            accepted.set(operation.requestCancellation(expecting: operation.key))
            cancellationReturned.signal()
        }
        let returnedBeforeRelease = await Task.detached {
            OperationSemaphore.wait(cancellationReturned, timeout: 0.2)
        }.value
        let terminalFinished = OperationCompletionFlag()
        let terminalTask = Task.detached {
            let terminal = await operation.terminalObservation()
            await terminalFinished.finish()
            return terminal
        }
        for _ in 0..<20 { await Task.yield() }
        let terminalPublishedEarly = await terminalFinished.isFinished()
        XCTAssertFalse(terminalPublishedEarly)
        XCTAssertEqual(h.budget.snapshot().count(.activeSourceSave), 1)
        release.signal()
        try await snapshot.value
        await cancellation.value
        XCTAssertEqual(returnedBeforeRelease, .success)
        XCTAssertTrue(accepted.value)
        let terminal = await terminalTask.value
        XCTAssertEqual(terminal.resolution, .cancelledBeforeCommit)
        try await h.service.closeWindow(h.windowID)
        assertBalanced(h)
    }

    func testCoordinatorReceivesOnlyExactServiceSelectedURLAndGateHasNoDescriptors() async throws {
        let h = try await WriteAccessHarness(); defer { try? h.fixture.remove() }
        let operation = try await makeOperation(h)
        let coordinator = OperationRecordingCoordinator(expectedURL: h.sourceURL)
        let gateSurfaceWasNarrow = OperationLockedValue(false)
        XCTAssertTrue(operation.begin(expecting: operation.key))
        _ = try await operation.coordinate(expecting: operation.key, using: coordinator) { gate in
            let directValues = Mirror(reflecting: gate).children.map(\.value)
            gateSurfaceWasNarrow.set(directValues.allSatisfy {
                !($0 is URL) && !($0 is Int32)
            })
        }
        XCTAssertEqual(coordinator.callCount, 1)
        XCTAssertTrue(coordinator.receivedExpectedURL)
        XCTAssertTrue(gateSurfaceWasNarrow.value)
        try await h.service.closeWindow(h.windowID)
        assertBalanced(h)
    }

    func testCoordinatorMissingAccessorCallFailsBeforeBody() async throws {
        let h = try await WriteAccessHarness(); defer { try? h.fixture.remove() }
        let operation = try await makeOperation(h)
        let bodyCalled = OperationLockedValue(false)
        XCTAssertTrue(operation.begin(expecting: operation.key))
        do {
            _ = try await operation.coordinate(
                expecting: operation.key, using: OperationMissingAccessorCoordinator()) { _ in
                    bodyCalled.set(true)
                }
            XCTFail("Coordinator without an accessor call was accepted")
        } catch {
            XCTAssertEqual(error as? ProjectFileWriteOperationError, .coordinationFailed)
        }
        XCTAssertFalse(bodyCalled.value)
        let terminal = await operation.terminalObservation()
        XCTAssertEqual(terminal.resolution, .failedBeforeCommit)
        try await h.service.closeWindow(h.windowID)
        assertBalanced(h)
    }

    func testCoordinatorSubstitutedURLFailsBeforeBody() async throws {
        let h = try await WriteAccessHarness(); defer { try? h.fixture.remove() }
        let operation = try await makeOperation(h)
        let bodyCalled = OperationLockedValue(false)
        let substituted = h.rootURL.appendingPathComponent("not-selected.swift")
        XCTAssertTrue(operation.begin(expecting: operation.key))
        do {
            _ = try await operation.coordinate(
                expecting: operation.key,
                using: OperationSubstitutingCoordinator(substitutedURL: substituted)) { _ in
                    bodyCalled.set(true)
                }
            XCTFail("Substituted coordinator URL was accepted")
        } catch {
            XCTAssertEqual(error as? ProjectFileWriteOperationError, .coordinationFailed)
        }
        XCTAssertFalse(bodyCalled.value)
        let terminal = await operation.terminalObservation()
        XCTAssertEqual(terminal.resolution, .failedBeforeCommit)
        try await h.service.closeWindow(h.windowID)
        assertBalanced(h)
    }

    func testRepeatedAccessorCallFailsEvenWhenCoordinatorSwallowsRejection() async throws {
        let h = try await WriteAccessHarness(); defer { try? h.fixture.remove() }
        let operation = try await makeOperation(h)
        let coordinator = OperationRepeatingAccessorCoordinator()
        let bodyCalls = OperationLockedValue(0)
        XCTAssertTrue(operation.begin(expecting: operation.key))
        do {
            _ = try await operation.coordinate(
                expecting: operation.key, using: coordinator) { _ in
                    bodyCalls.set(bodyCalls.value + 1)
                }
            XCTFail("Repeated accessor attempt was accepted")
        } catch {
            XCTAssertEqual(error as? ProjectFileWriteOperationError, .coordinationFailed)
        }
        XCTAssertEqual(bodyCalls.value, 1)
        XCTAssertTrue(coordinator.swallowedSecondCallError)
        let terminal = await operation.terminalObservation()
        XCTAssertEqual(terminal.resolution, .failedBeforeCommit)
        try await h.service.closeWindow(h.windowID)
        assertBalanced(h)
    }

    func testSubstitutedURLFailsWhenCoordinatorSwallowsAccessorRejection() async throws {
        let h = try await WriteAccessHarness(); defer { try? h.fixture.remove() }
        let operation = try await makeOperation(h)
        let coordinator = OperationSwallowingSubstitutionCoordinator(
            substitutedURL: h.rootURL.appendingPathComponent("not-selected.swift"))
        let bodyCalls = OperationLockedValue(0)
        XCTAssertTrue(operation.begin(expecting: operation.key))
        do {
            _ = try await operation.coordinate(
                expecting: operation.key, using: coordinator) { _ in
                    bodyCalls.set(bodyCalls.value + 1)
                }
            XCTFail("Swallowed substituted URL rejection was accepted")
        } catch {
            XCTAssertEqual(error as? ProjectFileWriteOperationError, .coordinationFailed)
        }
        XCTAssertTrue(coordinator.swallowedAccessorError)
        XCTAssertEqual(bodyCalls.value, 0)
        let terminal = await operation.terminalObservation()
        XCTAssertEqual(terminal.resolution, .failedBeforeCommit)
        XCTAssertFalse(terminal.commitMayHaveHappened)
        try await h.service.closeWindow(h.windowID)
        assertBalanced(h)
    }

    func testBodyThrowBeforeCommitFailsWhenCoordinatorSwallowsBodyError() async throws {
        let h = try await WriteAccessHarness(); defer { try? h.fixture.remove() }
        let operation = try await makeOperation(h)
        let coordinator = OperationSwallowingBodyErrorCoordinator()
        let bodyCalls = OperationLockedValue(0)
        XCTAssertTrue(operation.begin(expecting: operation.key))
        do {
            _ = try await operation.coordinate(
                expecting: operation.key, using: coordinator) { _ in
                    bodyCalls.set(bodyCalls.value + 1)
                    throw OperationTestFailure.injected
                }
            XCTFail("Swallowed pre-commit body error was accepted")
        } catch {
            XCTAssertEqual(error as? ProjectFileWriteOperationError, .coordinationFailed)
        }
        XCTAssertTrue(coordinator.swallowedBodyError)
        XCTAssertEqual(bodyCalls.value, 1)
        let terminal = await operation.terminalObservation()
        XCTAssertEqual(terminal.resolution, .failedBeforeCommit)
        XCTAssertFalse(terminal.commitMayHaveHappened)
        try await h.service.closeWindow(h.windowID)
        assertBalanced(h)
    }

    func testBodyThrowAfterCommitGateKeepsRiskWhenCoordinatorSwallowsBodyError() async throws {
        let h = try await WriteAccessHarness(); defer { try? h.fixture.remove() }
        let operation = try await makeOperation(h)
        let coordinator = OperationSwallowingBodyErrorCoordinator()
        let bodyCalls = OperationLockedValue(0)
        XCTAssertTrue(operation.begin(expecting: operation.key))
        do {
            _ = try await operation.coordinate(
                expecting: operation.key, using: coordinator) { gate in
                    bodyCalls.set(bodyCalls.value + 1)
                    XCTAssertTrue(gate.admitCommit())
                    throw OperationTestFailure.injected
                }
            XCTFail("Swallowed post-gate body error was accepted")
        } catch {
            XCTAssertEqual(error as? ProjectFileWriteOperationError, .coordinationFailed)
        }
        XCTAssertTrue(coordinator.swallowedBodyError)
        XCTAssertEqual(bodyCalls.value, 1)
        let terminal = await operation.terminalObservation()
        XCTAssertEqual(terminal.resolution, .commitRisk)
        XCTAssertTrue(terminal.commitMayHaveHappened)
        try await h.service.closeWindow(h.windowID)
        assertBalanced(h)
    }

    func testAccessorBodyIsLexicallyNestedInsideSynchronousCoordinatorCall() async throws {
        let h = try await WriteAccessHarness(); defer { try? h.fixture.remove() }
        let operation = try await makeOperation(h)
        let events = OperationLockedValue<[OperationCoordinationEvent]>([])
        let coordinator = OperationLifetimeCoordinator(events: events)
        XCTAssertTrue(operation.begin(expecting: operation.key))
        _ = try await operation.coordinate(expecting: operation.key, using: coordinator) { _ in
            events.set(events.value + [.body])
        }
        XCTAssertEqual(events.value, [.coordinatorEntered, .body, .accessorReturned])
        try await h.service.closeWindow(h.windowID)
        assertBalanced(h)
    }

    func testDuplicateCoordinateIsRejectedDuringAndAfterFirstCoordinate() async throws {
        let h = try await WriteAccessHarness(); defer { try? h.fixture.remove() }
        let operation = try await makeOperation(h)
        let entered = DispatchSemaphore(value: 0), release = DispatchSemaphore(value: 0)
        XCTAssertTrue(operation.begin(expecting: operation.key))
        let first = Task.detached {
            try await operation.coordinate(
                expecting: operation.key, using: OperationPassThroughCoordinator()) { _ in
                    entered.signal()
                    _ = OperationSemaphore.wait(release)
                }
        }
        let enteredResult = await Task.detached { OperationSemaphore.wait(entered) }.value
        XCTAssertEqual(enteredResult, .success)
        await XCTAssertThrowsErrorAsync(
            try await operation.coordinate(
                expecting: operation.key, using: OperationPassThroughCoordinator()) { _ in },
            ProjectFileWriteOperationError.invalidState)
        release.signal()
        _ = try await first.value
        await XCTAssertThrowsErrorAsync(
            try await operation.coordinate(
                expecting: operation.key, using: OperationPassThroughCoordinator()) { _ in },
            ProjectFileWriteOperationError.invalidState)
        try await h.service.closeWindow(h.windowID)
        assertBalanced(h)
    }

    func testDetachedSourceOwnerCannotReachCoordinatorAccessor() async throws {
        let h = try await WriteAccessHarness(); defer { try? h.fixture.remove() }
        let operation = try await makeOperation(h)
        let coordinator = OperationRecordingCoordinator(expectedURL: h.sourceURL)
        let bodyCalled = OperationLockedValue(false)
        XCTAssertTrue(operation.begin(expecting: operation.key))
        h.store.detachSource()
        await assertFailsBeforeAccessor(operation, coordinator: coordinator, bodyCalled: bodyCalled)
        try await h.service.closeWindow(h.windowID)
        assertBalanced(h)
    }

    func testDetachedWindowOwnerCannotReachCoordinatorAccessor() async throws {
        let h = try await WriteAccessHarness(); defer { try? h.fixture.remove() }
        let operation = try await makeOperation(h)
        let coordinator = OperationRecordingCoordinator(expectedURL: h.sourceURL)
        let bodyCalled = OperationLockedValue(false)
        XCTAssertTrue(operation.begin(expecting: operation.key))
        try await h.service.closeWindow(h.windowID)
        await assertFailsBeforeAccessor(operation, coordinator: coordinator, bodyCalled: bodyCalled)
        assertBalanced(h)
    }

    func testReplacedRootOwnerCannotReachCoordinatorAccessor() async throws {
        let h = try await WriteAccessHarness(); defer { try? h.fixture.remove() }
        let operation = try await makeOperation(h)
        let coordinator = OperationRecordingCoordinator(expectedURL: h.sourceURL)
        let bodyCalled = OperationLockedValue(false)
        XCTAssertTrue(operation.begin(expecting: operation.key))
        let movedRoot = h.fixture.root.appendingPathComponent("moved-selected")
        try FileManager.default.moveItem(at: h.rootURL, to: movedRoot)
        try FileManager.default.createDirectory(at: h.rootURL, withIntermediateDirectories: false)
        await assertFailsBeforeAccessor(operation, coordinator: coordinator, bodyCalled: bodyCalled)
        XCTAssertEqual(
            try Data(contentsOf: movedRoot.appendingPathComponent("source.swift")), h.original)
        try await h.service.closeWindow(h.windowID)
        assertBalanced(h)
    }

    func testRecoveringProfileOwnerCannotReachCoordinatorAccessor() async throws {
        let h = try await WriteAccessHarness(); defer { try? h.fixture.remove() }
        let operation = try await makeOperation(h)
        let coordinator = OperationRecordingCoordinator(expectedURL: h.sourceURL)
        let bodyCalled = OperationLockedValue(false)
        XCTAssertTrue(operation.begin(expecting: operation.key))
        let recoveryID = UUID()
        try await h.service.beginProfileRecovery(recoveryID: recoveryID)
        await assertFailsBeforeAccessor(operation, coordinator: coordinator, bodyCalled: bodyCalled)
        _ = try await h.service.drainProfileRecovery(recoveryID: recoveryID)
        assertBalanced(h)
    }

    private func assertFailsBeforeAccessor(
        _ operation: ProjectFileWriteOperation,
        coordinator: OperationRecordingCoordinator,
        bodyCalled: OperationLockedValue<Bool>,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async {
        do {
            _ = try await operation.coordinate(
                expecting: operation.key, using: coordinator) { _ in bodyCalled.set(true) }
            XCTFail("Stale owner reached coordination", file: file, line: line)
        } catch {
            XCTAssertEqual(error as? ProjectFileWriteOperationError, .coordinationFailed,
                           file: file, line: line)
        }
        XCTAssertEqual(coordinator.callCount, 0, file: file, line: line)
        XCTAssertFalse(bodyCalled.value, file: file, line: line)
        let terminal = await operation.terminalObservation()
        XCTAssertEqual(terminal.resolution, .failedBeforeCommit, file: file, line: line)
    }

    private func makeOperation(_ h: WriteAccessHarness) async throws -> ProjectFileWriteOperation {
        let lease = try await h.lease(authorization: h.authorization())
        return try await lease.claimOperation(expecting: lease.key)
    }

    private func assertFullOperationEnvelope(
        _ h: WriteAccessHarness,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        XCTAssertEqual(h.budget.snapshot().count(.activeSourceSave), 1, file: file, line: line)
        XCTAssertEqual(h.budget.snapshot().count(.retainedSourceSaveByte), 3_571_712,
                       file: file, line: line)
        XCTAssertEqual(h.budget.snapshot().count(.fileDescriptor), 4, file: file, line: line)
        XCTAssertEqual(h.budget.snapshot().count(.rootScope), 2, file: file, line: line)
    }

    private func waitForLocalOperationAccessDrain(
        _ h: WriteAccessHarness,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async {
        for _ in 0..<300 {
            let snapshot = h.budget.snapshot()
            if h.writeScopes.snapshot().stops == 1,
               snapshot.count(.fileDescriptor) == 1,
               snapshot.count(.rootScope) == 1 { return }
            await Task.yield()
        }
        XCTAssertEqual(h.writeScopes.snapshot().stops, 1, file: file, line: line)
        XCTAssertEqual(h.budget.snapshot().count(.fileDescriptor), 1, file: file, line: line)
        XCTAssertEqual(h.budget.snapshot().count(.rootScope), 1, file: file, line: line)
    }

    private func assertOperationIsFullyStale(
        _ operation: ProjectFileWriteOperation,
        retainedGate: ProjectFileWriteCommitGate?,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async {
        XCTAssertFalse(operation.begin(expecting: operation.key), file: file, line: line)
        XCTAssertFalse(operation.requestCancellation(expecting: operation.key),
                       file: file, line: line)
        XCTAssertFalse(retainedGate?.admitCommit() ?? true, file: file, line: line)
        XCTAssertThrowsError(
            try operation.withSnapshot(expecting: operation.key) { _, _ in },
            file: file, line: line)
        do {
            _ = try await operation.coordinate(
                expecting: operation.key, using: OperationPassThroughCoordinator()) { _ in }
            XCTFail("Coordinate replay succeeded after drain", file: file, line: line)
        } catch {
            XCTAssertEqual(error as? ProjectFileWriteOperationError, .invalidState,
                           file: file, line: line)
        }
    }

    private func waitForOnlyRoot(_ h: WriteAccessHarness,
                                 file: StaticString = #filePath, line: UInt = #line) async {
        for _ in 0..<300 {
            let snapshot = h.budget.snapshot()
            if snapshot.count(.activeSourceSave) == 0,
               snapshot.count(.retainedSourceSaveByte) == 0,
               snapshot.count(.fileDescriptor) == 1,
               snapshot.count(.rootScope) == 1 { return }
            await Task.yield()
        }
        XCTAssertEqual(h.budget.snapshot().count(.activeSourceSave), 0, file: file, line: line)
        XCTAssertEqual(h.budget.snapshot().count(.retainedSourceSaveByte), 0, file: file, line: line)
    }

    private func assertBalanced(_ h: WriteAccessHarness,
                                file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(h.budget.snapshot().reservations, 0, file: file, line: line)
        XCTAssertEqual(h.bookmarks.snapshot().starts, h.bookmarks.snapshot().stops,
                       file: file, line: line)
        XCTAssertEqual(h.writeScopes.snapshot().starts, h.writeScopes.snapshot().stops,
                       file: file, line: line)
    }

    private func XCTAssertThrowsErrorAsync<E: Error & Equatable>(
        _ expression: @autoclosure () async throws -> Any, _ expected: E,
        file: StaticString = #filePath, line: UInt = #line
    ) async {
        do { _ = try await expression(); XCTFail("Expected error", file: file, line: line) }
        catch { XCTAssertEqual(error as? E, expected, file: file, line: line) }
    }
}

private enum OperationTestFailure: Error { case injected }

private enum OperationSemaphore {
    static func wait(_ semaphore: DispatchSemaphore,
                     timeout: TimeInterval = 3) -> DispatchTimeoutResult {
        semaphore.wait(timeout: .now() + timeout)
    }
}

private struct OperationPassThroughCoordinator: ProjectFileWriteCoordinating {
    func coordinate(writingItemAt selectedURL: URL,
                    accessor: (URL) throws -> Void) throws {
        try accessor(selectedURL)
    }
}

private final class OperationRecordingCoordinator: ProjectFileWriteCoordinating,
    @unchecked Sendable {
    private let expectedURL: URL
    private let lock = NSLock()
    private var calls = 0
    private var exact = false

    init(expectedURL: URL) { self.expectedURL = expectedURL }

    var callCount: Int { lock.lock(); defer { lock.unlock() }; return calls }
    var receivedExpectedURL: Bool { lock.lock(); defer { lock.unlock() }; return exact }

    func coordinate(writingItemAt selectedURL: URL,
                    accessor: (URL) throws -> Void) throws {
        lock.lock()
        calls += 1
        exact = selectedURL == expectedURL
        lock.unlock()
        try accessor(selectedURL)
    }
}

private struct OperationMissingAccessorCoordinator: ProjectFileWriteCoordinating {
    func coordinate(writingItemAt selectedURL: URL,
                    accessor: (URL) throws -> Void) throws {
        _ = selectedURL
        _ = accessor
    }
}

private struct OperationSubstitutingCoordinator: ProjectFileWriteCoordinating {
    let substitutedURL: URL
    func coordinate(writingItemAt selectedURL: URL,
                    accessor: (URL) throws -> Void) throws {
        _ = selectedURL
        try accessor(substitutedURL)
    }
}

private final class OperationRepeatingAccessorCoordinator: ProjectFileWriteCoordinating,
    @unchecked Sendable {
    private let result = OperationLockedValue(false)
    var swallowedSecondCallError: Bool { result.value }

    func coordinate(writingItemAt selectedURL: URL,
                    accessor: (URL) throws -> Void) throws {
        try accessor(selectedURL)
        do {
            try accessor(selectedURL)
        } catch {
            result.set(true)
        }
    }
}

private final class OperationSwallowingSubstitutionCoordinator: ProjectFileWriteCoordinating,
    @unchecked Sendable {
    let substitutedURL: URL
    private let result = OperationLockedValue(false)
    var swallowedAccessorError: Bool { result.value }

    init(substitutedURL: URL) { self.substitutedURL = substitutedURL }

    func coordinate(writingItemAt selectedURL: URL,
                    accessor: (URL) throws -> Void) throws {
        _ = selectedURL
        do {
            try accessor(substitutedURL)
        } catch {
            result.set(true)
        }
    }
}

private final class OperationSwallowingBodyErrorCoordinator: ProjectFileWriteCoordinating,
    @unchecked Sendable {
    private let result = OperationLockedValue(false)
    var swallowedBodyError: Bool { result.value }

    func coordinate(writingItemAt selectedURL: URL,
                    accessor: (URL) throws -> Void) throws {
        do {
            try accessor(selectedURL)
        } catch {
            result.set(true)
        }
    }
}

private enum OperationCoordinationEvent: Equatable {
    case coordinatorEntered
    case body
    case accessorReturned
}

private struct OperationLifetimeCoordinator: ProjectFileWriteCoordinating {
    let events: OperationLockedValue<[OperationCoordinationEvent]>

    func coordinate(writingItemAt selectedURL: URL,
                    accessor: (URL) throws -> Void) throws {
        events.set(events.value + [.coordinatorEntered])
        try accessor(selectedURL)
        events.set(events.value + [.accessorReturned])
    }
}

private final class OperationLockedValue<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: Value
    init(_ value: Value) { stored = value }
    var value: Value { lock.lock(); defer { lock.unlock() }; return stored }
    func set(_ value: Value) { lock.lock(); stored = value; lock.unlock() }
}

private actor OperationCompletionFlag {
    private var finished = false
    func finish() { finished = true }
    func isFinished() -> Bool { finished }
}

private actor OperationAsyncGate {
    private var paused = false
    private var released = false
    private var pauseWaiters: [CheckedContinuation<Void, Never>] = []
    private var releaseWaiter: CheckedContinuation<Void, Never>?

    func pause() async {
        paused = true
        let waiters = pauseWaiters
        pauseWaiters.removeAll()
        for waiter in waiters { waiter.resume() }
        guard !released else { return }
        await withCheckedContinuation { releaseWaiter = $0 }
    }

    func waitUntilPaused() async {
        guard !paused else { return }
        await withCheckedContinuation { pauseWaiters.append($0) }
    }

    func release() {
        released = true
        releaseWaiter?.resume()
        releaseWaiter = nil
    }
}
