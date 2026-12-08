import CryptoKit
import Darwin
import Dispatch
import Foundation
import XCTest

final class SourceSaveAdmissionRaceTests: XCTestCase {
    func testCancellationLinearizesBeforeCommitAndCleansOnlyAfterAccessorDrain() throws {
        let fixture = try S0HStageReadyFixture(scenario: .cancelWins)
        addTeardownBlock { try fixture.tearDownExact() }
        try fixture.prepareThroughStageReady()
        let result = try S0HAdmissionHarness(fixture: fixture).runCancellationFirst()
        XCTAssertEqual(result.cancel, .cancelWon(1))
        XCTAssertEqual(result.commit, .rejected)
        XCTAssertEqual(fixture.audit.snapshot.exchangeAttempts, 0)
        XCTAssertFalse(fixture.ownerResourcesMayRelease)
        XCTAssertEqual(
            fixture.ledger.observedPhasePeaks[.deterministicAdmission],
            .init(transactionFDs: 11, harnessFDs: 7,
                  tasks: 4, children: 0))
        try fixture.registry.performLiveOwnerAbort()
        XCTAssertEqual(fixture.registry.terminal, .finishedCleanCancellation)
        XCTAssertTrue(fixture.ownerResourcesMayRelease)
        XCTAssertEqual(fixture.audit.events, [
            .accessorEntered, .accessorPrecommitValidated, .cancelWon,
            .loserRejected, .accessorReturned, .outerReturned,
            .callbackDomainQuiescent, .abortCleanupReturned,
        ])
    }

    func testCommitLinearizesBeforeCancellationAndRiskCannotBeDowngraded() throws {
        let fixture = try S0HStageReadyFixture(scenario: .commitWins)
        addTeardownBlock { try fixture.tearDownExact() }
        try fixture.prepareThroughStageReady()
        let result = try S0HAdmissionHarness(fixture: fixture).runCommitFirst()
        XCTAssertEqual(result.commit, .commitWonRiskLatched(1))
        XCTAssertEqual(result.cancel, .postCommitRecorded)
        XCTAssertTrue(fixture.registry.snapshot.riskLatched)
        XCTAssertEqual(fixture.audit.snapshot.exchangeAttempts, 1)
        XCTAssertEqual(fixture.audit.snapshot.exchangeEntries, 1)
        XCTAssertEqual(fixture.registry.terminal, .postMutationUncertain(.postAdmissionCancellation))
        try fixture.validateDurableVerifiedCrossRecordEvidence()
        XCTAssertThrowsError(
            try fixture.registry.requestCancellationAfterCommit())
        XCTAssertThrowsError(try fixture.commitCurrentAdmission())
        XCTAssertEqual(fixture.audit.snapshot.exchangeAttempts, 1)
    }

    func testRealCoordinatorCancellationDoesNotReleaseHeldAccessorResourcesEarly() throws {
        let fixture = try S0HStageReadyFixture(scenario: .realCoordinatorDrain)
        addTeardownBlock { try fixture.tearDownExact() }
        try fixture.prepareThroughStageReady()
        try S0HRealCoordinatorHarness(fixture: fixture).run()
        XCTAssertEqual(
            fixture.ledger.observedPhasePeaks[.realFoundation],
            .init(transactionFDs: 11, harnessFDs: 7,
                  tasks: 3, children: 0))
        XCTAssertEqual(fixture.audit.snapshot.exchangeAttempts, 0)
        XCTAssertEqual(fixture.registry.terminal, .finishedCleanCancellation)
        XCTAssertTrue(fixture.ownerResourcesMayRelease)
    }

    func testRealCoordinatorStartupTimeoutJoinsOwnerAndLeavesBoundedOwnerState()
        throws {
        let fixture = try S0HStageReadyFixture(scenario: .realCoordinatorDrain)
        addTeardownBlock { try fixture.tearDownExact() }
        try fixture.prepareThroughStageReady()
        let harness = S0HRealCoordinatorHarness(fixture: fixture)
        XCTAssertThrowsError(
            try harness.run(
                startupInjection: .withholdAccessorUntilAbort,
                controllerTimeout: 0.02)
        ) { error in
            XCTAssertEqual(
                error as? S0HError,
                .realCoordinatorTimeout(.accessorEnteredOrOuterReturned))
        }
        XCTAssertEqual(fixture.registry.terminal, .running)
        let unwind = try XCTUnwrap(harness.unwindSnapshot)
        XCTAssertEqual(
            unwind.attempted, S0HRealCoordinatorUnwindStep.allCases)
        XCTAssertEqual(
            unwind.completed, Set(S0HRealCoordinatorUnwindStep.allCases))
        XCTAssertTrue(unwind.failed.isEmpty)
        XCTAssertEqual(unwind.outerJoinAttempts, 1)
        XCTAssertTrue(unwind.outerJoined)
        XCTAssertTrue(unwind.callbackDomainClosedAndJoined)
        XCTAssertEqual(fixture.ledger.snapshot.tasks, 0)
        XCTAssertEqual(fixture.ledger.snapshot.children, 0)
        XCTAssertFalse(fixture.ownerResourcesMayRelease)
        try fixture.tearDownExact()
    }

    func testRealCoordinatorUnwindPreservesPrimaryAndAttemptsEveryFunnelStep()
        throws {
        let allSteps = Set(S0HRealCoordinatorUnwindStep.allCases)
        let rows: [(S0HRealCoordinatorFault,
                    Set<S0HRealCoordinatorUnwindStep>,
                    Set<S0HRealCoordinatorUnwindStep>, S0HTerminal)] = [
            (.outerBodyPublication, [.outerJoin], allSteps,
             .retainedNonquiescent(.pipeProtocol)),
            (.outerJoinBodyPropagation, [.outerJoin], allSteps,
             .retainedNonquiescent(.protocolFault)),
            (.unwind(.abortWrite), [.abortWrite, .outerJoin],
             allSteps.subtracting([.abortWrite]),
             .retainedNonquiescent(.pipeProtocol)),
            (.unwind(.outerJoin), [.outerJoin], allSteps, .running),
            (.unwind(.callbackDomainCloseJoin), [.callbackDomainCloseJoin],
             allSteps, .running),
            (.unwind(.channelDrainClose), [.channelDrainClose],
             allSteps, .running),
            (.unwind(.borrowedAuthorityRemoval), [.borrowedAuthorityRemoval],
             allSteps, .running),
            (.unwind(.parentRestoration), [.parentRestoration],
             allSteps, .running),
        ]
        let primary = S0HError.realCoordinatorTimeout(
            .accessorEnteredOrOuterReturned)
        for (fault, expectedFailed, expectedCompleted, expectedTerminal) in rows {
            let fixture = try S0HStageReadyFixture(
                scenario: .realCoordinatorDrain)
            addTeardownBlock { try fixture.tearDownExact() }
            try fixture.prepareThroughStageReady()
            let harness = S0HRealCoordinatorHarness(fixture: fixture)
            XCTAssertThrowsError(
                try harness.run(
                    startupInjection: .withholdAccessorUntilAbort,
                    controllerTimeout: 0.02,
                    fault: fault),
                "\(fault)"
            ) { error in
                XCTAssertEqual(error as? S0HError, primary, "\(fault)")
            }
            let unwind = try XCTUnwrap(harness.unwindSnapshot, "\(fault)")
            XCTAssertEqual(
                unwind.attempted,
                S0HRealCoordinatorUnwindStep.allCases,
                "\(fault)")
            XCTAssertEqual(unwind.failed, expectedFailed, "\(fault)")
            XCTAssertEqual(unwind.completed, expectedCompleted, "\(fault)")
            XCTAssertEqual(unwind.outerJoinAttempts, 1, "\(fault)")
            XCTAssertTrue(unwind.outerJoined, "\(fault)")
            XCTAssertTrue(
                unwind.callbackDomainClosedAndJoined, "\(fault)")
            XCTAssertEqual(
                fixture.registry.terminal, expectedTerminal, "\(fault)")
            XCTAssertEqual(fixture.ledger.snapshot.tasks, 0, "\(fault)")
            XCTAssertEqual(fixture.ledger.snapshot.children, 0, "\(fault)")
            try fixture.tearDownExact()
        }
    }

    func testLateSourceRegularSubstitutionRetainsEveryObjectWithoutRepair() throws { try exerciseLate(.lateSourceRegular) }
    func testLateSourceSymlinkSubstitutionRetainsLinkAndVictimWithoutFollowing() throws { try exerciseLate(.lateSourceSymlink) }
    func testLateSourceNonemptyDirectorySubstitutionRetainsSentinelWithoutRemoval() throws { try exerciseLate(.lateSourceDirectory) }
    func testLateStageRegularSubstitutionRetainsEveryObjectWithoutRepair() throws { try exerciseLate(.lateStageRegular) }
    func testLateStageSymlinkSubstitutionRetainsLinkAndVictimWithoutFollowing() throws { try exerciseLate(.lateStageSymlink) }
    func testLateStageNonemptyDirectorySubstitutionRetainsSentinelWithoutRemoval() throws { try exerciseLate(.lateStageDirectory) }

    func testSimultaneousLockContenderAndLaterSlotClassifierFollowExactChronology() throws {
        let clean = try S0HStageReadyFixture(scenario: .cancelWins)
        addTeardownBlock { try clean.tearDownExact() }
        try clean.prepareThroughStageReady()
        XCTAssertEqual(try clean.runAuthenticatedContender(.lockBusy), .lockBusy)
        let cancellation = try S0HAdmissionHarness(fixture: clean).runCancellationFirst()
        XCTAssertEqual(cancellation.cancel, .cancelWon(1))
        try clean.registry.performLiveOwnerAbort()
        try clean.releaseLockAfterTerminalForClassifier()
        XCTAssertEqual(try clean.runAuthenticatedContender(.classifyAvailable), .available)

        let uncertain = try S0HStageReadyFixture(scenario: .lateStageRegular)
        addTeardownBlock { try uncertain.tearDownExact() }
        try uncertain.prepareThroughStageReady()
        try S0HLateRaceHarness(fixture: uncertain).run()
        try uncertain.releaseLockAfterTerminalForClassifier()
        XCTAssertEqual(try uncertain.runAuthenticatedContender(.classifyBlocked), .blocked)
        XCTAssertEqual(uncertain.audit.snapshot.cleanupMutations, 0)
        try uncertain.tearDownExact()
        try clean.tearDownExact()
    }

    func testLateUncertaintyRejectsCleanupRetryAndSecondSaveWithoutMutation() throws {
        let fixture = try S0HStageReadyFixture(scenario: .lateSourceRegular)
        addTeardownBlock { try fixture.tearDownExact() }
        try fixture.prepareThroughStageReady()
        try S0HLateRaceHarness(fixture: fixture).run()
        XCTAssertEqual(
            fixture.ledger.observedPhasePeaks[.adversaryPrelaunch],
            .init(transactionFDs: 14, harnessFDs: 13,
                  tasks: 2, children: 1))
        let before = fixture.audit.snapshot
        XCTAssertThrowsError(try fixture.commitCurrentAdmission())
        XCTAssertThrowsError(try fixture.registry.performLiveOwnerAbort())
        XCTAssertThrowsError(try fixture.reserveSecondSave())
        XCTAssertEqual(fixture.audit.snapshot, before)
        try fixture.tearDownExact()
    }

    func testAdmissionReplayForeignGenerationAndOutOfOrderCallsAreInert() throws {
        let fixture = try S0HStageReadyFixture(scenario: .commitWins)
        addTeardownBlock { try fixture.tearDownExact() }
        try fixture.prepareThroughStageReady()
        try fixture.registry.assertForeignAdmissionStampsAreInert()
        XCTAssertEqual(try fixture.cancelCurrentAdmission(),
                       .cancelWon(1))
        XCTAssertThrowsError(try fixture.cancelCurrentAdmission())
        let secondTaskReplay = S0HResultBox<Error>()
        let registry = fixture.registry!
        let transaction = fixture.transaction!
        let replay = try S0HTaskHandle(ledger: fixture.ledger) {
            do {
                _ = try registry.cancelCoordinatedAdmission(
                    transactionID: transaction.transactionID,
                    attemptID: transaction.attemptID,
                    operationGeneration: 1)
            } catch { secondTaskReplay.store(error) }
        }
        try replay.join()
        XCTAssertNotNil(secondTaskReplay.value)
        XCTAssertEqual(fixture.audit.snapshot.exchangeAttempts, 0)
    }

    func testAdmissionRaceSelectorAndAdversaryLaunchSchemasAreCanonicalAndBounded() throws {
        try S0HSchemaProbe.exercise()
    }

    func testRuntimeAdversaryRejectsEveryWrongIdentityBeforeMutation()
        throws {
        XCTAssertEqual(S0HAdversaryIdentityCorruption.allCases.count, 18)
        XCTAssertEqual(
            Set(S0HAdversaryIdentityCorruption.allCases.map(\.rawValue)),
            Set([
                "sourceParentDevice", "sourceParentFileID",
                "replacementParentDevice", "replacementParentFileID",
                "adversaryParentDevice", "adversaryParentFileID",
                "eventPipeDevice", "eventPipeFileID",
                "releasePipeDevice", "releasePipeFileID",
                "sourceExpectedDevice", "sourceExpectedFileID",
                "stageExpectedDevice", "stageExpectedFileID",
                "adversaryExpectedDevice", "adversaryExpectedFileID",
                "adversaryExpectedSentinelDevice",
                "adversaryExpectedSentinelFileID",
            ]))
        for corruption in S0HAdversaryIdentityCorruption.allCases {
            let fixture = try S0HStageReadyFixture(
                scenario: .lateSourceDirectory)
            addTeardownBlock { try fixture.tearDownExact() }
            try fixture.prepareThroughStageReady()
            try fixture.runInvalidAdversaryIdentityLaunch(corruption)
            try fixture.tearDownExact()
        }
    }

    func testEveryChildTaskDescriptorAndReservationDrainsOnlyAfterExactJoin() throws {
        try S0HLifecycleProbe.exercise()

        // This lifecycle row isolates the contender shape; the six APFS rows
        // above exercise the adversary shape through its exact event and join.
        let fixture = try S0HStageReadyFixture(scenario: .cancelWins)
        addTeardownBlock { try fixture.tearDownExact() }
        try fixture.prepareThroughStageReady()
        XCTAssertEqual(
            fixture.ledger.observedPhasePeaks[.parentPreflight],
            .init(transactionFDs: 3, harnessFDs: 5, tasks: 0, children: 0))
        XCTAssertEqual(
            fixture.ledger.observedPhasePeaks[.parentStageReady],
            .init(transactionFDs: 11, harnessFDs: 7, tasks: 0, children: 0))
        try fixture.runAuthenticatedReader()
        try fixture.runSimultaneousAuthenticatedContenders()
        XCTAssertEqual(
            fixture.ledger.observedPhasePeaks[.contenderOverlap],
            .init(transactionFDs: 13, harnessFDs: 13,
                  tasks: 2, children: 2))
        XCTAssertEqual(fixture.audit.snapshot.childrenLaunched, fixture.audit.snapshot.childrenJoined)
    }

    func testFailureAndTimeoutAtEveryBarrierRetainsConservatively() throws {
        for step in S0HAbortStep.allCases {
            for mutation in S0HCleanupRaceMutation.allCases {
                let fixture = try S0HStageReadyFixture(scenario: .cancelWins)
                addTeardownBlock { try fixture.tearDownExact() }
                try fixture.prepareThroughStageReady()
                _ = try S0HAdmissionHarness(fixture: fixture).runCancellationFirst()
                XCTAssertThrowsError(try fixture.registry.performLiveOwnerAbort(
                    injection: .init(step: step, mutation: mutation)))
                XCTAssertEqual(fixture.registry.terminal, .retainedCleanupFailure(step))
                XCTAssertEqual(fixture.audit.snapshot.cleanupMutations, step.rawValue - 1)
                do { try fixture.tearDownExact() }
                catch {
                    XCTFail("teardown after cleanup mutation \(step) / \(mutation): \(error)")
                    throw error
                }
            }
            for point in S0HAbortFaultPoint.allCases {
                let fixture = try S0HStageReadyFixture(scenario: .cancelWins)
                addTeardownBlock { try fixture.tearDownExact() }
                try fixture.prepareThroughStageReady()
                _ = try S0HAdmissionHarness(fixture: fixture)
                    .runCancellationFirst()
                XCTAssertThrowsError(try fixture.registry.performLiveOwnerAbort(
                    faultInjection: .init(step: step, point: point)))
                XCTAssertEqual(
                    fixture.registry.terminal,
                    .retainedCleanupFailure(step))
                XCTAssertEqual(
                    fixture.audit.snapshot.cleanupMutations,
                    point == .parentSync ? step.rawValue : step.rawValue - 1)
                do { try fixture.tearDownExact() }
                catch {
                    XCTFail("teardown after cleanup fault \(step) / \(point): \(error)")
                    throw error
                }
            }
        }

        let timeoutFixture = try S0HStageReadyFixture(scenario: .cancelWins)
        addTeardownBlock { try timeoutFixture.tearDownExact() }
        try timeoutFixture.prepareThroughStageReady()
        _ = try timeoutFixture.cancelCurrentAdmission()
        let timeoutChannels = try timeoutFixture
            .prepareAdmissionOperationLifecycleChannels()
        let domain = S0HCallbackDomain(
            ledger: timeoutFixture.ledger, registry: timeoutFixture.registry)
        let callbackChannelError = S0HResultBox<Error>()
        try domain.register(requestCancellation: {
            do {
                try timeoutChannels.eventPipe.writeLifecycleFrame(
                    .cancellationRequested)
            } catch { callbackChannelError.store(error) }
        }) {
            do {
                try timeoutChannels.eventPipe.readLifecycleFrame(
                    .cancellationRequested)
            } catch { callbackChannelError.store(error) }
        }
        XCTAssertThrowsError(try domain.closeAdmissionAndJoinCallbacks(timeout: 0.01))
        XCTAssertNil(callbackChannelError.value)
        XCTAssertEqual(timeoutFixture.registry.terminal,
                       .retainedNonquiescent(.callbackJoin))
        XCTAssertThrowsError(try domain.register {})
        try domain.closeAdmissionAndJoinCallbacks()
        try timeoutChannels.closeAdmissionChannelsAfterOwnerJoin()
        try timeoutFixture.removeBorrowedOperationLifecycleChannels(
            timeoutChannels)
        try timeoutFixture.tearDownExact()

        XCTAssertEqual(
            S0HCoordinatorTimingMode.allCases,
            [.accessorBeforeOuter, .outerBeforeAccessor,
             .postOuterPreQuiescenceFault])
        for (mode, expected): (S0HCoordinatorTimingMode, S0HNonquiescent)
            in [(.outerBeforeAccessor, .coordinatorOuterReturn),
                (.postOuterPreQuiescenceFault, .scope)] {
            let fixture = try S0HStageReadyFixture(scenario: .cancelWins)
            addTeardownBlock { try fixture.tearDownExact() }
            try fixture.prepareThroughStageReady()
            let domain = S0HCallbackDomain(
                ledger: fixture.ledger, registry: fixture.registry)
            let adapter = S0HInjectedCoordinatorAdapter(
                fixture: fixture, domain: domain)
            let lifecycleChannels = try fixture
                .prepareAdmissionOperationLifecycleChannels()
            let callbackChannelError = S0HResultBox<Error>()
            let outer = try adapter.coordinate(mode: mode) {
                fixture.audit.event(.accessorEntered)
                do {
                    try lifecycleChannels.operationPublishAccessorBoundary(
                        .accessorEntered)
                    try lifecycleChannels.operationPublishAccessorBoundary(
                        .accessorPrecommitValidated)
                } catch { callbackChannelError.store(error) }
                fixture.audit.event(.accessorReturned)
                fixture.noteAccessorReturned()
                do {
                    try lifecycleChannels
                        .operationPublishAdmissionAccessorCompleted()
                } catch { callbackChannelError.store(error) }
            }
            try lifecycleChannels.controllerObserveAccessorBoundary(
                .accessorEntered)
            try lifecycleChannels.controllerObserveAccessorBoundary(
                .accessorPrecommitValidated)
            try outer.join()
            try lifecycleChannels.controllerObserveAdmissionAccessorCompleted()
            XCTAssertNil(callbackChannelError.value)
            fixture.noteContenderTasksJoined()
            try domain.closeAdmissionAndJoinCallbacks()
            fixture.noteCallbackDomainQuiescent()
            XCTAssertEqual(
                fixture.registry.terminal,
                .retainedNonquiescent(expected))
            try lifecycleChannels.closeAdmissionChannelsAfterOwnerJoin()
            try fixture.removeBorrowedOperationLifecycleChannels(
                lifecycleChannels)
            try fixture.tearDownExact()
        }

        for fault in S0HSelectedChildFault.allCases {
            let fixture = try S0HStageReadyFixture(scenario: .cancelWins)
            addTeardownBlock { try fixture.tearDownExact() }
            try fixture.prepareThroughStageReady()
            try fixture.runFaultingSelectedChild(fault)
            try fixture.tearDownExact()
        }

        for corruption in S0HInvalidChildLaunchCase.allCases {
            let fixture = try S0HStageReadyFixture(scenario: .cancelWins)
            addTeardownBlock { try fixture.tearDownExact() }
            try fixture.prepareThroughStageReady()
            try fixture.runInvalidSelectedChildLaunch(corruption)
            try fixture.tearDownExact()
        }

        let stubbornLedger = S0HResourceLedger()
        let stubbornRelease = try S0HPipe(ledger: stubbornLedger)
        let stubbornChannelError = S0HResultBox<Error>()
        let stubborn = try S0HTaskHandle(
            ledger: stubbornLedger,
            requestCancellation: {
                do {
                    try stubbornRelease.writeLifecycleFrame(
                        .stubbornTaskRelease)
                } catch { stubbornChannelError.store(error) }
            }) {
                do {
                    try stubbornRelease.readLifecycleFrame(
                        .stubbornTaskRelease)
                } catch { stubbornChannelError.store(error) }
        }
        XCTAssertThrowsError(try stubborn.join(timeout: 0.01))
        XCTAssertEqual(stubborn.state, .joined)
        XCTAssertNil(stubbornChannelError.value)
        try stubbornRelease.closeWriteAfterJoin()
        try stubbornRelease.closeReadAfterJoin()
        XCTAssertEqual(stubbornLedger.snapshot, .zero)
    }

    func testPostCoordinatorDurabilityExchangeAndLedgerFaultsRetain()
        throws {
        for fault in S0HPostCommitFault.allCases {
            let fixture = try S0HStageReadyFixture(scenario: .commitWins)
            addTeardownBlock { try fixture.tearDownExact() }
            try fixture.prepareThroughStageReady()
            try fixture.armPostCommitFault(fault)
            XCTAssertThrowsError(
                try S0HAdmissionHarness(fixture: fixture).runCommitFirst(),
                "\(fault)")
            XCTAssertEqual(fixture.audit.snapshot.exchangeAttempts, 1)
            XCTAssertEqual(fixture.audit.snapshot.exchangeEntries, 1)
            XCTAssertEqual(fixture.audit.snapshot.cleanupMutations, 0)
            XCTAssertEqual(fixture.ledger.snapshot.tasks, 0)
            XCTAssertFalse(fixture.hasArmedPostCommitFault)
            let publication = fixture
                .durableVerifiedPublicationAuditSnapshot
            if fault == .verifiedWrite {
                XCTAssertEqual(publication.writeBarriersReturned, 0)
                XCTAssertEqual(publication.fileSyncsReturned, 0)
                XCTAssertEqual(publication.parentSyncsReturned, 0)
                XCTAssertEqual(publication.storedBytes, Data())
            }
            if fault == .verifiedFileSync {
                XCTAssertEqual(publication.writeBarriersReturned, 1)
                XCTAssertEqual(publication.fileSyncsReturned, 0)
                XCTAssertEqual(publication.parentSyncsReturned, 0)
                XCTAssertNotEqual(publication.storedBytes, Data())
            }
            if fault == .exchangeErrno {
                XCTAssertEqual(
                    fixture.registry.terminal,
                    .postMutationUncertain(.postAdmissionCancellation))
            } else {
                XCTAssertEqual(
                    fixture.registry.terminal,
                    .postMutationUncertain(.postAdmissionCancellation))
            }
            try fixture.tearDownExact()
        }

        let ledgerFixture = try S0HStageReadyFixture(
            scenario: .cancelWins)
        addTeardownBlock { try ledgerFixture.tearDownExact() }
        try ledgerFixture.prepareThroughStageReady()
        try ledgerFixture.registry.submitActualLedgerCapacityFailure()
        XCTAssertEqual(
            ledgerFixture.registry.terminal,
            .retainedNonquiescent(.ledger))
        XCTAssertEqual(ledgerFixture.audit.snapshot.cleanupMutations, 0)
        try ledgerFixture.tearDownExact()
    }

    func testEveryDeclaredBarrierUsesJoinedPipeAndLiveRegistryPrecedence() throws {
        var corruptRows = Set<S0HBarrierCoverageRow>()
        var timeoutRows = Set<S0HBarrierCoverageRow>()
        for mode in [S0HEventMode.cancelFlow, .commitFlow, .lateFlow] {
            let sequence = S0HEventStateMachine.expected(mode)
            for targetIndex in sequence.indices {
                let target = sequence[targetIndex]
                let row = S0HBarrierCoverageRow(mode: mode, event: target)
                XCTAssertTrue(corruptRows.insert(row).inserted)
                try exerciseLiveBarrierFailure(
                    target: target, targetIndex: targetIndex,
                    sequence: sequence, mode: mode,
                    injection: .corruptFrame)
                XCTAssertTrue(timeoutRows.insert(row).inserted)
                try exerciseLiveBarrierFailure(
                    target: target, targetIndex: targetIndex,
                    sequence: sequence, mode: mode,
                    injection: .withheldFrameTimeout)
            }
        }
        let expectedRows = Set(
            [S0HEventMode.cancelFlow, .commitFlow, .lateFlow]
                .flatMap { mode in
                    S0HEventStateMachine.expected(mode).map {
                        S0HBarrierCoverageRow(mode: mode, event: $0)
                    }
                })
        XCTAssertEqual(corruptRows, expectedRows)
        XCTAssertEqual(timeoutRows, expectedRows)
        XCTAssertEqual(expectedRows.count, 31)
        XCTAssertEqual(corruptRows.count + timeoutRows.count, 62)
        XCTAssertEqual(
            Set(timeoutRows.map(\.event)),
            Set(S0HEvent.allCasesForFailureMatrix))
    }

    func testAmbiguousDescriptorAndDirectoryCloseRetainUntilVerifiedDrain()
        throws {
        XCTAssertEqual(S0HAmbiguousCloseRetentionVault.retainedCount, 0)

        let pipeLedger = S0HResourceLedger()
        let pipe = try S0HPipe(ledger: pipeLedger)
        try S0HCloseFaultInjection.armOnce(.descriptor)
        XCTAssertThrowsError(try pipe.closeReadAfterJoin())
        XCTAssertEqual(S0HAmbiguousCloseRetentionVault.retainedCount, 1)
        XCTAssertEqual(
            pipeLedger.snapshot,
            .init(transactionFDs: 0, harnessFDs: 2, tasks: 0, children: 0))
        try S0HAmbiguousCloseRetentionVault.drainInjectedCompletedCloses()
        XCTAssertEqual(S0HAmbiguousCloseRetentionVault.retainedCount, 0)
        XCTAssertEqual(
            pipeLedger.snapshot,
            .init(transactionFDs: 0, harnessFDs: 1, tasks: 0, children: 0))
        try pipe.closeWriteAfterJoin()
        XCTAssertEqual(pipeLedger.snapshot, .zero)

        let fixture = try S0HStageReadyFixture(scenario: .cancelWins)
        addTeardownBlock { try fixture.tearDownExact() }
        try fixture.prepareThroughStageReady()
        let before = fixture.ledger.snapshot
        try S0HCloseFaultInjection.armOnce(.directoryStream)
        XCTAssertThrowsError(try fixture.retentionSnapshot())
        XCTAssertEqual(S0HAmbiguousCloseRetentionVault.retainedCount, 1)
        XCTAssertEqual(fixture.ledger.snapshot.transactionFDs,
                       before.transactionFDs + 1)
        XCTAssertEqual(fixture.ledger.snapshot.harnessFDs,
                       before.harnessFDs)
        try S0HAmbiguousCloseRetentionVault.drainInjectedCompletedCloses()
        XCTAssertEqual(S0HAmbiguousCloseRetentionVault.retainedCount, 0)
        XCTAssertEqual(fixture.ledger.snapshot, before)
        try fixture.tearDownExact()

        let spawnFixture = try S0HStageReadyFixture(
            scenario: .cancelWins)
        addTeardownBlock { try spawnFixture.tearDownExact() }
        try spawnFixture.prepareThroughStageReady()
        try spawnFixture
            .runAuthenticatedReaderWithAmbiguousSpawnPackageClose()
        XCTAssertEqual(S0HAmbiguousCloseRetentionVault.retainedCount, 0)
        XCTAssertEqual(spawnFixture.ledger.snapshot.tasks, 0)
        XCTAssertEqual(spawnFixture.ledger.snapshot.children, 0)
        try spawnFixture.tearDownExact()

        let typedFixture = try S0HStageReadyFixture(
            scenario: .cancelWins)
        addTeardownBlock { try typedFixture.tearDownExact() }
        try typedFixture.prepareThroughStageReady()
        try typedFixture.exerciseStageAndSelectorCloseAmbiguity()
        XCTAssertEqual(S0HAmbiguousCloseRetentionVault.retainedCount, 0)
        try typedFixture.tearDownExact()
    }

    private func exerciseLiveBarrierFailure(
        target: S0HEvent, targetIndex: Int,
        sequence: [S0HEvent], mode: S0HEventMode,
        injection: S0HLiveBarrierInjection
    ) throws {
        let scenario: S0HScenario
        switch mode {
        case .cancelFlow: scenario = .cancelWins
        case .commitFlow: scenario = .commitWins
        case .lateFlow: scenario = .lateStageRegular
        case .adversary, .reader, .contender, .successorGate:
            throw S0HError.policy
        }
        let fixture = try S0HStageReadyFixture(scenario: scenario)
        try fixture.prepareThroughStageReady()
        let barrier = try S0HLiveEventBarrier(
            target: target, registry: fixture.registry,
            injection: injection)
        try fixture.audit.installLiveBarrier(barrier)
        let lateLifecycleChannels: S0HLateLifecycleChannels?
        if mode == .cancelFlow || mode == .commitFlow {
            lateLifecycleChannels = try fixture
                .prepareAdmissionOperationLifecycleChannels()
        } else if mode == .lateFlow {
            try fixture.finishStageReadyPhaseForOperation()
            fixture.ledger.enter(.adversaryPrelaunch)
            let channels = try S0HLateLifecycleChannels(
                ledger: fixture.ledger)
            try fixture.audit.attachLiveBarrierToBorrowedChannelIfInstalled(
                eventPipe: channels.eventPipe,
                commandPipe: channels.releasePipe)
            lateLifecycleChannels = channels
        } else {
            lateLifecycleChannels = nil
        }
        let completed = S0HResultBox<Bool>()
        let operationError = S0HResultBox<Error>()
        let operation = try S0HTaskHandle(ledger: fixture.ledger) {
            do {
                switch mode {
                case .cancelFlow:
                    _ = try S0HAdmissionHarness(
                        fixture: fixture,
                        preparedLifecycleChannels: lateLifecycleChannels)
                        .runCancellationFirst(
                            barrierControllerOwnsOneContender: true)
                    if target == .abortCleanupReturned {
                        try fixture.registry.performLiveOwnerAbort()
                    }
                case .commitFlow:
                    _ = try S0HAdmissionHarness(
                        fixture: fixture,
                        preparedLifecycleChannels: lateLifecycleChannels)
                        .runCommitFirst(
                            barrierControllerOwnsOneContender: true)
                case .lateFlow:
                    try S0HLateRaceHarness(
                        fixture: fixture,
                        preparedLifecycleChannels: lateLifecycleChannels).run()
                case .adversary, .reader, .contender, .successorGate:
                    throw S0HError.policy
                }
                completed.store(true)
            } catch {
                operationError.store(error)
                throw error
            }
        }
        var operationJoined = false
        var barrierRemoved = false
        var barrierResumed = false
        var barrierClosed = false
        var admissionChannelsClosed = false
        do {
            try barrier.waitUntilStopped()
            XCTAssertNil(completed.value, "\(mode) / \(target)")
            XCTAssertNil(operationError.value, "\(mode) / \(target)")
            XCTAssertEqual(
                fixture.audit.events,
                Array(sequence.prefix(through: targetIndex)),
                "\(mode) / \(target)")

            let cleanupHasReturned = target == .abortCleanupReturned
            let ownerProof = cleanupHasReturned
                ? nil : try fixture.ownerLifetimeProof()
            XCTAssertEqual(
                S0HGlobalAdmissionEnvelope.isHeld, !cleanupHasReturned)
            XCTAssertEqual(
                fixture.audit.snapshot.cleanupMutations,
                cleanupHasReturned ? S0HAbortStep.allCases.count : 0)
            let resourcesBeforeFault = fixture.ledger.snapshot
            XCTAssertGreaterThan(resourcesBeforeFault.tasks, 0)
            if mode == .lateFlow,
               target == .adversaryReady || target == .substitutionReturned
                || target == .childDone {
                XCTAssertEqual(fixture.audit.snapshot.childrenLaunched, 1)
                XCTAssertEqual(fixture.audit.snapshot.childrenJoined, 0)
                XCTAssertEqual(resourcesBeforeFault.children, 1)
            }

            switch injection {
            case .corruptFrame:
                try barrier.injectCorruptFrameAndWaitForReducer()
            case .withheldFrameTimeout:
                // Both ends of the exact lifecycle channel remain live. The
                // controller deliberately sends no frame and waits for the
                // operation's bounded read to report its timeout.
                try barrier.withholdFrameAndWaitForTimeoutReducer()
            }
            XCTAssertNil(completed.value, "\(mode) / \(target)")
            XCTAssertEqual(
                fixture.registry.terminal,
                expectedTerminalWhileStopped(target: target, mode: mode),
                "\(mode) / \(target)")
            XCTAssertEqual(
                fixture.ledger.snapshot, resourcesBeforeFault,
                "\(mode) / \(target)")
            if let ownerProof {
                XCTAssertEqual(
                    try fixture.ownerLifetimeProof(), ownerProof,
                    "\(mode) / \(target)")
            } else {
                XCTAssertFalse(fixture.ownerResourcesMayRelease)
            }

            try barrier.resumeExactlyOnce()
            barrierResumed = true
            operationJoined = true
            let stoppedTerminal = expectedTerminalWhileStopped(
                target: target, mode: mode)
            // A channel failure never resumes the success path, regardless of
            // whether the terminal reducer preserves the stronger post-risk
            // uncertainty. The exact operation unwinds and is joined here.
            XCTAssertThrowsError(try operation.join())
            XCTAssertNotNil(operationError.value)
            if mode == .cancelFlow || mode == .commitFlow,
               let lateLifecycleChannels {
                try lateLifecycleChannels
                    .closeAdmissionChannelsAfterOwnerJoin()
                try fixture.removeBorrowedOperationLifecycleChannels(
                    lateLifecycleChannels)
                admissionChannelsClosed = true
            }
            try barrier.closeAfterOperationJoin()
            barrierClosed = true
            try fixture.audit.removeLiveBarrier(barrier)
            barrierRemoved = true
            XCTAssertEqual(fixture.ledger.snapshot.tasks, 0)
            XCTAssertEqual(
                fixture.registry.terminal,
                stoppedTerminal,
                "\(mode) / \(target)")
            let stoppedPrefix = Array(sequence.prefix(through: targetIndex))
            let joinedEvents = fixture.audit.events
            XCTAssertEqual(
                Array(joinedEvents.prefix(stoppedPrefix.count)), stoppedPrefix,
                "\(mode) / \(target)")
            let allowedJoinSuffix: Set<S0HEvent> = [
                .accessorReturned, .outerReturned, .callbackDomainQuiescent,
            ]
            XCTAssertTrue(
                joinedEvents.dropFirst(stoppedPrefix.count)
                    .allSatisfy { allowedJoinSuffix.contains($0) },
                "\(mode) / \(target): \(joinedEvents)")
            XCTAssertEqual(
                fixture.audit.snapshot.cleanupMutations,
                cleanupHasReturned ? S0HAbortStep.allCases.count : 0)
            try fixture.tearDownExact()
        } catch {
            let primaryError = error
            XCTFail(
                "live barrier \(mode) / \(target) failed: \(primaryError); "
                + "operation error: \(String(describing: operationError.value)); "
                + "resources: \(fixture.ledger.snapshot); events: \(fixture.audit.events)")
            if !barrierResumed {
                do {
                    try barrier.resumeExactlyOnce()
                    barrierResumed = true
                } catch {
                    XCTFail("live barrier emergency resume failed: \(error)")
                }
            }
            if !operationJoined {
                operationJoined = true
                do { try operation.join() }
                catch { XCTFail("live barrier operation join failed: \(error)") }
            }
            if !admissionChannelsClosed,
               mode == .cancelFlow || mode == .commitFlow,
               let lateLifecycleChannels {
                do {
                    try lateLifecycleChannels
                        .closeAdmissionChannelsAfterOwnerJoin()
                    try fixture.removeBorrowedOperationLifecycleChannels(
                        lateLifecycleChannels)
                    admissionChannelsClosed = true
                } catch {
                    XCTFail("live barrier admission channel close failed: \(error)")
                }
            }
            if !barrierClosed {
                do {
                    try barrier.closeAfterOperationJoin()
                    barrierClosed = true
                } catch {
                    XCTFail("live barrier channel close failed: \(error)")
                }
            }
            if !barrierRemoved {
                do { try fixture.audit.removeLiveBarrier(barrier) }
                catch { XCTFail("live barrier removal failed: \(error)") }
            }
            do { try fixture.tearDownExact() }
            catch { XCTFail("live barrier teardown failed: \(error)") }
            throw primaryError
        }
    }

    private func expectedTerminalWhileStopped(
        target: S0HEvent, mode: S0HEventMode
    ) -> S0HTerminal {
        switch mode {
        case .cancelFlow:
            return .retainedNonquiescent(.pipeProtocol)
        case .commitFlow:
            if target == .accessorEntered
                || target == .accessorPrecommitValidated {
                return .retainedNonquiescent(.pipeProtocol)
            }
            if target == .commitWonRiskLatched {
                return .postMutationUncertain(.exchangeFailure)
            }
            return .postMutationUncertain(.postAdmissionCancellation)
        case .lateFlow:
            if target == .adversaryReady || target == .accessorEntered
                || target == .accessorPrecommitValidated {
                return .retainedNonquiescent(.pipeProtocol)
            }
            if target == .commitWonRiskLatched
                || target == .preexchangeNamespaceRechecked {
                return .postMutationUncertain(.exchangeFailure)
            }
            return .postMutationUncertain(.lateNamespaceSubstitution)
        case .adversary, .reader, .contender, .successorGate:
            return .retainedNonquiescent(.protocolFault)
        }
    }

    func testForbiddenSyscallAuditIsZeroForCancellationAndUncertaintyPaths() throws {
        let cancellation = try S0HStageReadyFixture(scenario: .cancelWins)
        addTeardownBlock { try cancellation.tearDownExact() }
        try cancellation.prepareThroughStageReady()
        _ = try S0HAdmissionHarness(fixture: cancellation).runCancellationFirst()
        try cancellation.registry.performLiveOwnerAbort()
        XCTAssertEqual(cancellation.audit.snapshot.exchangeAttempts, 0)
        try cancellation.tearDownExact()

        let uncertain = try S0HStageReadyFixture(scenario: .lateStageSymlink)
        addTeardownBlock { try uncertain.tearDownExact() }
        try uncertain.prepareThroughStageReady()
        try S0HLateRaceHarness(fixture: uncertain).run()
        XCTAssertEqual(uncertain.audit.snapshot.exchangeAttempts, 1)
        XCTAssertEqual(uncertain.audit.snapshot.adversaryExchanges, 1)
        XCTAssertEqual(uncertain.audit.snapshot.cleanupMutations, 0)
        try uncertain.tearDownExact()

        try S0HStaticInventoryProbe.exercise()
    }

    func testAdmissionRaceSelectedReader() throws { try S0HSelectedChild.runIfSelected(entry: .reader) }
    func testAdmissionRaceSelectedContender() throws { try S0HSelectedChild.runIfSelected(entry: .contender) }
    func testAdmissionRaceSelectedAdversary() throws { try S0HSelectedChild.runIfSelected(entry: .adversary) }

    private func exerciseLate(_ scenario: S0HScenario) throws {
        let fixture = try S0HStageReadyFixture(scenario: scenario)
        addTeardownBlock { try fixture.tearDownExact() }
        try fixture.prepareThroughStageReady()
        let before = try fixture.retentionSnapshot()
        try S0HLateRaceHarness(fixture: fixture).run()
        XCTAssertEqual(fixture.registry.terminal,
                       .postMutationUncertain(.lateNamespaceSubstitution))
        XCTAssertEqual(fixture.audit.snapshot.exchangeAttempts, 1)
        XCTAssertEqual(fixture.audit.snapshot.adversaryExchanges, 1)
        XCTAssertEqual(fixture.audit.snapshot.cleanupMutations, 0)
        XCTAssertEqual(fixture.audit.snapshot.childrenLaunched, 1)
        XCTAssertEqual(fixture.audit.snapshot.childrenJoined, 1)
        XCTAssertTrue(fixture.selectedScope.isActive)
        XCTAssertTrue(fixture.replacementScope.isActive)
        XCTAssertEqual(fixture.audit.events, [
            .adversaryReady, .accessorEntered,
            .accessorPrecommitValidated, .commitWonRiskLatched,
            .preexchangeNamespaceRechecked, .substitutionReturned,
            .childDone, .exchangeReturned, .endpointsObserved,
            .accessorReturned, .outerReturned,
            .callbackDomainQuiescent, .uncertaintyRetained,
        ])
        try fixture.assertExactLatePlacement()
        try fixture.assertRetainedTransaction(equalTo: before)
        try fixture.tearDownExact()
    }
}

private enum S0HLimits {
    static let payloadBytes = 1_048_576
    static let metadataBytes = 393_216
    static let recordBytes = 8_192
    static let launchBytes = 4_096
    static let logicalEnvelopeBytes = 3_571_712
    static let selectorBytes = 598
    static let adversaryWireBytes = 4_342
    static let eventBytes = 2_048
    static let childTimeout: TimeInterval = 10
    static let terminationGrace: TimeInterval = 2
    static let xattrNames = 64
    static let xattrListBytes = 8_192
    static let xattrValueBytes = 65_536
    static let xattrAggregateBytes = 262_144
}

private enum S0HRealCoordinatorWaitStage: String, Equatable {
    case invocationStarted
    case accessorEnteredOrOuterReturned
    case accessorReady
    case accessorCompleted
    case outerReturned
}

private enum S0HRealCoordinatorUnwindStep: String, CaseIterable, Hashable {
    case abortWrite
    case outerJoin
    case callbackDomainCloseJoin
    case channelDrainClose
    case borrowedAuthorityRemoval
    case parentRestoration
}

private enum S0HRealCoordinatorFault: Equatable {
    case outerBodyPublication
    case outerJoinBodyPropagation
    case unwind(S0HRealCoordinatorUnwindStep)
}

private struct S0HRealCoordinatorUnwindSnapshot: Equatable {
    let attempted: [S0HRealCoordinatorUnwindStep]
    let completed: Set<S0HRealCoordinatorUnwindStep>
    let failed: Set<S0HRealCoordinatorUnwindStep>
    let outerJoinAttempts: Int
    let outerJoined: Bool
    let callbackDomainClosedAndJoined: Bool
}

private final class S0HRealCoordinatorUnwindAudit: @unchecked Sendable {
    private let lock = NSLock()
    private var attempted: [S0HRealCoordinatorUnwindStep] = []
    private var completed = Set<S0HRealCoordinatorUnwindStep>()
    private var failed = Set<S0HRealCoordinatorUnwindStep>()
    private var outerJoinAttempts = 0
    private var outerJoined = false
    private var callbackDomainClosedAndJoined = false

    func begin(_ step: S0HRealCoordinatorUnwindStep) {
        lock.withLock {
            attempted.append(step)
        }
    }

    func noteOuterJoinCall() {
        lock.withLock { outerJoinAttempts += 1 }
    }

    func complete(_ step: S0HRealCoordinatorUnwindStep) {
        lock.withLock { _ = completed.insert(step) }
    }

    func fail(_ step: S0HRealCoordinatorUnwindStep) {
        lock.withLock { _ = failed.insert(step) }
    }

    func finish(
        outerJoined: Bool,
        callbackDomainClosedAndJoined: Bool
    ) {
        lock.withLock {
            self.outerJoined = outerJoined
            self.callbackDomainClosedAndJoined =
                callbackDomainClosedAndJoined
        }
    }

    var snapshot: S0HRealCoordinatorUnwindSnapshot {
        lock.withLock {
            .init(
                attempted: attempted,
                completed: completed,
                failed: failed,
                outerJoinAttempts: outerJoinAttempts,
                outerJoined: outerJoined,
                callbackDomainClosedAndJoined:
                    callbackDomainClosedAndJoined)
        }
    }
}

private enum S0HError: Error, Equatable {
    case policy, stale, changed, oversized, noncanonical, timeout, childFailed
    case descriptorMismatch, unsupported, injected
    case realCoordinatorTimeout(S0HRealCoordinatorWaitStage)
    case realCoordinatorReturnedWithoutAccessor(S0HFoundationOuterResult)
    case system(Int32)
}

private enum S0HNames {
    static let sourceDirectory = Data("source".utf8)
    static let recoveryDirectory = Data("recovery".utf8)
    static let replacementContainer = Data("replacement".utf8)
    static let replacementDirectory = Data("replacement-item".utf8)
    static let controlDirectory = Data("control".utf8)
    static let adversaryDirectory = Data("adversary-private".utf8)
    static let lock = Data(".recovery.lock".utf8)
    static let active = Data("active".utf8)
    static let source = Data("source.txt".utf8)
    static let unrelatedSentinel = Data("unrelated.bin".utf8)
    static let baseline = Data("baseline.bytes".utf8)
    static let proposal = Data("proposal.bytes".utf8)
    static let metadata = Data("metadata.bin".utf8)
    static let locator = Data("locator.v1.json".utf8)
    static let intent = Data("intent.v1.json".utf8)
    static let stageReady = Data("stage-ready.v1.json".utf8)
    static let verified = Data("verified.v1.json".utf8)
    static let stage = Data("prepared.stage".utf8)
    static let selection = Data("trusted-selection.v1.json".utf8)
    static let launch = Data("child-launch.v1.json".utf8)
    static let selector = Data("admission-race.v1.json".utf8)
    static let adversaryWire = Data("race-adversary.v1.json".utf8)
    static let adversary = Data("adversary-object".utf8)
    static let adversarySentinel = Data("sentinel".utf8)
    static let victim = Data("victim".utf8)
    static let cleanupExtra = Data("cleanup-extra".utf8)
    static let injectedInterior = Data("injected-interior".utf8)
    static let endpointFaultProbe = Data("missing-endpoint-fault-probe".utf8)
    static let verifiedFaultProbe = Data("missing-verified-fault-probe".utf8)
    static let resourceFork = Data("com.apple.ResourceFork".utf8)
    static let compressed = Data("com.apple.decmpfs".utf8)
}

private enum S0HEndpoint: String, Codable, CaseIterable { case none, source, stage }
private enum S0HObjectKind: String, Codable, CaseIterable { case none, regular, symlink, directory }
private enum S0HScenario: String, Codable, CaseIterable {
    case cancelWins, commitWins, realCoordinatorDrain
    case lateSourceRegular, lateSourceSymlink, lateSourceDirectory
    case lateStageRegular, lateStageSymlink, lateStageDirectory

    var endpoint: S0HEndpoint {
        switch self {
        case .cancelWins, .commitWins, .realCoordinatorDrain: return .none
        case .lateSourceRegular, .lateSourceSymlink, .lateSourceDirectory: return .source
        case .lateStageRegular, .lateStageSymlink, .lateStageDirectory: return .stage
        }
    }
    var objectKind: S0HObjectKind {
        switch self {
        case .cancelWins, .commitWins, .realCoordinatorDrain: return .none
        case .lateSourceRegular, .lateStageRegular: return .regular
        case .lateSourceSymlink, .lateStageSymlink: return .symlink
        case .lateSourceDirectory, .lateStageDirectory: return .directory
        }
    }
}

private enum S0HEvent: String, Equatable, Hashable {
    case accessorEntered = "ACCESSOR_ENTERED"
    case accessorPrecommitValidated = "ACCESSOR_PRECOMMIT_VALIDATED"
    case cancelWon = "CANCEL_WON"
    case commitWonRiskLatched = "COMMIT_WON_RISK_LATCHED"
    case loserRejected = "LOSER_REJECTED"
    case preexchangeNamespaceRechecked = "PREEXCHANGE_NAMESPACE_RECHECKED"
    case adversaryReady = "ADVERSARY_READY"
    case substitutionReturned = "SUBSTITUTION_RETURNED"
    case exchangeReturned = "EXCHANGE_RETURNED"
    case endpointsObserved = "ENDPOINTS_OBSERVED"
    case accessorReturned = "ACCESSOR_RETURNED"
    case outerReturned = "OUTER_RETURNED"
    case callbackDomainQuiescent = "CALLBACK_DOMAIN_QUIESCENT"
    case abortCleanupReturned = "ABORT_CLEANUP_RETURNED"
    case uncertaintyRetained = "UNCERTAINTY_RETAINED"
    case childDone = "CHILD_DONE"

    static let allCasesForFailureMatrix: [Self] = [
        .accessorEntered, .accessorPrecommitValidated, .cancelWon,
        .commitWonRiskLatched, .loserRejected, .preexchangeNamespaceRechecked,
        .adversaryReady, .substitutionReturned, .exchangeReturned,
        .endpointsObserved, .accessorReturned, .outerReturned,
        .callbackDomainQuiescent, .abortCleanupReturned,
        .uncertaintyRetained, .childDone,
    ]
}

private enum S0HUncertainty: Equatable { case lateNamespaceSubstitution, exchangeFailure, postAdmissionCancellation, identityMismatch }
private enum S0HNonquiescent: Equatable {
    case callbackJoin, taskJoin, pipeProtocol, childJoin, childExit
    case coordinatorOuterReturn, protocolFault, descriptor, scope, ledger
}
private enum S0HTerminal: Equatable {
    case running
    case postMutationUncertain(S0HUncertainty)
    case retainedNonquiescent(S0HNonquiescent)
    case retainedCleanupFailure(S0HAbortStep)
    case finishedCleanCancellation
}

// Callers report only observed facts. Terminal classification and precedence
// live inside S0HTransactionCapabilityRegistry below.
private enum S0HTerminalFact: Equatable {
    case cancellationConsumed(mutationObserved: Bool)
    case exchangeAdmitted
    case exchangeEntered
    case exchangeAttempted
    case exchangeReported(S0HFixedExchangeReportFact)
    case postAdmissionCancellation
    case accessorReturned
    case outerReturned
    case cancellationCallReturned(accessorStillRunning: Bool)
    case contenderTasksJoined
    case callbackDomainQuiescent
    case childLaunched
    case childJoined
    case cleanupStepCompleted(S0HAbortStep)
    case freshBaselineMatched
    case ownerResourcesReleased
    case callbackJoinFailed
    case taskJoinFailed
    case pipeFailed
    case childJoinFailed
    case childExitedNonzero
    case childExitUnknown
    case coordinatorOuterReturnAmbiguous
    case protocolFailed
    case descriptorFailed
    case scopeFailed
    case ledgerFailed
    case adversaryReleased
    case cleanupFailed(S0HAbortStep)
}

private struct S0HFixedExchangeReportFact: Equatable {
    let syscallFailed: Bool
    let observationFailed: Bool
    let unracedExchange: Bool
    let lateSubstitution: Bool
}

private struct S0HAuditSnapshot: Equatable {
    var exchangeAttempts: Int, exchangeEntries: Int, adversaryExchanges: Int
    var cleanupMutations: Int
    var childrenLaunched: Int, childrenJoined: Int
}

private enum S0HLiveBarrierInjection: Equatable {
    case corruptFrame
    case withheldFrameTimeout
}

private struct S0HBarrierCoverageRow: Hashable {
    let mode: S0HEventMode
    let event: S0HEvent
}

private final class S0HLiveEventBarrier: @unchecked Sendable {
    private let target: S0HEvent
    private let injection: S0HLiveBarrierInjection
    private var eventPipe: S0HPipe?
    private var commandPipe: S0HPipe?
    private var ownsPipes = false
    private var acknowledgeSuccessorRelease = false
    private unowned let registry: S0HTransactionCapabilityRegistry
    private let lock = NSLock()
    private var consumed = false
    private var released = false
    private var faultObserved = false
    var targetsCommitRiskLatch: Bool { target == .commitWonRiskLatched }
    var targetsBeforeRegistrySuccessorGate: Bool {
        target == .adversaryReady || target == .accessorEntered
            || target == .accessorPrecommitValidated
            || target == .commitWonRiskLatched
            || target == .preexchangeNamespaceRechecked
    }
    init(
        target: S0HEvent,
        registry: S0HTransactionCapabilityRegistry,
        injection: S0HLiveBarrierInjection = .corruptFrame
    ) throws {
        self.target = target
        self.registry = registry
        self.injection = injection
    }

    func activateAdmissionChannel(ledger: S0HResourceLedger) throws {
        try lock.withLock {
            guard eventPipe == nil, commandPipe == nil, !consumed else {
                throw S0HError.stale
            }
            eventPipe = try S0HPipe(ledger: ledger, duplex: true)
            do { commandPipe = try S0HPipe(ledger: ledger, duplex: true) }
            catch {
                try eventPipe?.closeReadAfterJoin()
                try eventPipe?.closeWriteAfterJoin()
                eventPipe = nil
                throw error
            }
            ownsPipes = true
        }
    }

    func attachBorrowedLifecycleChannel(
        eventPipe: S0HPipe,
        commandPipe: S0HPipe,
        acknowledgeSuccessorRelease: Bool
    ) throws {
        try lock.withLock {
            guard self.eventPipe == nil, self.commandPipe == nil,
                  !consumed else { throw S0HError.stale }
            self.eventPipe = eventPipe
            self.commandPipe = commandPipe
            self.acknowledgeSuccessorRelease = acknowledgeSuccessorRelease
            ownsPipes = false
        }
    }

    @discardableResult
    func stopAtTarget(_ event: S0HEvent) -> Bool {
        let shouldStop = lock.withLock { () -> Bool in
            guard event == target, !consumed else { return false }
            consumed = true
            return true
        }
        guard shouldStop else { return false }
        do {
            guard let eventPipe, commandPipe != nil else {
                throw S0HError.policy
            }
            // The operation remains the sole reader of the normal lifecycle
            // direction. Publish barrier control on the socket's reverse
            // direction so the test controller never races a child, successor,
            // or owner event reader.
            try eventPipe.writeControllerProtocolFailureBytes(
                Data("ARRIVED:\(event.rawValue)\n".utf8))
            do {
                let command = try readBoundedLine(
                    from: eventPipe.readFD,
                    timeout: injection == .withheldFrameTimeout
                        ? 0.05 : S0HLimits.childTimeout)
                guard command == Data("RESUME".utf8) else {
                    throw S0HError.noncanonical
                }
            } catch {
                registry.submit(.pipeFailed)
                lock.withLock { faultObserved = true }
                try eventPipe.writeControllerProtocolFailureBytes(
                    Data("FAULT\n".utf8))
                let recovery = try readBoundedLine(from: eventPipe.readFD)
                guard recovery == Data("RESUME".utf8) else {
                    registry.submit(.protocolFailed)
                    return true
                }
            }
        } catch {
            registry.submit(.pipeFailed)
            lock.withLock { faultObserved = true }
        }
        return lock.withLock { faultObserved }
    }

    func waitUntilStopped(
        timeout: TimeInterval = S0HLimits.childTimeout
    ) throws {
        guard let eventPipe, commandPipe != nil else { throw S0HError.policy }
        let frame = try readBoundedLine(
            from: eventPipe.writeFD, timeout: timeout)
        guard frame == Data("ARRIVED:\(target.rawValue)".utf8) else {
            throw S0HError.noncanonical
        }
    }

    func injectCorruptFrameAndWaitForReducer(
        timeout: TimeInterval = S0HLimits.childTimeout
    ) throws {
        guard injection == .corruptFrame else { throw S0HError.policy }
        guard let eventPipe, commandPipe != nil else { throw S0HError.policy }
        try eventPipe.writeProtocolFailureBytes(
            Data("{corrupt\n".utf8))
        guard try readBoundedLine(from: eventPipe.writeFD, timeout: timeout)
                == Data("FAULT".utf8) else {
            throw S0HError.noncanonical
        }
        guard lock.withLock({ faultObserved }) else { throw S0HError.policy }
    }

    func withholdFrameAndWaitForTimeoutReducer(
        timeout: TimeInterval = S0HLimits.childTimeout
    ) throws {
        guard injection == .withheldFrameTimeout,
              let eventPipe, commandPipe != nil else {
            throw S0HError.policy
        }
        // No write occurs on the reverse direction here. Its writer remains
        // open so the operation observes a monotonic timeout, never EOF.
        guard try readBoundedLine(from: eventPipe.writeFD, timeout: timeout)
                == Data("FAULT".utf8),
              lock.withLock({ faultObserved }) else {
            throw S0HError.policy
        }
    }

    func resumeExactlyOnce() throws {
        guard let eventPipe, commandPipe != nil else { throw S0HError.policy }
        try lock.withLock {
            guard !released else { throw S0HError.stale }
            released = true
        }
        // Every stopped owner is blocked reading the reverse direction of
        // this exact lifecycle socket. Resuming through any later release or
        // timeout would leave the named owner live and make ordering depend
        // on an unrelated channel.
        try eventPipe.writeProtocolFailureBytes(
            Data("RESUME\n".utf8))
    }

    func closeAfterOperationJoin() throws {
        guard let eventPipe, let commandPipe else { throw S0HError.policy }
        guard lock.withLock({ consumed && released }) else {
            throw S0HError.policy
        }
        if !lock.withLock({ ownsPipes }) {
            lock.withLock {
                self.eventPipe = nil
                self.commandPipe = nil
            }
            return
        }
        var firstError: Error?
        do { try eventPipe.closeWriteAfterJoin() }
        catch { firstError = error }
        do { try commandPipe.closeWriteAfterJoin() }
        catch { if firstError == nil { firstError = error } }
        do { try commandPipe.closeReadAfterJoin() }
        catch { if firstError == nil { firstError = error } }
        var byte: UInt8 = 0
        if Darwin.read(eventPipe.readFD, &byte, 1) != 0, firstError == nil {
            firstError = S0HError.noncanonical
        }
        do { try eventPipe.closeReadAfterJoin() }
        catch { if firstError == nil { firstError = error } }
        lock.withLock {
            self.eventPipe = nil
            self.commandPipe = nil
            ownsPipes = false
        }
        if let firstError { throw firstError }
    }

    func registryStopAtSuccessorGate() throws {
        guard let eventPipe, let commandPipe else { throw S0HError.policy }
        try eventPipe.writeProtocolFailureBytes(Data("SUCCESSOR_GATE\n".utf8))
        guard try readBoundedLine(from: commandPipe.writeFD)
                == Data("SUCCESSOR_RELEASE".utf8) else {
            registry.submit(.protocolFailed)
            throw S0HError.noncanonical
        }
        if lock.withLock({ acknowledgeSuccessorRelease }) {
            try eventPipe.writeProtocolFailureBytes(
                Data("SUCCESSOR_RELEASE_CONSUMED\n".utf8))
        }
    }

    func controllerWaitForSuccessorObservation() throws {
        guard let eventPipe, commandPipe != nil else { throw S0HError.policy }
        guard try readBoundedLine(from: eventPipe.readFD)
                == Data("SUCCESSOR_GATE".utf8) else {
            throw S0HError.noncanonical
        }
    }

    func controllerReleaseSuccessor() throws {
        guard let commandPipe else { throw S0HError.policy }
        try commandPipe.writeControllerProtocolFailureBytes(
            Data("SUCCESSOR_RELEASE\n".utf8))
        if lock.withLock({ acknowledgeSuccessorRelease }) {
            guard let eventPipe else { throw S0HError.policy }
            guard try readBoundedLine(from: eventPipe.readFD)
                    == Data("SUCCESSOR_RELEASE_CONSUMED".utf8) else {
                throw S0HError.noncanonical
            }
        }
    }

    private func readBoundedLine(
        from fd: Int32,
        timeout: TimeInterval = S0HLimits.childTimeout
    ) throws -> Data {
        let start = DispatchTime.now().uptimeNanoseconds
        let limit = UInt64(max(0, timeout) * 1_000_000_000)
        var bytes = Data()
        while bytes.count <= S0HLimits.eventBytes {
            let elapsed = DispatchTime.now().uptimeNanoseconds &- start
            guard elapsed < limit else { throw S0HError.timeout }
            var descriptor = pollfd(
                fd: fd, events: Int16(POLLIN | POLLHUP), revents: 0)
            let remaining = limit - elapsed
            let milliseconds = Int32(min(
                (remaining + 999_999) / 1_000_000,
                UInt64(Int32.max)))
            let result = Darwin.poll(&descriptor, 1, milliseconds)
            if result < 0, errno == EINTR { continue }
            guard result > 0,
                  descriptor.revents & Int16(POLLIN) != 0,
                  descriptor.revents & Int16(POLLNVAL) == 0 else {
                throw result == 0 ? S0HError.timeout : S0HError.childFailed
            }
            var byte: UInt8 = 0
            let count = Darwin.read(fd, &byte, 1)
            if count < 0, errno == EINTR { continue }
            guard count == 1 else { throw S0HError.childFailed }
            if byte == 10 { return bytes }
            bytes.append(byte)
        }
        throw S0HError.oversized
    }

}

private final class S0HAudit: @unchecked Sendable {
    private let lock = NSLock()
    private var storage = S0HAuditSnapshot(exchangeAttempts: 0, exchangeEntries: 0, adversaryExchanges: 0, cleanupMutations: 0, childrenLaunched: 0, childrenJoined: 0)
    private var eventStorage: [S0HEvent] = []
    private var liveBarrier: S0HLiveEventBarrier?
    var snapshot: S0HAuditSnapshot { lock.withLock { storage } }
    var events: [S0HEvent] { lock.withLock { eventStorage } }
    func installLiveBarrier(_ barrier: S0HLiveEventBarrier) throws {
        try lock.withLock {
            guard liveBarrier == nil else { throw S0HError.policy }
            liveBarrier = barrier
        }
    }
    func removeLiveBarrier(_ barrier: S0HLiveEventBarrier) throws {
        try lock.withLock {
            guard liveBarrier === barrier else { throw S0HError.stale }
            liveBarrier = nil
        }
    }
    var hasLiveBarrier: Bool { lock.withLock { liveBarrier != nil } }
    func activateAdmissionChannelIfInstalled(
        ledger: S0HResourceLedger
    ) throws {
        let barrier = lock.withLock { liveBarrier }
        try barrier?.activateAdmissionChannel(ledger: ledger)
    }
    func attachLiveBarrierToBorrowedChannelIfInstalled(
        eventPipe: S0HPipe,
        commandPipe: S0HPipe,
        acknowledgeSuccessorRelease: Bool = false
    ) throws {
        let barrier = lock.withLock { liveBarrier }
        try barrier?.attachBorrowedLifecycleChannel(
            eventPipe: eventPipe,
            commandPipe: commandPipe,
            acknowledgeSuccessorRelease: acknowledgeSuccessorRelease)
    }
    func registryStopAtLiveSuccessorGateIfInstalled() throws -> Bool {
        guard let barrier = lock.withLock({ liveBarrier }) else { return false }
        try barrier.registryStopAtSuccessorGate()
        return true
    }
    func controllerWaitForLiveSuccessorIfInstalled() throws -> Bool {
        guard let barrier = lock.withLock({ liveBarrier }) else { return false }
        if barrier.targetsBeforeRegistrySuccessorGate { return true }
        try barrier.controllerWaitForSuccessorObservation()
        return true
    }
    func controllerReleaseLiveSuccessorIfInstalled() throws -> Bool {
        guard let barrier = lock.withLock({ liveBarrier }) else { return false }
        try barrier.controllerReleaseSuccessor()
        return true
    }
    var liveBarrierTargetsBeforeRegistryGate: Bool {
        lock.withLock {
            liveBarrier?.targetsBeforeRegistrySuccessorGate == true
        }
    }
    @discardableResult
    func event(_ value: S0HEvent) -> Bool {
        let barrier = lock.withLock { () -> S0HLiveEventBarrier? in
            eventStorage.append(value)
            return liveBarrier
        }
        return barrier?.stopAtTarget(value) ?? false
    }
    func exchangeEntered() { update(\.exchangeEntries) }
    func exchangeAttempted() { update(\.exchangeAttempts) }
    func adversaryExchanged() { update(\.adversaryExchanges) }
    func cleanupMutated() { update(\.cleanupMutations) }
    func childLaunched() { update(\.childrenLaunched) }
    func childJoined() { update(\.childrenJoined) }
    private func update(_ keyPath: WritableKeyPath<S0HAuditSnapshot, Int>) {
        lock.withLock {
            var value = storage
            value[keyPath: keyPath] += 1
            storage = value
        }
    }
}

private extension NSLock {
    func withLock<T>(_ body: () throws -> T) rethrows -> T { lock(); defer { unlock() }; return try body() }
}

private enum S0HResourceKind: Equatable { case transactionFD, harnessFD, task, child }
private enum S0HResourcePhase: String, CaseIterable {
    case parentPreflight, parentStageReady, deterministicAdmission
    case adversaryPrelaunch, contenderOverlap, realFoundation
    case childLaunchAuthentication
    case adversaryChild, contenderChild, classifierChild, readerChild
    case boundedTeardown
}
private struct S0HResourceSnapshot: Equatable {
    var transactionFDs: Int, harnessFDs: Int, tasks: Int, children: Int
    static let zero = Self(transactionFDs: 0, harnessFDs: 0, tasks: 0, children: 0)
}

private final class S0HResourceCapacityToken: @unchecked Sendable {
    let capacity: S0HResourceSnapshot
    private let lock = NSLock()
    private var active = true
    init(capacity: S0HResourceSnapshot) { self.capacity = capacity }
    var isActive: Bool { lock.withLock { active } }
    func invalidateAfterDrain() { lock.withLock { active = false } }
}

private final class S0HResourceLedger: @unchecked Sendable {
    private let lock = NSLock()
    private var counts = S0HResourceSnapshot.zero
    private var highWater = S0HResourceSnapshot.zero
    private var currentPhase: S0HResourcePhase = .parentPreflight
    private var phaseHighWater: [S0HResourcePhase: S0HResourceSnapshot] = [:]
    private let capacityToken: S0HResourceCapacityToken
    // Retain the exact global lease from the first reservation through fixture
    // initialization. Otherwise Swift may end the local lease lifetime after
    // extracting its token, invalidating that token before the first real FD.
    private let retainedAdmissionEnvelope: S0HAdmissionEnvelopeLease?
    private var boundedTeardownAuthority = false
    init(
        capacityToken: S0HResourceCapacityToken? = nil,
        retainedAdmissionEnvelope: S0HAdmissionEnvelopeLease? = nil
    ) {
        self.capacityToken = capacityToken ?? S0HResourceCapacityToken(
            capacity: .init(
                transactionFDs: 30, harnessFDs: 24,
                tasks: 4, children: 2))
        self.retainedAdmissionEnvelope = retainedAdmissionEnvelope
    }
    var snapshot: S0HResourceSnapshot { lock.withLock { counts } }
    var peaks: S0HResourceSnapshot { lock.withLock { highWater } }
    var observedPhasePeaks: [S0HResourcePhase: S0HResourceSnapshot] {
        lock.withLock { phaseHighWater }
    }

    func enter(_ phase: S0HResourcePhase) {
        lock.withLock {
            currentPhase = phase
            recordPhasePeak()
        }
    }

    func enterBoundedTeardownAfterEnvelopeRelease() throws {
        try lock.withLock {
            guard !capacityToken.isActive, counts.tasks == 0,
                  counts.children == 0 else { throw S0HError.policy }
            boundedTeardownAuthority = true
            currentPhase = .boundedTeardown
            recordPhasePeak()
        }
    }

    func reserve(_ kind: S0HResourceKind) throws -> S0HResourceLease {
        return try lock.withLock {
            guard capacityToken.isActive || boundedTeardownAuthority else {
                throw S0HError.policy
            }
            if boundedTeardownAuthority,
               kind == .task || kind == .child {
                throw S0HError.policy
            }
            let capacity = capacityToken.capacity
            switch kind {
            case .transactionFD:
                guard counts.transactionFDs < capacity.transactionFDs
                    else { throw S0HError.policy }
                counts.transactionFDs += 1
            case .harnessFD:
                guard counts.harnessFDs < capacity.harnessFDs
                    else { throw S0HError.policy }
                counts.harnessFDs += 1
            case .task:
                guard counts.tasks < capacity.tasks else { throw S0HError.policy }
                counts.tasks += 1
            case .child:
                guard counts.children < capacity.children
                    else { throw S0HError.policy }
                counts.children += 1
            }
            highWater.transactionFDs = max(highWater.transactionFDs, counts.transactionFDs)
            highWater.harnessFDs = max(highWater.harnessFDs, counts.harnessFDs)
            highWater.tasks = max(highWater.tasks, counts.tasks)
            highWater.children = max(highWater.children, counts.children)
            recordPhasePeak()
            return S0HResourceLease(ledger: self, kind: kind)
        }
    }

    func registerExisting(
        _ descriptor: Int32, kind: S0HResourceKind
    ) throws -> S0HResourceLease {
        guard Darwin.fcntl(descriptor, F_GETFD) >= 0 else {
            throw S0HError.descriptorMismatch
        }
        return try reserve(kind)
    }

    private func recordPhasePeak() {
        var peak = phaseHighWater[currentPhase] ?? .zero
        peak.transactionFDs = max(peak.transactionFDs, counts.transactionFDs)
        peak.harnessFDs = max(peak.harnessFDs, counts.harnessFDs)
        peak.tasks = max(peak.tasks, counts.tasks)
        peak.children = max(peak.children, counts.children)
        phaseHighWater[currentPhase] = peak
    }

    fileprivate func release(_ kind: S0HResourceKind) {
        lock.withLock {
            switch kind {
            case .transactionFD: counts.transactionFDs -= 1
            case .harnessFD: counts.harnessFDs -= 1
            case .task: counts.tasks -= 1
            case .child: counts.children -= 1
            }
            precondition(counts.transactionFDs >= 0 && counts.harnessFDs >= 0
                         && counts.tasks >= 0 && counts.children >= 0)
        }
    }
}

private final class S0HResourceLease: @unchecked Sendable {
    private weak var ledger: S0HResourceLedger?
    private let kind: S0HResourceKind
    private let lock = NSLock()
    private var released = false
    init(ledger: S0HResourceLedger, kind: S0HResourceKind) { self.ledger = ledger; self.kind = kind }
    func releaseAfterJoin() {
        lock.withLock {
            guard !released else { return }
            released = true
            ledger?.release(kind)
        }
    }
}

private protocol S0HAmbiguousCloseRetainedOwner: AnyObject {
    func resolveInjectedCompletedClose() throws -> Bool
}

private enum S0HCloseFaultInjection {
    enum Kind: Equatable { case descriptor, directoryStream }
    private static let lock = NSLock()
    private static var armed: Kind?
    static func armOnce(_ kind: Kind) throws {
        try lock.withLock {
            guard armed == nil else { throw S0HError.stale }
            armed = kind
        }
    }
    static func consume(_ kind: Kind) -> Bool {
        lock.withLock {
            guard armed == kind else { return false }
            armed = nil
            return true
        }
    }
}

private enum S0HAmbiguousCloseRetentionVault {
    private static let lock = NSLock()
    private static var owners: [S0HAmbiguousCloseRetainedOwner] = []
    static func retain(_ owner: S0HAmbiguousCloseRetainedOwner) {
        lock.withLock { owners.append(owner) }
    }
    static var retainedCount: Int { lock.withLock { owners.count } }
    static func drainInjectedCompletedCloses() throws {
        let retained = lock.withLock { owners }
        var unresolved: [S0HAmbiguousCloseRetainedOwner] = []
        var firstError: Error?
        for owner in retained {
            do {
                if try !owner.resolveInjectedCompletedClose() {
                    unresolved.append(owner)
                }
            } catch {
                unresolved.append(owner)
                if firstError == nil { firstError = error }
            }
        }
        lock.withLock { owners = unresolved }
        if let firstError { throw firstError }
    }
}

private final class S0HOwnedDescriptor: @unchecked Sendable,
    S0HAmbiguousCloseRetainedOwner {
    let fd: Int32
    private let lease: S0HResourceLease
    private let lock = NSLock()
    private var closed = false
    private var ambiguous = false
    private var injectedCloseCompleted = false
    init(fd: Int32, lease: S0HResourceLease) { self.fd = fd; self.lease = lease }
    func closeAfterUse() throws {
        try lock.withLock {
            guard !closed else { return }
            guard !ambiguous else { throw S0HError.policy }
            if S0HCloseFaultInjection.consume(.descriptor) {
                guard Darwin.close(fd) == 0 else {
                    throw S0HError.system(errno)
                }
                ambiguous = true
                injectedCloseCompleted = true
                S0HAmbiguousCloseRetentionVault.retain(self)
                throw S0HError.system(EINTR)
            }
            guard Darwin.close(fd) == 0 else {
                let failure = errno
                ambiguous = true
                S0HAmbiguousCloseRetentionVault.retain(self)
                throw S0HError.system(failure)
            }
            closed = true
            lease.releaseAfterJoin()
        }
    }

    func resolveInjectedCompletedClose() throws -> Bool {
        try lock.withLock {
            guard ambiguous else { return closed }
            guard injectedCloseCompleted else { return false }
            guard fcntl(fd, F_GETFD) == -1, errno == EBADF else {
                throw S0HError.changed
            }
            ambiguous = false
            injectedCloseCompleted = false
            closed = true
            lease.releaseAfterJoin()
            return true
        }
    }
}

private final class S0HDirectoryStreamOwner: @unchecked Sendable,
    S0HAmbiguousCloseRetainedOwner {
    private let directory: UnsafeMutablePointer<DIR>
    private let lease: S0HResourceLease
    private let lock = NSLock()
    private var closed = false
    private var ambiguous = false
    private var injectedCloseCompleted = false
    init(directory: UnsafeMutablePointer<DIR>, lease: S0HResourceLease) {
        self.directory = directory; self.lease = lease
    }
    var pointer: UnsafeMutablePointer<DIR> { directory }
    func closeAfterUse() throws {
        try lock.withLock {
            guard !closed else { return }
            guard !ambiguous else { throw S0HError.policy }
            if S0HCloseFaultInjection.consume(.directoryStream) {
                guard Darwin.closedir(directory) == 0 else {
                    throw S0HError.system(errno)
                }
                ambiguous = true
                injectedCloseCompleted = true
                S0HAmbiguousCloseRetentionVault.retain(self)
                throw S0HError.system(EINTR)
            }
            guard Darwin.closedir(directory) == 0 else {
                let failure = errno
                ambiguous = true
                S0HAmbiguousCloseRetentionVault.retain(self)
                throw S0HError.system(failure)
            }
            closed = true
            lease.releaseAfterJoin()
        }
    }


    func resolveInjectedCompletedClose() throws -> Bool {
        lock.withLock {
            guard ambiguous else { return closed }
            guard injectedCloseCompleted else { return false }
            ambiguous = false
            injectedCloseCompleted = false
            closed = true
            lease.releaseAfterJoin()
            return true
        }
    }
}

private enum S0HKind: String, Codable { case regular, directory, symlink, other }
private struct S0HIdentity: Codable, Equatable, Hashable {
    let device: UInt64
    let inode: UInt64
    let generation: UInt64
    let kind: S0HKind
    let linkCount: UInt64
    let owner: UInt64
    let group: UInt64
    let permissions: UInt32
    let flags: UInt32

    func matches(_ expected: Self) -> Bool {
        device == expected.device && inode == expected.inode
            && generation == expected.generation && kind == expected.kind
            && owner == expected.owner && group == expected.group
            && permissions == expected.permissions && flags == expected.flags
            && (kind == .directory || linkCount == expected.linkCount)
    }

    func isSameObject(as expected: Self) -> Bool {
        device == expected.device && inode == expected.inode
            && generation == expected.generation && kind == expected.kind
    }

    var namespaceStable: Self {
        guard kind == .directory else { return self }
        return .init(device: device, inode: inode, generation: generation,
                     kind: kind, linkCount: 0, owner: owner, group: group,
                     permissions: permissions, flags: flags)
    }
}
private struct S0HMetadata: Codable, Equatable {
    let mode: UInt16
    let owner: UInt32
    let group: UInt32
    let flags: UInt32
    let aclAbsent: Bool
    let xattrs: [Data: Data]
}
private struct S0HObjectObservation: Equatable {
    let identity: S0HIdentity
    let byteCount: UInt64
    let sha256: String?
    let metadata: S0HMetadata?
    let linkTarget: Data?
    let names: Set<Data>?
    var payloadDigest: S0HDigestV1? {
        guard let sha256 else { return nil }
        return .init(byteCount: byteCount, sha256: sha256)
    }
}

private enum S0HNewFileLeaf: CaseIterable {
    case lock, unrelatedSentinel, baseline, proposal, metadata
    case locator, intent, stageReady, verified, stage, selection
    case launch, selector, adversaryWire, adversary
    case adversarySentinel, victim, cleanupExtra, injectedInterior

    var rawName: Data {
        switch self {
        case .lock: return S0HNames.lock
        case .unrelatedSentinel: return S0HNames.unrelatedSentinel
        case .baseline: return S0HNames.baseline
        case .proposal: return S0HNames.proposal
        case .metadata: return S0HNames.metadata
        case .locator: return S0HNames.locator
        case .intent: return S0HNames.intent
        case .stageReady: return S0HNames.stageReady
        case .verified: return S0HNames.verified
        case .stage: return S0HNames.stage
        case .selection: return S0HNames.selection
        case .launch: return S0HNames.launch
        case .selector: return S0HNames.selector
        case .adversaryWire: return S0HNames.adversaryWire
        case .adversary: return S0HNames.adversary
        case .adversarySentinel: return S0HNames.adversarySentinel
        case .victim: return S0HNames.victim
        case .cleanupExtra: return S0HNames.cleanupExtra
        case .injectedInterior: return S0HNames.injectedInterior
        }
    }
}

private struct S0HNewFileAuthority {
    fileprivate let parent: S0HOwnedDescriptor
    fileprivate let expectedParent: S0HIdentity
    fileprivate let name: Data
    fileprivate let bytes: Data
    fileprivate let mode: mode_t
    private init(
        parent: S0HOwnedDescriptor, expectedParent: S0HIdentity,
        name: Data, bytes: Data, mode: mode_t
    ) {
        self.parent = parent
        self.expectedParent = expectedParent
        self.name = name
        self.bytes = bytes
        self.mode = mode
    }

    static func initialSource(
        parent: S0HOwnedDescriptor, expectedParent: S0HIdentity, bytes: Data
    ) -> Self {
        Self(parent: parent, expectedParent: expectedParent,
             name: S0HNames.source, bytes: bytes, mode: 0o644)
    }

    static func fixedSchemaLeaf(
        parent: S0HOwnedDescriptor, expectedParent: S0HIdentity,
        leaf: S0HNewFileLeaf, bytes: Data, mode: mode_t = 0o600
    ) -> Self {
        return Self(parent: parent, expectedParent: expectedParent,
                    name: leaf.rawName, bytes: bytes, mode: mode)
    }
}

/// The only read/write authority for the recovery lock.  Its initializer is
/// private, its leaf is fixed, and minting authenticates both the containing
/// recovery directory and the exact pre-existing lock before returning.
private final class S0HFixedRecoveryLockDescriptor: @unchecked Sendable {
    private let owner: S0HOwnedDescriptor
    let expectedIdentity: S0HIdentity
    private init(owner: S0HOwnedDescriptor, expectedIdentity: S0HIdentity) {
        self.owner = owner
        self.expectedIdentity = expectedIdentity
    }

    var fd: Int32 { owner.fd }

    static func openAuthenticated(
        recoveryFD: Int32,
        expectedRecovery: S0HIdentity,
        expectedLock: S0HIdentity,
        ledger: S0HResourceLedger
    ) throws -> S0HFixedRecoveryLockDescriptor {
        guard try S0HFS.identity(fd: recoveryFD).matches(expectedRecovery),
              try S0HFS.identity(parent: recoveryFD, name: S0HNames.lock)
                == expectedLock else {
            throw S0HError.changed
        }
        let lease = try ledger.reserve(.transactionFD)
        let descriptorFD = S0HFS.withName(S0HNames.lock) {
            openat(recoveryFD, $0, O_RDWR | O_NOFOLLOW | O_CLOEXEC)
        }
        guard descriptorFD >= 0 else {
            lease.releaseAfterJoin()
            throw S0HError.system(errno)
        }
        let owner = S0HOwnedDescriptor(fd: descriptorFD, lease: lease)
        do {
            guard try S0HFS.identity(fd: descriptorFD) == expectedLock,
                  try S0HFS.identity(fd: recoveryFD).matches(expectedRecovery),
                  try S0HFS.identity(parent: recoveryFD, name: S0HNames.lock)
                    == expectedLock else {
                throw S0HError.changed
            }
            return .init(owner: owner, expectedIdentity: expectedLock)
        } catch {
            let primary = error
            do { try owner.closeAfterUse() } catch { throw error }
            throw primary
        }
    }

    func withDescriptor<R>(_ body: (Int32) throws -> R) throws -> R {
        try S0HFS.withDescriptor(owner, body)
    }

    func closeAfterUse() throws { try owner.closeAfterUse() }
}

private enum S0HFS {
    static func requireLocalAPFS(_ fd: Int32) throws {
        var value = statfs()
        guard fstatfs(fd, &value) == 0 else { throw S0HError.system(errno) }
        let name = withUnsafePointer(to: &value.f_fstypename) {
            $0.withMemoryRebound(to: CChar.self, capacity: Int(MFSNAMELEN)) { String(cString: $0) }
        }
        guard name == "apfs", value.f_flags & UInt32(MNT_LOCAL) != 0 else {
            throw XCTSkip("S0h requires local APFS for the real filesystem rows")
        }
    }

    static func openDirectory(
        path: String, kind: S0HResourceKind = .transactionFD,
        ledger: S0HResourceLedger
    ) throws -> S0HOwnedDescriptor {
        let lease = try ledger.reserve(kind)
        let fd = Darwin.open(path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { lease.releaseAfterJoin(); throw S0HError.system(errno) }
        return .init(fd: fd, lease: lease)
    }

    static func openDirectory(
        parent: Int32, name: Data,
        kind: S0HResourceKind = .transactionFD,
        ledger: S0HResourceLedger
    ) throws -> S0HOwnedDescriptor {
        let lease = try ledger.reserve(kind)
        let fd = withName(name) { openat(parent, $0, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC) }
        guard fd >= 0 else { lease.releaseAfterJoin(); throw S0HError.system(errno) }
        return .init(fd: fd, lease: lease)
    }

    static func openReadOnlyFile(
        parent: Int32, name: Data, ledger: S0HResourceLedger
    ) throws -> S0HOwnedDescriptor {
        let lease = try ledger.reserve(.transactionFD)
        let fd = withName(name) {
            openat(parent, $0, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        }
        guard fd >= 0 else { lease.releaseAfterJoin(); throw S0HError.system(errno) }
        return .init(fd: fd, lease: lease)
    }

    static func mintDirectory(
        parent: Int32, name: Data,
        kind: S0HResourceKind = .transactionFD,
        ledger: S0HResourceLedger
    )
        throws -> (S0HOwnedDescriptor, S0HIdentity) {
        guard withName(name, { mkdirat(parent, $0, 0o700) }) == 0 else { throw S0HError.system(errno) }
        let descriptor = try openDirectory(
            parent: parent, name: name, kind: kind, ledger: ledger)
        return (descriptor, try identity(fd: descriptor.fd))
    }

    static func mintAuthorizedFile(
        _ authority: S0HNewFileAuthority,
        ledger: S0HResourceLedger
    ) throws -> S0HIdentity {
        guard authority.bytes.count <= S0HLimits.logicalEnvelopeBytes else {
            throw S0HError.oversized
        }
        guard try identity(fd: authority.parent.fd)
                .matches(authority.expectedParent) else {
            throw S0HError.changed
        }
        let lease = try ledger.reserve(.transactionFD)
        let fd = withName(authority.name) {
            openat(authority.parent.fd, $0,
                   O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC,
                   authority.mode)
        }
        guard fd >= 0 else { lease.releaseAfterJoin(); throw S0HError.system(errno) }
        let descriptor = S0HOwnedDescriptor(fd: fd, lease: lease)
        return try withDescriptor(descriptor) { ownedFD in
            try writeAuthorizedBytes(ownedFD, authority.bytes)
            guard fsync(ownedFD) == 0 else { throw S0HError.system(errno) }
            return try identity(fd: ownedFD)
        }
    }

    static func mintSymlink(parent: Int32, name: Data, target: Data) throws -> S0HIdentity {
        guard !target.isEmpty, target.count <= 255 else { throw S0HError.oversized }
        let result = withTwoNames(target, name) { symlinkat($0, parent, $1) }
        guard result == 0 else { throw S0HError.system(errno) }
        return try identity(parent: parent, name: name)
    }

    static func identity(fd: Int32) throws -> S0HIdentity {
        var status = Darwin.stat()
        guard fstat(fd, &status) == 0 else { throw S0HError.system(errno) }
        return identity(status)
    }
    static func identity(parent: Int32, name: Data) throws -> S0HIdentity {
        var status = Darwin.stat()
        let result = withName(name) { fstatat(parent, $0, &status, AT_SYMLINK_NOFOLLOW) }
        guard result == 0 else { throw S0HError.system(errno) }
        return identity(status)
    }
    static func optionalIdentity(parent: Int32, name: Data) throws -> S0HIdentity? {
        var status = Darwin.stat()
        let result = withName(name) { fstatat(parent, $0, &status, AT_SYMLINK_NOFOLLOW) }
        if result == 0 { return identity(status) }
        if errno == ENOENT { return nil }
        throw S0HError.system(errno)
    }
    private static func identity(_ status: Darwin.stat) -> S0HIdentity {
        let kind: S0HKind
        switch status.st_mode & S_IFMT {
        case S_IFREG: kind = .regular
        case S_IFDIR: kind = .directory
        case S_IFLNK: kind = .symlink
        default: kind = .other
        }
        return .init(
                     device: UInt64(truncatingIfNeeded: status.st_dev),
                     inode: UInt64(truncatingIfNeeded: status.st_ino),
                     generation: UInt64(truncatingIfNeeded: status.st_gen), kind: kind,
                     linkCount: UInt64(status.st_nlink), owner: UInt64(status.st_uid),
                     group: UInt64(status.st_gid), permissions: UInt32(status.st_mode & 0o7777),
                     flags: UInt32(status.st_flags))
    }

    static func metadata(fd: Int32) throws -> S0HMetadata {
        var status = Darwin.stat()
        guard fstat(fd, &status) == 0,
              status.st_mode & mode_t(S_IFMT) == mode_t(S_IFREG),
              status.st_nlink == 1, status.st_uid == geteuid(),
              status.st_flags == 0,
              status.st_mode & mode_t(S_ISUID | S_ISGID | S_ISVTX) == 0 else {
            throw S0HError.policy
        }
        let expected = identity(status)
        errno = 0
        if let acl = acl_get_fd_np(fd, ACL_TYPE_EXTENDED) {
            acl_free(UnsafeMutableRawPointer(acl))
            throw S0HError.unsupported
        }
        guard errno == ENOENT, try identity(fd: fd) == expected else {
            throw S0HError.system(errno == 0 ? EIO : errno)
        }
        let xattrs = try readXattrs(fd: fd, expected: expected)
        return .init(mode: UInt16(status.st_mode & 0o7777),
                     owner: UInt32(status.st_uid), group: UInt32(status.st_gid),
                     flags: UInt32(status.st_flags), aclAbsent: true, xattrs: xattrs)
    }

    static func metadata(parent: Int32, name: Data, ledger: S0HResourceLedger) throws -> S0HMetadata {
        let fd = try openReadOnlyFile(parent: parent, name: name, ledger: ledger)
        return try withDescriptor(fd) { try metadata(fd: $0) }
    }

    static func read(parent: Int32, name: Data, maximum: Int,
                     ledger: S0HResourceLedger) throws -> Data {
        let fd = try openReadOnlyFile(parent: parent, name: name, ledger: ledger)
        return try withDescriptor(fd) { try read(fd: $0, maximum: maximum) }
    }
    static func read(fd: Int32, maximum: Int) throws -> Data {
        var result = Data(), buffer = [UInt8](repeating: 0, count: 16_384)
        var offset: off_t = 0
        while true {
            let count = pread(fd, &buffer, buffer.count, offset)
            guard count >= 0 else { throw S0HError.system(errno) }
            if count == 0 { break }
            guard result.count <= maximum - count else { throw S0HError.oversized }
            result.append(buffer, count: count)
            offset += off_t(count)
        }
        return result
    }

    static func readlink(parent: Int32, name: Data, maximum: Int = 255) throws -> Data {
        var buffer = [UInt8](repeating: 0, count: maximum + 1)
        let count = withName(name) { readlinkat(parent, $0, &buffer, buffer.count) }
        guard count >= 0, count <= maximum else { throw S0HError.oversized }
        return Data(buffer.prefix(count))
    }

    static func names(_ fd: Int32, maximum: Int = 32,
                      ledger: S0HResourceLedger) throws -> Set<Data> {
        let lease = try ledger.reserve(.transactionFD)
        let duplicate = openat(fd, ".", O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard duplicate >= 0 else {
            lease.releaseAfterJoin(); throw S0HError.system(errno)
        }
        guard let directory = fdopendir(duplicate) else {
            let primary = errno
            guard Darwin.close(duplicate) == 0 else {
                let failure = errno
                let retained = S0HOwnedDescriptor(fd: duplicate, lease: lease)
                S0HAmbiguousCloseRetentionVault.retain(retained)
                throw S0HError.system(failure)
            }
            lease.releaseAfterJoin()
            throw S0HError.system(primary)
        }
        let stream = S0HDirectoryStreamOwner(directory: directory, lease: lease)
        do {
            var result = Set<Data>()
            while let entry = readdir(stream.pointer) {
                let name = withUnsafePointer(to: &entry.pointee.d_name) {
                    $0.withMemoryRebound(to: CChar.self,
                                         capacity: Int(NAME_MAX) + 1) {
                        Data(bytes: $0, count: strlen($0))
                    }
                }
                if name == Data(".".utf8) || name == Data("..".utf8) {
                    continue
                }
                guard result.count < maximum,
                      result.insert(name).inserted else {
                    throw S0HError.oversized
                }
            }
            try stream.closeAfterUse()
            return result
        } catch {
            let primary = error
            do { try stream.closeAfterUse() }
            catch { throw error }
            throw primary
        }
    }

    static func observation(parent: Int32, name: Data, ledger: S0HResourceLedger) throws -> S0HObjectObservation {
        let identity = try identity(parent: parent, name: name)
        switch identity.kind {
        case .regular:
            let fd = try openReadOnlyFile(
                parent: parent, name: name, ledger: ledger)
            return try withDescriptor(fd) { descriptor in
                let bytes = try read(
                    fd: descriptor, maximum: S0HLimits.logicalEnvelopeBytes)
                guard try self.identity(fd: descriptor) == identity else {
                    throw S0HError.changed
                }
                return .init(
                    identity: identity, byteCount: UInt64(bytes.count),
                    sha256: hash(bytes), metadata: try metadata(fd: descriptor),
                    linkTarget: nil, names: nil)
            }
        case .symlink:
            let target = try readlink(parent: parent, name: name)
            return .init(identity: identity, byteCount: UInt64(target.count),
                         sha256: nil, metadata: nil, linkTarget: target,
                         names: nil)
        case .directory:
            let fd = try openDirectory(parent: parent, name: name, ledger: ledger)
            return try withDescriptor(fd) { descriptor in
                .init(identity: identity, byteCount: 0, sha256: nil,
                      metadata: nil, linkTarget: nil,
                      names: try names(descriptor, ledger: ledger))
            }
        case .other: throw S0HError.changed
        }
    }

    fileprivate static func readXattrs(
        fd: Int32, expected: S0HIdentity
    ) throws -> [Data: Data] {
        let size = flistxattr(fd, nil, 0, 0)
        guard size >= 0, size <= S0HLimits.xattrListBytes,
              try identity(fd: fd) == expected else { throw S0HError.oversized }
        if size == 0 { return [:] }
        var list = Data(count: size)
        let read = list.withUnsafeMutableBytes {
            flistxattr(fd, $0.bindMemory(to: CChar.self).baseAddress, size, 0)
        }
        guard read == size, list.last == 0,
              try identity(fd: fd) == expected else { throw S0HError.changed }
        var names: [Data] = [], start = list.startIndex
        for index in list.indices where list[index] == 0 {
            let name = Data(list[start..<index])
            guard !name.isEmpty, name.count <= Int(XATTR_MAXNAMELEN),
                  !names.contains(name) else { throw S0HError.policy }
            names.append(name); start = list.index(after: index)
        }
        guard start == list.endIndex, names.count <= S0HLimits.xattrNames,
              !names.contains(S0HNames.resourceFork),
              !names.contains(S0HNames.compressed) else { throw S0HError.unsupported }
        var result: [Data: Data] = [:], aggregate = 0
        for name in names {
            let value = try withXattrName(name) { pointer -> Data in
                let valueSize = fgetxattr(fd, pointer, nil, 0, 0, 0)
                guard valueSize >= 0, valueSize <= S0HLimits.xattrValueBytes,
                      try identity(fd: fd) == expected else { throw S0HError.oversized }
                var data = Data(count: valueSize)
                let valueRead = data.withUnsafeMutableBytes {
                    fgetxattr(fd, pointer, $0.baseAddress, valueSize, 0, 0)
                }
                guard valueRead == valueSize,
                      try identity(fd: fd) == expected else { throw S0HError.changed }
                return data
            }
            let (next, overflow) = aggregate.addingReportingOverflow(value.count)
            guard !overflow, next <= S0HLimits.xattrAggregateBytes else {
                throw S0HError.oversized
            }
            aggregate = next; result[name] = value
        }
        return result
    }

    fileprivate static func withXattrName<T>(
        _ name: Data,
        _ body: (UnsafePointer<CChar>) throws -> T
    ) throws -> T {
        guard !name.isEmpty, !name.contains(0),
              name.count <= Int(XATTR_MAXNAMELEN) else { throw S0HError.policy }
        var bytes = name; bytes.append(0)
        return try bytes.withUnsafeBytes {
            try body($0.bindMemory(to: CChar.self).baseAddress!)
        }
    }

    static func sync(_ fd: Int32) throws { guard fsync(fd) == 0 else { throw S0HError.system(errno) } }
    static func hash(_ data: Data) -> String { SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined() }
    private static func writeAuthorizedBytes(
        _ fd: Int32, _ data: Data
    ) throws {
        try data.withUnsafeBytes { raw in
            var offset = 0
            while offset < raw.count {
                let count = Darwin.write(fd, raw.baseAddress!.advanced(by: offset), raw.count - offset)
                guard count > 0 else { throw S0HError.system(errno) }
                offset += count
            }
        }
    }
    static func url(directoryFD: Int32, rawLeaf: Data) throws -> URL {
        guard !rawLeaf.isEmpty, rawLeaf.count <= 255,
              !rawLeaf.contains(0), !rawLeaf.contains(UInt8(ascii: "/")),
              rawLeaf != Data(".".utf8), rawLeaf != Data("..".utf8),
              let leaf = String(data: rawLeaf, encoding: .utf8),
              Data(leaf.utf8) == rawLeaf else { throw S0HError.changed }
        var path = [CChar](repeating: 0, count: Int(MAXPATHLEN))
        guard Darwin.fcntl(directoryFD, F_GETPATH, &path) == 0 else {
            throw S0HError.system(errno)
        }
        let parent = String(cString: path)
        guard !parent.isEmpty, parent.utf8.count < Int(MAXPATHLEN) else {
            throw S0HError.changed
        }
        return URL(fileURLWithPath: parent, isDirectory: true)
            .appendingPathComponent(leaf)
    }
    static func withDescriptor<T>(
        _ descriptor: S0HOwnedDescriptor,
        _ body: (Int32) throws -> T
    ) throws -> T {
        do {
            let value = try body(descriptor.fd)
            try descriptor.closeAfterUse()
            return value
        } catch {
            let primary = error
            do { try descriptor.closeAfterUse() }
            catch { throw error }
            throw primary
        }
    }
    static func withName<T>(_ name: Data, _ body: (UnsafePointer<CChar>) throws -> T) rethrows -> T {
        var bytes = Array(name) + [0]
        return try bytes.withUnsafeMutableBytes { try body($0.baseAddress!.assumingMemoryBound(to: CChar.self)) }
    }
    static func withTwoNames<T>(_ first: Data, _ second: Data,
                                _ body: (UnsafePointer<CChar>, UnsafePointer<CChar>) throws -> T) rethrows -> T {
        try withName(first) { lhs in try withName(second) { rhs in try body(lhs, rhs) } }
    }
}

private func s0hURLRepresentation(_ url: URL) throws -> Data {
    try url.withUnsafeFileSystemRepresentation { pointer in
        guard let pointer else { throw S0HError.changed }
        return Data(bytes: pointer, count: strlen(pointer) + 1)
    }
}

private func s0hCoordinatorParentRepresentation(
    _ representation: Data, trustedRawLeaf: Data
) throws -> Data {
    guard !trustedRawLeaf.isEmpty, trustedRawLeaf.count <= 255,
          !trustedRawLeaf.contains(0),
          !trustedRawLeaf.contains(UInt8(ascii: "/")),
          trustedRawLeaf != Data(".".utf8),
          trustedRawLeaf != Data("..".utf8) else {
        throw S0HError.descriptorMismatch
    }
    guard representation.count >= 3,
          representation.count <= Int(PATH_MAX) + 1,
          representation.last == 0,
          !representation.dropLast().contains(0) else {
        throw S0HError.descriptorMismatch
    }
    let body = representation.dropLast()
    guard body.first == UInt8(ascii: "/"),
          let finalSlash = body.lastIndex(of: UInt8(ascii: "/")) else {
        throw S0HError.descriptorMismatch
    }
    let leaf = Data(body[body.index(after: finalSlash)...])
    guard leaf == trustedRawLeaf else { throw S0HError.descriptorMismatch }
    let components = body.dropFirst().split(
        separator: UInt8(ascii: "/"), omittingEmptySubsequences: false)
    guard !components.isEmpty,
          components.allSatisfy({
              !$0.isEmpty && $0.count <= 255
                  && Data($0) != Data(".".utf8)
                  && Data($0) != Data("..".utf8)
          }) else { throw S0HError.descriptorMismatch }
    var parent = finalSlash == body.startIndex
        ? Data([UInt8(ascii: "/")]) : Data(body[..<finalSlash])
    parent.append(0)
    return parent
}

private final class S0HCoordinatorAliasAuthority {
    private let inheritedParent: Int32
    private let expectedParent: S0HIdentity
    private let trustedRawLeaf: Data
    private let targetRepresentation: Data
    private let accessorRepresentation: Data
    private let targetParentRepresentation: Data
    private let accessorParentRepresentation: Data
    private let targetParent: S0HOwnedDescriptor
    private let accessorParent: S0HOwnedDescriptor
    private var closed = false

    init(target: URL, accessor: URL, inheritedParent: Int32,
         expectedParent: S0HIdentity, trustedRawLeaf: Data,
         ledger: S0HResourceLedger) throws {
        self.inheritedParent = inheritedParent
        self.expectedParent = expectedParent
        self.trustedRawLeaf = trustedRawLeaf
        targetRepresentation = try s0hURLRepresentation(target)
        accessorRepresentation = try s0hURLRepresentation(accessor)
        targetParentRepresentation = try s0hCoordinatorParentRepresentation(
            targetRepresentation, trustedRawLeaf: trustedRawLeaf)
        accessorParentRepresentation = try s0hCoordinatorParentRepresentation(
            accessorRepresentation, trustedRawLeaf: trustedRawLeaf)
        func open(_ representation: Data) throws -> S0HOwnedDescriptor {
            guard representation.last == 0,
                  let path = String(
                    data: Data(representation.dropLast()), encoding: .utf8),
                  Data(path.utf8) == Data(representation.dropLast()) else {
                throw S0HError.descriptorMismatch
            }
            return try S0HFS.openDirectory(path: path, ledger: ledger)
        }
        targetParent = try open(targetParentRepresentation)
        do { accessorParent = try open(accessorParentRepresentation) }
        catch {
            try targetParent.closeAfterUse()
            throw error
        }
        do { try revalidate() }
        catch {
            let primary = error
            do { try close() }
            catch { throw error }
            throw primary
        }
    }

    func revalidate() throws {
        guard try s0hCoordinatorParentRepresentation(
                targetRepresentation, trustedRawLeaf: trustedRawLeaf)
                == targetParentRepresentation,
              try s0hCoordinatorParentRepresentation(
                accessorRepresentation, trustedRawLeaf: trustedRawLeaf)
                == accessorParentRepresentation else {
            throw S0HError.descriptorMismatch
        }
        let inherited = try S0HFS.identity(fd: inheritedParent)
        let target = try S0HFS.identity(fd: targetParent.fd)
        let accessor = try S0HFS.identity(fd: accessorParent.fd)
        guard inherited.matches(expectedParent),
              target.namespaceStable == inherited.namespaceStable,
              accessor.namespaceStable == inherited.namespaceStable,
              inherited.kind == .directory, target.kind == .directory,
              accessor.kind == .directory,
              inherited.owner == UInt64(geteuid()),
              target.owner == UInt64(geteuid()),
              accessor.owner == UInt64(geteuid()) else {
            throw S0HError.descriptorMismatch
        }
    }

    func close() throws {
        guard !closed else { return }
        try accessorParent.closeAfterUse()
        try targetParent.closeAfterUse()
        closed = true
    }
}

private final class S0HExclusiveSelectorDescriptor {
    private let owner: S0HOwnedDescriptor
    let initialIdentity: S0HIdentity
    var fd: Int32 { owner.fd }

    private init(owner: S0HOwnedDescriptor, identity: S0HIdentity) {
        self.owner = owner
        initialIdentity = identity
    }

    static func create(for fixture: S0HStageReadyFixture) throws -> Self {
        let lease = try fixture.ledger.reserve(.transactionFD)
        let fd = S0HFS.withName(S0HNames.selector) {
            openat(
                fixture.controlFD, $0,
                O_RDWR | O_CREAT | O_EXCL | O_CLOEXEC, 0o600)
        }
        guard fd >= 0 else {
            lease.releaseAfterJoin()
            throw S0HError.system(errno)
        }
        let owner = S0HOwnedDescriptor(fd: fd, lease: lease)
        let identity = try S0HFS.identity(fd: fd)
        guard identity.kind == .regular, identity.linkCount == 1,
              identity.owner == UInt64(geteuid()),
              identity.permissions == 0o600 else {
            try owner.closeAfterUse()
            throw S0HError.changed
        }
        return self.init(owner: owner, identity: identity)
    }

    func closeAfterUse() throws { try owner.closeAfterUse() }
}

private final class S0HExclusiveStageDescriptor {
    private let owner: S0HOwnedDescriptor
    let initialIdentity: S0HIdentity
    var fd: Int32 { owner.fd }

    private init(owner: S0HOwnedDescriptor, identity: S0HIdentity) {
        self.owner = owner
        initialIdentity = identity
    }

    static func create(for fixture: S0HStageReadyFixture) throws -> Self {
        let lease = try fixture.ledger.reserve(.transactionFD)
        let fd = S0HFS.withName(S0HNames.stage) {
            openat(
                fixture.replacementFD, $0,
                O_RDWR | O_CREAT | O_EXCL | O_CLOEXEC, 0o600)
        }
        guard fd >= 0 else {
            lease.releaseAfterJoin()
            throw S0HError.system(errno)
        }
        let owner = S0HOwnedDescriptor(fd: fd, lease: lease)
        let identity = try S0HFS.identity(fd: fd)
        guard identity.kind == .regular, identity.linkCount == 1,
              identity.owner == UInt64(geteuid()),
              identity.permissions == 0o600 else {
            try owner.closeAfterUse()
            throw S0HError.changed
        }
        return self.init(owner: owner, identity: identity)
    }

    func withDescriptor<T>(
        _ body: (S0HExclusiveStageDescriptor) throws -> T
    ) throws -> T {
        do {
            let value = try body(self)
            try owner.closeAfterUse()
            return value
        } catch {
            let primary = error
            do { try owner.closeAfterUse() }
            catch { throw error }
            throw primary
        }
    }
}

private enum S0HSelectorRecordFinalization {
    struct Authority {
        fileprivate let freshlyCreatedSelector: S0HExclusiveSelectorDescriptor
        fileprivate let canonicalBytes: Data
        private init(
            selector: S0HExclusiveSelectorDescriptor, bytes: Data
        ) {
            freshlyCreatedSelector = selector
            canonicalBytes = bytes
        }
        fileprivate static func mint(
            selector: S0HExclusiveSelectorDescriptor, bytes: Data
        ) -> Self {
            Self(selector: selector, bytes: bytes)
        }
    }
    static func mintForNewSelector(
        _ selector: S0HExclusiveSelectorDescriptor,
        canonicalBytes: Data
    ) -> Authority {
        Authority.mint(selector: selector, bytes: canonicalBytes)
    }
    static func finish(_ authority: Authority) throws {
        let fd = authority.freshlyCreatedSelector.fd
        guard try S0HFS.identity(fd: fd)
                .isSameObject(as: authority.freshlyCreatedSelector.initialIdentity),
              ftruncate(fd, 0) == 0 else {
            throw S0HError.system(errno)
        }
        try authority.canonicalBytes.withUnsafeBytes { raw in
            var offset = 0
            while offset < raw.count {
                let count = pwrite(
                    fd,
                    raw.baseAddress!.advanced(by: offset), raw.count - offset,
                    off_t(offset))
                if count < 0, errno == EINTR { continue }
                guard count > 0 else {
                    throw S0HError.system(errno == 0 ? EIO : errno)
                }
                offset += count
            }
        }
    }
}
private enum S0HPreparedStageFinalization {
    struct Authority {
        fileprivate let freshlyCreatedStage: S0HExclusiveStageDescriptor
        fileprivate let proposalBytes: Data
        fileprivate let capturedSourceMetadata: S0HMetadata
        private init(
            stage: S0HExclusiveStageDescriptor, bytes: Data,
            metadata: S0HMetadata
        ) {
            freshlyCreatedStage = stage
            proposalBytes = bytes
            capturedSourceMetadata = metadata
        }
        fileprivate static func mint(
            stage: S0HExclusiveStageDescriptor, bytes: Data,
            metadata: S0HMetadata
        ) -> Self {
            Self(stage: stage, bytes: bytes, metadata: metadata)
        }
    }
    static func mintForNewStage(
        _ stage: S0HExclusiveStageDescriptor,
        proposalBytes: Data, capturedSourceMetadata: S0HMetadata
    ) -> Authority {
        Authority.mint(
            stage: stage, bytes: proposalBytes,
            metadata: capturedSourceMetadata)
    }
    static func finish(_ authority: Authority) throws {
        let fd = authority.freshlyCreatedStage.fd
        guard try S0HFS.identity(fd: fd)
                .isSameObject(as: authority.freshlyCreatedStage.initialIdentity),
              ftruncate(fd, 0) == 0 else {
            throw S0HError.system(errno)
        }
        try authority.proposalBytes.withUnsafeBytes { raw in
            var offset = 0
            while offset < raw.count {
                let count = pwrite(
                    fd,
                    raw.baseAddress!.advanced(by: offset), raw.count - offset,
                    off_t(offset))
                if count < 0, errno == EINTR { continue }
                guard count > 0 else {
                    throw S0HError.system(errno == 0 ? EIO : errno)
                }
                offset += count
            }
        }
        let metadata = authority.capturedSourceMetadata
        guard metadata.aclAbsent,
              metadata.owner == UInt32(geteuid()), metadata.flags == 0 else {
            throw S0HError.unsupported
        }
        guard fchown(fd, uid_t.max, gid_t(metadata.group)) == 0,
              fchmod(fd, mode_t(metadata.mode)) == 0 else {
            throw S0HError.system(errno)
        }
        errno = 0
        if let existing = acl_get_fd_np(fd, ACL_TYPE_EXTENDED) {
            acl_free(UnsafeMutableRawPointer(existing))
            guard let empty = acl_init(0) else {
                throw S0HError.system(errno)
            }
            defer { acl_free(UnsafeMutableRawPointer(empty)) }
            guard acl_set_fd_np(fd, empty, ACL_TYPE_EXTENDED) == 0 else {
                throw S0HError.system(errno)
            }
        } else if errno != ENOENT {
            throw S0HError.system(errno)
        }
        let current = try S0HFS.readXattrs(
            fd: fd, expected: S0HFS.identity(fd: fd))
        for name in current.keys where metadata.xattrs[name] == nil {
            try S0HFS.withXattrName(name) { pointer in
                guard fremovexattr(fd, pointer, 0) == 0 else {
                    throw S0HError.system(errno)
                }
            }
        }
        for (name, bytes) in metadata.xattrs {
            try S0HFS.withXattrName(name) { pointer in
                let result = bytes.withUnsafeBytes {
                    fsetxattr(fd, pointer, $0.baseAddress, bytes.count, 0, 0)
                }
                guard result == 0 else { throw S0HError.system(errno) }
            }
        }
        guard try S0HFS.metadata(fd: fd) == metadata else {
            throw S0HError.changed
        }
    }
}

private enum S0HDurableVerifiedPublication {
    struct AuditSnapshot: Equatable {
        var createdIdentity: S0HIdentity?
        var storedBytes: Data?
        var writeBarriersReturned = 0
        var fileSyncsReturned = 0
        var parentSyncsReturned = 0
    }

    final class Audit: @unchecked Sendable {
        private let lock = NSLock()
        private var storage = AuditSnapshot()
        var snapshot: AuditSnapshot { lock.withLock { storage } }
        func created(_ identity: S0HIdentity, storedBytes: Data) {
            lock.withLock {
                storage.createdIdentity = identity
                storage.storedBytes = storedBytes
            }
        }
        func writeReturned(storedBytes: Data) {
            lock.withLock {
                storage.storedBytes = storedBytes
                storage.writeBarriersReturned += 1
            }
        }
        func fileSyncReturned() {
            lock.withLock { storage.fileSyncsReturned += 1 }
        }
        func parentSyncReturned() {
            lock.withLock { storage.parentSyncsReturned += 1 }
        }
    }

    struct Result {
        let identity: S0HIdentity
        let canonicalBytes: Data
        let storedBytes: Data
        let injectedFault: S0HPostCommitFault?
    }

    struct Authority {
        fileprivate let activeDirectoryFD: Int32
        fileprivate let expectedActiveIdentity: S0HIdentity
        fileprivate let value: S0HVerifiedV1
        private init(fixture: S0HStageReadyFixture, value: S0HVerifiedV1) {
            activeDirectoryFD = fixture.activeFD
            expectedActiveIdentity = value.slot.activeIdentity
            self.value = value
        }
        fileprivate static func mint(
            fixture: S0HStageReadyFixture, value: S0HVerifiedV1
        ) -> Self {
            Self(fixture: fixture, value: value)
        }
    }

    static func mintForPostExchangeVerified(
        fixture: S0HStageReadyFixture, value: S0HVerifiedV1
    ) -> Authority {
        Authority.mint(fixture: fixture, value: value)
    }

    static func publish(
        _ authority: Authority, ledger: S0HResourceLedger,
        fault: S0HPostCommitFault?, audit: Audit
    ) throws -> Result {
        let bytes = try S0HRecordWire.encode(authority.value)
        guard try S0HFS.identity(fd: authority.activeDirectoryFD)
                .matches(authority.expectedActiveIdentity) else {
            throw S0HError.changed
        }
        if fault == .verifiedCreate { throw S0HError.injected }
        let lease = try ledger.reserve(.transactionFD)
        let fd = S0HFS.withName(S0HNames.verified) {
            openat(
                authority.activeDirectoryFD, $0,
                O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o600)
        }
        guard fd >= 0 else {
            lease.releaseAfterJoin()
            throw S0HError.system(errno)
        }
        let descriptor = S0HOwnedDescriptor(fd: fd, lease: lease)
        let storedBytes: Data
        do {
            let identity = try S0HFS.identity(fd: fd)
            audit.created(identity, storedBytes: Data())
            if fault == .verifiedWrite {
                storedBytes = Data()
                // Frozen S0g semantics: a write-barrier failure leaves the
                // O_EXCL-created record empty and stops before either sync.
                throw S0HError.injected
            } else {
                try writeVerifiedBytes(fd, bytes)
                storedBytes = bytes
                audit.writeReturned(storedBytes: storedBytes)
            }
            if fault == .verifiedFileSync {
                // The file-sync barrier did not return. In particular the
                // active directory must not be synced afterward.
                throw S0HError.injected
            }
            try S0HFS.sync(fd)
            audit.fileSyncReturned()
            try descriptor.closeAfterUse()
            if fault != .verifiedParentSync {
                try S0HFS.sync(authority.activeDirectoryFD)
                audit.parentSyncReturned()
            }
            return .init(
                identity: identity, canonicalBytes: bytes,
                storedBytes: storedBytes, injectedFault: fault)
        } catch {
            let primary = error
            do { try descriptor.closeAfterUse() }
            catch { throw error }
            throw primary
        }
    }

    private static func writeVerifiedBytes(_ fd: Int32, _ data: Data) throws {
        try data.withUnsafeBytes { raw in
            var offset = 0
            while offset < raw.count {
                let count = Darwin.write(
                    fd, raw.baseAddress!.advanced(by: offset),
                    raw.count - offset)
                if count < 0, errno == EINTR { continue }
                guard count > 0 else {
                    throw S0HError.system(errno == 0 ? EIO : errno)
                }
                offset += count
            }
        }
    }
}

private enum S0HLiveAbortMutation {
    struct Authority {
        fileprivate let parentFD: Int32
        fileprivate let name: Data
        fileprivate let directory: Bool
        fileprivate let step: S0HAbortStep
        private init(target: S0HCleanupTarget, step: S0HAbortStep) {
            parentFD = target.parentFD; name = target.name
            directory = target.directory; self.step = step
        }
        fileprivate static func mint(
            target: S0HCleanupTarget, step: S0HAbortStep
        ) -> Self { Self(target: target, step: step) }
    }
    static func mintFixedStep(
        _ step: S0HAbortStep, target: S0HCleanupTarget
    ) -> Authority { Authority.mint(target: target, step: step) }
    static func remove(_ authority: Authority) -> Int32 {
        S0HFS.withName(authority.name) {
            Darwin.unlinkat(
                authority.parentFD, $0,
                authority.directory ? AT_REMOVEDIR : 0)
        }
    }
}
private enum S0HParentFixtureTeardownMutation {
    struct Authority {
        fileprivate let parentFD: Int32
        fileprivate let name: Data
        fileprivate let directory: Bool
        private init(parentFD: Int32, name: Data, directory: Bool) {
            self.parentFD = parentFD; self.name = name
            self.directory = directory
        }
        fileprivate static func mint(
            parentFD: Int32, name: Data, directory: Bool
        ) -> Self {
            Self(parentFD: parentFD, name: name, directory: directory)
        }
    }
    static func mint(
        parentFD: Int32, name: Data, directory: Bool
    ) -> Authority {
        Authority.mint(parentFD: parentFD, name: name, directory: directory)
    }
    static func remove(_ authority: Authority) -> Int32 {
        S0HFS.withName(authority.name) {
            Darwin.unlinkat(
                authority.parentFD, $0,
                authority.directory ? AT_REMOVEDIR : 0)
        }
    }
}

private enum S0HParentFixtureRootMutation {
    struct Request {
        fileprivate let parentFD: Int32
        fileprivate let rawName: Data
    }

    static func create(_ request: Request) -> Int32 {
        S0HFS.withName(request.rawName) {
            Darwin.mkdirat(request.parentFD, $0, 0o700)
        }
    }
}
private enum S0HCleanupInjectionMutation {
    struct Authority {
        fileprivate let parentFD: Int32
        fileprivate let originalName: Data
        fileprivate let retainedName: Data
        private init(parentFD: Int32, originalName: Data, retainedName: Data) {
            self.parentFD = parentFD; self.originalName = originalName
            self.retainedName = retainedName
        }
        fileprivate static func mint(
            parentFD: Int32, originalName: Data, retainedName: Data
        ) -> Self {
            Self(parentFD: parentFD, originalName: originalName,
                 retainedName: retainedName)
        }
    }
    static func mint(
        parentFD: Int32, originalName: Data, retainedName: Data
    ) -> Authority {
        Authority.mint(parentFD: parentFD, originalName: originalName,
                       retainedName: retainedName)
    }
    static func move(_ authority: Authority) -> Int32 {
        S0HFS.withTwoNames(authority.originalName, authority.retainedName) {
            Darwin.renameat(authority.parentFD, $0, authority.parentFD, $1)
        }
    }
}

private enum S0HStaticInventoryProbe {
    static func exercise(file: StaticString = #filePath) throws {
        let source = try String(contentsOfFile: String(describing: file),
                                encoding: .utf8)
        let syscallNeedle = "renameatx" + "_np("
        let truncateNeedle = "ftrun" + "cate("
        let positionedWriteNeedle = "pwri" + "te("
        let unlinkAtNeedle = "Darwin.un" + "linkat("
        let renameAtNeedle = "Darwin.re" + "nameat("
        let mkdirAtNeedle = "Darwin.mk" + "dirat("
        let plainMkdirAtNeedle = "mk" + "dirat(parent,"
        let symlinkAtNeedle = "sym" + "linkat($0, parent, $1)"
        let openAtNeedle = "open" + "at("
        let pathOpenNeedle = "Darwin.op" + "en(path,"
        let rawWriteNeedle = "Darwin.wri" + "te("
        let rawPipeNeedle = "pi" + "pe(&descriptors)"
        let rawDuplicateNeedle = "fc" + "ntl(source, F_DUPFD_CLOEXEC, 300)"
        let rawSpawnNeedle = "posix_" + "spawn(&pid,"
        let typedFileMintNeedle = "fixedSchema" + "Leaf("
        let authorizedFileMintNeedle = "mintAuthorized" + "File("
        let initialSourceMintNeedle = "initial" + "Source("
        let rawAuthorityInitNeedle = "S0HNewFile" + "Authority("
        let registryStartNeedle = "\nprivate final class "
            + "S0HTransactionCapabilityRegistry"
        let registryEndNeedle = "\nprivate final class "
            + "S0HAdmissionEnvelopeLease"
        guard let registryStart = source.range(
                of: registryStartNeedle),
              let registryEnd = source.range(
                of: registryEndNeedle,
                range: registryStart.upperBound..<source.endIndex) else {
            throw S0HError.policy
        }
        let registrySource = String(
            source[registryStart.lowerBound..<registryEnd.lowerBound])
        let finalizerSource = try section(
            in: source, from: "private enum S0HSelectorRecordFinalization",
            through: "private enum S0HLiveAbortMutation")
        let selectorFinalizerSource = try section(
            in: source, from: "private enum S0HSelectorRecordFinalization",
            through: "private enum S0HPreparedStageFinalization")
        let stageFinalizerSource = try section(
            in: source, from: "private enum S0HPreparedStageFinalization",
            through: "private enum S0HDurableVerifiedPublication")
        let newFileAuthoritySource = try section(
            in: source, from: "private struct S0HNewFileAuthority",
            through: "private final class S0HFixedRecoveryLockDescriptor")
        let fsSource = try section(
            in: source, from: "private enum S0HFS",
            through: "private enum S0HMetadataBin")
        let liveAbortSource = try section(
            in: source, from: "private enum S0HLiveAbortMutation",
            through: "private enum S0HParentFixtureTeardownMutation")
        let parentTeardownSource = try section(
            in: source, from: "private enum S0HParentFixtureTeardownMutation",
            through: "private enum S0HParentFixtureRootMutation")
        let rootCreationSource = try section(
            in: source, from: "private enum S0HParentFixtureRootMutation",
            through: "private enum S0HCleanupInjectionMutation")
        let injectionSource = try section(
            in: source, from: "private enum S0HCleanupInjectionMutation",
            through: "private enum S0HStaticInventoryProbe")
        let pipeSource = try section(
            in: source, from: "private final class S0HPipe",
            through: "private final class S0HEventChannel")
        let childEventWriterSource = try section(
            in: source, from: "private enum S0HAuthenticatedChildEventWriter",
            through: "private final class S0HTaskHandle")
        let duplicateSource = try section(
            in: source, from: "private enum S0HDescriptorDuplicate",
            through: "private final class S0HSpawnPackage")
        let spawnSource = try section(
            in: source, from: "private enum S0HSpawn",
            through: "private struct S0HAuthenticatedLaunch")
        guard let childReservation = spawnSource.range(
                of: "let childLease = try reserveChildBeforeSpawn(package.resourceLedger)"),
              let childSpawn = spawnSource.range(of: rawSpawnNeedle),
              childReservation.lowerBound < childSpawn.lowerBound else {
            throw S0HError.policy
        }
        let forbiddenFileManagerMutations = [
            "FileManager.default." + "removeItem",
            "FileManager.default." + "moveItem",
            "FileManager.default." + "replaceItem",
            "FileManager.default." + "createFile",
        ]
        guard occurrences(of: syscallNeedle, in: source) == 2,
              occurrences(of: syscallNeedle, in: registrySource) == 2,
              occurrences(of: truncateNeedle, in: source) == 2,
              occurrences(of: positionedWriteNeedle, in: source) == 2,
              occurrences(of: truncateNeedle, in: finalizerSource) == 2,
              occurrences(of: positionedWriteNeedle, in: finalizerSource) == 2,
              !selectorFinalizerSource.contains(": Int32"),
              !stageFinalizerSource.contains(": Int32"),
              selectorFinalizerSource.contains(
                "S0HExclusiveSelectorDescriptor"),
              stageFinalizerSource.contains("S0HExclusiveStageDescriptor"),
              occurrences(of: unlinkAtNeedle, in: source) == 2,
              occurrences(of: unlinkAtNeedle, in: liveAbortSource) == 1,
              occurrences(of: unlinkAtNeedle, in: parentTeardownSource) == 1,
              occurrences(of: renameAtNeedle, in: source) == 1,
              occurrences(of: renameAtNeedle, in: injectionSource) == 1,
              occurrences(of: mkdirAtNeedle, in: source) == 1,
              occurrences(of: mkdirAtNeedle, in: rootCreationSource) == 1,
              occurrences(of: plainMkdirAtNeedle, in: source) == 1,
              occurrences(of: plainMkdirAtNeedle, in: fsSource) == 1,
              occurrences(of: symlinkAtNeedle, in: source) == 1,
              occurrences(of: symlinkAtNeedle, in: fsSource) == 1,
              occurrences(of: openAtNeedle, in: source) == 8,
              occurrences(of: openAtNeedle, in: fsSource) == 7,
              occurrences(of: pathOpenNeedle, in: source) == 1,
              occurrences(of: pathOpenNeedle, in: fsSource) == 1,
              occurrences(of: rawWriteNeedle, in: source) == 4,
              occurrences(of: rawWriteNeedle, in: fsSource) == 2,
              occurrences(of: rawWriteNeedle, in: pipeSource) == 1,
              occurrences(of: rawWriteNeedle, in: childEventWriterSource) == 1,
              !source.contains("S0HFS." + "writeAll"),
              !source.contains("S0HFS." + "writeAuthorizedBytes"),
              occurrences(of: rawPipeNeedle, in: source) == 1,
              occurrences(of: rawPipeNeedle, in: pipeSource) == 1,
              occurrences(of: rawDuplicateNeedle, in: source) == 1,
              occurrences(of: rawDuplicateNeedle, in: duplicateSource) == 1,
              occurrences(of: rawSpawnNeedle, in: source) == 1,
              occurrences(of: rawSpawnNeedle, in: spawnSource) == 1,
              occurrences(of: typedFileMintNeedle, in: source) == 13,
              occurrences(of: authorizedFileMintNeedle, in: source) == 14,
              occurrences(of: initialSourceMintNeedle, in: source) == 2,
              occurrences(
                of: "S0HExclusiveSelectorDescriptor.create(for: self)",
                in: source) == 2,
              occurrences(
                of: "S0HExclusiveStageDescriptor.create(for: self)",
                in: source) == 2,
              occurrences(
                of: "S0HFixedRecoveryLockDescriptor.openAuthenticated(",
                in: source) == 3,
              !source.contains("openExisting" + "LockFile("),
              !source.contains("mintForNewSelector(\n                    fd:"),
              !source.contains("mintForNewStage(\n                    fd:"),
              !source.contains(
                "mintForPostExchangeVerified(\n                activeDirectoryFD:"),
              !newFileAuthoritySource.contains("parentFD: Int32"),
              newFileAuthoritySource.contains(
                "fileprivate let parent: S0HOwnedDescriptor"),
              !source.contains("fixed" + "NonSource("),
              !source.contains(rawAuthorityInitNeedle),
              !source.contains("try" + "?"),
              !source.contains("var " + "stack ="),
              !source.contains("Darwin.rm" + "dir("),
              !source.contains("Darwin.un" + "link("),
              !source.contains("Darwin.re" + "name("),
              !source.contains("Darwin.mk" + "dir("),
              !source.contains("Darwin.sym" + "link("),
              !source.contains("S0HStructural" + "Adapter"),
              !source.contains(
                "performAuthenticatedAdversary" + "ExchangeOnce"),
              !source.contains(
                "executeAuthenticatedAdversary" + "Successor"),
              occurrences(
                of: "let phase = " + "AuthenticatedAdversaryPhase(",
                in: source) == 1,
              occurrences(
                of: "let phase = " + "AuthenticatedAdversaryPhase(",
                in: registrySource) == 1,
              !source.contains("func replace" + "(_ fd:"),
              forbiddenFileManagerMutations.allSatisfy({ !source.contains($0) }) else {
            throw S0HError.policy
        }
    }

    private static func section(
        in source: String, from startNeedle: String, through endNeedle: String
    ) throws -> String {
        let anchoredStart = "\n" + startNeedle
        let anchoredEnd = "\n" + endNeedle
        guard let start = source.range(of: anchoredStart),
              let end = source.range(
                of: anchoredEnd,
                range: start.upperBound..<source.endIndex) else {
            throw S0HError.policy
        }
        return String(source[start.lowerBound..<end.lowerBound])
    }

    private static func occurrences(of needle: String, in haystack: String) -> Int {
        guard !needle.isEmpty else { return 0 }
        var count = 0
        var search = haystack.startIndex..<haystack.endIndex
        while let match = haystack.range(of: needle, range: search) {
            count += 1
            search = match.upperBound..<haystack.endIndex
        }
        return count
    }
}

private struct S0HTransactionV1: Codable, Equatable {
    let attemptID: String, profileID: String, transactionID: String
}
private struct S0HSlotV1: Codable, Equatable {
    let activeIdentity: S0HIdentity, lockIdentity: S0HIdentity
    let recoveryRootIdentity: S0HIdentity, slotGeneration: String
}
private struct S0HDigestV1: Codable, Equatable { let byteCount: UInt64, sha256: String }
private struct S0HCopyV1: Codable, Equatable { let identity: S0HIdentity, leaf: String, payload: S0HDigestV1 }
private struct S0HCopiesV1: Codable, Equatable { let baseline: S0HCopyV1, metadata: S0HCopyV1, proposal: S0HCopyV1 }
private struct S0HRecordLinkV1: Codable, Equatable { let identity: S0HIdentity, leaf: String, sha256: String }
private struct S0HLocatorLinkV1: Codable, Equatable { let identity: S0HIdentity, leaf: String, sha256: String }
private struct S0HSelectionSourceV1: Codable, Equatable {
    let originalIdentity: S0HIdentity, parentIdentity: S0HIdentity, rawLeaf: Data
}
private struct S0HSelectionReplacementV1: Codable, Equatable {
    let containerIdentity: S0HIdentity, containerPath: Data, directoryIdentity: S0HIdentity
    let directoryLeaf: Data, stageLeaf: Data
}
private struct S0HTrustedSelectionV1: Codable, Equatable {
    let schemaVersion: UInt64, recordKind: String, transaction: S0HTransactionV1
    let slot: S0HSlotV1, source: S0HSelectionSourceV1, replacement: S0HSelectionReplacementV1
}
private struct S0HLocatorSourceV1: Codable, Equatable {
    let parentIdentity: S0HIdentity, rawLeaf: Data
}
private struct S0HLocatorReplacementV1: Codable, Equatable {
    let containerIdentity: S0HIdentity, containerPath: Data, directoryIdentity: S0HIdentity
    let directoryLeaf: Data, stageLeaf: Data
}
private struct S0HLocatorV1: Codable, Equatable {
    let schemaVersion: UInt64, recordKind: String, transaction: S0HTransactionV1
    let slot: S0HSlotV1, source: S0HLocatorSourceV1, replacement: S0HLocatorReplacementV1
}
private struct S0HIntentSourceV1: Codable, Equatable {
    let baseline: S0HDigestV1, metadata: S0HDigestV1
    let originalIdentity: S0HIdentity, parentIdentity: S0HIdentity, rawLeaf: Data
}
private struct S0HRecordReplacementV1: Codable, Equatable {
    let containerIdentity: S0HIdentity, containerPath: Data, directoryIdentity: S0HIdentity
    let directoryLeaf: Data, locator: S0HLocatorLinkV1, stageLeaf: Data
}
private struct S0HIntentV1: Codable, Equatable {
    let schemaVersion: UInt64, recordKind: String, transaction: S0HTransactionV1
    let slot: S0HSlotV1, mutationRisk: String, copies: S0HCopiesV1
    let source: S0HIntentSourceV1, replacement: S0HRecordReplacementV1
}
private struct S0HStageReadyLinksV1: Codable, Equatable { let intent: S0HRecordLinkV1 }
private struct S0HStageReadySourceV1: Codable, Equatable {
    let originalIdentity: S0HIdentity, parentIdentity: S0HIdentity, rawLeaf: Data
}
private struct S0HStageV1: Codable, Equatable {
    let identity: S0HIdentity, metadata: S0HDigestV1, payload: S0HDigestV1
}
private struct S0HStageReadySyncEvidence: Codable, Equatable {
    let replacementDirectorySynced: Bool, stageFileSynced: Bool
    static let allTrue = Self(replacementDirectorySynced: true, stageFileSynced: true)
}
private struct S0HStageReadyV1: Codable, Equatable {
    let schemaVersion: UInt64, recordKind: String, transaction: S0HTransactionV1
    let slot: S0HSlotV1, recordLinks: S0HStageReadyLinksV1
    let source: S0HStageReadySourceV1, replacement: S0HRecordReplacementV1
    let stage: S0HStageV1, syncEvidence: S0HStageReadySyncEvidence
}

private struct S0HEndpointV1: Codable, Equatable {
    let identity: S0HIdentity
    let metadata: S0HDigestV1
    let payload: S0HDigestV1
}
private struct S0HVerifiedLinksV1: Codable, Equatable {
    let intent: S0HRecordLinkV1
    let stageReady: S0HRecordLinkV1
}
private struct S0HVerifiedSourceV1: Codable, Equatable {
    let committed: S0HEndpointV1
    let original: S0HEndpointV1
    let parentIdentity: S0HIdentity
    let rawLeaf: Data
}
private struct S0HVerifiedStageV1: Codable, Equatable {
    let identity: S0HIdentity
    let leaf: Data
    let metadata: S0HDigestV1
    let payload: S0HDigestV1
}
private struct S0HVerifiedReplacementV1: Codable, Equatable {
    let containerIdentity: S0HIdentity
    let containerPath: Data
    let directoryIdentity: S0HIdentity
    let directoryLeaf: Data
    let locator: S0HLocatorLinkV1
    let stage: S0HVerifiedStageV1
}
private struct S0HVerifiedSyncEvidence: Codable, Equatable {
    let replacementParentSynced: Bool
    let sourceFileSynced: Bool
    let sourceParentSynced: Bool
    static let allTrue = Self(replacementParentSynced: true,
                              sourceFileSynced: true,
                              sourceParentSynced: true)
}
private struct S0HVerifiedV1: Codable, Equatable {
    let schemaVersion: UInt64
    let recordKind: String
    let cleanupPolicyVersion: UInt64
    let transaction: S0HTransactionV1
    let slot: S0HSlotV1
    let copies: S0HCopiesV1
    let recordLinks: S0HVerifiedLinksV1
    let source: S0HVerifiedSourceV1
    let replacement: S0HVerifiedReplacementV1
    let syncEvidence: S0HVerifiedSyncEvidence
}

private struct S0HStageReadyEvidence: Equatable {
    let transactionID: String, attemptID: String, operationGeneration: UInt64
    let stageReadyIdentity: S0HIdentity, stageReadySHA256: String
}

private enum S0HVerifiedCrossRecordValidator {
    static func validate(
        _ verified: S0HVerifiedV1,
        selection: S0HTrustedSelectionV1,
        locator: S0HLocatorV1, locatorIdentity: S0HIdentity,
        locatorBytes: Data,
        intent: S0HIntentV1, intentIdentity: S0HIdentity,
        intentBytes: Data,
        stageReady: S0HStageReadyV1,
        stageReadyIdentity: S0HIdentity, stageReadyBytes: Data,
        committed: S0HObjectObservation,
        displaced: S0HObjectObservation,
        metadata: S0HMetadata,
        metadataBytes: Data
    ) throws {
        guard verified.transaction == selection.transaction,
              verified.slot == selection.slot,
              locator.transaction == selection.transaction,
              locator.slot == selection.slot,
              intent.transaction == selection.transaction,
              intent.slot == selection.slot,
              stageReady.transaction == selection.transaction,
              stageReady.slot == selection.slot,
              verified.copies == intent.copies,
              verified.recordLinks.intent.identity == intentIdentity,
              verified.recordLinks.intent.sha256 == S0HFS.hash(intentBytes),
              verified.recordLinks.stageReady.identity == stageReadyIdentity,
              verified.recordLinks.stageReady.sha256
                == S0HFS.hash(stageReadyBytes),
              stageReady.recordLinks.intent
                == verified.recordLinks.intent,
              verified.source.parentIdentity
                == selection.source.parentIdentity,
              verified.source.rawLeaf == selection.source.rawLeaf,
              verified.source.committed.identity == committed.identity,
              verified.source.committed.payload == committed.payloadDigest,
              verified.source.committed.metadata
                == .init(byteCount: UInt64(metadataBytes.count),
                         sha256: S0HFS.hash(metadataBytes)),
              committed.metadata == metadata,
              verified.source.original.identity == displaced.identity,
              verified.source.original.payload == displaced.payloadDigest,
              verified.source.original.metadata
                == verified.source.committed.metadata,
              displaced.metadata == metadata,
              verified.replacement.containerIdentity
                == selection.replacement.containerIdentity,
              verified.replacement.containerPath
                == selection.replacement.containerPath,
              verified.replacement.directoryIdentity
                == selection.replacement.directoryIdentity,
              verified.replacement.directoryLeaf
                == selection.replacement.directoryLeaf,
              verified.replacement.locator.identity == locatorIdentity,
              verified.replacement.locator.sha256 == S0HFS.hash(locatorBytes),
              verified.replacement.locator.leaf == "locator.v1.json",
              verified.replacement.stage.identity == displaced.identity,
              verified.replacement.stage.leaf
                == selection.replacement.stageLeaf,
              verified.replacement.stage.payload == displaced.payloadDigest,
              verified.replacement.stage.metadata
                == verified.source.original.metadata,
              intent.replacement.locator
                == verified.replacement.locator,
              stageReady.replacement == intent.replacement,
              stageReady.stage.identity == committed.identity,
              verified.syncEvidence == .allTrue else {
            throw S0HError.changed
        }
    }
}

private enum S0HMetadataBin {
    static func encode(_ value: S0HMetadata) throws -> Data {
        guard value.mode <= 0o7777, value.flags == 0, value.aclAbsent,
              value.xattrs.count <= S0HLimits.xattrNames else { throw S0HError.policy }
        var body = Data("FUSMETA1".utf8)
        body.s0hAppendBE(UInt16(1)); body.s0hAppendBE(UInt16(0))
        body.s0hAppendBE(value.mode); body.s0hAppendBE(value.owner)
        body.s0hAppendBE(value.group); body.s0hAppendBE(value.flags)
        body.append(0); body.s0hAppendBE(UInt32(0)); body.s0hAppendBE(UInt16(0))
        let names = value.xattrs.keys.sorted { $0.lexicographicallyPrecedes($1) }
        body.s0hAppendBE(UInt16(names.count))
        var aggregate = 0
        for name in names {
            guard !name.isEmpty, !name.contains(0), name.count <= Int(XATTR_MAXNAMELEN),
                  name != S0HNames.resourceFork, name != S0HNames.compressed,
                  let bytes = value.xattrs[name], bytes.count <= S0HLimits.xattrValueBytes else {
                throw S0HError.policy
            }
            let (next, overflow) = aggregate.addingReportingOverflow(bytes.count)
            guard !overflow, next <= S0HLimits.xattrAggregateBytes else {
                throw S0HError.oversized
            }
            aggregate = next
            body.s0hAppendBE(UInt16(name.count)); body.append(name)
            body.s0hAppendBE(UInt32(bytes.count)); body.append(bytes)
        }
        guard body.count <= S0HLimits.metadataBytes - 32 else { throw S0HError.oversized }
        body.append(Data(SHA256.hash(data: body)))
        return body
    }

    static func decode(_ bytes: Data) throws -> S0HMetadata {
        guard bytes.count <= S0HLimits.metadataBytes, bytes.count >= 65 else {
            throw S0HError.oversized
        }
        let body = Data(bytes.dropLast(32))
        guard Data(SHA256.hash(data: body)) == Data(bytes.suffix(32)) else {
            throw S0HError.noncanonical
        }
        var reader = S0HMetadataReader(bytes: body)
        guard try reader.take(8) == Data("FUSMETA1".utf8),
              try reader.u16() == 1, try reader.u16() == 0 else {
            throw S0HError.noncanonical
        }
        let mode = try reader.u16(), owner = try reader.u32()
        let group = try reader.u32(), flags = try reader.u32()
        guard mode <= 0o7777, flags == 0, try reader.u8() == 0,
              try reader.u32() == 0, try reader.u16() == 0 else {
            throw S0HError.noncanonical
        }
        let count = Int(try reader.u16())
        guard count <= S0HLimits.xattrNames else { throw S0HError.oversized }
        var xattrs: [Data: Data] = [:], prior: Data?, aggregate = 0
        for _ in 0..<count {
            let name = try reader.take(Int(try reader.u16()))
            guard !name.isEmpty, !name.contains(0), name.count <= Int(XATTR_MAXNAMELEN),
                  name != S0HNames.resourceFork, name != S0HNames.compressed,
                  prior.map({ $0.lexicographicallyPrecedes(name) }) ?? true else {
                throw S0HError.noncanonical
            }
            let value = try reader.take(Int(try reader.u32()))
            let (next, overflow) = aggregate.addingReportingOverflow(value.count)
            guard !overflow, next <= S0HLimits.xattrAggregateBytes,
                  value.count <= S0HLimits.xattrValueBytes,
                  xattrs.updateValue(value, forKey: name) == nil else {
                throw S0HError.oversized
            }
            aggregate = next; prior = name
        }
        guard reader.isAtEnd else { throw S0HError.noncanonical }
        let value = S0HMetadata(mode: mode, owner: owner, group: group,
                                flags: flags, aclAbsent: true, xattrs: xattrs)
        guard try encode(value) == bytes else { throw S0HError.noncanonical }
        return value
    }
}

private struct S0HMetadataReader {
    let bytes: Data
    var index = 0
    var isAtEnd: Bool { index == bytes.count }
    mutating func take(_ count: Int) throws -> Data {
        guard count >= 0, index <= bytes.count, count <= bytes.count - index else {
            throw S0HError.noncanonical
        }
        defer { index += count }
        return bytes.subdata(in: index..<(index + count))
    }
    mutating func u8() throws -> UInt8 { try take(1).first! }
    mutating func u16() throws -> UInt16 { try take(2).reduce(0) { ($0 << 8) | UInt16($1) } }
    mutating func u32() throws -> UInt32 { try take(4).reduce(0) { ($0 << 8) | UInt32($1) } }
}

private enum S0HImportedSchemaProbe {
    private static let uuid = "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa"
    private static let hash = String(repeating: "a", count: 64)

    static func exercise() throws {
        try exerciseVerifiedSemantics()
        try exerciseChildLaunchCorruptionMatrix()
    }

    private static func exerciseVerifiedSemantics() throws {
        let transaction = S0HTransactionV1(
            attemptID: uuid, profileID: uuid, transactionID: uuid)
        let slot = S0HSlotV1(
            activeIdentity: directory(), lockIdentity: regular(),
            recoveryRootIdentity: directory(), slotGeneration: uuid)
        let payload = S0HDigestV1(byteCount: 1, sha256: hash)
        let metadata = S0HDigestV1(byteCount: 1, sha256: hash)
        let copies = S0HCopiesV1(
            baseline: .init(identity: regular(), leaf: "baseline.bytes",
                            payload: payload),
            metadata: .init(identity: regular(), leaf: "metadata.bin",
                            payload: metadata),
            proposal: .init(identity: regular(), leaf: "proposal.bytes",
                            payload: payload))
        let locator = S0HLocatorLinkV1(
            identity: regular(), leaf: "locator.v1.json", sha256: hash)
        let endpoint = S0HEndpointV1(identity: regular(), metadata: metadata,
                                    payload: payload)
        let verified = S0HVerifiedV1(
            schemaVersion: 1, recordKind: "verified", cleanupPolicyVersion: 1,
            transaction: transaction, slot: slot, copies: copies,
            recordLinks: .init(
                intent: .init(identity: regular(), leaf: "intent.v1.json",
                              sha256: hash),
                stageReady: .init(identity: regular(),
                                  leaf: "stage-ready.v1.json", sha256: hash)),
            source: .init(committed: endpoint, original: endpoint,
                          parentIdentity: directory(), rawLeaf: Data("source.txt".utf8)),
            replacement: .init(
                containerIdentity: directory(), containerPath: Data("/tmp/replacement".utf8),
                directoryIdentity: directory(),
                directoryLeaf: Data("replacement-item".utf8), locator: locator,
                stage: .init(identity: regular(), leaf: Data("prepared.stage".utf8),
                             metadata: metadata, payload: payload)),
            syncEvidence: .allTrue)
        let bytes = try S0HRecordWire.encode(verified)
        XCTAssertEqual(try S0HRecordWire.decode(S0HVerifiedV1.self, bytes: bytes),
                       verified)
        let verifiedObject = try XCTUnwrap(
            JSONSerialization.jsonObject(with: bytes) as? [String: Any])
        for path in allObjectPaths(verifiedObject) {
            XCTAssertThrowsError(try S0HRecordWire.decode(
                S0HVerifiedV1.self, bytes: removing(bytes, path: path)),
                "accepted Verified missing \(path.joined(separator: "."))")
            let current = try value(
                in: verifiedObject, path: ArraySlice(path))
            let wrong: Any = current is String ? 1
                : (current is NSNumber ? "wrong-type" : false)
            try rejectRecordMutation(bytes, path: path, value: wrong)
        }
        try rejectRecordMutation(bytes, path: ["schemaVersion"], value: 2)
        try rejectRecordMutation(bytes, path: ["recordKind"], value: "stageReady")
        try rejectRecordMutation(bytes, path: ["cleanupPolicyVersion"], value: 2)
        try rejectRecordMutation(bytes, path: ["transaction", "attemptID"],
                                 value: uuid.uppercased())
        try rejectRecordMutation(bytes, path: ["copies", "baseline", "leaf"],
                                 value: "wrong.bytes")
        try rejectRecordMutation(bytes,
                                 path: ["copies", "proposal", "payload", "byteCount"],
                                 value: S0HLimits.payloadBytes + 1)
        try rejectRecordMutation(bytes,
                                 path: ["recordLinks", "intent", "sha256"],
                                 value: String(repeating: "A", count: 64))
        try rejectRecordMutation(bytes, path: ["source", "rawLeaf"],
                                 value: Data("../source".utf8).base64EncodedString())
        try rejectRecordMutation(bytes,
                                 path: ["syncEvidence", "sourceParentSynced"],
                                 value: false)
    }

    private static func exerciseChildLaunchCorruptionMatrix() throws {
        let launch = S0HChildLaunchV1(
            schemaVersion: 1, recordKind: "childLaunch", runToken: uuid,
            role: .reader, controlDirectoryIdentity: directory(),
            bootstrap: .init(lockIdentity: regular(), profileID: uuid,
                             recoveryRootIdentity: directory()),
            recoveryRoot: .init(fd: 224, identity: directory()),
            sourceParent: .init(fd: 200, identity: directory()),
            selection: .init(identity: regular(), sha256: hash),
            checkpoint: .stageReadyReader)
        let bytes = try S0HLaunchWire.encode(launch)
        XCTAssertEqual(try S0HLaunchWire.decode(bytes), launch)
        XCTAssertThrowsError(try S0HLaunchWire.decode(
            bytes + Data(repeating: 0, count: S0HLimits.launchBytes + 1)))
        let object = try XCTUnwrap(
            JSONSerialization.jsonObject(with: bytes) as? [String: Any])
        for path in allObjectPaths(object) {
            XCTAssertThrowsError(
                try S0HLaunchWire.decode(removing(bytes, path: path)),
                "accepted child-launch missing \(path.joined(separator: "."))")
            let current = try value(in: object, path: ArraySlice(path))
            let wrong: Any = current is String ? 1
                : (current is NSNumber ? "wrong-type" : false)
            try rejectLaunchMutation(bytes, path: path, value: wrong)
        }
        try rejectLaunchMutation(bytes, path: ["runToken"], value: uuid.uppercased())
        try rejectLaunchMutation(bytes, path: ["recoveryRoot", "fd"], value: 223)
        try rejectLaunchMutation(bytes, path: ["sourceParent", "fd"], value: 224)
        try rejectLaunchMutation(bytes, path: ["selection", "sha256"],
                                 value: String(repeating: "A", count: 64))
        try rejectLaunchMutation(bytes, path: ["checkpoint"], value: "lockBusy")
        try rejectLaunchMutation(bytes, path: ["role"], value: "contender")
        try rejectLaunchMutation(bytes, path: ["sourceParent", "identity", "kind"],
                                 value: "regular")
        var unknown = object; unknown["unknown"] = 1
        XCTAssertThrowsError(try S0HLaunchWire.decode(canonical(unknown)))
        for path in allDictionaryPaths(object) where !path.isEmpty {
            XCTAssertThrowsError(
                try S0HLaunchWire.decode(insertingUnknown(bytes, path: path)),
                "accepted child-launch nested unknown at \(path.joined(separator: "."))")
        }
        let duplicate = Data(bytes.dropLast()) + Data(",\"schemaVersion\":1}".utf8)
        XCTAssertThrowsError(try S0HLaunchWire.decode(duplicate))

        for boundary in S0HCreationBoundary.allCases {
            for role in [S0HChildRole.worker, .reader] {
                let value = S0HChildLaunchV1(
                    schemaVersion: 1, recordKind: "childLaunch",
                    runToken: uuid, role: role,
                    controlDirectoryIdentity: directory(),
                    bootstrap: launch.bootstrap,
                    recoveryRoot: launch.recoveryRoot,
                    sourceParent: launch.sourceParent,
                    selection: launch.selection,
                    checkpoint: .init(.creation(boundary)))
                XCTAssertEqual(
                    try S0HLaunchWire.decode(S0HLaunchWire.encode(value)),
                    value)
            }
        }
        for prefix in UInt64(0)...10 {
            for boundary in S0HCleanupSubBoundary.allCases
                where prefix != 0 || boundary == .beforeMutation {
                for role in [S0HChildRole.worker, .reader, .cleanupResumer] {
                    let value = S0HChildLaunchV1(
                        schemaVersion: 1, recordKind: "childLaunch",
                        runToken: uuid, role: role,
                        controlDirectoryIdentity: directory(),
                        bootstrap: launch.bootstrap,
                        recoveryRoot: launch.recoveryRoot,
                        sourceParent: launch.sourceParent,
                        selection: launch.selection,
                        checkpoint: .init(.cleanup(
                            prefix: prefix, subBoundary: boundary)))
                    XCTAssertEqual(
                        try S0HLaunchWire.decode(S0HLaunchWire.encode(value)),
                        value)
                }
            }
        }
        for boundary in S0HContentionBoundary.allCases {
            let value = S0HChildLaunchV1(
                schemaVersion: 1, recordKind: "childLaunch",
                runToken: uuid, role: .contender,
                controlDirectoryIdentity: directory(),
                bootstrap: launch.bootstrap,
                recoveryRoot: launch.recoveryRoot,
                sourceParent: nil, selection: nil,
                checkpoint: .init(.contention(boundary)))
            XCTAssertEqual(
                try S0HLaunchWire.decode(S0HLaunchWire.encode(value)), value)
        }
        for prefix in UInt64(0)...10 {
            for boundary in S0HCleanupSubBoundary.allCases
                where prefix != 0 || boundary == .beforeMutation {
                let value = S0HChildLaunchV1(
                    schemaVersion: 1, recordKind: "childLaunch",
                    runToken: uuid, role: .cleanupResumer,
                    controlDirectoryIdentity: directory(),
                    bootstrap: launch.bootstrap,
                    recoveryRoot: launch.recoveryRoot,
                    sourceParent: launch.sourceParent,
                    selection: launch.selection,
                    checkpoint: .init(.cleanup(
                        prefix: prefix, subBoundary: boundary)))
                XCTAssertEqual(
                    try S0HLaunchWire.decode(S0HLaunchWire.encode(value)),
                    value)
            }
        }
        try rejectLaunchMutation(bytes, path: ["sourceParent"], value: NSNull())
        try rejectLaunchMutation(bytes, path: ["selection"], value: NSNull())
        try rejectLaunchMutation(bytes, path: ["sourceParent", "fd"], value: 199)
        try rejectLaunchMutation(bytes, path: ["recoveryRoot", "fd"], value: 248)
        try rejectLaunchMutation(bytes, path: ["sourceParent", "fd"], value: 224)
        try rejectLaunchMutation(bytes, path: ["checkpoint", "kind"],
                                 value: "contention")
        try rejectLaunchMutation(bytes, path: ["checkpoint", "boundary"],
                                 value: S0HContentionBoundary.acquireRace.rawValue)
        try rejectLaunchMutation(bytes, path: ["role"], value: "cleanupResumer")

        let cleanup = S0HChildLaunchV1(
            schemaVersion: 1, recordKind: "childLaunch", runToken: uuid,
            role: .cleanupResumer, controlDirectoryIdentity: directory(),
            bootstrap: launch.bootstrap, recoveryRoot: launch.recoveryRoot,
            sourceParent: launch.sourceParent, selection: launch.selection,
            checkpoint: .init(.cleanup(prefix: 1, subBoundary: .beforeMutation)))
        let cleanupBytes = try S0HLaunchWire.encode(cleanup)
        try rejectLaunchMutation(cleanupBytes, path: ["checkpoint", "prefix"],
                                 value: 11)
        let zeroPrefix = try replacing(
            cleanupBytes, path: ["checkpoint", "prefix"], value: 0)
        let invalidZeroPrefix = try replacing(
            zeroPrefix, path: ["checkpoint", "subBoundary"],
            value: S0HCleanupSubBoundary.parentSyncReturned.rawValue)
        XCTAssertThrowsError(try S0HLaunchWire.decode(invalidZeroPrefix))
        try rejectLaunchMutation(cleanupBytes, path: ["role"], value: "contender")

        let contender = S0HChildLaunchV1(
            schemaVersion: 1, recordKind: "childLaunch", runToken: uuid,
            role: .contender, controlDirectoryIdentity: directory(),
            bootstrap: launch.bootstrap, recoveryRoot: launch.recoveryRoot,
            sourceParent: nil, selection: nil,
            checkpoint: .init(.contention(.acquireRace)))
        let contenderBytes = try S0HLaunchWire.encode(contender)
        try rejectLaunchMutation(contenderBytes, path: ["role"], value: "reader")
        try rejectLaunchMutation(contenderBytes, path: ["checkpoint", "boundary"],
                                 value: S0HCreationBoundary.locatorWriteReturned.rawValue)
    }

    private static func regular() -> S0HIdentity {
        .init(device: 1, inode: 2, generation: 3, kind: .regular,
              linkCount: 1, owner: UInt64(geteuid()), group: UInt64(getegid()),
              permissions: 0o600, flags: 0)
    }

    private static func directory() -> S0HIdentity {
        .init(device: 1, inode: 4, generation: 3, kind: .directory,
              linkCount: 2, owner: UInt64(geteuid()), group: UInt64(getegid()),
              permissions: 0o700, flags: 0)
    }

    private static func rejectRecordMutation(_ bytes: Data, path: [String],
                                             value: Any) throws {
        let changed = try replacing(bytes, path: path, value: value)
        XCTAssertThrowsError(try S0HRecordWire.decode(
            S0HVerifiedV1.self, bytes: changed),
            "accepted record mutation at \(path.joined(separator: "."))")
    }

    private static func rejectLaunchMutation(_ bytes: Data, path: [String],
                                             value: Any) throws {
        let changed = try replacing(bytes, path: path, value: value)
        XCTAssertThrowsError(try S0HLaunchWire.decode(changed),
                             "accepted launch mutation at \(path.joined(separator: "."))")
    }

    private static func replacing(_ bytes: Data, path: [String],
                                  value: Any) throws -> Data {
        var object = try XCTUnwrap(
            JSONSerialization.jsonObject(with: bytes) as? [String: Any])
        try replace(&object, path: ArraySlice(path), value: value)
        return canonical(object)
    }

    private static func removing(_ bytes: Data, path: [String]) throws -> Data {
        var object = try XCTUnwrap(
            JSONSerialization.jsonObject(with: bytes) as? [String: Any])
        try remove(&object, path: ArraySlice(path))
        return canonical(object)
    }

    private static func remove(_ object: inout [String: Any],
                               path: ArraySlice<String>) throws {
        guard let first = path.first else { throw S0HError.policy }
        if path.count == 1 { object.removeValue(forKey: first); return }
        var nested = try XCTUnwrap(object[first] as? [String: Any])
        try remove(&nested, path: path.dropFirst())
        object[first] = nested
    }

    private static func allObjectPaths(
        _ object: [String: Any], prefix: [String] = []
    ) -> [[String]] {
        object.keys.sorted().flatMap { key -> [[String]] in
            let path = prefix + [key]
            guard let nested = object[key] as? [String: Any] else {
                return [path]
            }
            return [path] + allObjectPaths(nested, prefix: path)
        }
    }

    private static func allDictionaryPaths(
        _ object: [String: Any], prefix: [String] = []
    ) -> [[String]] {
        [prefix] + object.keys.sorted().flatMap { key -> [[String]] in
            guard let nested = object[key] as? [String: Any] else { return [] }
            return allDictionaryPaths(nested, prefix: prefix + [key])
        }
    }

    private static func insertingUnknown(
        _ bytes: Data, path: [String]
    ) throws -> Data {
        var object = try XCTUnwrap(
            JSONSerialization.jsonObject(with: bytes) as? [String: Any])
        try insertUnknown(&object, path: ArraySlice(path))
        return canonical(object)
    }

    private static func insertUnknown(
        _ object: inout [String: Any], path: ArraySlice<String>
    ) throws {
        guard let first = path.first else {
            object["unknown"] = 1
            return
        }
        var nested = try XCTUnwrap(object[first] as? [String: Any])
        try insertUnknown(&nested, path: path.dropFirst())
        object[first] = nested
    }

    private static func value(in object: [String: Any],
                              path: ArraySlice<String>) throws -> Any {
        guard let first = path.first, let current = object[first] else {
            throw S0HError.policy
        }
        if path.count == 1 { return current }
        return try value(in: try XCTUnwrap(current as? [String: Any]),
                         path: path.dropFirst())
    }

    private static func replace(_ object: inout [String: Any],
                                path: ArraySlice<String>, value: Any) throws {
        guard let first = path.first else { throw S0HError.policy }
        if path.count == 1 { object[first] = value; return }
        var nested = try XCTUnwrap(object[first] as? [String: Any])
        try replace(&nested, path: path.dropFirst(), value: value)
        object[first] = nested
    }

    private static func canonical(_ object: [String: Any]) -> Data {
        // Test dictionaries originate from valid JSON and the mutations above
        // remain JSON-compatible.
        try! JSONSerialization.data(
            withJSONObject: object, options: [.sortedKeys, .withoutEscapingSlashes])
    }
}

private extension Data {
    mutating func s0hAppendBE<T: FixedWidthInteger>(_ value: T) {
        var big = value.bigEndian
        Swift.withUnsafeBytes(of: &big) { append(contentsOf: $0) }
    }
}

private enum S0HRecordWire {
    static func encode<T: Encodable>(_ value: T, maximum: Int = S0HLimits.recordBytes) throws -> Data {
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let bytes = try encoder.encode(value)
        guard bytes.count <= maximum else { throw S0HError.oversized }
        return bytes
    }
    static func decode<T: Codable & Equatable>(_ type: T.Type, bytes: Data,
                                                maximum: Int = S0HLimits.recordBytes) throws -> T {
        guard bytes.count <= maximum else { throw S0HError.oversized }
        var scanner = S0HJSONScanner(bytes); try scanner.validate()
        let value: T
        do { value = try JSONDecoder().decode(T.self, from: bytes) }
        catch { throw S0HError.noncanonical }
        guard try encode(value, maximum: maximum) == bytes else { throw S0HError.noncanonical }
        try validateSemantic(value)
        return value
    }

    static func validateSemantic<T>(_ value: T) throws {
        switch value {
        case let identity as S0HIdentity:
            try validate(identity, expected: nil, singleLink: false)
        case let selection as S0HTrustedSelectionV1: try validate(selection)
        case let locator as S0HLocatorV1: try validate(locator)
        case let intent as S0HIntentV1: try validate(intent)
        case let stageReady as S0HStageReadyV1: try validate(stageReady)
        case let verified as S0HVerifiedV1: try validate(verified)
        default: break
        }
    }

    private static func validate(_ identity: S0HIdentity, expected: S0HKind?,
                                 singleLink: Bool) throws {
        guard identity.owner <= UInt64(UInt32.max),
              identity.group <= UInt64(UInt32.max),
              identity.permissions <= 0o7777,
              expected == nil || identity.kind == expected,
              !singleLink || identity.linkCount == 1 else {
            throw S0HError.noncanonical
        }
    }

    private static func validateUUID(_ value: String) throws {
        guard S0HWireValidation.canonicalUUID(value) else {
            throw S0HError.noncanonical
        }
    }

    private static func validateHash(_ value: String) throws {
        try S0HWireValidation.hash(value)
    }

    private static func validateLeaf(_ value: Data) throws {
        guard !value.isEmpty, value.count <= 255, !value.contains(0),
              !value.contains(UInt8(ascii: "/")), value != Data(".".utf8),
              value != Data("..".utf8) else { throw S0HError.noncanonical }
    }

    private static func validatePath(_ value: Data) throws {
        guard !value.isEmpty, value.count <= 1_024, !value.contains(0),
              let string = String(data: value, encoding: .utf8),
              Data(string.utf8) == value else { throw S0HError.noncanonical }
    }

    private static func validate(_ transaction: S0HTransactionV1) throws {
        try validateUUID(transaction.attemptID)
        try validateUUID(transaction.profileID)
        try validateUUID(transaction.transactionID)
    }

    private static func validate(_ slot: S0HSlotV1) throws {
        try validate(slot.activeIdentity, expected: .directory, singleLink: false)
        try validate(slot.lockIdentity, expected: .regular, singleLink: true)
        try validate(slot.recoveryRootIdentity, expected: .directory, singleLink: false)
        try validateUUID(slot.slotGeneration)
    }

    private static func validate(_ digest: S0HDigestV1, cap: UInt64) throws {
        guard digest.byteCount <= cap else { throw S0HError.oversized }
        try validateHash(digest.sha256)
    }

    private static func validate(_ copy: S0HCopyV1, leaf: String,
                                 cap: UInt64) throws {
        try validate(copy.identity, expected: .regular, singleLink: true)
        guard copy.leaf == leaf else { throw S0HError.noncanonical }
        try validate(copy.payload, cap: cap)
    }

    private static func validate(_ link: S0HRecordLinkV1,
                                 leaf: String) throws {
        try validate(link.identity, expected: .regular, singleLink: true)
        guard link.leaf == leaf else { throw S0HError.noncanonical }
        try validateHash(link.sha256)
    }

    private static func validate(_ locator: S0HLocatorLinkV1) throws {
        try validate(locator.identity, expected: .regular, singleLink: true)
        guard locator.leaf == "locator.v1.json" else {
            throw S0HError.noncanonical
        }
        try validateHash(locator.sha256)
    }

    private static func validate(_ copies: S0HCopiesV1) throws {
        try validate(copies.baseline, leaf: "baseline.bytes",
                     cap: UInt64(S0HLimits.payloadBytes))
        try validate(copies.metadata, leaf: "metadata.bin",
                     cap: UInt64(S0HLimits.metadataBytes))
        try validate(copies.proposal, leaf: "proposal.bytes",
                     cap: UInt64(S0HLimits.payloadBytes))
    }

    private static func validate(_ value: S0HTrustedSelectionV1) throws {
        guard value.schemaVersion == 1,
              value.recordKind == "trustedTransactionSelection" else {
            throw S0HError.noncanonical
        }
        try validate(value.transaction); try validate(value.slot)
        try validate(value.source.originalIdentity, expected: .regular,
                     singleLink: true)
        try validate(value.source.parentIdentity, expected: .directory,
                     singleLink: false)
        try validateLeaf(value.source.rawLeaf)
        try validate(value.replacement.containerIdentity, expected: .directory,
                     singleLink: false)
        try validate(value.replacement.directoryIdentity, expected: .directory,
                     singleLink: false)
        try validatePath(value.replacement.containerPath)
        try validateLeaf(value.replacement.directoryLeaf)
        try validateLeaf(value.replacement.stageLeaf)
        guard value.replacement.directoryLeaf != value.replacement.stageLeaf else {
            throw S0HError.noncanonical
        }
    }

    private static func validate(_ value: S0HLocatorV1) throws {
        guard value.schemaVersion == 1,
              value.recordKind == "replacementLocator" else {
            throw S0HError.noncanonical
        }
        try validate(value.transaction); try validate(value.slot)
        try validate(value.source.parentIdentity, expected: .directory,
                     singleLink: false)
        try validateLeaf(value.source.rawLeaf)
        try validate(value.replacement.containerIdentity, expected: .directory,
                     singleLink: false)
        try validate(value.replacement.directoryIdentity, expected: .directory,
                     singleLink: false)
        try validatePath(value.replacement.containerPath)
        try validateLeaf(value.replacement.directoryLeaf)
        try validateLeaf(value.replacement.stageLeaf)
        guard value.replacement.directoryLeaf != value.replacement.stageLeaf else {
            throw S0HError.noncanonical
        }
    }

    private static func validate(_ value: S0HRecordReplacementV1) throws {
        try validate(value.containerIdentity, expected: .directory,
                     singleLink: false)
        try validate(value.directoryIdentity, expected: .directory,
                     singleLink: false)
        try validatePath(value.containerPath)
        try validateLeaf(value.directoryLeaf); try validateLeaf(value.stageLeaf)
        guard value.directoryLeaf != value.stageLeaf else {
            throw S0HError.noncanonical
        }
        try validate(value.locator)
    }

    private static func validate(_ value: S0HIntentV1) throws {
        guard value.schemaVersion == 1, value.recordKind == "intent",
              value.mutationRisk == "mayFollowOrHaveOccurred" else {
            throw S0HError.noncanonical
        }
        try validate(value.transaction); try validate(value.slot)
        try validate(value.copies)
        try validate(value.source.baseline, cap: UInt64(S0HLimits.payloadBytes))
        try validate(value.source.metadata, cap: UInt64(S0HLimits.metadataBytes))
        try validate(value.source.originalIdentity, expected: .regular,
                     singleLink: true)
        try validate(value.source.parentIdentity, expected: .directory,
                     singleLink: false)
        try validateLeaf(value.source.rawLeaf)
        try validate(value.replacement)
    }

    private static func validate(_ value: S0HStageReadyV1) throws {
        guard value.schemaVersion == 1, value.recordKind == "stageReady",
              value.syncEvidence == .allTrue else { throw S0HError.noncanonical }
        try validate(value.transaction); try validate(value.slot)
        try validate(value.recordLinks.intent, leaf: "intent.v1.json")
        try validate(value.source.originalIdentity, expected: .regular,
                     singleLink: true)
        try validate(value.source.parentIdentity, expected: .directory,
                     singleLink: false)
        try validateLeaf(value.source.rawLeaf)
        try validate(value.replacement)
        try validate(value.stage.identity, expected: .regular, singleLink: true)
        try validate(value.stage.metadata, cap: UInt64(S0HLimits.metadataBytes))
        try validate(value.stage.payload, cap: UInt64(S0HLimits.payloadBytes))
    }

    private static func validate(_ value: S0HVerifiedV1) throws {
        guard value.schemaVersion == 1, value.recordKind == "verified",
              value.cleanupPolicyVersion == 1,
              value.syncEvidence == .allTrue else { throw S0HError.noncanonical }
        try validate(value.transaction); try validate(value.slot)
        try validate(value.copies)
        try validate(value.recordLinks.intent, leaf: "intent.v1.json")
        try validate(value.recordLinks.stageReady, leaf: "stage-ready.v1.json")
        for endpoint in [value.source.committed, value.source.original] {
            try validate(endpoint.identity, expected: .regular, singleLink: true)
            try validate(endpoint.metadata, cap: UInt64(S0HLimits.metadataBytes))
            try validate(endpoint.payload, cap: UInt64(S0HLimits.payloadBytes))
        }
        try validate(value.source.parentIdentity, expected: .directory,
                     singleLink: false)
        try validateLeaf(value.source.rawLeaf)
        try validate(value.replacement.containerIdentity, expected: .directory,
                     singleLink: false)
        try validate(value.replacement.directoryIdentity, expected: .directory,
                     singleLink: false)
        try validatePath(value.replacement.containerPath)
        try validateLeaf(value.replacement.directoryLeaf)
        try validate(value.replacement.locator)
        try validate(value.replacement.stage.identity, expected: .regular,
                     singleLink: true)
        try validateLeaf(value.replacement.stage.leaf)
        try validate(value.replacement.stage.metadata,
                     cap: UInt64(S0HLimits.metadataBytes))
        try validate(value.replacement.stage.payload,
                     cap: UInt64(S0HLimits.payloadBytes))
    }
}

private struct S0HJSONScanner {
    private let bytes: [UInt8]
    private var index = 0
    private let maximumDepth = 16
    init(_ data: Data) { bytes = Array(data) }
    mutating func validate() throws {
        guard !bytes.isEmpty else { throw S0HError.noncanonical }
        try value(depth: 0)
        guard index == bytes.count else { throw S0HError.noncanonical }
    }
    private mutating func value(depth: Int) throws {
        guard index < bytes.count else { throw S0HError.noncanonical }
        switch bytes[index] {
        case 123: guard depth < maximumDepth else { throw S0HError.noncanonical }; try object(depth: depth + 1)
        case 91: guard depth < maximumDepth else { throw S0HError.noncanonical }; try array(depth: depth + 1)
        case 34: _ = try string()
        case 116: try literal("true")
        case 102: try literal("false")
        case 110: try literal("null")
        case 48...57: try unsignedInteger()
        default: throw S0HError.noncanonical
        }
    }
    private mutating func object(depth: Int) throws {
        index += 1
        if consume(125) { return }
        var keys = Set<String>()
        while true {
            let token = try string()
            guard let key = try JSONSerialization.jsonObject(
                with: Data(bytes[token]), options: .fragmentsAllowed) as? String,
                keys.count < 64, keys.insert(key).inserted, consume(58) else {
                throw S0HError.noncanonical
            }
            try value(depth: depth)
            if consume(125) { return }
            guard consume(44) else { throw S0HError.noncanonical }
        }
    }
    private mutating func array(depth: Int) throws {
        index += 1
        if consume(93) { return }
        while true {
            try value(depth: depth)
            if consume(93) { return }
            guard consume(44) else { throw S0HError.noncanonical }
        }
    }
    private mutating func string() throws -> Range<Int> {
        let start = index
        guard consume(34) else { throw S0HError.noncanonical }
        while index < bytes.count {
            let byte = bytes[index]; index += 1
            if byte == 34 { return start..<index }
            guard byte >= 32 else { throw S0HError.noncanonical }
            if byte == 92 {
                guard index < bytes.count else { throw S0HError.noncanonical }
                let escaped = bytes[index]; index += 1
                if escaped == 117 {
                    guard index + 4 <= bytes.count,
                          bytes[index..<(index + 4)].allSatisfy({
                              (48...57).contains($0) || (65...70).contains($0) || (97...102).contains($0)
                          }) else { throw S0HError.noncanonical }
                    index += 4
                } else if ![34, 47, 92, 98, 102, 110, 114, 116].contains(escaped) {
                    throw S0HError.noncanonical
                }
            }
        }
        throw S0HError.noncanonical
    }
    private mutating func unsignedInteger() throws {
        let start = index
        if bytes[index] == 48 {
            index += 1
            guard index == bytes.count || !(48...57).contains(bytes[index]) else { throw S0HError.noncanonical }
        } else {
            while index < bytes.count, (48...57).contains(bytes[index]) { index += 1 }
        }
        guard index > start else { throw S0HError.noncanonical }
    }
    private mutating func literal(_ value: String) throws {
        let literal = Array(value.utf8)
        guard index + literal.count <= bytes.count,
              Array(bytes[index..<(index + literal.count)]) == literal else {
            throw S0HError.noncanonical
        }
        index += literal.count
    }
    private mutating func consume(_ byte: UInt8) -> Bool {
        guard index < bytes.count, bytes[index] == byte else { return false }
        index += 1; return true
    }
}

private struct S0HAdmissionRaceSelector: Codable, Equatable {
    let schemaVersion: Int
    let recordKind: String
    let runToken: String
    let transactionID: String
    let attemptID: String
    let operationGeneration: UInt64
    let scenario: S0HScenario
    let endpoint: S0HEndpoint
    let objectKind: S0HObjectKind
    let adversaryWireParentDevice: UInt64?
    let adversaryWireParentFileID: UInt64?
    let adversaryWireDevice: UInt64?
    let adversaryWireFileID: UInt64?
    let adversaryWireSHA256: String?

    static let maximumVector = Self(
        schemaVersion: 1, recordKind: "admissionRace",
        runToken: "ffffffff-ffff-ffff-ffff-ffffffffffff",
        transactionID: "ffffffff-ffff-ffff-ffff-ffffffffffff",
        attemptID: "ffffffff-ffff-ffff-ffff-ffffffffffff",
        operationGeneration: .max, scenario: .lateSourceDirectory,
        endpoint: .source, objectKind: .directory,
        adversaryWireParentDevice: .max, adversaryWireParentFileID: .max,
        adversaryWireDevice: .max, adversaryWireFileID: .max,
        adversaryWireSHA256: String(repeating: "f", count: 64))

    static var validProduct: [Self] {
        S0HScenario.allCases.map { scenario in
            let late = scenario.endpoint != .none
            return .init(schemaVersion: 1, recordKind: "admissionRace",
                         runToken: "11111111-1111-1111-1111-111111111111",
                         transactionID: "22222222-2222-2222-2222-222222222222",
                         attemptID: "33333333-3333-3333-3333-333333333333",
                         operationGeneration: 1, scenario: scenario,
                         endpoint: scenario.endpoint, objectKind: scenario.objectKind,
                         adversaryWireParentDevice: late ? 1 : nil,
                         adversaryWireParentFileID: late ? 2 : nil,
                         adversaryWireDevice: late ? 3 : nil,
                         adversaryWireFileID: late ? 4 : nil,
                         adversaryWireSHA256: late ? String(repeating: "a", count: 64) : nil)
        }
    }

    func validate() throws {
        guard schemaVersion == 1, recordKind == "admissionRace",
              S0HWireValidation.canonicalUUID(runToken),
              S0HWireValidation.canonicalUUID(transactionID),
              S0HWireValidation.canonicalUUID(attemptID),
              endpoint == scenario.endpoint, objectKind == scenario.objectKind else {
            throw S0HError.noncanonical
        }
        let values: [Any?] = [adversaryWireParentDevice, adversaryWireParentFileID,
                              adversaryWireDevice, adversaryWireFileID, adversaryWireSHA256]
        let late = endpoint != .none
        guard values.allSatisfy({ ($0 != nil) == late }) else { throw S0HError.noncanonical }
        if let hash = adversaryWireSHA256 { try S0HWireValidation.hash(hash) }
    }
}

private struct S0HRaceAdversaryWire: Codable, Equatable {
    let adversaryExpectedByteCount: UInt64
    let adversaryExpectedDevice: UInt64
    let adversaryExpectedFileID: UInt64
    let adversaryExpectedKind: String
    let adversaryExpectedLinkCount: UInt64
    let adversaryExpectedLinkTargetHex: String?
    let adversaryExpectedMode: UInt32
    let adversaryExpectedOwner: UInt32
    let adversaryExpectedSHA256: String?
    let adversaryExpectedSentinelDevice: UInt64?
    let adversaryExpectedSentinelFileID: UInt64?
    let adversaryExpectedSentinelLeafHex: String?
    let adversaryLeafHex: String
    let adversaryParentDevice: UInt64
    let adversaryParentFD: Int
    let adversaryParentFileID: UInt64
    let attemptID: String
    let controlMarkerDevice: UInt64
    let controlMarkerFileID: UInt64
    let controlParentDevice: UInt64
    let controlParentFileID: UInt64
    let endpoint: String
    let eventPipeDevice: UInt64
    let eventPipeFileID: UInt64
    let eventWriteFD: Int
    let objectKind: String
    let operationGeneration: UInt64
    let recordKind: String
    let releasePipeDevice: UInt64
    let releasePipeFileID: UInt64
    let releaseReadFD: Int
    let replacementParentDevice: UInt64
    let replacementParentFD: Int
    let replacementParentFileID: UInt64
    let runToken: String
    let scenario: String
    let schemaVersion: Int
    let sourceExpectedByteCount: UInt64
    let sourceExpectedDevice: UInt64
    let sourceExpectedFileID: UInt64
    let sourceExpectedKind: String
    let sourceExpectedLinkCount: UInt64
    let sourceExpectedMode: UInt32
    let sourceExpectedOwner: UInt32
    let sourceExpectedSHA256: String
    let sourceLeafHex: String
    let sourceParentDevice: UInt64
    let sourceParentFD: Int
    let sourceParentFileID: UInt64
    let stageExpectedByteCount: UInt64
    let stageExpectedDevice: UInt64
    let stageExpectedFileID: UInt64
    let stageExpectedKind: String
    let stageExpectedLinkCount: UInt64
    let stageExpectedMode: UInt32
    let stageExpectedOwner: UInt32
    let stageExpectedSHA256: String
    let stageLeafHex: String
    let transactionID: String

    static let maximumVector: Self = {
        let leaf = String(repeating: "ff", count: 255)
        let hash = String(repeating: "f", count: 64)
        let uuid = "ffffffff-ffff-ffff-ffff-ffffffffffff"
        return .init(
            adversaryExpectedByteCount: .max, adversaryExpectedDevice: .max,
            adversaryExpectedFileID: .max, adversaryExpectedKind: "symlink",
            adversaryExpectedLinkCount: .max,
            adversaryExpectedLinkTargetHex: String(repeating: "ff", count: 255),
            adversaryExpectedMode: .max, adversaryExpectedOwner: .max,
            adversaryExpectedSHA256: nil, adversaryExpectedSentinelDevice: nil,
            adversaryExpectedSentinelFileID: nil, adversaryExpectedSentinelLeafHex: nil,
            adversaryLeafHex: leaf, adversaryParentDevice: .max, adversaryParentFD: 271,
            adversaryParentFileID: .max, attemptID: uuid, controlMarkerDevice: .max,
            controlMarkerFileID: .max, controlParentDevice: .max, controlParentFileID: .max,
            endpoint: "source", eventPipeDevice: .max, eventPipeFileID: .max,
            eventWriteFD: 248, objectKind: "symlink", operationGeneration: .max,
            recordKind: "raceAdversary", releasePipeDevice: .max, releasePipeFileID: .max,
            releaseReadFD: 249, replacementParentDevice: .max, replacementParentFD: 263,
            replacementParentFileID: .max, runToken: uuid, scenario: "lateSourceSymlink",
            schemaVersion: 1, sourceExpectedByteCount: .max, sourceExpectedDevice: .max,
            sourceExpectedFileID: .max, sourceExpectedKind: "regular",
            sourceExpectedLinkCount: .max, sourceExpectedMode: .max,
            sourceExpectedOwner: .max, sourceExpectedSHA256: hash,
            sourceLeafHex: leaf, sourceParentDevice: .max, sourceParentFD: 223,
            sourceParentFileID: .max, stageExpectedByteCount: .max,
            stageExpectedDevice: .max, stageExpectedFileID: .max,
            stageExpectedKind: "regular", stageExpectedLinkCount: .max,
            stageExpectedMode: .max, stageExpectedOwner: .max,
            stageExpectedSHA256: hash, stageLeafHex: leaf, transactionID: uuid)
    }()

    static let validRegularVector = validVector(for: .lateSourceRegular)
    static var validProduct: [Self] {
        S0HScenario.allCases.filter { $0.endpoint != .none }.map(validVector)
    }

    static func validVector(for scenario: S0HScenario) -> Self {
        precondition(scenario.endpoint != .none)
        let expectedKind: String
        let expectedByteCount: UInt64
        let expectedLinkCount: UInt64
        let expectedMode: UInt32
        let linkTarget: String?
        let sha256: String?
        let sentinelDevice: UInt64?
        let sentinelFileID: UInt64?
        let sentinelLeaf: String?
        switch scenario.objectKind {
        case .regular:
            expectedKind = "regular"; expectedByteCount = 1
            expectedLinkCount = 1; expectedMode = 0o600
            linkTarget = nil; sha256 = String(repeating: "a", count: 64)
            sentinelDevice = nil; sentinelFileID = nil; sentinelLeaf = nil
        case .symlink:
            expectedKind = "symlink"; expectedByteCount = 1
            expectedLinkCount = 1; expectedMode = 0o777
            linkTarget = "74"; sha256 = nil
            sentinelDevice = nil; sentinelFileID = nil; sentinelLeaf = nil
        case .directory:
            expectedKind = "directory"; expectedByteCount = 0
            expectedLinkCount = 2; expectedMode = 0o700
            linkTarget = nil; sha256 = nil
            sentinelDevice = 12; sentinelFileID = 13
            sentinelLeaf = "73656e74696e656c"
        case .none:
            preconditionFailure("non-late scenarios have no adversary wire")
        }
        return .init(
            adversaryExpectedByteCount: expectedByteCount, adversaryExpectedDevice: 1,
            adversaryExpectedFileID: 2, adversaryExpectedKind: expectedKind,
            adversaryExpectedLinkCount: expectedLinkCount,
            adversaryExpectedLinkTargetHex: linkTarget,
            adversaryExpectedMode: expectedMode, adversaryExpectedOwner: UInt32(geteuid()),
            adversaryExpectedSHA256: sha256,
            adversaryExpectedSentinelDevice: sentinelDevice,
            adversaryExpectedSentinelFileID: sentinelFileID,
            adversaryExpectedSentinelLeafHex: sentinelLeaf, adversaryLeafHex: "61",
            adversaryParentDevice: 1, adversaryParentFD: 264, adversaryParentFileID: 3,
            attemptID: "33333333-3333-3333-3333-333333333333",
            controlMarkerDevice: 1, controlMarkerFileID: 4,
            controlParentDevice: 1, controlParentFileID: 5,
            endpoint: scenario.endpoint.rawValue, eventPipeDevice: 1,
            eventPipeFileID: 6, eventWriteFD: 248,
            objectKind: scenario.objectKind.rawValue, operationGeneration: 1,
            recordKind: "raceAdversary", releasePipeDevice: 1,
            releasePipeFileID: 7, releaseReadFD: 249,
            replacementParentDevice: 1, replacementParentFD: 250,
            replacementParentFileID: 8,
            runToken: "11111111-1111-1111-1111-111111111111",
            scenario: scenario.rawValue, schemaVersion: 1,
            sourceExpectedByteCount: 1, sourceExpectedDevice: 1,
            sourceExpectedFileID: 9, sourceExpectedKind: "regular",
            sourceExpectedLinkCount: 1, sourceExpectedMode: 0o644,
            sourceExpectedOwner: UInt32(geteuid()),
            sourceExpectedSHA256: String(repeating: "b", count: 64),
            sourceLeafHex: "62", sourceParentDevice: 1, sourceParentFD: 200,
            sourceParentFileID: 10, stageExpectedByteCount: 1,
            stageExpectedDevice: 1, stageExpectedFileID: 11,
            stageExpectedKind: "regular", stageExpectedLinkCount: 1,
            stageExpectedMode: 0o644, stageExpectedOwner: UInt32(geteuid()),
            stageExpectedSHA256: String(repeating: "c", count: 64),
            stageLeafHex: "63", transactionID: "22222222-2222-2222-2222-222222222222")
    }

    func validate() throws {
        guard schemaVersion == 1, recordKind == "raceAdversary",
              (200...223).contains(sourceParentFD), eventWriteFD == 248,
              releaseReadFD == 249, (250...263).contains(replacementParentFD),
              (264...271).contains(adversaryParentFD),
              sourceExpectedKind == "regular", stageExpectedKind == "regular",
              sourceExpectedLinkCount == 1, stageExpectedLinkCount == 1,
              sourceExpectedByteCount <= UInt64(S0HLimits.payloadBytes),
              stageExpectedByteCount <= UInt64(S0HLimits.payloadBytes),
              S0HWireValidation.supportedMode(sourceExpectedMode),
              S0HWireValidation.supportedMode(stageExpectedMode),
              S0HWireValidation.supportedMode(adversaryExpectedMode),
              sourceExpectedOwner == UInt32(geteuid()),
              stageExpectedOwner == UInt32(geteuid()),
              adversaryExpectedOwner == UInt32(geteuid()),
              adversaryExpectedLinkCount > 0,
              S0HWireValidation.canonicalUUID(runToken),
              S0HWireValidation.canonicalUUID(transactionID),
              S0HWireValidation.canonicalUUID(attemptID),
              let scenarioValue = S0HScenario(rawValue: scenario),
              scenarioValue.endpoint.rawValue == endpoint,
              scenarioValue.objectKind.rawValue == objectKind else { throw S0HError.noncanonical }
        try S0HWireValidation.hash(sourceExpectedSHA256)
        try S0HWireValidation.hash(stageExpectedSHA256)
        for leaf in [sourceLeafHex, stageLeafHex, adversaryLeafHex] {
            try S0HWireValidation.leafHex(leaf)
        }
        switch scenarioValue.objectKind {
        case .regular:
            guard adversaryExpectedKind == "regular", adversaryExpectedLinkCount == 1,
                  adversaryExpectedByteCount <= UInt64(S0HLimits.payloadBytes),
                  let sha = adversaryExpectedSHA256,
                  adversaryExpectedLinkTargetHex == nil,
                  adversaryExpectedSentinelDevice == nil,
                  adversaryExpectedSentinelFileID == nil,
                  adversaryExpectedSentinelLeafHex == nil else { throw S0HError.noncanonical }
            try S0HWireValidation.hash(sha)
        case .symlink:
            guard adversaryExpectedKind == "symlink",
                  adversaryExpectedByteCount > 0, adversaryExpectedByteCount <= 255,
                  let target = adversaryExpectedLinkTargetHex,
                  target.count.isMultiple(of: 2), target.count <= 510,
                  adversaryExpectedByteCount == UInt64(target.count / 2),
                  S0HWireValidation.lowerHex(target),
                  adversaryExpectedSHA256 == nil,
                  adversaryExpectedSentinelDevice == nil,
                  adversaryExpectedSentinelFileID == nil,
                  adversaryExpectedSentinelLeafHex == nil else { throw S0HError.noncanonical }
        case .directory:
            guard adversaryExpectedKind == "directory", adversaryExpectedByteCount == 0,
                  adversaryExpectedSHA256 == nil, adversaryExpectedLinkTargetHex == nil,
                  adversaryExpectedSentinelDevice != nil,
                  adversaryExpectedSentinelFileID != nil,
                  adversaryExpectedSentinelLeafHex == "73656e74696e656c" else {
                throw S0HError.noncanonical
            }
        case .none: throw S0HError.noncanonical
        }
    }
}

private enum S0HWireValidation {
    static func canonicalUUID(_ value: String) -> Bool {
        guard let uuid = UUID(uuidString: value) else { return false }
        return uuid.uuidString.lowercased() == value
    }
    static func lowerHex(_ value: String) -> Bool {
        !value.isEmpty && value == value.lowercased()
            && value.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) })
    }
    static func hash(_ value: String) throws {
        guard value.utf8.count == 64, lowerHex(value) else { throw S0HError.noncanonical }
    }
    static func supportedMode(_ value: UInt32) -> Bool { value & ~UInt32(0o777) == 0 }
    static func leafHex(_ value: String) throws {
        guard value.count >= 2, value.count <= 510, value.count.isMultiple(of: 2),
              lowerHex(value), let data = Data(hex: value), !data.contains(0),
              !data.contains(UInt8(ascii: "/")), data != Data(".".utf8),
              data != Data("..".utf8) else { throw S0HError.noncanonical }
    }
}

private enum S0HRaceBinding {
    static func validateSelectorEnvelope(
        actualControl: S0HIdentity,
        expectedControl: S0HIdentity,
        markerBefore: S0HIdentity,
        expectedMarker: S0HIdentity,
        markerAfter: S0HIdentity,
        bytes: Data,
        expectedSHA256: String
    ) throws {
        try S0HWireValidation.hash(expectedSHA256)
        guard actualControl.matches(expectedControl),
              actualControl.kind == .directory,
              actualControl.owner == UInt64(geteuid()),
              actualControl.permissions == 0o700,
              actualControl.flags == 0,
              markerBefore == expectedMarker, markerAfter == markerBefore,
              markerBefore.kind == .regular, markerBefore.linkCount == 1,
              markerBefore.owner == UInt64(geteuid()),
              markerBefore.permissions == 0o600, markerBefore.flags == 0,
              S0HFS.hash(bytes) == expectedSHA256 else {
            throw S0HError.descriptorMismatch
        }
    }

    static func validateSelectorReplay(
        _ selector: S0HAdmissionRaceSelector,
        expectedRunToken: String,
        control: S0HIdentity
    ) throws {
        guard selector.endpoint != .none,
              S0HWireValidation.canonicalUUID(expectedRunToken),
              selector.runToken == expectedRunToken,
              selector.adversaryWireParentDevice == control.device,
              selector.adversaryWireParentFileID == control.inode else {
            throw S0HError.stale
        }
    }

    static func validateAdversaryEnvelope(
        selector: S0HAdmissionRaceSelector,
        wireIdentityBefore: S0HIdentity,
        wireIdentityAfter: S0HIdentity,
        wireBytes: Data,
        wire: S0HRaceAdversaryWire,
        control: S0HIdentity,
        marker: S0HIdentity
    ) throws {
        guard wireIdentityAfter == wireIdentityBefore,
              wireIdentityBefore.kind == .regular,
              wireIdentityBefore.linkCount == 1,
              wireIdentityBefore.owner == UInt64(geteuid()),
              wireIdentityBefore.permissions == 0o600,
              wireIdentityBefore.flags == 0,
              selector.adversaryWireDevice == wireIdentityBefore.device,
              selector.adversaryWireFileID == wireIdentityBefore.inode,
              selector.adversaryWireSHA256 == S0HFS.hash(wireBytes),
              wire.runToken == selector.runToken,
              wire.transactionID == selector.transactionID,
              wire.attemptID == selector.attemptID,
              wire.operationGeneration == selector.operationGeneration,
              wire.scenario == selector.scenario.rawValue,
              wire.endpoint == selector.endpoint.rawValue,
              wire.objectKind == selector.objectKind.rawValue,
              wire.controlMarkerDevice == marker.device,
              wire.controlMarkerFileID == marker.inode,
              wire.controlParentDevice == control.device,
              wire.controlParentFileID == control.inode else {
            throw S0HError.stale
        }
    }
}

private enum S0HRaceWire {
    private static let selectorKeys: Set<String> = [
        "schemaVersion", "recordKind", "runToken", "transactionID", "attemptID",
        "operationGeneration", "scenario", "endpoint", "objectKind",
        "adversaryWireParentDevice", "adversaryWireParentFileID",
        "adversaryWireDevice", "adversaryWireFileID", "adversaryWireSHA256",
    ]
    private static let adversaryKeys: Set<String> = [
        "adversaryExpectedByteCount", "adversaryExpectedDevice", "adversaryExpectedFileID",
        "adversaryExpectedKind", "adversaryExpectedLinkCount", "adversaryExpectedLinkTargetHex",
        "adversaryExpectedMode", "adversaryExpectedOwner", "adversaryExpectedSHA256",
        "adversaryExpectedSentinelDevice", "adversaryExpectedSentinelFileID",
        "adversaryExpectedSentinelLeafHex", "adversaryLeafHex", "adversaryParentDevice",
        "adversaryParentFD", "adversaryParentFileID", "attemptID", "controlMarkerDevice",
        "controlMarkerFileID", "controlParentDevice", "controlParentFileID", "endpoint",
        "eventPipeDevice", "eventPipeFileID", "eventWriteFD", "objectKind",
        "operationGeneration", "recordKind", "releasePipeDevice", "releasePipeFileID",
        "releaseReadFD", "replacementParentDevice", "replacementParentFD",
        "replacementParentFileID", "runToken", "scenario", "schemaVersion",
        "sourceExpectedByteCount", "sourceExpectedDevice", "sourceExpectedFileID",
        "sourceExpectedKind", "sourceExpectedLinkCount", "sourceExpectedMode",
        "sourceExpectedOwner", "sourceExpectedSHA256", "sourceLeafHex",
        "sourceParentDevice", "sourceParentFD", "sourceParentFileID",
        "stageExpectedByteCount", "stageExpectedDevice", "stageExpectedFileID",
        "stageExpectedKind", "stageExpectedLinkCount", "stageExpectedMode",
        "stageExpectedOwner", "stageExpectedSHA256", "stageLeafHex", "transactionID",
    ]
    private static let optionalSelector = ["adversaryWireParentDevice", "adversaryWireParentFileID",
                                           "adversaryWireDevice", "adversaryWireFileID",
                                           "adversaryWireSHA256"]
    private static let optionalAdversary = ["adversaryExpectedLinkTargetHex", "adversaryExpectedSHA256",
                                            "adversaryExpectedSentinelDevice", "adversaryExpectedSentinelFileID",
                                            "adversaryExpectedSentinelLeafHex"]

    static func encodeSelector(_ value: S0HAdmissionRaceSelector) throws -> Data {
        try value.validate()
        let bytes = try encodeWithNulls(value, optional: optionalSelector)
        guard bytes.count <= S0HLimits.selectorBytes else { throw S0HError.oversized }
        return bytes
    }
    static func decodeSelector(_ bytes: Data) throws -> S0HAdmissionRaceSelector {
        guard bytes.count <= S0HLimits.selectorBytes else { throw S0HError.oversized }
        try validateTopLevel(bytes, keys: selectorKeys)
        let value: S0HAdmissionRaceSelector
        do { value = try JSONDecoder().decode(S0HAdmissionRaceSelector.self, from: bytes) }
        catch { throw S0HError.noncanonical }
        try value.validate()
        guard try encodeSelector(value) == bytes else { throw S0HError.noncanonical }
        return value
    }
    static func encodeAdversary(_ value: S0HRaceAdversaryWire) throws -> Data {
        try value.validate()
        return try encodeAdversaryLexical(value)
    }
    static func encodeAdversaryLexical(_ value: S0HRaceAdversaryWire) throws -> Data {
        let bytes = try encodeWithNulls(value, optional: optionalAdversary)
        guard bytes.count <= S0HLimits.adversaryWireBytes else { throw S0HError.oversized }
        return bytes
    }
    static func decodeAdversary(_ bytes: Data) throws -> S0HRaceAdversaryWire {
        guard bytes.count <= S0HLimits.adversaryWireBytes else { throw S0HError.oversized }
        try validateTopLevel(bytes, keys: adversaryKeys)
        let value: S0HRaceAdversaryWire
        do { value = try JSONDecoder().decode(S0HRaceAdversaryWire.self, from: bytes) }
        catch { throw S0HError.noncanonical }
        try value.validate()
        guard try encodeAdversary(value) == bytes else { throw S0HError.noncanonical }
        return value
    }

    private static func encodeWithNulls<T: Encodable>(_ value: T, optional: [String]) throws -> Data {
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let encoded = try encoder.encode(value)
        guard var object = try JSONSerialization.jsonObject(with: encoded) as? [String: Any] else {
            throw S0HError.noncanonical
        }
        for key in optional where object[key] == nil { object[key] = NSNull() }
        return try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys, .withoutEscapingSlashes])
    }
    private static func validateTopLevel(_ bytes: Data, keys: Set<String>) throws {
        var scanner = S0HJSONScanner(bytes); try scanner.validate()
        guard let object = try JSONSerialization.jsonObject(with: bytes) as? [String: Any],
              Set(object.keys) == keys else { throw S0HError.noncanonical }
    }
}

private enum S0HSchemaProbe {
    static func exercise() throws {
        let selectorMaximum = try S0HRaceWire.encodeSelector(.maximumVector)
        XCTAssertEqual(selectorMaximum.count, S0HLimits.selectorBytes)
        XCTAssertEqual(try S0HRaceWire.decodeSelector(selectorMaximum), .maximumVector)
        XCTAssertThrowsError(try S0HRaceWire.decodeSelector(selectorMaximum + Data([0])))
        XCTAssertEqual(S0HAdmissionRaceSelector.validProduct.count, 9)
        for value in S0HAdmissionRaceSelector.validProduct {
            let bytes = try S0HRaceWire.encodeSelector(value)
            XCTAssertEqual(try S0HRaceWire.decodeSelector(bytes), value)
            try assertEveryRemovedKeyRejects(bytes, selector: true)
            try assertEveryWrongTypeRejects(bytes, selector: true)
            let object = try jsonObject(bytes)
            XCTAssertEqual(object.count, 14)
            for endpoint in S0HEndpoint.allCases where endpoint != value.endpoint {
                try assertSelectorMutationRejects(bytes, key: "endpoint", value: endpoint.rawValue)
            }
            for kind in S0HObjectKind.allCases where kind != value.objectKind {
                try assertSelectorMutationRejects(bytes, key: "objectKind", value: kind.rawValue)
            }
        }
        let nonLate = try S0HRaceWire.encodeSelector(
            try XCTUnwrap(S0HAdmissionRaceSelector.validProduct.first(where: { $0.endpoint == .none })))
        try assertSelectorMutationRejects(nonLate, key: "adversaryWireDevice", value: 1)
        let lateSelector = try S0HRaceWire.encodeSelector(
            try XCTUnwrap(S0HAdmissionRaceSelector.validProduct.first(where: { $0.endpoint != .none })))
        try assertSelectorMutationRejects(lateSelector, key: "adversaryWireDevice", value: NSNull())
        for uuidKey in ["runToken", "transactionID", "attemptID"] {
            try assertSelectorMutationRejects(lateSelector, key: uuidKey,
                                              value: "AAAAAAAA-AAAA-AAAA-AAAA-AAAAAAAAAAAA")
            try assertSelectorMutationRejects(lateSelector, key: uuidKey, value: "not-a-uuid")
        }
        try assertSelectorMutationRejects(lateSelector, key: "adversaryWireSHA256",
                                          value: String(repeating: "A", count: 64))
        for number in ["01", "1.0", "1e0", "-1", "18446744073709551616"] {
            XCTAssertThrowsError(try S0HRaceWire.decodeSelector(
                replacing(lateSelector, "\"operationGeneration\":1", with: "\"operationGeneration\":\(number)")))
        }

        let adversaryMaximum = try S0HRaceWire.encodeAdversaryLexical(.maximumVector)
        XCTAssertEqual(adversaryMaximum.count, S0HLimits.adversaryWireBytes)
        XCTAssertThrowsError(try S0HRaceWire.decodeAdversary(adversaryMaximum))
        XCTAssertThrowsError(try S0HRaceWire.decodeAdversary(adversaryMaximum + Data([0])))
        XCTAssertEqual(S0HRaceAdversaryWire.validProduct.count, 6)
        for value in S0HRaceAdversaryWire.validProduct {
            let bytes = try S0HRaceWire.encodeAdversary(value)
            XCTAssertEqual(try S0HRaceWire.decodeAdversary(bytes), value)
            try assertEveryRemovedKeyRejects(bytes, selector: false)
            try assertEveryWrongTypeRejects(bytes, selector: false)
            XCTAssertEqual(try jsonObject(bytes).count, 59)
            for endpoint in [S0HEndpoint.source, .stage] where endpoint.rawValue != value.endpoint {
                try assertAdversaryMutationRejects(bytes, key: "endpoint", value: endpoint.rawValue)
            }
            for kind in [S0HObjectKind.regular, .symlink, .directory]
                where kind.rawValue != value.objectKind {
                try assertAdversaryMutationRejects(bytes, key: "objectKind", value: kind.rawValue)
            }
        }
        let valid = S0HRaceAdversaryWire.validRegularVector
        let validBytes = try S0HRaceWire.encodeAdversary(valid)
        let duplicate = Data(validBytes.dropLast()) + Data(",\"schemaVersion\":1}".utf8)
        XCTAssertThrowsError(try S0HRaceWire.decodeAdversary(duplicate))
        var object = try jsonObject(validBytes)
        object["unknown"] = 1
        let unknown = try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
        XCTAssertThrowsError(try S0HRaceWire.decodeAdversary(unknown))

        for (key, values) in [
            ("sourceParentFD", [199, 224]), ("eventWriteFD", [247, 249]),
            ("releaseReadFD", [248, 250]), ("replacementParentFD", [249, 264]),
            ("adversaryParentFD", [263, 272]),
        ] {
            for value in values { try assertAdversaryMutationRejects(validBytes, key: key, value: value) }
        }
        for key in ["sourceExpectedLinkCount", "stageExpectedLinkCount"] {
            for value in [0, 2] { try assertAdversaryMutationRejects(validBytes, key: key, value: value) }
        }
        try assertAdversaryMutationRejects(validBytes, key: "adversaryExpectedLinkCount", value: 2)
        for key in ["sourceExpectedMode", "stageExpectedMode", "adversaryExpectedMode"] {
            try assertAdversaryMutationRejects(validBytes, key: key, value: 0o1000)
        }
        let foreignOwner = geteuid() == 0 ? 1 : 0
        for key in ["sourceExpectedOwner", "stageExpectedOwner", "adversaryExpectedOwner"] {
            try assertAdversaryMutationRejects(validBytes, key: key, value: foreignOwner)
        }
        for key in ["sourceExpectedByteCount", "stageExpectedByteCount", "adversaryExpectedByteCount"] {
            try assertAdversaryMutationRejects(
                validBytes, key: key, value: UInt64(S0HLimits.payloadBytes) + 1)
        }
        for key in ["sourceExpectedSHA256", "stageExpectedSHA256", "adversaryExpectedSHA256"] {
            try assertAdversaryMutationRejects(validBytes, key: key,
                                               value: String(repeating: "A", count: 64))
            try assertAdversaryMutationRejects(validBytes, key: key,
                                               value: String(repeating: "a", count: 63))
        }
        for key in ["sourceLeafHex", "stageLeafHex", "adversaryLeafHex"] {
            for value in ["", "A0", "0", "00", "2f", "2e", "2e2e",
                          String(repeating: "aa", count: 256)] {
                try assertAdversaryMutationRejects(validBytes, key: key, value: value)
            }
        }
        for key in ["runToken", "transactionID", "attemptID"] {
            try assertAdversaryMutationRejects(validBytes, key: key,
                                               value: "AAAAAAAA-AAAA-AAAA-AAAA-AAAAAAAAAAAA")
            try assertAdversaryMutationRejects(validBytes, key: key, value: "not-a-uuid")
        }
        for number in ["01", "1.0", "1e0", "-1", "18446744073709551616"] {
            XCTAssertThrowsError(try S0HRaceWire.decodeAdversary(
                replacing(validBytes, "\"operationGeneration\":1",
                          with: "\"operationGeneration\":\(number)")))
        }
        let symlink = try S0HRaceWire.encodeAdversary(
            S0HRaceAdversaryWire.validVector(for: .lateSourceSymlink))
        try assertAdversaryMutationRejects(symlink, key: "adversaryExpectedByteCount", value: 2)
        try assertAdversaryMutationRejects(symlink, key: "adversaryExpectedLinkTargetHex", value: "")
        let directory = try S0HRaceWire.encodeAdversary(
            S0HRaceAdversaryWire.validVector(for: .lateSourceDirectory))
        try assertAdversaryMutationRejects(directory, key: "adversaryExpectedSentinelDevice", value: NSNull())
        try assertAdversaryMutationRejects(directory, key: "adversaryExpectedSentinelFileID", value: NSNull())
        try assertAdversaryMutationRejects(directory, key: "adversaryExpectedSentinelLeafHex", value: "00")
        try S0HImportedSchemaProbe.exercise()
        try exerciseBindings()
    }

    private static func assertEveryRemovedKeyRejects(_ bytes: Data, selector: Bool) throws {
        let object = try jsonObject(bytes)
        for key in object.keys {
            var changed = object; changed.removeValue(forKey: key)
            let corrupt = try JSONSerialization.data(withJSONObject: changed, options: [.sortedKeys])
            if selector { XCTAssertThrowsError(try S0HRaceWire.decodeSelector(corrupt)) }
            else { XCTAssertThrowsError(try S0HRaceWire.decodeAdversary(corrupt)) }
        }
    }

    private static func assertEveryWrongTypeRejects(_ bytes: Data, selector: Bool) throws {
        let object = try jsonObject(bytes)
        for (key, value) in object {
            var changed = object
            if value is String { changed[key] = 1 }
            else if value is NSNumber { changed[key] = "1" }
            else { changed[key] = true }
            let corrupt = try JSONSerialization.data(withJSONObject: changed, options: [.sortedKeys])
            if selector { XCTAssertThrowsError(try S0HRaceWire.decodeSelector(corrupt), "accepted wrong type for \(key)") }
            else { XCTAssertThrowsError(try S0HRaceWire.decodeAdversary(corrupt), "accepted wrong type for \(key)") }
        }
    }

    private static func assertSelectorMutationRejects(_ bytes: Data, key: String, value: Any) throws {
        XCTAssertThrowsError(try S0HRaceWire.decodeSelector(try mutated(bytes, key: key, value: value)))
    }

    private static func assertAdversaryMutationRejects(_ bytes: Data, key: String, value: Any) throws {
        XCTAssertThrowsError(try S0HRaceWire.decodeAdversary(try mutated(bytes, key: key, value: value)))
    }

    private static func exerciseBindings() throws {
        func identity(_ device: UInt64, _ inode: UInt64, _ kind: S0HKind,
                      _ links: UInt64, _ mode: UInt32) -> S0HIdentity {
            .init(device: device, inode: inode, generation: 1, kind: kind,
                  linkCount: links, owner: UInt64(geteuid()), group: UInt64(getegid()),
                  permissions: mode, flags: 0)
        }
        let control = identity(1, 5, .directory, 2, 0o700)
        let marker = identity(1, 4, .regular, 1, 0o600)
        let wireIdentity = identity(1, 14, .regular, 1, 0o600)
        let wire = S0HRaceAdversaryWire.validRegularVector
        let wireBytes = try S0HRaceWire.encodeAdversary(wire)
        let selector = S0HAdmissionRaceSelector(
            schemaVersion: 1, recordKind: "admissionRace", runToken: wire.runToken,
            transactionID: wire.transactionID, attemptID: wire.attemptID,
            operationGeneration: wire.operationGeneration, scenario: .lateSourceRegular,
            endpoint: .source, objectKind: .regular,
            adversaryWireParentDevice: control.device,
            adversaryWireParentFileID: control.inode,
            adversaryWireDevice: wireIdentity.device,
            adversaryWireFileID: wireIdentity.inode,
            adversaryWireSHA256: S0HFS.hash(wireBytes))
        let selectorBytes = try S0HRaceWire.encodeSelector(selector)
        try S0HRaceBinding.validateSelectorEnvelope(
            actualControl: control, expectedControl: control,
            markerBefore: marker, expectedMarker: marker, markerAfter: marker,
            bytes: selectorBytes, expectedSHA256: S0HFS.hash(selectorBytes))
        try S0HRaceBinding.validateSelectorReplay(
            selector, expectedRunToken: selector.runToken, control: control)
        try S0HRaceBinding.validateAdversaryEnvelope(
            selector: selector, wireIdentityBefore: wireIdentity,
            wireIdentityAfter: wireIdentity, wireBytes: wireBytes,
            wire: wire, control: control, marker: marker)

        let changedControl = identity(control.device, control.inode + 1, .directory, 2, 0o700)
        XCTAssertThrowsError(try S0HRaceBinding.validateSelectorEnvelope(
            actualControl: changedControl, expectedControl: control,
            markerBefore: marker, expectedMarker: marker, markerAfter: marker,
            bytes: selectorBytes, expectedSHA256: S0HFS.hash(selectorBytes)))
        let changedMarker = identity(marker.device, marker.inode + 1, .regular, 1, 0o600)
        XCTAssertThrowsError(try S0HRaceBinding.validateSelectorEnvelope(
            actualControl: control, expectedControl: control,
            markerBefore: marker, expectedMarker: marker, markerAfter: changedMarker,
            bytes: selectorBytes, expectedSHA256: S0HFS.hash(selectorBytes)))
        XCTAssertThrowsError(try S0HRaceBinding.validateSelectorEnvelope(
            actualControl: control, expectedControl: control,
            markerBefore: marker, expectedMarker: marker, markerAfter: marker,
            bytes: selectorBytes, expectedSHA256: String(repeating: "A", count: 64)))
        XCTAssertThrowsError(try S0HRaceBinding.validateSelectorReplay(
            selector, expectedRunToken: "aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa", control: control))
        let parentReplay = try S0HRaceWire.decodeSelector(try mutated(
            selectorBytes, key: "adversaryWireParentFileID", value: control.inode + 1))
        XCTAssertThrowsError(try S0HRaceBinding.validateSelectorReplay(
            parentReplay, expectedRunToken: selector.runToken, control: control))

        let changedWireIdentity = identity(
            wireIdentity.device, wireIdentity.inode + 1, .regular, 1, 0o600)
        XCTAssertThrowsError(try S0HRaceBinding.validateAdversaryEnvelope(
            selector: selector, wireIdentityBefore: changedWireIdentity,
            wireIdentityAfter: changedWireIdentity, wireBytes: wireBytes,
            wire: wire, control: control, marker: marker))
        XCTAssertThrowsError(try S0HRaceBinding.validateAdversaryEnvelope(
            selector: selector, wireIdentityBefore: wireIdentity,
            wireIdentityAfter: changedWireIdentity, wireBytes: wireBytes,
            wire: wire, control: control, marker: marker))
        XCTAssertThrowsError(try S0HRaceBinding.validateAdversaryEnvelope(
            selector: selector, wireIdentityBefore: wireIdentity,
            wireIdentityAfter: wireIdentity, wireBytes: wireBytes + Data([0]),
            wire: wire, control: control, marker: marker))
        for (key, value): (String, Any) in [
            ("runToken", "aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa"),
            ("transactionID", "aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa"),
            ("attemptID", "aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa"),
            ("operationGeneration", 2), ("controlMarkerFileID", marker.inode + 1),
            ("controlParentFileID", control.inode + 1),
        ] {
            let replay = try S0HRaceWire.decodeAdversary(try mutated(wireBytes, key: key, value: value))
            XCTAssertThrowsError(try S0HRaceBinding.validateAdversaryEnvelope(
                selector: selector, wireIdentityBefore: wireIdentity,
                wireIdentityAfter: wireIdentity, wireBytes: try S0HRaceWire.encodeAdversary(replay),
                wire: replay, control: control, marker: marker))
        }
    }

    private static func jsonObject(_ bytes: Data) throws -> [String: Any] {
        try XCTUnwrap(JSONSerialization.jsonObject(with: bytes) as? [String: Any])
    }

    private static func mutated(_ bytes: Data, key: String, value: Any) throws -> Data {
        var object = try jsonObject(bytes)
        object[key] = value
        return try JSONSerialization.data(
            withJSONObject: object, options: [.sortedKeys, .withoutEscapingSlashes])
    }

    private static func replacing(_ bytes: Data, _ needle: String, with replacement: String) -> Data {
        let text = String(decoding: bytes, as: UTF8.self)
        precondition(text.components(separatedBy: needle).count == 2)
        return Data(text.replacingOccurrences(of: needle, with: replacement).utf8)
    }
}

private extension Data {
    init?(hex: String) {
        guard hex.count.isMultiple(of: 2) else { return nil }
        var result = Data(); result.reserveCapacity(hex.count / 2)
        var index = hex.startIndex
        while index < hex.endIndex {
            let next = hex.index(index, offsetBy: 2)
            guard let byte = UInt8(hex[index..<next], radix: 16) else { return nil }
            result.append(byte); index = next
        }
        self = result
    }
    var lowercaseHex: String { map { String(format: "%02x", $0) }.joined() }
}

private enum S0HAbortStep: Int, CaseIterable { case a1 = 1, a2, a3, a4, a5, a6, a7, a8, a9 }
private enum S0HCleanupRaceMutation: CaseIterable {
    case wrongIdentity, symlink, wrongTypeOrNonemptyDirectory, missing, extraEntry
}

private enum S0HAdmissionState: Equatable {
    case coordinatedAdmission(transactionID: String, attemptID: String,
                              operationGeneration: UInt64, admissionNonce: UUID,
                              durableStageReadyEvidence: S0HStageReadyEvidence)
    case cancelledBeforeCommit(cancelOrdinal: UInt64, mutationObserved: Bool)
    case exchangeReady(commitOrdinal: UInt64, riskLatched: Bool,
                       cancellationRequested: Bool, exchangeNonce: UUID)
    case exchangeEntered(commitOrdinal: UInt64, riskLatched: Bool,
                         cancellationRequested: Bool)
    case retainedNonquiescent(reason: S0HNonquiescent)
    case finishedCleanCancellation
}
private enum S0HCancelResult: Equatable { case cancelWon(UInt64), postCommitRecorded }
private enum S0HCommitResult: Equatable { case commitWonRiskLatched(UInt64), rejected }
private struct S0HRegistrySnapshot: Equatable {
    let riskLatched: Bool, cancellationRequested: Bool
    let commitOrdinal: UInt64?, exchangeEntered: Bool
}

private struct S0HFixedExchangeReport {
    let syscallErrno: Int32?
    let observation: S0HExchangeLocations?
    let observationError: Bool
    let exchangeSucceeded: Bool
}

private enum S0HPostCommitFault: CaseIterable, Equatable {
    case exchangeErrno, endpointObservation
    case committedFileSync, displacedFileSync
    case sourceParentSync, replacementParentSync
    case verifiedCreate, verifiedWrite, verifiedFileSync
    case verifiedParentSync, verifiedReopen, crossRecord
    case postDrainVerifiedSync, postDrainActiveSync, postDrainReopen
}

private enum S0HAdversaryIdentityCorruption: String, CaseIterable {
    case sourceParentDevice, sourceParentFileID
    case replacementParentDevice, replacementParentFileID
    case adversaryParentDevice, adversaryParentFileID
    case eventPipeDevice, eventPipeFileID
    case releasePipeDevice, releasePipeFileID
    case sourceExpectedDevice, sourceExpectedFileID
    case stageExpectedDevice, stageExpectedFileID
    case adversaryExpectedDevice, adversaryExpectedFileID
    case adversaryExpectedSentinelDevice, adversaryExpectedSentinelFileID

    func replacingIdentityInCanonicalWire(_ bytes: Data) throws -> Data {
        guard var object = try JSONSerialization.jsonObject(with: bytes)
                as? [String: Any], object[rawValue] != nil else {
            throw S0HError.noncanonical
        }
        // Zero is a valid unsigned wire integer but cannot match any live
        // filesystem/pipe object used by the fixture. Re-encoding and decoding
        // below proves this is canonical corruption, not malformed JSON.
        object[rawValue] = NSNumber(value: UInt64(0))
        let changed = try JSONSerialization.data(
            withJSONObject: object,
            options: [.sortedKeys, .withoutEscapingSlashes])
        let decoded = try S0HRaceWire.decodeAdversary(changed)
        guard try S0HRaceWire.encodeAdversary(decoded) == changed else {
            throw S0HError.noncanonical
        }
        return changed
    }
}

private struct S0HCleanupTarget {
    let parentFD: Int32, name: Data, expectedIdentity: S0HIdentity
    let expectedParentNames: Set<Data>, directory: Bool, syncParentFD: Int32
    let requireTargetEmpty: Bool, requireStageAbsent: Bool
    let fileLeaf: S0HNewFileLeaf?
}

private struct S0HAbortInjection: Equatable {
    let step: S0HAbortStep
    let mutation: S0HCleanupRaceMutation
}
private enum S0HAbortFaultPoint: CaseIterable, Equatable {
    case enumeration, targetOpen, finalIdentity, mutation, parentSync
}
private struct S0HAbortFaultInjection: Equatable {
    let step: S0HAbortStep
    let point: S0HAbortFaultPoint
}
private final class S0HOneShotAbortFailureInjector {
    private let lock = NSLock()
    private let injection: S0HAbortFaultInjection?
    private var consumed = false
    init(_ injection: S0HAbortFaultInjection?) { self.injection = injection }
    func failIfSelected(_ point: S0HAbortFaultPoint,
                        step: S0HAbortStep) throws {
        try lock.withLock {
            guard !consumed, injection?.step == step,
                  injection?.point == point else { return }
            consumed = true
            throw S0HError.injected
        }
    }
}

private struct S0HAbortCompletion: Equatable {
    let completedSteps: Set<S0HAbortStep>
    let freshBaselineMatched: Bool
    let ownerResourcesReleased: Bool
}

private final class S0HTransactionCapabilityRegistry: @unchecked Sendable {
    private struct AuthenticatedAdmissionStamp: Equatable {
        fileprivate let admissionNonce: UUID
        fileprivate let evidence: S0HStageReadyEvidence
        private init(
            admissionNonce: UUID, evidence: S0HStageReadyEvidence
        ) {
            self.admissionNonce = admissionNonce
            self.evidence = evidence
        }
        fileprivate static func mintInsideRegistry(
            admissionNonce: UUID, evidence: S0HStageReadyEvidence
        ) -> Self {
            Self(admissionNonce: admissionNonce, evidence: evidence)
        }
    }

    private struct TerminalReducer {
        private(set) var terminal: S0HTerminal = .running
        private(set) var cancellationConsumed = false
        private(set) var mutationObserved = false
        private(set) var exchangeAdmitted = false
        private(set) var exchangeEntered = false
        private(set) var exchangeAttempts = 0
        private(set) var accessorReturned = false
        private(set) var outerReturned = false
        private(set) var contenderTasksJoined = false
        private(set) var callbackDomainQuiescent = false
        private(set) var adversaryReleased = false
        private(set) var cancellationReturnedWhileAccessorRunning: Bool?
        private(set) var childrenLaunched = 0
        private(set) var childrenJoined = 0
        private(set) var cleanupStepsCompleted = Set<S0HAbortStep>()
        private(set) var freshBaselineMatched = false
        private(set) var ownerResourcesReleased = false

        var fullCoordinatorQuiescence: Bool {
            accessorReturned && outerReturned && contenderTasksJoined
                && callbackDomainQuiescent && terminal == .running
        }

        var fullPostCommitQuiescence: Bool {
            accessorReturned && outerReturned && contenderTasksJoined
                && callbackDomainQuiescent
        }

        mutating func consume(_ fact: S0HTerminalFact) {
            switch fact {
            case let .cancellationConsumed(observed):
                cancellationConsumed = true
                mutationObserved = mutationObserved || observed
                if observed { retainPostMutation(.identityMismatch) }
            case .exchangeAdmitted:
                exchangeAdmitted = true
                retainPostMutation(.exchangeFailure)
            case .exchangeEntered:
                exchangeEntered = true
                retainPostMutation(.exchangeFailure)
            case .exchangeAttempted:
                exchangeAttempts += 1
                retainPostMutation(.exchangeFailure)
            case let .exchangeReported(report):
                consumeExchangeReport(report)
            case .postAdmissionCancellation:
                retainPostMutation(.postAdmissionCancellation)
            case .accessorReturned: accessorReturned = true
            case .outerReturned: outerReturned = true
            case let .cancellationCallReturned(accessorStillRunning):
                cancellationReturnedWhileAccessorRunning = accessorStillRunning
            case .contenderTasksJoined: contenderTasksJoined = true
            case .callbackDomainQuiescent: callbackDomainQuiescent = true
            case .childLaunched: childrenLaunched += 1
            case .childJoined: childrenJoined += 1
            case let .cleanupStepCompleted(step): cleanupStepsCompleted.insert(step)
            case .freshBaselineMatched: freshBaselineMatched = true
            case .ownerResourcesReleased: ownerResourcesReleased = true
            case .adversaryReleased:
                adversaryReleased = true
                retainPostMutation(.lateNamespaceSubstitution)
            case .callbackJoinFailed: retainNonquiescent(.callbackJoin)
            case .taskJoinFailed: retainNonquiescent(.taskJoin)
            case .pipeFailed: retainNonquiescent(.pipeProtocol)
            case .childJoinFailed: retainNonquiescent(.childJoin)
            case .childExitedNonzero, .childExitUnknown:
                retainNonquiescent(.childExit)
            case .coordinatorOuterReturnAmbiguous:
                retainNonquiescent(.coordinatorOuterReturn)
            case .protocolFailed: retainNonquiescent(.protocolFault)
            case .descriptorFailed: retainNonquiescent(.descriptor)
            case .scopeFailed: retainNonquiescent(.scope)
            case .ledgerFailed: retainNonquiescent(.ledger)
            case let .cleanupFailed(step): retainCleanupFailure(step)
            }
            reduceCleanCancellationIfComplete()
        }

        private mutating func consumeExchangeReport(
            _ report: S0HFixedExchangeReportFact
        ) {
            if report.syscallFailed || report.observationFailed {
                retainPostMutation(.exchangeFailure)
            } else if report.lateSubstitution {
                retainPostMutation(.lateNamespaceSubstitution)
            } else if !report.unracedExchange {
                retainPostMutation(.identityMismatch)
            }
        }

        private mutating func reduceCleanCancellationIfComplete() {
            guard terminal == .running, cancellationConsumed, !mutationObserved,
                  !exchangeAdmitted, !exchangeEntered, exchangeAttempts == 0,
                  accessorReturned, outerReturned, contenderTasksJoined,
                  callbackDomainQuiescent, childrenJoined == childrenLaunched,
                  cleanupStepsCompleted == Set(S0HAbortStep.allCases),
                  freshBaselineMatched, ownerResourcesReleased else { return }
            terminal = .finishedCleanCancellation
        }

        private mutating func retainPostMutation(_ reason: S0HUncertainty) {
            if case let .postMutationUncertain(current) = terminal {
                if postMutationReasonRank(reason) > postMutationReasonRank(current) {
                    terminal = .postMutationUncertain(reason)
                }
                return
            }
            guard precedence(of: terminal) < 4 else { return }
            terminal = .postMutationUncertain(reason)
        }

        private func postMutationReasonRank(_ reason: S0HUncertainty) -> Int {
            switch reason {
            case .exchangeFailure: return 0
            case .postAdmissionCancellation: return 1
            case .identityMismatch: return 2
            case .lateNamespaceSubstitution: return 3
            }
        }

        private mutating func retainNonquiescent(_ reason: S0HNonquiescent) {
            guard precedence(of: terminal) < 3 else { return }
            terminal = .retainedNonquiescent(reason)
        }

        private mutating func retainCleanupFailure(_ step: S0HAbortStep) {
            guard precedence(of: terminal) < 2 else { return }
            terminal = .retainedCleanupFailure(step)
        }

        private func precedence(of terminal: S0HTerminal) -> Int {
            switch terminal {
            case .running: return 0
            case .finishedCleanCancellation: return 1
            case .retainedCleanupFailure: return 2
            case .retainedNonquiescent: return 3
            case .postMutationUncertain: return 4
            }
        }
    }

    private final class FrozenExchangeOwner {
        private unowned let fixture: S0HStageReadyFixture
        private let successorNonce: UUID
        private var consumed = false
        init(fixture: S0HStageReadyFixture, successorNonce: UUID) {
            self.fixture = fixture
            self.successorNonce = successorNonce
        }

        func performOnce(expecting exactSuccessorNonce: UUID) -> S0HFixedExchangeReport {
            guard !consumed, exactSuccessorNonce == successorNonce else {
                return .init(syscallErrno: EALREADY, observation: nil,
                             observationError: true,
                             exchangeSucceeded: false)
            }
            consumed = true
            fixture.audit.exchangeAttempted()
            let stageName = fixture.consumePostCommitFault(.exchangeErrno)
                ? Data("missing-stage-for-errno".utf8) : S0HNames.stage
            let result = S0HFS.withTwoNames(S0HNames.source, stageName) {
                Darwin.renameatx_np(
                    fixture.sourceParentFD, $0, fixture.replacementFD, $1,
                    UInt32(RENAME_SWAP | RENAME_NOFOLLOW_ANY | RENAME_RESOLVE_BENEATH))
            }
            let syscallErrno: Int32? = result == 0 ? nil : errno
            if result == 0,
               fixture.consumePostCommitFault(.endpointObservation) {
                do {
                    try fixture.produceActualEndpointObservationFailure()
                    return .init(
                        syscallErrno: nil, observation: nil,
                        observationError: false, exchangeSucceeded: true)
                } catch {
                    return .init(
                        syscallErrno: nil, observation: nil,
                        observationError: true, exchangeSucceeded: true)
                }
            }
            do {
                return .init(syscallErrno: syscallErrno,
                             observation: try fixture.observeExchangeLocationsAfterAttempt(),
                             observationError: false,
                             exchangeSucceeded: result == 0)
            } catch {
                return .init(syscallErrno: syscallErrno, observation: nil,
                             observationError: true,
                             exchangeSucceeded: result == 0)
            }
        }
    }

    private final class AuthenticatedAdversaryPhase {
        private enum State { case ready(UUID), entered }
        private let lock = NSLock()
        private let wire: S0HRaceAdversaryWire
        private let successorNonce: UUID
        private var state: State

        init(authenticatedWire: S0HRaceAdversaryWire) {
            wire = authenticatedWire
            let nonce = UUID()
            successorNonce = nonce
            state = .ready(nonce)
        }

        func consumeSuccessorAndExchangeOnce() throws {
            // The successor nonce never leaves this registry-owned phase. Its
            // exact value is consumed while the state advances before either
            // frozen exchange call site can be reached.
            try lock.withLock {
                guard case let .ready(nonce) = state,
                      nonce == successorNonce else { throw S0HError.stale }
                state = .entered
                try performFinalNoFollowChecksAndExchange()
            }
        }

        private func performFinalNoFollowChecksAndExchange() throws {
            guard let endpoint = S0HEndpoint(rawValue: wire.endpoint),
                  endpoint != .none,
                  let selectedName = Data(hex: endpoint == .source
                    ? wire.sourceLeafHex : wire.stageLeafHex),
                  let sourceName = Data(hex: wire.sourceLeafHex),
                  let stageName = Data(hex: wire.stageLeafHex),
                  let adversaryName = Data(hex: wire.adversaryLeafHex),
                  let adversaryKind = S0HKind(
                    rawValue: wire.adversaryExpectedKind) else {
                throw S0HError.noncanonical
            }
            if endpoint == .source {
                try requireIdentity(
                    parent: 250, name: stageName,
                    device: wire.stageExpectedDevice,
                    fileID: wire.stageExpectedFileID, kind: .regular,
                    linkCount: wire.stageExpectedLinkCount,
                    mode: wire.stageExpectedMode, owner: wire.stageExpectedOwner)
                try requireIdentity(
                    parent: 200, name: selectedName,
                    device: wire.sourceExpectedDevice,
                    fileID: wire.sourceExpectedFileID, kind: .regular,
                    linkCount: wire.sourceExpectedLinkCount,
                    mode: wire.sourceExpectedMode, owner: wire.sourceExpectedOwner)
            } else {
                try requireIdentity(
                    parent: 200, name: sourceName,
                    device: wire.sourceExpectedDevice,
                    fileID: wire.sourceExpectedFileID, kind: .regular,
                    linkCount: wire.sourceExpectedLinkCount,
                    mode: wire.sourceExpectedMode, owner: wire.sourceExpectedOwner)
                try requireIdentity(
                    parent: 250, name: selectedName,
                    device: wire.stageExpectedDevice,
                    fileID: wire.stageExpectedFileID, kind: .regular,
                    linkCount: wire.stageExpectedLinkCount,
                    mode: wire.stageExpectedMode, owner: wire.stageExpectedOwner)
            }
            try requireIdentity(
                parent: 264, name: adversaryName,
                device: wire.adversaryExpectedDevice,
                fileID: wire.adversaryExpectedFileID, kind: adversaryKind,
                linkCount: wire.adversaryExpectedLinkCount,
                mode: wire.adversaryExpectedMode,
                owner: wire.adversaryExpectedOwner)
            let selectedParent: Int32 = endpoint == .source ? 200 : 250
            let result = S0HFS.withTwoNames(selectedName, adversaryName) {
                Darwin.renameatx_np(
                    selectedParent, $0, 264, $1,
                    UInt32(RENAME_SWAP | RENAME_NOFOLLOW_ANY
                        | RENAME_RESOLVE_BENEATH))
            }
            guard result == 0 else { throw S0HError.system(errno) }
        }

        private func requireIdentity(
            parent: Int32, name: Data, device: UInt64, fileID: UInt64,
            kind: S0HKind, linkCount: UInt64, mode: UInt32, owner: UInt32
        ) throws {
            let identity = try S0HFS.identity(parent: parent, name: name)
            guard identity.device == device, identity.inode == fileID,
                  identity.kind == kind, identity.linkCount == linkCount,
                  identity.permissions == mode,
                  identity.owner == UInt64(owner) else {
                throw S0HError.changed
            }
        }
    }

    private final class LiveAbortOwner {
        private unowned let fixture: S0HStageReadyFixture
        private let serialized = NSLock()
        private let expectedOwner = UInt64(geteuid())
        private var consumed = false
        private var failureInjector = S0HOneShotAbortFailureInjector(nil)
        init(fixture: S0HStageReadyFixture) { self.fixture = fixture }

        private(set) var failedStep: S0HAbortStep?

        func perform(injection: S0HAbortInjection?,
                     faultInjection: S0HAbortFaultInjection?) throws
            -> S0HAbortCompletion {
            var current: S0HAbortStep? = .a1
            return try serialized.withLock {
                do {
                    guard !consumed else { throw S0HError.stale }
                    failureInjector = S0HOneShotAbortFailureInjector(
                        faultInjection)
                    try fixture.releaseDurableObservationDescriptorsAfterJoin()
                    try fixture.verifyCompleteAbortPreflight()
                    var completed = Set<S0HAbortStep>()
                    for step in S0HAbortStep.allCases {
                        current = step
                        if injection?.step == step, let mutation = injection?.mutation {
                            try fixture.inject(mutation, immediatelyBefore: step)
                        }
                        try remove(step)
                        completed.insert(step)
                    }
                    current = nil
                    try fixture.verifyFreshSourceBaselineAfterAbort()
                    try fixture.releaseCleanReservationsAfterJoinedAbort()
                    consumed = true
                    return .init(completedSteps: completed,
                                 freshBaselineMatched: true,
                                 ownerResourcesReleased: true)
                } catch {
                    failedStep = current
                    throw error
                }
            }
        }

        private func remove(_ step: S0HAbortStep) throws {
            let target = try fixture.cleanupTarget(for: step)
            try failureInjector.failIfSelected(.enumeration, step: step)
            guard try S0HFS.names(target.parentFD, ledger: fixture.ledger)
                    == target.expectedParentNames else {
                throw S0HError.changed
            }
            if target.requireStageAbsent {
                guard try S0HFS.optionalIdentity(parent: fixture.replacementFD,
                                                 name: S0HNames.stage) == nil else {
                    throw S0HError.changed
                }
            }
            try failureInjector.failIfSelected(.targetOpen, step: step)
            if target.requireTargetEmpty {
                let targetFD = try S0HFS.openDirectory(
                    parent: target.parentFD, name: target.name, ledger: fixture.ledger)
                let empty = try S0HFS.names(targetFD.fd, ledger: fixture.ledger).isEmpty
                try targetFD.closeAfterUse()
                guard empty else { throw S0HError.changed }
            }
            try failureInjector.failIfSelected(.finalIdentity, step: step)
            try failureInjector.failIfSelected(.mutation, step: step)
            let removal = S0HLiveAbortMutation.mintFixedStep(
                step, target: target)
            // This fstatat is the final syscall before the exact mutation.
            let immediatelyBefore = try S0HFS.identity(
                parent: target.parentFD, name: target.name)
            guard immediatelyBefore.matches(target.expectedIdentity),
                  immediatelyBefore.owner == expectedOwner,
                  target.directory == (immediatelyBefore.kind == .directory),
                  target.directory || immediatelyBefore.linkCount == 1 else {
                throw S0HError.changed
            }
            let result = S0HLiveAbortMutation.remove(removal)
            guard result == 0 else { throw S0HError.system(errno) }
            fixture.audit.cleanupMutated()
            fixture.noteAbortRemoval(step)
            try failureInjector.failIfSelected(.parentSync, step: step)
            try S0HFS.sync(target.syncParentFD)
        }
    }

    private let lock = NSLock()
    private var state: S0HAdmissionState
    private let evidence: S0HStageReadyEvidence
    private var exchangeOwner: FrozenExchangeOwner?
    private var pendingVerifiedLocations: S0HExchangeLocations?
    private var durableFinalizationClaimed = false
    private var reducer = TerminalReducer()
    private var fixedSuccessorBlockedByLifecycleFailure = false
    private let audit: S0HAudit
    private unowned let fixture: S0HStageReadyFixture
    private var ordinal: UInt64 = 0
    private var abortClaimed = false

    init(evidence: S0HStageReadyEvidence, fixture: S0HStageReadyFixture,
         audit: S0HAudit) {
        self.evidence = evidence
        self.audit = audit; self.fixture = fixture
        state = .coordinatedAdmission(
            transactionID: evidence.transactionID,
            attemptID: evidence.attemptID,
            operationGeneration: evidence.operationGeneration,
            admissionNonce: UUID(), durableStageReadyEvidence: evidence)
    }

    var terminal: S0HTerminal { lock.withLock { reducer.terminal } }

    var snapshot: S0HRegistrySnapshot {
        lock.withLock {
            switch state {
            case let .exchangeReady(commit, risk, cancelled, _):
                return .init(riskLatched: risk, cancellationRequested: cancelled,
                             commitOrdinal: commit, exchangeEntered: false)
            case let .exchangeEntered(commit, risk, cancelled):
                return .init(riskLatched: risk, cancellationRequested: cancelled,
                             commitOrdinal: commit, exchangeEntered: true)
            default:
                return .init(riskLatched: false, cancellationRequested: false,
                             commitOrdinal: nil, exchangeEntered: false)
            }
        }
    }

    private func authenticateCurrentAdmissionOutsideLock() throws
        -> AuthenticatedAdmissionStamp {
        let snapshot: (UUID, S0HStageReadyEvidence) = try lock.withLock {
            guard case let .coordinatedAdmission(
                _, _, _, admissionNonce, currentEvidence
            ) = state else { throw S0HError.stale }
            return (admissionNonce, currentEvidence)
        }
        // All descriptor reads and record decoding occur outside the registry
        // lock. The immutable stamp is accepted only if the exact private nonce
        // and evidence still match when the lock is reacquired.
        let freshEvidence = try fixture.authenticateFreshStageReadyEvidence()
        guard freshEvidence == snapshot.1 else { throw S0HError.stale }
        return .mintInsideRegistry(
            admissionNonce: snapshot.0, evidence: freshEvidence)
    }

    private func currentAdmissionMatches(
        _ stamp: AuthenticatedAdmissionStamp
    ) -> Bool {
        guard case let .coordinatedAdmission(
            transactionID, attemptID, generation, admissionNonce,
            currentEvidence
        ) = state else { return false }
        return admissionNonce == stamp.admissionNonce
            && currentEvidence == stamp.evidence
            && transactionID == stamp.evidence.transactionID
            && attemptID == stamp.evidence.attemptID
            && generation == stamp.evidence.operationGeneration
    }

    func cancelCoordinatedAdmission(
        transactionID: String, attemptID: String,
        operationGeneration: UInt64
    ) throws -> S0HCancelResult {
        let stamp = try authenticateCurrentAdmissionOutsideLock()
        guard stamp.evidence.transactionID == transactionID,
              stamp.evidence.attemptID == attemptID,
              stamp.evidence.operationGeneration == operationGeneration else {
            throw S0HError.stale
        }
        return try cancelCoordinatedAdmission(expecting: stamp)
    }

    private func cancelCoordinatedAdmission(
        expecting stamp: AuthenticatedAdmissionStamp
    ) throws -> S0HCancelResult {
        let result: S0HCancelResult = try lock.withLock {
            guard currentAdmissionMatches(stamp) else { throw S0HError.stale }
            ordinal &+= 1
            // Replacing the enum case atomically destroys the only registry-
            // retained copy of the admission nonce and durable admission value.
            state = .cancelledBeforeCommit(cancelOrdinal: ordinal,
                                           mutationObserved: false)
            reducer.consume(.cancellationConsumed(mutationObserved: false))
            return .cancelWon(ordinal)
        }
        return result
    }

    func commitCoordinatedAdmission(
        transactionID: String, attemptID: String,
        operationGeneration: UInt64
    ) throws -> S0HCommitResult {
        let alreadyCancelled = lock.withLock { () -> Bool in
            if case .cancelledBeforeCommit = state { return true }
            return false
        }
        if alreadyCancelled { return .rejected }
        let stamp = try authenticateCurrentAdmissionOutsideLock()
        guard stamp.evidence.transactionID == transactionID,
              stamp.evidence.attemptID == attemptID,
              stamp.evidence.operationGeneration == operationGeneration else {
            throw S0HError.stale
        }
        return try commitCoordinatedAdmission(expecting: stamp)
    }

    private func commitCoordinatedAdmission(
        expecting stamp: AuthenticatedAdmissionStamp
    ) throws -> S0HCommitResult {
        // UUID generation is intentionally outside the registry lock. The
        // freshly minted value remains private to this method and is only
        // installed if the exact authenticated admission is still current.
        let successorNonce = UUID()
        let result: S0HCommitResult = try lock.withLock {
            if case .cancelledBeforeCommit = state {
                return .rejected
            }
            guard currentAdmissionMatches(stamp) else {
                throw S0HError.stale
            }
            ordinal &+= 1
            exchangeOwner = FrozenExchangeOwner(
                fixture: fixture, successorNonce: successorNonce)
            state = .exchangeReady(commitOrdinal: ordinal, riskLatched: true,
                                   cancellationRequested: false,
                                   exchangeNonce: successorNonce)
            reducer.consume(.exchangeAdmitted)
            return .commitWonRiskLatched(ordinal)
        }
        guard case .commitWonRiskLatched = result else { return result }
        if audit.event(.commitWonRiskLatched) {
            throw S0HError.noncanonical
        }
        if fixture.scenario.endpoint != .none {
            try fixture.finalPrecommitValidation()
            if audit.event(.preexchangeNamespaceRechecked) {
                throw S0HError.noncanonical
            }
        }
        try fixture.waitAtRegistryOwnedSuccessorGate()
        guard lock.withLock({ !fixedSuccessorBlockedByLifecycleFailure }) else {
            throw S0HError.noncanonical
        }
        try performFixedSuccessorAndDurableFinalization()
        return result
    }

    func requestCancellationAfterCommit() throws -> S0HCancelResult {
        try lock.withLock {
            switch state {
            case let .exchangeReady(commit, true, false, nonce):
                state = .exchangeReady(commitOrdinal: commit, riskLatched: true,
                                       cancellationRequested: true,
                                       exchangeNonce: nonce)
            case let .exchangeEntered(commit, true, false):
                state = .exchangeEntered(commitOrdinal: commit, riskLatched: true,
                                         cancellationRequested: true)
            default:
                throw S0HError.stale
            }
            reducer.consume(.postAdmissionCancellation)
            return .postCommitRecorded
        }
    }

    private func performFixedSuccessorAndDurableFinalization() throws {
        let phase: (Bool, UUID, FrozenExchangeOwner) = try lock.withLock {
            guard case let .exchangeReady(commit, true, cancellation, exchangeNonce) = state,
                  let owner = exchangeOwner else {
                throw S0HError.stale
            }
            // Only this registry-owned fixed phase can consume the exact private
            // successor. It is never returned to a caller.
            state = .exchangeEntered(commitOrdinal: commit, riskLatched: true,
                                     cancellationRequested: cancellation)
            exchangeOwner = nil
            reducer.consume(.exchangeEntered)
            return (cancellation, exchangeNonce, owner)
        }
        audit.exchangeEntered()
        submit(.exchangeAttempted)
        let report = phase.2.performOnce(expecting: phase.1)
        if report.exchangeSucceeded {
            // The syscall and two-endpoint observation have already happened.
            // Update only the fixture's teardown identity graph before any
            // later event-channel failure can unwind the operation.
            fixture.noteExchangePlacementForTeardown()
        }
        if audit.event(.exchangeReturned) {
            throw S0HError.noncanonical
        }
        if audit.event(.endpointsObserved) {
            throw S0HError.noncanonical
        }
        lock.withLock {
            reducer.consume(.exchangeReported(.init(
                syscallFailed: report.syscallErrno != nil,
                observationFailed: report.observationError,
                unracedExchange: report.observation?.unracedExchange == true,
                lateSubstitution: report.observation?.lateSubstitution == true)))
        }
        if let observation = report.observation,
           report.syscallErrno == nil, !report.observationError,
           observation.unracedExchange {
            try lock.withLock {
                guard pendingVerifiedLocations == nil else {
                    throw S0HError.stale
                }
                pendingVerifiedLocations = observation
            }
        }
    }

    func completePostCoordinatorDurableFinalization() throws {
        let locations: S0HExchangeLocations = try lock.withLock {
            guard reducer.fullPostCommitQuiescence,
                  !durableFinalizationClaimed,
                  let locations = pendingVerifiedLocations else {
                throw S0HError.policy
            }
            durableFinalizationClaimed = true
            pendingVerifiedLocations = nil
            return locations
        }
        do {
            try fixture.publishAndAuthenticateDurableVerified(
                locations: locations)
        } catch {
            submit(.descriptorFailed)
            throw error
        }
    }

    func assertForeignAdmissionStampsAreInert() throws {
        let current: AuthenticatedAdmissionStamp = try lock.withLock {
            guard case let .coordinatedAdmission(
                _, _, _, nonce, currentEvidence
            ) = state else { throw S0HError.stale }
            return .mintInsideRegistry(
                admissionNonce: nonce, evidence: currentEvidence)
        }
        let foreign = [
            AuthenticatedAdmissionStamp.mintInsideRegistry(
                admissionNonce: UUID(), evidence: current.evidence),
            AuthenticatedAdmissionStamp.mintInsideRegistry(
                admissionNonce: current.admissionNonce,
                evidence: .init(
                    transactionID: current.evidence.transactionID + "-foreign",
                    attemptID: current.evidence.attemptID,
                    operationGeneration: current.evidence.operationGeneration,
                    stageReadyIdentity: current.evidence.stageReadyIdentity,
                    stageReadySHA256: current.evidence.stageReadySHA256)),
            AuthenticatedAdmissionStamp.mintInsideRegistry(
                admissionNonce: current.admissionNonce,
                evidence: .init(
                    transactionID: current.evidence.transactionID,
                    attemptID: current.evidence.attemptID + "-foreign",
                    operationGeneration: current.evidence.operationGeneration,
                    stageReadyIdentity: current.evidence.stageReadyIdentity,
                    stageReadySHA256: current.evidence.stageReadySHA256)),
            AuthenticatedAdmissionStamp.mintInsideRegistry(
                admissionNonce: current.admissionNonce,
                evidence: .init(
                    transactionID: current.evidence.transactionID,
                    attemptID: current.evidence.attemptID,
                    operationGeneration:
                        current.evidence.operationGeneration &+ 1,
                    stageReadyIdentity: current.evidence.stageReadyIdentity,
                    stageReadySHA256: current.evidence.stageReadySHA256)),
        ]
        try lock.withLock {
            guard foreign.allSatisfy({ !currentAdmissionMatches($0) }) else {
                throw S0HError.policy
            }
        }
    }

    func performLiveOwnerAbort(
        injection: S0HAbortInjection? = nil,
        faultInjection: S0HAbortFaultInjection? = nil
    ) throws {
        let abortOwner: LiveAbortOwner = try lock.withLock {
            guard case .cancelledBeforeCommit(_, false) = state,
                  reducer.fullCoordinatorQuiescence,
                  reducer.childrenJoined == reducer.childrenLaunched,
                  !abortClaimed else { throw S0HError.policy }
            abortClaimed = true
            return LiveAbortOwner(fixture: fixture)
        }
        let completion: S0HAbortCompletion
        do {
            completion = try abortOwner.perform(
                injection: injection, faultInjection: faultInjection)
        } catch {
            lock.withLock {
                if abortOwner.failedStep == nil {
                    reducer.consume(.descriptorFailed)
                    if case let .retainedNonquiescent(reason) = reducer.terminal {
                        state = .retainedNonquiescent(reason: reason)
                    }
                } else {
                    reducer.consume(.cleanupFailed(abortOwner.failedStep ?? .a1))
                }
            }
            throw error
        }
        // This event is truthful: all A1...A9 mutations, required parent
        // syncs, fresh-baseline authentication, and live-owner reservation
        // release have returned before the frame is emitted. The reducer has
        // not yet published the clean terminal result.
        if audit.event(.abortCleanupReturned) {
            throw S0HError.noncanonical
        }
        lock.withLock {
            for step in completion.completedSteps {
                reducer.consume(.cleanupStepCompleted(step))
            }
            if completion.freshBaselineMatched {
                reducer.consume(.freshBaselineMatched)
            }
            if completion.ownerResourcesReleased {
                reducer.consume(.ownerResourcesReleased)
            }
            guard reducer.terminal == .finishedCleanCancellation else { return }
            state = .finishedCleanCancellation
        }
        guard terminal == .finishedCleanCancellation else { throw S0HError.policy }
    }

    func submit(_ fact: S0HTerminalFact) {
        lock.withLock {
            switch fact {
            case .callbackJoinFailed, .taskJoinFailed, .pipeFailed,
                 .childJoinFailed, .childExitedNonzero, .childExitUnknown,
                 .coordinatorOuterReturnAmbiguous, .protocolFailed,
                 .descriptorFailed, .scopeFailed, .ledgerFailed,
                 .cleanupFailed:
                fixedSuccessorBlockedByLifecycleFailure = true
            default:
                break
            }
            reducer.consume(fact)
            if case let .retainedNonquiescent(reason) = reducer.terminal {
                state = .retainedNonquiescent(reason: reason)
            }
        }
    }

    func submitActualLedgerCapacityFailure() throws {
        let exhausted = S0HResourceCapacityToken(capacity: .zero)
        let probe = S0HResourceLedger(capacityToken: exhausted)
        do {
            _ = try probe.reserve(.transactionFD)
            throw S0HError.policy
        } catch let failure as S0HError where failure == .policy {
            submit(.ledgerFailed)
        }
        guard probe.snapshot == .zero else { throw S0HError.changed }
    }

    static func runSelectedAdversaryProcess(
        _ environment: [String: String],
        ledger: S0HResourceLedger
    ) throws {
        let authenticatedWire = try S0HSelectedChild
            .authenticateSelectedAdversary(environment, ledger: ledger)
        ledger.enter(.adversaryChild)
        guard ledger.observedPhasePeaks[.adversaryChild]
                == .init(transactionFDs: 3, harnessFDs: 5,
                         tasks: 0, children: 0) else {
            throw S0HError.changed
        }
        let phase = AuthenticatedAdversaryPhase(
            authenticatedWire: authenticatedWire)
        try S0HAuthenticatedChildEventWriter.write(.adversaryReady)
        var release: UInt8 = 0
        try readAdversaryReleaseOrReport(&release)
        try phase.consumeSuccessorAndExchangeOnce()
        try S0HAuthenticatedChildEventWriter.write(.substitutionReturned)
        release = 0
        try readAdversaryReleaseOrReport(&release)
        try S0HAuthenticatedChildEventWriter.write(.childDone)
    }

    private static func readAdversaryReleaseOrReport(
        _ release: inout UInt8
    ) throws {
        let count = Darwin.read(249, &release, 1)
        guard count == 1, release == 1 else {
            try S0HAuthenticatedChildEventWriter.writeProtocolFault()
            throw S0HError.childFailed
        }
    }

}

private final class S0HAdmissionEnvelopeLease {
    let capacityToken: S0HResourceCapacityToken
    private let releaseBody: () -> Void
    private let lock = NSLock()
    private var released = false
    init(
        capacityToken: S0HResourceCapacityToken,
        _ releaseBody: @escaping () -> Void
    ) {
        self.capacityToken = capacityToken
        self.releaseBody = releaseBody
    }
    func release() {
        lock.withLock {
            guard !released else { return }
            released = true
            capacityToken.invalidateAfterDrain()
            releaseBody()
        }
    }
    deinit { release() }
}

// The process transaction gate, logical bytes, and every process-wide resource
// class are admitted by one lock-confined transition. There is no interval in
// which the process gate is visible without all resource envelopes.
private enum S0HGlobalAdmissionEnvelope {
    private static let lock = NSLock()
    private static var reserved = false
    private static var logicalBytes = 0
    private static var capacity = S0HResourceSnapshot.zero
    static var isHeld: Bool {
        lock.withLock {
            reserved && logicalBytes == S0HLimits.logicalEnvelopeBytes
                && capacity == .init(
                    transactionFDs: 30, harnessFDs: 24,
                    tasks: 4, children: 2)
        }
    }

    static func reserve(
        logicalBytes requestedBytes: Int,
        transactionFDs: Int,
        harnessFDs: Int,
        tasks: Int,
        children: Int
    ) -> S0HAdmissionEnvelopeLease? {
        lock.withLock {
            guard !reserved,
                  requestedBytes == S0HLimits.logicalEnvelopeBytes,
                  transactionFDs == 30, harnessFDs == 24,
                  tasks == 4, children == 2 else { return nil }
            reserved = true
            logicalBytes = requestedBytes
            capacity = .init(
                transactionFDs: transactionFDs, harnessFDs: harnessFDs,
                tasks: tasks, children: children)
            let token = S0HResourceCapacityToken(capacity: capacity)
            return S0HAdmissionEnvelopeLease(capacityToken: token) {
                lock.withLock {
                    capacity = .zero
                    logicalBytes = 0
                    reserved = false
                }
            }
        }
    }
}

private final class S0HScopeLease {
    private struct Authority {
        let descriptor: Int32
        let identity: S0HIdentity
    }
    private let lock = NSLock()
    private var authority: Authority?
    func bindExactFileAccess(
        descriptor: Int32, identity: S0HIdentity
    ) throws {
        try lock.withLock {
            guard authority == nil,
                  try S0HFS.identity(fd: descriptor).matches(identity) else {
                throw S0HError.changed
            }
            authority = .init(descriptor: descriptor, identity: identity)
        }
    }
    var isActive: Bool {
        lock.withLock {
            guard let authority,
                  fcntl(authority.descriptor, F_GETFD) >= 0 else {
                return false
            }
            do {
                return try S0HFS.identity(fd: authority.descriptor)
                    .matches(authority.identity)
            } catch {
                return false
            }
        }
    }
    func stopAfterJoin() { lock.withLock { authority = nil } }
}

private enum S0HEventMode: Hashable {
    case adversary, reader, contender, successorGate
    case cancelFlow, commitFlow, lateFlow
}
private final class S0HEventStateMachine {
    private let mode: S0HEventMode
    private var accepted: [S0HEvent] = []
    private var seen = Set<String>()
    init(mode: S0HEventMode) { self.mode = mode }
    func accept(_ event: S0HEvent) throws {
        guard seen.insert(event.rawValue).inserted else { throw S0HError.noncanonical }
        let expected = Self.expected(mode)
        guard accepted.count < expected.count, expected[accepted.count] == event else {
            throw S0HError.noncanonical
        }
        accepted.append(event)
    }
    func requireComplete() throws {
        guard accepted == Self.expected(mode) else {
            throw S0HError.noncanonical
        }
    }
    static func expected(_ mode: S0HEventMode) -> [S0HEvent] {
        switch mode {
        case .adversary:
            return [.adversaryReady, .substitutionReturned, .childDone]
        case .reader, .contender:
            return [.childDone]
        case .successorGate:
            return [.commitWonRiskLatched]
        case .cancelFlow:
            return [.accessorEntered, .accessorPrecommitValidated,
                    .cancelWon, .loserRejected, .accessorReturned,
                    .outerReturned, .callbackDomainQuiescent,
                    .abortCleanupReturned]
        case .commitFlow:
            return [.accessorEntered, .accessorPrecommitValidated,
                    .commitWonRiskLatched, .loserRejected,
                    .exchangeReturned, .endpointsObserved,
                    .accessorReturned, .outerReturned,
                    .callbackDomainQuiescent, .uncertaintyRetained]
        case .lateFlow:
            return [.adversaryReady, .accessorEntered,
                    .accessorPrecommitValidated, .commitWonRiskLatched,
                    .preexchangeNamespaceRechecked,
                    .substitutionReturned, .childDone, .exchangeReturned,
                    .endpointsObserved, .accessorReturned, .outerReturned,
                    .callbackDomainQuiescent, .uncertaintyRetained]
        }
    }
}

private enum S0HLifecycleControlFrame: String {
    case cancellationRequested = "CANCELLATION_REQUESTED"
    case cancellationObserved = "CANCELLATION_OBSERVED"
    case callbackRelease = "CALLBACK_RELEASE"
    case stubbornTaskRelease = "STUBBORN_TASK_RELEASE"
}

private final class S0HPipe: @unchecked Sendable {
    let readFD: Int32, writeFD: Int32
    private let duplex: Bool
    private let readOwner: S0HOwnedDescriptor
    private let writeOwner: S0HOwnedDescriptor
    private let lock = NSLock()
    private var readClosed = false, writeClosed = false
    private var releaseBytesWritten = 0
    init(ledger: S0HResourceLedger, duplex: Bool = false) throws {
        self.duplex = duplex
        let readLease = try ledger.reserve(.harnessFD)
        let writeLease: S0HResourceLease
        do { writeLease = try ledger.reserve(.harnessFD) }
        catch { readLease.releaseAfterJoin(); throw error }
        var descriptors: [Int32] = [-1, -1]
        let creationResult = duplex
            ? socketpair(AF_UNIX, SOCK_STREAM, 0, &descriptors)
            : pipe(&descriptors)
        guard creationResult == 0 else {
            readLease.releaseAfterJoin(); writeLease.releaseAfterJoin(); throw S0HError.system(errno)
        }
        readFD = descriptors[0]; writeFD = descriptors[1]
        let readFlags = fcntl(readFD, F_GETFD)
        let writeFlags = fcntl(writeFD, F_GETFD)
        guard readFlags >= 0, writeFlags >= 0,
              fcntl(readFD, F_SETFD, readFlags | FD_CLOEXEC) == 0,
              fcntl(writeFD, F_SETFD, writeFlags | FD_CLOEXEC) == 0,
              fcntl(writeFD, F_SETNOSIGPIPE, 1) == 0,
              (!duplex || fcntl(readFD, F_SETNOSIGPIPE, 1) == 0) else {
            let saved = errno
            guard close(readFD) == 0 else { throw S0HError.system(errno) }
            readLease.releaseAfterJoin()
            guard close(writeFD) == 0 else { throw S0HError.system(errno) }
            writeLease.releaseAfterJoin()
            throw S0HError.system(saved)
        }
        readOwner = S0HOwnedDescriptor(fd: readFD, lease: readLease)
        writeOwner = S0HOwnedDescriptor(fd: writeFD, lease: writeLease)
    }
    func closeReadAfterJoin() throws {
        try lock.withLock {
            guard !readClosed else { return }
            try readOwner.closeAfterUse()
            readClosed = true
        }
    }
    func closeWriteAfterJoin() throws {
        try lock.withLock {
            guard !writeClosed else { return }
            try writeOwner.closeAfterUse()
            writeClosed = true
        }
    }
    func writeRelease(count releaseCount: Int = 1) throws {
        try lock.withLock {
            guard !writeClosed, releaseBytesWritten == 0,
                  (1...2).contains(releaseCount) else {
                throw S0HError.stale
            }
            try writeAll(Data(repeating: 1, count: releaseCount))
            releaseBytesWritten = releaseCount
        }
    }

    func writeFollowupRelease() throws {
        try lock.withLock {
            guard !writeClosed, releaseBytesWritten == 1 else {
                throw S0HError.stale
            }
            try writeAll(Data([1]))
            releaseBytesWritten = 2
        }
    }

    func readRelease(
        timeout: TimeInterval = S0HLimits.childTimeout
    ) throws {
        let timeoutNanos = UInt64(max(0, timeout) * 1_000_000_000)
        let start = DispatchTime.now().uptimeNanoseconds
        while true {
            let elapsed = DispatchTime.now().uptimeNanoseconds &- start
            guard elapsed < timeoutNanos else { throw S0HError.timeout }
            let remaining = timeoutNanos - elapsed
            var descriptor = pollfd(
                fd: readFD, events: Int16(POLLIN | POLLHUP), revents: 0)
            let milliseconds = Int32(min(
                (remaining + 999_999) / 1_000_000,
                UInt64(Int32.max)))
            let result = Darwin.poll(&descriptor, 1, milliseconds)
            if result < 0, errno == EINTR { continue }
            guard result > 0,
                  descriptor.revents & Int16(POLLIN) != 0,
                  descriptor.revents & Int16(POLLNVAL) == 0 else {
                throw result == 0 ? S0HError.timeout : S0HError.childFailed
            }
            var release: UInt8 = 0
            guard Darwin.read(readFD, &release, 1) == 1, release == 1 else {
                throw S0HError.childFailed
            }
            return
        }
    }

    func writeEvent(_ event: S0HEvent) throws {
        let bytes = Data((event.rawValue + "\n").utf8)
        guard bytes.count <= S0HLimits.eventBytes else {
            throw S0HError.oversized
        }
        try lock.withLock { try writeAll(bytes) }
    }

    func writeProtocolFailureBytes(_ bytes: Data) throws {
        guard bytes.count <= S0HLimits.eventBytes + 1 else {
            throw S0HError.oversized
        }
        try lock.withLock { try writeAll(bytes) }
    }

    func writeControllerProtocolFailureBytes(_ bytes: Data) throws {
        guard duplex, bytes.count <= S0HLimits.eventBytes + 1 else {
            throw S0HError.policy
        }
        try lock.withLock {
            guard !readClosed else { throw S0HError.stale }
            try writeAll(bytes, fd: readFD)
        }
    }

    func writeLifecycleFrame(_ frame: S0HLifecycleControlFrame) throws {
        try writeProtocolFailureBytes(Data((frame.rawValue + "\n").utf8))
    }

    func readLifecycleFrame(
        _ expected: S0HLifecycleControlFrame,
        timeout: TimeInterval = S0HLimits.childTimeout
    ) throws {
        guard try readBoundedLifecycleFrame(from: readFD, timeout: timeout)
                == expected.rawValue else {
            throw S0HError.noncanonical
        }
    }

    func writeReverseLifecycleFrame(
        _ frame: S0HLifecycleControlFrame
    ) throws {
        try writeControllerProtocolFailureBytes(
            Data((frame.rawValue + "\n").utf8))
    }

    func readReverseLifecycleFrame(
        _ expected: S0HLifecycleControlFrame,
        timeout: TimeInterval = S0HLimits.childTimeout
    ) throws {
        guard duplex,
              try readBoundedLifecycleFrame(from: writeFD, timeout: timeout)
                == expected.rawValue else {
            throw S0HError.noncanonical
        }
    }

    private func readBoundedLifecycleFrame(
        from fd: Int32,
        timeout: TimeInterval
    ) throws -> String {
        let deadline = DispatchTime.now().uptimeNanoseconds
            &+ UInt64(max(0, timeout) * 1_000_000_000)
        var bytes = Data()
        while bytes.count <= S0HLimits.eventBytes {
            let now = DispatchTime.now().uptimeNanoseconds
            guard now < deadline else { throw S0HError.timeout }
            var descriptor = pollfd(
                fd: fd, events: Int16(POLLIN | POLLHUP), revents: 0)
            let remaining = deadline - now
            let milliseconds = Int32(min(
                (remaining + 999_999) / 1_000_000,
                UInt64(Int32.max)))
            let result = Darwin.poll(&descriptor, 1, milliseconds)
            if result < 0, errno == EINTR { continue }
            guard result > 0,
                  descriptor.revents & Int16(POLLIN) != 0,
                  descriptor.revents & Int16(POLLNVAL) == 0 else {
                throw result == 0 ? S0HError.timeout : S0HError.childFailed
            }
            var byte: UInt8 = 0
            let count = Darwin.read(fd, &byte, 1)
            if count < 0, errno == EINTR { continue }
            guard count == 1 else { throw S0HError.childFailed }
            if byte == 10 {
                guard !bytes.isEmpty,
                      let frame = String(data: bytes, encoding: .utf8)
                        else { throw S0HError.noncanonical }
                return frame
            }
            bytes.append(byte)
        }
        throw S0HError.oversized
    }

    private func writeAll(_ data: Data, fd: Int32? = nil) throws {
        guard !writeClosed else { throw S0HError.stale }
        let targetFD = fd ?? writeFD
        try data.withUnsafeBytes { raw in
            var offset = 0
            while offset < raw.count {
                let count = Darwin.write(
                    targetFD, raw.baseAddress!.advanced(by: offset),
                    raw.count - offset)
                if count < 0, errno == EINTR { continue }
                guard count > 0 else {
                    throw S0HError.system(errno == 0 ? EIO : errno)
                }
                offset += count
            }
        }
    }
}

private final class S0HRegistrySuccessorGate: @unchecked Sendable {
    private let eventPipe: S0HPipe
    private let releasePipe: S0HPipe
    private let eventChannel: S0HEventChannel
    private let lock = NSLock()
    private var registryStopped = false
    private var controllerObserved = false
    private var controllerReleased = false
    private var closed = false

    init(ledger: S0HResourceLedger) throws {
        eventPipe = try S0HPipe(ledger: ledger)
        releasePipe = try S0HPipe(ledger: ledger)
        eventChannel = S0HEventChannel(
            fd: eventPipe.readFD, mode: .successorGate)
    }

    func registryStopBeforeFixedSuccessor() throws {
        try lock.withLock {
            guard !registryStopped, !closed else { throw S0HError.stale }
            registryStopped = true
        }
        try eventPipe.writeEvent(.commitWonRiskLatched)
        try releasePipe.readRelease()
    }

    func controllerWaitForRiskLatch() throws {
        guard try eventChannel.read() == .commitWonRiskLatched else {
            throw S0HError.noncanonical
        }
        try eventChannel.requireComplete()
        try lock.withLock {
            guard registryStopped, !controllerObserved else {
                throw S0HError.stale
            }
            controllerObserved = true
        }
    }

    func controllerReleaseFixedSuccessor() throws {
        try lock.withLock {
            guard controllerObserved, !controllerReleased else {
                throw S0HError.stale
            }
            controllerReleased = true
        }
        try releasePipe.writeRelease()
    }

    func closeAfterRegistryJoin() throws {
        try lock.withLock {
            guard registryStopped, controllerObserved, controllerReleased,
                  !closed else { throw S0HError.policy }
            closed = true
        }
        try eventPipe.closeWriteAfterJoin()
        try releasePipe.closeReadAfterJoin()
        try releasePipe.closeWriteAfterJoin()
        try eventChannel.requireEOF()
        try eventPipe.closeReadAfterJoin()
    }
}

private final class S0HEventChannel {
    private let fd: Int32, machine: S0HEventStateMachine
    private var total = 0
    init(fd: Int32, mode: S0HEventMode) { self.fd = fd; machine = .init(mode: mode) }
    func read(timeout: TimeInterval = S0HLimits.childTimeout) throws -> S0HEvent {
        var bytes = Data(), byte: UInt8 = 0
        let deadline = monotonicDeadline(timeout)
        while true {
            try waitUntilReadable(deadline: deadline)
            let count = Darwin.read(fd, &byte, 1)
            if count < 0, errno == EINTR { continue }
            guard count == 1 else { throw S0HError.childFailed }
            total += 1
            guard total <= S0HLimits.eventBytes else { throw S0HError.oversized }
            if byte == 10 { break }
            bytes.append(byte)
        }
        guard !bytes.isEmpty, let string = String(data: bytes, encoding: .utf8),
              let event = S0HEvent(rawValue: string) else { throw S0HError.noncanonical }
        try machine.accept(event)
        return event
    }
    func requireComplete() throws { try machine.requireComplete() }
    func requireEOF(timeout: TimeInterval = S0HLimits.terminationGrace) throws {
        try waitUntilReadable(deadline: monotonicDeadline(timeout))
        var byte: UInt8 = 0
        let count = Darwin.read(fd, &byte, 1)
        guard count == 0 else {
            if count > 0 {
                total += 1
                if total > S0HLimits.eventBytes { throw S0HError.oversized }
            }
            throw S0HError.noncanonical
        }
    }
    private func monotonicDeadline(_ timeout: TimeInterval) -> UInt64 {
        DispatchTime.now().uptimeNanoseconds
            &+ UInt64(max(0, timeout) * 1_000_000_000)
    }
    private func waitUntilReadable(deadline: UInt64) throws {
        while true {
            let now = DispatchTime.now().uptimeNanoseconds
            guard now < deadline else { throw S0HError.timeout }
            let remaining = deadline - now
            var descriptor = pollfd(fd: fd, events: Int16(POLLIN | POLLHUP), revents: 0)
            let milliseconds = Int32(min(
                (remaining + 999_999) / 1_000_000,
                UInt64(Int32.max)))
            let result = Darwin.poll(&descriptor, 1, milliseconds)
            if result < 0, errno == EINTR { continue }
            guard result > 0,
                  descriptor.revents & Int16(POLLIN | POLLHUP) != 0,
                  descriptor.revents & Int16(POLLNVAL) == 0 else {
                throw result == 0 ? S0HError.timeout : S0HError.childFailed
            }
            return
        }
    }
}

private enum S0HAuthenticatedChildEventWriter {
    static func write(_ event: S0HEvent) throws {
        try writeFrame(event.rawValue)
    }

    static func writeProtocolFault() throws {
        try writeFrame("CHILD_PROTOCOL_FAULT")
    }

    private static func writeFrame(_ frame: String) throws {
        let bytes = Data((frame + "\n").utf8)
        guard bytes.count <= S0HLimits.eventBytes,
              fcntl(248, F_GETFD) >= 0 else {
            throw S0HError.descriptorMismatch
        }
        try bytes.withUnsafeBytes { raw in
            var offset = 0
            while offset < raw.count {
                let count = Darwin.write(
                    248, raw.baseAddress!.advanced(by: offset),
                    raw.count - offset)
                if count < 0, errno == EINTR { continue }
                guard count > 0 else {
                    throw S0HError.system(errno == 0 ? EIO : errno)
                }
                offset += count
            }
        }
    }
}

private final class S0HTaskHandle: @unchecked Sendable {
    enum State: Equatable { case running, cancellationRequested, joined }
    private let group = DispatchGroup(), lease: S0HResourceLease
    private let lock = NSLock()
    private let requestCancellation: @Sendable () -> Void
    private var result: Result<Void, Error>?
    private var storageState: State = .running
    private var joining = false
    var state: State { lock.withLock { storageState } }
    var hasCompletedBody: Bool { lock.withLock { result != nil } }
    init(ledger: S0HResourceLedger,
         requestCancellation: @escaping @Sendable () -> Void = {},
         body: @escaping @Sendable () throws -> Void) throws {
        lease = try ledger.reserve(.task)
        self.requestCancellation = requestCancellation
        group.enter()
        DispatchQueue.global(qos: .userInitiated).async {
            let value: Result<Void, Error>
            do { try body(); value = .success(()) } catch { value = .failure(error) }
            self.lock.withLock { self.result = value }
            self.group.leave()
        }
    }
    func join(timeout: TimeInterval = 10) throws {
        try lock.withLock {
            guard storageState != .joined, !joining else {
                throw S0HError.stale
            }
            joining = true
        }
        var primaryTimedOut = false
        let completed = group.wait(timeout: .now() + timeout) == .success
        if !completed {
            primaryTimedOut = true
            let shouldCancel = lock.withLock { () -> Bool in
                if storageState == .running {
                    storageState = .cancellationRequested
                    return true
                }
                return false
            }
            if shouldCancel { requestCancellation() }
            // A timeout changes the requested outcome, never the ownership
            // rule. The exact task is still joined before this method returns.
            group.wait()
        }
        let taskResult = lock.withLock { () -> Result<Void, Error>? in
            storageState = .joined
            joining = false
            return result
        }
        lease.releaseAfterJoin()
        if primaryTimedOut { throw S0HError.timeout }
        try taskResult?.get()
    }
}

private enum S0HLifecycleProbe {
    static func exercise() throws {
        try exerciseCapPlusOne()
        try exerciseDescriptorAllowlist()
        try exerciseEventProtocol()
        try exerciseEveryDeclaredBarrierAndPipeFault()
    }

    private static func exerciseCapPlusOne() throws {
        XCTAssertNil(S0HGlobalAdmissionEnvelope.reserve(
            logicalBytes: S0HLimits.logicalEnvelopeBytes + 1,
            transactionFDs: 30, harnessFDs: 24, tasks: 4, children: 2))
        XCTAssertNil(S0HGlobalAdmissionEnvelope.reserve(
            logicalBytes: S0HLimits.logicalEnvelopeBytes,
            transactionFDs: 31, harnessFDs: 24, tasks: 4, children: 2))
        XCTAssertNil(S0HGlobalAdmissionEnvelope.reserve(
            logicalBytes: S0HLimits.logicalEnvelopeBytes,
            transactionFDs: 30, harnessFDs: 25, tasks: 4, children: 2))
        XCTAssertNil(S0HGlobalAdmissionEnvelope.reserve(
            logicalBytes: S0HLimits.logicalEnvelopeBytes,
            transactionFDs: 30, harnessFDs: 24, tasks: 5, children: 2))
        XCTAssertNil(S0HGlobalAdmissionEnvelope.reserve(
            logicalBytes: S0HLimits.logicalEnvelopeBytes,
            transactionFDs: 30, harnessFDs: 24, tasks: 4, children: 3))
        XCTAssertFalse(S0HGlobalAdmissionEnvelope.isHeld)
        let admissionEnvelope = try XCTUnwrap(
            S0HGlobalAdmissionEnvelope.reserve(
                logicalBytes: S0HLimits.logicalEnvelopeBytes,
                transactionFDs: 30, harnessFDs: 24,
                tasks: 4, children: 2))
        XCTAssertTrue(S0HGlobalAdmissionEnvelope.isHeld)
        XCTAssertNil(S0HGlobalAdmissionEnvelope.reserve(
            logicalBytes: S0HLimits.logicalEnvelopeBytes,
            transactionFDs: 30, harnessFDs: 24, tasks: 4, children: 2))
        admissionEnvelope.release()
        XCTAssertFalse(S0HGlobalAdmissionEnvelope.isHeld)

        let joinedTaskLedger = S0HResourceLedger()
        let cancellationChannel = try S0HPipe(
            ledger: joinedTaskLedger, duplex: true)
        let channelError = S0HResultBox<Error>()
        let task = try S0HTaskHandle(
            ledger: joinedTaskLedger,
            requestCancellation: {
                do {
                    try cancellationChannel.writeLifecycleFrame(
                        .cancellationRequested)
                } catch { channelError.store(error) }
            }) {
                do {
                    try cancellationChannel.readLifecycleFrame(
                        .cancellationRequested)
                    try cancellationChannel.writeReverseLifecycleFrame(
                        .cancellationObserved)
                } catch { channelError.store(error) }
            }
        XCTAssertThrowsError(try task.join(timeout: 0.01))
        try cancellationChannel.readReverseLifecycleFrame(
            .cancellationObserved)
        XCTAssertNil(channelError.value)
        try cancellationChannel.closeWriteAfterJoin()
        try cancellationChannel.closeReadAfterJoin()
        XCTAssertEqual(joinedTaskLedger.snapshot, .zero)
        XCTAssertThrowsError(try task.join())

    }

    private static func exerciseDescriptorAllowlist() throws {
        try S0HSpawnDescriptorPolicy.validate(entry: .reader, inherited: [
            (10, 200, .transactionFD), (11, 224, .transactionFD),
            (12, 248, .harnessFD), (13, 249, .harnessFD),
        ])
        try S0HSpawnDescriptorPolicy.validate(entry: .contender, inherited: [
            (10, 224, .transactionFD), (11, 248, .harnessFD),
            (12, 249, .harnessFD),
        ])
        try S0HSpawnDescriptorPolicy.validate(entry: .adversary, inherited: [
            (10, 200, .transactionFD), (11, 248, .harnessFD),
            (12, 249, .harnessFD), (13, 250, .transactionFD),
            (14, 264, .transactionFD),
        ])
        XCTAssertThrowsError(try S0HSpawnDescriptorPolicy.validate(entry: .adversary, inherited: [
            (10, 200, .transactionFD), (11, 224, .transactionFD),
            (12, 248, .harnessFD), (13, 249, .harnessFD),
            (14, 250, .transactionFD), (15, 264, .transactionFD),
        ]))
        XCTAssertThrowsError(try S0HSpawnDescriptorPolicy.validate(entry: .contender, inherited: [
            (10, 224, .transactionFD), (11, 248, .transactionFD),
            (12, 249, .harnessFD),
        ]))
        XCTAssertThrowsError(try S0HSpawnDescriptorPolicy.validate(entry: .reader, inherited: [
            (10, 200, .transactionFD), (10, 224, .transactionFD),
            (12, 248, .harnessFD), (13, 249, .harnessFD),
        ]))
        XCTAssertThrowsError(try S0HSpawnDescriptorPolicy.validate(entry: .reader, inherited: [
            (10, 200, .transactionFD), (11, 224, .transactionFD),
            (12, 248, .harnessFD), (13, 272, .harnessFD),
        ]))
    }

    private static func exerciseEventProtocol() throws {
        try withEventBytes("ADVERSARY_READY\nSUBSTITUTION_RETURNED\nCHILD_DONE\n") { channel in
            XCTAssertEqual(try channel.read(), .adversaryReady)
            XCTAssertEqual(try channel.read(), .substitutionReturned)
            XCTAssertEqual(try channel.read(), .childDone)
            try channel.requireComplete(); try channel.requireEOF()
        }
        try withEventBytes("ADVERSARY_READY\nADVERSARY_READY\n") { channel in
            XCTAssertEqual(try channel.read(), .adversaryReady)
            XCTAssertThrowsError(try channel.read())
        }
        try withEventBytes("SUBSTITUTION_RETURNED\n") { channel in
            XCTAssertThrowsError(try channel.read())
        }
        try withEventBytes("NOT_AN_EVENT\n") { channel in
            XCTAssertThrowsError(try channel.read())
        }
        try withEventBytes("ADVERSARY_READY\nSUBSTITUTION_RETURNED\n") { channel in
            XCTAssertEqual(try channel.read(), .adversaryReady)
            XCTAssertEqual(try channel.read(), .substitutionReturned)
            XCTAssertThrowsError(try channel.requireComplete())
        }
        try withEventBytes("") { channel in
            XCTAssertThrowsError(try channel.read())
        }
        let oversized = Data(repeating: UInt8(ascii: "X"), count: S0HLimits.eventBytes + 1)
        try withEventBytes(oversized) { channel in
            XCTAssertThrowsError(try channel.read())
        }
    }

    private static func exerciseEveryDeclaredBarrierAndPipeFault() throws {
        let flows: [S0HEventMode] = [.cancelFlow, .commitFlow, .lateFlow]
        let declared = Set(S0HEvent.allCasesForFailureMatrix)
        let covered = Set(flows.flatMap(S0HEventStateMachine.expected))
        XCTAssertEqual(covered, declared)
        for mode in flows {
            let sequence = S0HEventStateMachine.expected(mode)
            try exerciseJoinedFlow(sequence, mode: mode)
            for index in sequence.indices {
                let missing = Array(sequence[..<index])
                try withEventBytes(eventBytes(missing), mode: mode) { channel in
                    for _ in missing { _ = try channel.read() }
                    XCTAssertThrowsError(try channel.read(timeout: 0.01),
                                         "missing barrier \(sequence[index])")
                }
                var duplicate = Array(sequence[...index])
                duplicate.append(sequence[index])
                try withEventBytes(eventBytes(duplicate), mode: mode) { channel in
                    for _ in 0...index { _ = try channel.read() }
                    XCTAssertThrowsError(try channel.read(),
                                         "duplicate barrier \(sequence[index])")
                }
                if index + 1 < sequence.count {
                    var outOfOrder = sequence
                    outOfOrder.swapAt(index, index + 1)
                    try withEventBytes(eventBytes(outOfOrder), mode: mode) { channel in
                        for _ in 0..<index { _ = try channel.read() }
                        XCTAssertThrowsError(try channel.read(),
                                             "out-of-order barrier \(sequence[index])")
                    }
                }
            }
        }

        let partialLedger = S0HResourceLedger()
        let partialPipe = try S0HPipe(ledger: partialLedger)
        try partialPipe.writeProtocolFailureBytes(Data("ACCESSOR_ENTERED".utf8))
        try partialPipe.closeWriteAfterJoin()
        let partial = S0HEventChannel(fd: partialPipe.readFD, mode: .cancelFlow)
        XCTAssertThrowsError(try partial.read())
        try partialPipe.closeReadAfterJoin()
        XCTAssertEqual(partialLedger.snapshot, .zero)

        let timeoutLedger = S0HResourceLedger()
        let timeoutPipe = try S0HPipe(ledger: timeoutLedger)
        let timeoutChannel = S0HEventChannel(
            fd: timeoutPipe.readFD, mode: .cancelFlow)
        XCTAssertThrowsError(try timeoutChannel.read(timeout: 0.01))
        try timeoutPipe.closeWriteAfterJoin()
        try timeoutPipe.closeReadAfterJoin()
        XCTAssertEqual(timeoutLedger.snapshot, .zero)

        let epipeLedger = S0HResourceLedger()
        let epipe = try S0HPipe(ledger: epipeLedger)
        try epipe.closeReadAfterJoin()
        XCTAssertThrowsError(try epipe.writeEvent(.accessorEntered))
        try epipe.closeWriteAfterJoin()
        XCTAssertEqual(epipeLedger.snapshot, .zero)
    }

    private static func exerciseJoinedFlow(
        _ sequence: [S0HEvent], mode: S0HEventMode
    ) throws {
        let ledger = S0HResourceLedger()
        let pipe = try S0HPipe(ledger: ledger)
        let writer = try S0HTaskHandle(ledger: ledger) {
            for event in sequence {
                try pipe.writeEvent(event)
            }
        }
        let channel = S0HEventChannel(fd: pipe.readFD, mode: mode)
        for expected in sequence { XCTAssertEqual(try channel.read(), expected) }
        try channel.requireComplete()
        try writer.join()
        try pipe.closeWriteAfterJoin()
        try channel.requireEOF()
        try pipe.closeReadAfterJoin()
        XCTAssertEqual(ledger.snapshot, .zero)
    }

    private static func eventBytes(_ events: [S0HEvent]) -> Data {
        Data(events.map({ $0.rawValue + "\n" }).joined().utf8)
    }

    private static func withEventBytes(
        _ string: String,
        body: (S0HEventChannel) throws -> Void
    ) throws {
        try withEventBytes(Data(string.utf8), body: body)
    }

    private static func withEventBytes(
        _ bytes: Data,
        mode: S0HEventMode = .adversary,
        body: (S0HEventChannel) throws -> Void
    ) throws {
        let ledger = S0HResourceLedger()
        let pipe = try S0HPipe(ledger: ledger)
        try pipe.writeProtocolFailureBytes(bytes)
        try pipe.closeWriteAfterJoin()
        let channel = S0HEventChannel(fd: pipe.readFD, mode: mode)
        try body(channel)
        try pipe.closeReadAfterJoin()
        XCTAssertEqual(ledger.snapshot, .zero)
    }
}

private final class S0HCallbackDomain: @unchecked Sendable {
    private let lock = NSLock(), group = DispatchGroup()
    private let ledger: S0HResourceLedger
    private unowned let registry: S0HTransactionCapabilityRegistry
    private var open = true, leases: [S0HResourceLease] = []
    private var cancellationRequests: [@Sendable () -> Void] = []
    private var closeCompleted = false
    init(ledger: S0HResourceLedger, registry: S0HTransactionCapabilityRegistry) {
        self.ledger = ledger; self.registry = registry
    }
    func register(
        requestCancellation: @escaping @Sendable () -> Void = {},
        _ callback: @escaping @Sendable () -> Void
    ) throws {
        let lease = try ledger.reserve(.task)
        try lock.withLock {
            guard open else { lease.releaseAfterJoin(); throw S0HError.policy }
            leases.append(lease)
            cancellationRequests.append(requestCancellation)
            group.enter()
        }
        DispatchQueue.global(qos: .userInitiated).async { callback(); self.group.leave() }
    }

    func beginInlineCallback() throws -> S0HInlineCallbackLease {
        let lease = try ledger.reserve(.task)
        try lock.withLock {
            guard open else { lease.releaseAfterJoin(); throw S0HError.policy }
            leases.append(lease); group.enter()
        }
        return S0HInlineCallbackLease { self.group.leave() }
    }
    func joinRegisteredCallbacks(
        timeout: TimeInterval = S0HLimits.childTimeout
    ) throws {
        let timedOut = group.wait(timeout: .now() + timeout) != .success
        if timedOut {
            let requests = lock.withLock { cancellationRequests }
            requests.forEach { $0() }
            group.wait()
            registry.submit(.callbackJoinFailed)
            throw S0HError.timeout
        }
    }
    func closeAdmissionAndJoinCallbacks(timeout: TimeInterval = 10) throws {
        lock.withLock { open = false }
        let timedOut = group.wait(timeout: .now() + timeout) != .success
        if timedOut {
            let requests = lock.withLock { cancellationRequests }
            requests.forEach { $0() }
            // Do not report or return a callback timeout while any callback can
            // still touch registry/descriptor state.
            group.wait()
        }
        let values = lock.withLock {
            let values = leases
            leases.removeAll()
            cancellationRequests.removeAll()
            return values
        }
        values.forEach { $0.releaseAfterJoin() }
        lock.withLock { closeCompleted = true }
        if timedOut {
            registry.submit(.callbackJoinFailed)
            throw S0HError.timeout
        }
    }

    var isClosedAndJoined: Bool { lock.withLock { closeCompleted } }
}

private final class S0HInlineCallbackLease {
    private let lock = NSLock()
    private var finished = false
    private let finishBody: () -> Void
    init(_ finishBody: @escaping () -> Void) { self.finishBody = finishBody }
    func finish() {
        lock.withLock {
            guard !finished else { return }
            finished = true; finishBody()
        }
    }
}

private final class S0HResultBox<Value>: @unchecked Sendable {
    private let lock = NSLock(); private var storage: Value?
    func store(_ value: Value) { lock.withLock { storage = value } }
    var value: Value? { lock.withLock { storage } }
}

private struct S0HAdmissionHarnessResult {
    let cancel: S0HCancelResult, commit: S0HCommitResult
}
private enum S0HCoordinatorTimingMode: CaseIterable, Equatable {
    case accessorBeforeOuter
    case outerBeforeAccessor
    case postOuterPreQuiescenceFault
}
private final class S0HInjectedCoordinatorAdapter {
    private let fixture: S0HStageReadyFixture
    private let domain: S0HCallbackDomain
    init(fixture: S0HStageReadyFixture, domain: S0HCallbackDomain) {
        self.fixture = fixture; self.domain = domain
    }

    func coordinate(
        mode: S0HCoordinatorTimingMode = .accessorBeforeOuter,
        _ accessor: @escaping @Sendable () -> Void
    ) throws -> S0HTaskHandle {
        try S0HTaskHandle(ledger: fixture.ledger) {
            if mode == .outerBeforeAccessor {
                let stopped = self.fixture.audit.event(.outerReturned)
                self.fixture.noteOuterReturned()
                self.fixture.registry.submit(.coordinatorOuterReturnAmbiguous)
                if stopped { throw S0HError.noncanonical }
            }
            try self.domain.register {
                accessor()
            }
            try self.domain.joinRegisteredCallbacks()
            if mode != .outerBeforeAccessor {
                let stopped = self.fixture.audit.event(.outerReturned)
                self.fixture.noteOuterReturned()
                if stopped { throw S0HError.noncanonical }
            }
            if mode == .postOuterPreQuiescenceFault {
                self.fixture.registry.submit(.scopeFailed)
            }
        }
    }
}

private final class S0HAdmissionHarness {
    private unowned let fixture: S0HStageReadyFixture
    private let preparedLifecycleChannels: S0HLateLifecycleChannels?
    init(
        fixture: S0HStageReadyFixture,
        preparedLifecycleChannels: S0HLateLifecycleChannels? = nil
    ) {
        self.fixture = fixture
        self.preparedLifecycleChannels = preparedLifecycleChannels
    }

    func runCancellationFirst(
        barrierControllerOwnsOneContender: Bool = false
    ) throws -> S0HAdmissionHarnessResult {
        try run(first: .cancel,
                barrierControllerOwnsOneContender:
                    barrierControllerOwnsOneContender)
    }
    func runCommitFirst(
        barrierControllerOwnsOneContender: Bool = false
    ) throws -> S0HAdmissionHarnessResult {
        try run(first: .commit,
                barrierControllerOwnsOneContender:
                    barrierControllerOwnsOneContender)
    }
    private enum First: Equatable { case cancel, commit }
    private func run(
        first: First,
        barrierControllerOwnsOneContender: Bool
    ) throws -> S0HAdmissionHarnessResult {
        let lifecycleChannels = try preparedLifecycleChannels
            ?? fixture.prepareAdmissionOperationLifecycleChannels()
        let domain = S0HCallbackDomain(
            ledger: fixture.ledger, registry: fixture.registry)
        let adapter = S0HInjectedCoordinatorAdapter(
            fixture: fixture, domain: domain)
        let accessorFlowError = S0HResultBox<Error>()
        let cancelResult = S0HResultBox<S0HCancelResult>()
        let commitResult = S0HResultBox<S0HCommitResult>()
        let contenderError = S0HResultBox<Error>()
        if first == .commit {
            try fixture.prepareRegistryOwnedSuccessorGate()
        }
        let runCancel: @Sendable () -> Void = {
            do {
                let result: S0HCancelResult
                if first == .cancel {
                    result = try self.fixture.cancelCurrentAdmission()
                } else {
                    result = try self.fixture.registry.requestCancellationAfterCommit()
                }
                cancelResult.store(result)
                let stopped: Bool
                if case .cancelWon = result {
                    stopped = self.fixture.audit.event(.cancelWon)
                } else {
                    stopped = self.fixture.audit.event(.loserRejected)
                }
                if stopped { contenderError.store(S0HError.noncanonical) }
            } catch { contenderError.store(error) }
        }
        let runCommit: @Sendable () -> Void = {
            do {
                let result = try self.fixture.commitCurrentAdmission()
                commitResult.store(result)
                if result == .rejected {
                    if self.fixture.audit.event(.loserRejected) {
                        contenderError.store(S0HError.noncanonical)
                    }
                }
            } catch { contenderError.store(error) }
        }
        let outer = try adapter.coordinate {
            let stoppedAtEntry = self.fixture.audit.event(.accessorEntered)
            do {
                try lifecycleChannels.operationPublishAccessorBoundary(
                    .accessorEntered)
            } catch {
                self.fixture.registry.submit(.pipeFailed)
                accessorFlowError.store(error)
                return
            }
            defer {
                if self.fixture.audit.event(.accessorReturned) {
                    accessorFlowError.store(S0HError.noncanonical)
                }
                self.fixture.noteAccessorReturned()
            }
            if stoppedAtEntry {
                accessorFlowError.store(S0HError.noncanonical)
                do {
                    try lifecycleChannels
                        .operationPublishAdmissionAccessorEndedEarly()
                } catch {
                    self.fixture.registry.submit(.pipeFailed)
                    accessorFlowError.store(error)
                }
                return
            }
            do { try self.fixture.finalPrecommitValidation() }
            catch {
                self.fixture.registry.submit(.descriptorFailed)
                accessorFlowError.store(error)
                do {
                    try lifecycleChannels
                        .operationPublishAdmissionAccessorEndedEarly()
                } catch {
                    self.fixture.registry.submit(.pipeFailed)
                    accessorFlowError.store(error)
                }
                return
            }
            let stoppedAfterValidation = self.fixture.audit.event(
                .accessorPrecommitValidated)
            do {
                try lifecycleChannels.operationPublishAccessorBoundary(
                    .accessorPrecommitValidated)
            } catch {
                self.fixture.registry.submit(.pipeFailed)
                accessorFlowError.store(error)
                return
            }
            if stoppedAfterValidation {
                accessorFlowError.store(S0HError.noncanonical)
                do {
                    try lifecycleChannels
                        .operationPublishAdmissionAccessorEndedEarly()
                } catch {
                    self.fixture.registry.submit(.pipeFailed)
                    accessorFlowError.store(error)
                }
                return
            }
            do {
                try lifecycleChannels.operationPublishAdmissionAccessorReady()
                try lifecycleChannels
                    .operationWaitForAdmissionReadyAcknowledgement()
                var injectedProtocolFault = false
                if barrierControllerOwnsOneContender {
                    switch first {
                    case .cancel:
                        let contender = try S0HTaskHandle(
                            ledger: self.fixture.ledger) {
                                runCancel()
                                runCommit()
                                do {
                                    try lifecycleChannels
                                        .operationPublishCombinedContendersCompleted()
                                } catch {
                                    self.fixture.registry.submit(.pipeFailed)
                                    contenderError.store(error)
                                }
                            }
                        try lifecycleChannels
                            .operationObserveCombinedContendersCompleted()
                        try contender.join()
                    case .commit:
                        let contender = try S0HTaskHandle(
                            ledger: self.fixture.ledger) {
                                runCommit()
                                do {
                                    try lifecycleChannels
                                        .operationPublishBarrierContenderCompletion(
                                            cancel: false)
                                } catch {
                                    self.fixture.registry.submit(.pipeFailed)
                                    contenderError.store(error)
                                }
                            }
                        try self.fixture.controllerWaitForRegistryRiskLatch()
                        runCancel()
                        if !self.fixture.audit
                            .liveBarrierTargetsBeforeRegistryGate {
                            try self.fixture.controllerReleaseRegistrySuccessor()
                        }
                        try lifecycleChannels
                            .operationObserveBarrierContenderCompletion(
                                cancel: false)
                        try contender.join()
                        try self.fixture
                            .closeRegistrySuccessorGateAfterCommitJoin()
                    }
                } else {
                    switch first {
                    case .cancel:
                        let cancelTask = try S0HTaskHandle(
                            ledger: self.fixture.ledger) {
                                runCancel()
                                do {
                                    try lifecycleChannels
                                        .operationPublishInternalContenderCompletion(
                                            cancel: true)
                                } catch {
                                    self.fixture.registry.submit(.pipeFailed)
                                    contenderError.store(error)
                                }
                            }
                        injectedProtocolFault = try lifecycleChannels
                            .operationObserveInternalContenderCompletion(
                                cancel: true)
                        let commitTask = try S0HTaskHandle(
                            ledger: self.fixture.ledger) {
                                runCommit()
                                do {
                                    try lifecycleChannels
                                        .operationPublishInternalContenderCompletion(
                                            cancel: false)
                                } catch {
                                    self.fixture.registry.submit(.pipeFailed)
                                    contenderError.store(error)
                                }
                            }
                        injectedProtocolFault = try lifecycleChannels
                            .operationObserveInternalContenderCompletion(
                                cancel: false) || injectedProtocolFault
                        try cancelTask.join()
                        try commitTask.join()
                    case .commit:
                        let commitTask = try S0HTaskHandle(
                            ledger: self.fixture.ledger) {
                                runCommit()
                                do {
                                    try lifecycleChannels
                                        .operationPublishInternalContenderCompletion(
                                            cancel: false)
                                } catch {
                                    self.fixture.registry.submit(.pipeFailed)
                                    contenderError.store(error)
                                }
                            }
                        try self.fixture.controllerWaitForRegistryRiskLatch()
                        let cancelTask = try S0HTaskHandle(
                            ledger: self.fixture.ledger) {
                                runCancel()
                                do {
                                    try lifecycleChannels
                                        .operationPublishInternalContenderCompletion(
                                            cancel: true)
                                } catch {
                                    self.fixture.registry.submit(.pipeFailed)
                                    contenderError.store(error)
                                }
                            }
                        injectedProtocolFault = try lifecycleChannels
                            .operationObserveInternalContenderCompletion(
                                cancel: true)
                        try self.fixture.controllerReleaseRegistrySuccessor()
                        injectedProtocolFault = try lifecycleChannels
                            .operationObserveInternalContenderCompletion(
                                cancel: false) || injectedProtocolFault
                        try cancelTask.join()
                        try commitTask.join()
                        try self.fixture
                            .closeRegistrySuccessorGateAfterCommitJoin()
                    }
                }
                self.fixture.noteContenderTasksJoined()
                if injectedProtocolFault {
                    self.fixture.registry.submit(.pipeFailed)
                    contenderError.store(S0HError.noncanonical)
                }
                try lifecycleChannels
                    .operationPublishAdmissionAccessorCompleted()
            } catch {
                self.fixture.registry.submit(.pipeFailed)
                accessorFlowError.store(error)
                do {
                    try lifecycleChannels
                        .operationPublishAdmissionAccessorCompleted()
                } catch {
                    accessorFlowError.store(error)
                }
            }
        }
        try lifecycleChannels.controllerObserveAccessorBoundary(
            .accessorEntered)
        let accessorReady = try lifecycleChannels
            .controllerObserveAdmissionAccessorReadyAfterEntry()
        if !accessorReady {
            fixture.noteContenderTasksJoined()
        } else {
            try lifecycleChannels
                .controllerAcknowledgeAdmissionAccessorReady()
        }
        XCTAssertFalse(fixture.ownerResourcesMayRelease)
        var primaryError: Error?
        do { try outer.join() }
        catch { if primaryError == nil { primaryError = error } }
        do { try domain.closeAdmissionAndJoinCallbacks() }
        catch { if primaryError == nil { primaryError = error } }
        if accessorReady {
            do {
                try lifecycleChannels
                    .controllerObserveAdmissionAccessorCompleted()
            } catch { if primaryError == nil { primaryError = error } }
        }
        if primaryError == nil {
            primaryError = contenderError.value ?? accessorFlowError.value
        }
        if fixture.noteCallbackDomainQuiescent(), primaryError == nil {
            primaryError = S0HError.noncanonical
        }
        if primaryError == nil, first == .commit {
            do {
                try fixture.registry
                    .completePostCoordinatorDurableFinalization()
            } catch { primaryError = error }
        }
        if primaryError == nil,
           case .retainedNonquiescent = fixture.registry.terminal {
            primaryError = S0HError.noncanonical
        }
        if primaryError == nil, first == .commit,
           fixture.audit.event(.uncertaintyRetained) {
            primaryError = S0HError.noncanonical
        }
        if !fixture.audit.hasLiveBarrier {
            do { try lifecycleChannels.closeAdmissionChannelsAfterOwnerJoin() }
            catch { if primaryError == nil { primaryError = error } }
            do {
                try fixture.removeBorrowedOperationLifecycleChannels(
                    lifecycleChannels)
            } catch { if primaryError == nil { primaryError = error } }
        }
        if let primaryError {
            throw primaryError
        }
        return .init(cancel: try XCTUnwrap(cancelResult.value),
                     commit: try XCTUnwrap(commitResult.value))
    }
}

private final class S0HCoordinatorBox: @unchecked Sendable {
    let value: NSFileCoordinator
    init(_ value: NSFileCoordinator) { self.value = value }
}
private enum S0HRealCoordinatorStartupInjection: Equatable {
    case none
    case withholdAccessorUntilAbort
}
private final class S0HRealCoordinatorHarness: @unchecked Sendable {
    private unowned let fixture: S0HStageReadyFixture
    private let unwindAudit = S0HRealCoordinatorUnwindAudit()
    init(fixture: S0HStageReadyFixture) { self.fixture = fixture }
    var unwindSnapshot: S0HRealCoordinatorUnwindSnapshot? {
        let snapshot = unwindAudit.snapshot
        return snapshot.attempted.isEmpty ? nil : snapshot
    }
    func run(
        startupInjection: S0HRealCoordinatorStartupInjection = .none,
        controllerTimeout: TimeInterval = S0HLimits.childTimeout,
        fault: S0HRealCoordinatorFault? = nil
    ) throws {
        let lifecycleChannels = try fixture
            .prepareRealFoundationOperationLifecycleChannels()
        let coordinator = S0HCoordinatorBox(NSFileCoordinator(filePresenter: nil))
        let domain = S0HCallbackDomain(ledger: fixture.ledger, registry: fixture.registry)
        let callbackError = S0HResultBox<Error>()
        let outer = try S0HTaskHandle(
            ledger: fixture.ledger,
            requestCancellation: { coordinator.value.cancel() }
        ) {
            var error: NSError?
            var operationError: Error?
            do {
                try lifecycleChannels
                    .operationPublishFoundationInvocationStarted()
                if startupInjection == .withholdAccessorUntilAbort {
                    try lifecycleChannels
                        .operationPublishRealCoordinatorAbortWaitReady()
                    // The controller deadline must expire first so its abort
                    // frame, rather than a competing owner-side timeout, is
                    // the chronology oracle for this injected startup row.
                    let ownerAbortWait = max(controllerTimeout * 4, 0.08)
                    try lifecycleChannels.operationWaitForRealCoordinatorAbort(
                        timeout: ownerAbortWait)
                } else {
                    coordinator.value.coordinate(
                        writingItemAt: self.fixture.sourceURL,
                        options: [], error: &error
                    ) { accessorURL in
                        let callback: S0HInlineCallbackLease
                        do { callback = try domain.beginInlineCallback() }
                        catch {
                            self.fixture.registry.submit(.protocolFailed)
                            callbackError.store(error)
                            do {
                                try lifecycleChannels
                                    .operationPublishAdmissionAccessorEndedEarly()
                            } catch { callbackError.store(error) }
                            return
                        }
                        defer {
                            self.fixture.audit.event(.accessorReturned)
                            self.fixture.noteAccessorReturned()
                            do {
                                try lifecycleChannels
                                    .operationPublishAdmissionAccessorCompleted()
                            } catch { callbackError.store(error) }
                            callback.finish()
                        }
                        self.fixture.audit.event(.accessorEntered)
                        do {
                            try lifecycleChannels
                                .operationPublishAccessorBoundary(
                                    .accessorEntered)
                        } catch {
                            self.fixture.registry.submit(.pipeFailed)
                            callbackError.store(error)
                            return
                        }
                        do {
                            try self.fixture.finalPrecommitValidation(
                                accessorURL: accessorURL)
                        } catch {
                            self.fixture.registry.submit(.descriptorFailed)
                            callbackError.store(error)
                            do {
                                try lifecycleChannels
                                    .operationPublishAdmissionAccessorEndedEarly()
                            } catch { callbackError.store(error) }
                            return
                        }
                        self.fixture.audit.event(.accessorPrecommitValidated)
                        do {
                            try lifecycleChannels
                                .operationPublishAccessorBoundary(
                                    .accessorPrecommitValidated)
                            try lifecycleChannels
                                .operationPublishAdmissionAccessorReady()
                            try lifecycleChannels
                                .operationWaitForAdmissionReadyAcknowledgement()
                            try lifecycleChannels
                                .operationWaitForAccessorRelease()
                        } catch {
                            self.fixture.registry.submit(.pipeFailed)
                            callbackError.store(error)
                        }
                    }
                }
            } catch {
                operationError = error
            }
            self.fixture.recordFoundationResult(error)
            self.fixture.audit.event(.outerReturned)
            self.fixture.noteOuterReturned()
            if fault == .outerBodyPublication {
                self.fixture.registry.submit(.pipeFailed)
                throw S0HError.injected
            }
            try lifecycleChannels.operationPublishFoundationOuterReturned()
            if fault == .outerJoinBodyPropagation {
                self.fixture.registry.submit(.protocolFailed)
                throw S0HError.injected
            }
            if let operationError { throw operationError }
        }
        var outerJoined = false
        var domainClosed = false
        var channelsClosed = false
        var channelsRemoved = false
        var parentsRestored = false
        do {
            try wait(.invocationStarted) {
                try lifecycleChannels.controllerObserveFoundationInvocationStarted(
                    timeout: controllerTimeout)
            }
            if startupInjection == .withholdAccessorUntilAbort {
                try lifecycleChannels
                    .controllerObserveRealCoordinatorAbortWaitReady(
                        timeout: controllerTimeout)
            }
            let accessorEntered = try wait(
                .accessorEnteredOrOuterReturned
            ) {
                try lifecycleChannels
                    .controllerObserveFoundationAccessorOrOuterReturned(
                        timeout: controllerTimeout)
            }
            guard accessorEntered else {
                if let callbackError = callbackError.value {
                    throw callbackError
                }
                let foundationResult = try XCTUnwrap(
                    fixture.foundationOuterResult)
                throw S0HError.realCoordinatorReturnedWithoutAccessor(
                    foundationResult)
            }
            let accessorReady = try wait(.accessorReady) {
                try lifecycleChannels
                    .controllerObserveAdmissionAccessorReadyAfterEntry(
                        timeout: controllerTimeout)
            }
            guard accessorReady else {
                throw callbackError.value ?? S0HError.changed
            }
            try lifecycleChannels.controllerAcknowledgeAdmissionAccessorReady()
            let proofBefore = try fixture.ownerLifetimeProof()
            let cancellation = try S0HTaskHandle(ledger: fixture.ledger) {
                _ = try self.fixture.cancelCurrentAdmission()
                self.fixture.audit.event(.cancelWon)
                coordinator.value.cancel()
            }
            try cancellation.join()
            fixture.recordCancellationCallReturnBeforeAccessor()
            fixture.noteContenderTasksJoined()
            XCTAssertFalse(fixture.ownerResourcesMayRelease)
            XCTAssertTrue(fixture.selectedScope.isActive)
            XCTAssertTrue(fixture.replacementScope.isActive)
            XCTAssertEqual(fixture.audit.snapshot.cleanupMutations, 0)
            XCTAssertEqual(try fixture.ownerLifetimeProof(), proofBefore)
            try lifecycleChannels.controllerReleaseAccessor()
            do { try outer.join(); outerJoined = true }
            catch {
                outerJoined = outer.state == .joined
                throw error
            }
            try wait(.accessorCompleted) {
                try lifecycleChannels.controllerObserveAdmissionAccessorCompleted(
                    timeout: controllerTimeout)
            }
            try wait(.outerReturned) {
                try lifecycleChannels.controllerObserveFoundationOuterReturned(
                    timeout: controllerTimeout)
            }
            try domain.closeAdmissionAndJoinCallbacks(); domainClosed = true
            if let callbackError = callbackError.value { throw callbackError }
            fixture.noteCallbackDomainQuiescent()
            let foundationResult = try XCTUnwrap(fixture.foundationResult)
            XCTAssertEqual(
                foundationResult.cancellationReturn, .beforeAccessorReturn)
            switch foundationResult.outer {
            case .returnedWithoutError, .returnedError:
                break
            }
            try lifecycleChannels.closeAdmissionChannelsAfterOwnerJoin()
            channelsClosed = true
            try fixture.removeBorrowedOperationLifecycleChannels(
                lifecycleChannels)
            channelsRemoved = true
            try fixture.restoreHarnessParentsAfterOperationChannelJoin()
            parentsRestored = true
            try fixture.registry.performLiveOwnerAbort()
            try fixture.assertOwnerLifetimeReleased(after: proofBefore)
        } catch {
            let primaryError = error
            coordinator.value.cancel()
            var cleanupErrors: [(S0HRealCoordinatorUnwindStep, Error)] = []
            func selected(_ step: S0HRealCoordinatorUnwindStep) -> Bool {
                fault == .unwind(step)
            }
            func attempt(
                _ step: S0HRealCoordinatorUnwindStep,
                injectBefore: Bool = false,
                _ body: () throws -> Void
            ) {
                unwindAudit.begin(step)
                do {
                    if injectBefore, selected(step) {
                        throw S0HError.injected
                    }
                    try body()
                    unwindAudit.complete(step)
                    if !injectBefore, selected(step) {
                        throw S0HError.injected
                    }
                } catch {
                    unwindAudit.fail(step)
                    cleanupErrors.append((step, error))
                }
            }

            attempt(.abortWrite, injectBefore: true) {
                guard !outer.hasCompletedBody else { return }
                try lifecycleChannels.controllerAbortRealCoordinatorOwner()
            }
            if cleanupErrors.contains(where: { $0.0 == .abortWrite }) {
                fixture.registry.submit(.pipeFailed)
            }

            unwindAudit.begin(.outerJoin)
            if !outerJoined, outer.state != .joined {
                unwindAudit.noteOuterJoinCall()
                do {
                    try outer.join(timeout: controllerTimeout)
                    outerJoined = true
                    unwindAudit.complete(.outerJoin)
                    if selected(.outerJoin) { throw S0HError.injected }
                } catch {
                    outerJoined = outer.state == .joined
                    if outerJoined { unwindAudit.complete(.outerJoin) }
                    unwindAudit.fail(.outerJoin)
                    cleanupErrors.append((.outerJoin, error))
                }
            } else {
                outerJoined = outer.state == .joined
                unwindAudit.complete(.outerJoin)
                if selected(.outerJoin) {
                    unwindAudit.fail(.outerJoin)
                    cleanupErrors.append((.outerJoin, S0HError.injected))
                }
            }

            attempt(.callbackDomainCloseJoin) {
                guard !domainClosed else { return }
                do {
                    try domain.closeAdmissionAndJoinCallbacks(
                        timeout: controllerTimeout)
                } catch {
                    domainClosed = domain.isClosedAndJoined
                    throw error
                }
                domainClosed = domain.isClosedAndJoined
            }
            domainClosed = domain.isClosedAndJoined

            attempt(.channelDrainClose) {
                guard !channelsClosed else { return }
                try lifecycleChannels
                    .closeAdmissionChannelsAfterRetainedOwnerJoin()
                channelsClosed = true
            }
            attempt(.borrowedAuthorityRemoval) {
                guard !channelsRemoved else { return }
                try fixture.removeBorrowedOperationLifecycleChannels(
                    lifecycleChannels)
                channelsRemoved = true
            }
            attempt(.parentRestoration) {
                guard !parentsRestored else { return }
                try fixture.restoreHarnessParentsAfterOperationChannelJoin()
                parentsRestored = true
            }

            if !outerJoined {
                fixture.registry.submit(.coordinatorOuterReturnAmbiguous)
            } else if !domainClosed {
                fixture.registry.submit(.callbackJoinFailed)
            }
            if !channelsClosed {
                fixture.registry.submit(.pipeFailed)
            }
            if !channelsRemoved {
                fixture.registry.submit(.protocolFailed)
            }
            if !parentsRestored {
                fixture.registry.submit(.descriptorFailed)
            }
            unwindAudit.finish(
                outerJoined: outerJoined,
                callbackDomainClosedAndJoined: domainClosed)
            throw primaryError
        }
    }

    private func wait<T>(
        _ stage: S0HRealCoordinatorWaitStage,
        _ body: () throws -> T
    ) throws -> T {
        do { return try body() }
        catch let error as S0HError where error == .timeout {
            throw S0HError.realCoordinatorTimeout(stage)
        }
    }
}

private enum S0HChildRole: String, Codable, CaseIterable {
    case worker, reader, cleanupResumer, contender
}
private enum S0HCreationBoundary: String, Codable, CaseIterable {
    case locatorWriteReturned, locatorFileSyncReturned, locatorParentSyncReturned
    case intentWriteReturned, intentFileSyncReturned, intentParentSyncReturned
    case stageReadyWriteReturned, stageReadyFileSyncReturned
    case stageReadyParentSyncReturned, postExchangeUnverifiedObserved
    case verifiedWriteReturned, verifiedFileSyncReturned, verifiedParentSyncReturned
}
private enum S0HCleanupSubBoundary: String, Codable, CaseIterable {
    case beforeMutation, mutationReturned, parentSyncReturned
}
private enum S0HContentionBoundary: String, Codable, CaseIterable {
    case acquireRace, winnerHolding, laterBlocked
}
private enum S0HChildCheckpoint: Equatable {
    case creation(S0HCreationBoundary)
    case cleanup(prefix: UInt64, subBoundary: S0HCleanupSubBoundary)
    case contention(S0HContentionBoundary)

    static let stageReadyReader: Self = .creation(.stageReadyParentSyncReturned)
    static let lockBusy: Self = .contention(.acquireRace)
    static let classifyAvailable: Self = .contention(.winnerHolding)
    static let classifyBlocked: Self = .contention(.laterBlocked)
}
private struct S0HCheckpointV1: Codable, Equatable {
    let kind: String
    let boundary: String?
    let prefix: UInt64?
    let subBoundary: String?

    static let stageReadyReader = Self(S0HChildCheckpoint.stageReadyReader)

    init(_ checkpoint: S0HChildCheckpoint) {
        switch checkpoint {
        case let .creation(value):
            kind = "creation"; boundary = value.rawValue
            prefix = nil; subBoundary = nil
        case let .cleanup(value, sub):
            kind = "cleanup"; boundary = nil
            prefix = value; subBoundary = sub.rawValue
        case let .contention(value):
            kind = "contention"; boundary = value.rawValue
            prefix = nil; subBoundary = nil
        }
    }

    var value: S0HChildCheckpoint? {
        switch kind {
        case "creation":
            guard prefix == nil, subBoundary == nil, let boundary,
                  let value = S0HCreationBoundary(rawValue: boundary) else {
                return nil
            }
            return .creation(value)
        case "cleanup":
            guard boundary == nil, let prefix, prefix <= 10,
                  let subBoundary,
                  let value = S0HCleanupSubBoundary(rawValue: subBoundary),
                  prefix != 0 || value == .beforeMutation else { return nil }
            return .cleanup(prefix: prefix, subBoundary: value)
        case "contention":
            guard prefix == nil, subBoundary == nil, let boundary,
                  let value = S0HContentionBoundary(rawValue: boundary) else {
                return nil
            }
            return .contention(value)
        default:
            return nil
        }
    }

    private enum CodingKeys: String, CodingKey {
        case kind, boundary, prefix, subBoundary
    }
    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        kind = try values.decode(String.self, forKey: .kind)
        boundary = try values.decodeIfPresent(String.self, forKey: .boundary)
        prefix = try values.decodeIfPresent(UInt64.self, forKey: .prefix)
        subBoundary = try values.decodeIfPresent(String.self, forKey: .subBoundary)
    }
    func encode(to encoder: Encoder) throws {
        var values = encoder.container(keyedBy: CodingKeys.self)
        try values.encode(kind, forKey: .kind)
        if let boundary { try values.encode(boundary, forKey: .boundary) }
        if let prefix { try values.encode(prefix, forKey: .prefix) }
        if let subBoundary { try values.encode(subBoundary, forKey: .subBoundary) }
    }
}
private enum S0HChildEntry: String { case reader, contender, adversary }
private struct S0HLaunchBootstrapV1: Codable, Equatable {
    let lockIdentity: S0HIdentity, profileID: String, recoveryRootIdentity: S0HIdentity
}
private struct S0HLaunchDescriptorV1: Codable, Equatable {
    let fd: UInt64
    let identity: S0HIdentity
}
private struct S0HLaunchSelectionV1: Codable, Equatable { let identity: S0HIdentity, sha256: String }
private struct S0HChildLaunchV1: Codable, Equatable {
    let schemaVersion: UInt64, recordKind: String, runToken: String, role: S0HChildRole
    let controlDirectoryIdentity: S0HIdentity, bootstrap: S0HLaunchBootstrapV1
    let recoveryRoot: S0HLaunchDescriptorV1, sourceParent: S0HLaunchDescriptorV1?
    let selection: S0HLaunchSelectionV1?, checkpoint: S0HCheckpointV1
}

private enum S0HLaunchWire {
    private static let allowedKeySets: Set<Set<String>> = [
        ["schemaVersion", "recordKind", "runToken", "role",
         "controlDirectoryIdentity", "bootstrap", "recoveryRoot",
         "sourceParent", "selection", "checkpoint"],
        ["device", "inode", "generation", "kind", "linkCount", "owner",
         "group", "permissions", "flags"],
        ["lockIdentity", "profileID", "recoveryRootIdentity"],
        ["fd", "identity"],
        ["identity", "sha256"],
        ["kind", "boundary"],
        ["kind", "prefix", "subBoundary"],
    ]

    static func encode(_ value: S0HChildLaunchV1) throws -> Data {
        try validate(value)
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let encoded = try encoder.encode(value)
        guard var object = try JSONSerialization.jsonObject(with: encoded) as? [String: Any] else {
            throw S0HError.noncanonical
        }
        for key in ["sourceParent", "selection"] where object[key] == nil { object[key] = NSNull() }
        let bytes = try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys, .withoutEscapingSlashes])
        guard bytes.count <= S0HLimits.launchBytes else { throw S0HError.oversized }
        return bytes
    }
    static func decode(_ bytes: Data) throws -> S0HChildLaunchV1 {
        guard bytes.count <= S0HLimits.launchBytes else { throw S0HError.oversized }
        var scanner = S0HJSONScanner(bytes); try scanner.validate()
        guard let object = try JSONSerialization.jsonObject(with: bytes) as? [String: Any],
              Set(object.keys) == ["schemaVersion", "recordKind", "runToken", "role",
                                   "controlDirectoryIdentity", "bootstrap", "recoveryRoot",
                                   "sourceParent", "selection", "checkpoint"] else {
            throw S0HError.noncanonical
        }
        try validateObjectKeys(object)
        let value: S0HChildLaunchV1
        do { value = try JSONDecoder().decode(S0HChildLaunchV1.self, from: bytes) }
        catch { throw S0HError.noncanonical }
        try validate(value)
        guard try encode(value) == bytes else { throw S0HError.noncanonical }
        return value
    }
    private static func validate(_ value: S0HChildLaunchV1) throws {
        guard value.schemaVersion == 1, value.recordKind == "childLaunch",
              S0HWireValidation.canonicalUUID(value.runToken),
              S0HWireValidation.canonicalUUID(value.bootstrap.profileID),
              (224...247).contains(value.recoveryRoot.fd),
              validDirectory(value.controlDirectoryIdentity),
              validDirectory(value.bootstrap.recoveryRootIdentity),
              validDirectory(value.recoveryRoot.identity),
              validRegular(value.bootstrap.lockIdentity),
              let checkpoint = value.checkpoint.value else {
            throw S0HError.noncanonical
        }
        switch value.role {
        case .reader:
            guard let source = value.sourceParent,
                  (200...223).contains(source.fd),
                  source.fd != value.recoveryRoot.fd, validDirectory(source.identity),
                  let selection = value.selection,
                  validRegular(selection.identity) else {
                throw S0HError.noncanonical
            }
            if case .contention = checkpoint { throw S0HError.noncanonical }
        case .contender:
            guard value.sourceParent == nil, value.selection == nil,
                  case .contention = checkpoint else {
                throw S0HError.noncanonical
            }
        case .worker:
            guard let source = value.sourceParent,
                  (200...223).contains(source.fd),
                  source.fd != value.recoveryRoot.fd,
                  validDirectory(source.identity),
                  let selection = value.selection,
                  validRegular(selection.identity) else {
                throw S0HError.noncanonical
            }
            switch checkpoint {
            case .creation, .cleanup: break
            case .contention: throw S0HError.noncanonical
            }
        case .cleanupResumer:
            guard let source = value.sourceParent,
                  (200...223).contains(source.fd),
                  source.fd != value.recoveryRoot.fd,
                  validDirectory(source.identity),
                  let selection = value.selection,
                  validRegular(selection.identity),
                  case .cleanup = checkpoint else { throw S0HError.noncanonical }
        }
        if let selection = value.selection { try S0HWireValidation.hash(selection.sha256) }
    }

    private static func validateObjectKeys(_ value: Any) throws {
        if let object = value as? [String: Any] {
            guard allowedKeySets.contains(Set(object.keys)) else {
                throw S0HError.noncanonical
            }
            for nested in object.values {
                try validateObjectKeys(nested)
            }
        } else if let array = value as? [Any] {
            for nested in array { try validateObjectKeys(nested) }
        }
    }

    private static func validDirectory(_ identity: S0HIdentity) -> Bool {
        identity.kind == .directory && identity.owner <= UInt64(UInt32.max)
            && identity.group <= UInt64(UInt32.max)
            && identity.permissions <= 0o7777
    }

    private static func validRegular(_ identity: S0HIdentity) -> Bool {
        identity.kind == .regular && identity.linkCount == 1
            && identity.owner <= UInt64(UInt32.max)
            && identity.group <= UInt64(UInt32.max)
            && identity.permissions <= 0o7777
    }
}

private enum S0HChildEnvironment {
    static let selected = "FUSION_S0H_SELECTED"
    static let entry = "FUSION_S0H_ENTRY"
    static let launchPath = "FUSION_S0H_LAUNCH_PATH"
    static let launchHash = "FUSION_S0H_LAUNCH_HASH"
    static let launchIdentity = "FUSION_S0H_LAUNCH_IDENTITY"
    static let controlIdentity = "FUSION_S0H_CONTROL_IDENTITY"
    static let runToken = "FUSION_S0H_RUN_TOKEN"
    static let selectorPath = "FUSION_S0H_SELECTOR_PATH"
    static let selectorHash = "FUSION_S0H_SELECTOR_HASH"
    static let selectorIdentity = "FUSION_S0H_SELECTOR_IDENTITY"
    static let fault = "FUSION_S0H_FAULT"
}

private enum S0HSelectedChildFault: String, CaseIterable {
    case nonzero, signal, timeout
}

private enum S0HInvalidChildLaunchCase: CaseIterable {
    case wrongHash, malformedIdentity, foreignRunToken, wrongRole
    case wrongSelectionHash, wrongSourceIdentity, wrongRecoveryIdentity
}

private enum S0HSpawnDescriptorPolicy {
    static func validate(
        entry: S0HChildEntry,
        inherited: [(source: Int32, target: Int32, kind: S0HResourceKind)]
    ) throws {
        let sources = inherited.map(\.source)
        let targets = inherited.map(\.target)
        guard Set(sources).count == sources.count,
              Set(targets).count == targets.count,
              sources.allSatisfy({ $0 >= 0 }),
              targets.allSatisfy({ (200...271).contains($0) }) else {
            throw S0HError.descriptorMismatch
        }
        func has(_ target: Int32, _ kind: S0HResourceKind) -> Bool {
            inherited.contains { $0.target == target && $0.kind == kind }
        }
        switch entry {
        case .reader:
            guard inherited.count == 4,
                  inherited.filter({ (200...223).contains($0.target) && $0.kind == .transactionFD }).count == 1,
                  inherited.filter({ (224...247).contains($0.target) && $0.kind == .transactionFD }).count == 1,
                  has(248, .harnessFD), has(249, .harnessFD) else {
                throw S0HError.descriptorMismatch
            }
        case .contender:
            guard inherited.count == 3,
                  inherited.filter({ (224...247).contains($0.target) && $0.kind == .transactionFD }).count == 1,
                  has(248, .harnessFD), has(249, .harnessFD) else {
                throw S0HError.descriptorMismatch
            }
        case .adversary:
            guard inherited.count == 5, has(200, .transactionFD),
                  has(248, .harnessFD), has(249, .harnessFD),
                  has(250, .transactionFD), has(264, .transactionFD) else {
                throw S0HError.descriptorMismatch
            }
        }
    }
}

private enum S0HDescriptorDuplicate {
    static func make(
        source: Int32,
        kind: S0HResourceKind,
        ledger: S0HResourceLedger
    ) throws -> S0HOwnedDescriptor {
        let lease = try ledger.reserve(kind)
        do {
            guard fcntl(source, F_GETFD) >= 0 else { throw S0HError.descriptorMismatch }
            let duplicate = fcntl(source, F_DUPFD_CLOEXEC, 300)
            guard duplicate >= 0 else { throw S0HError.system(errno) }
            return S0HOwnedDescriptor(fd: duplicate, lease: lease)
        } catch {
            lease.releaseAfterJoin()
            throw error
        }
    }
}

private final class S0HSpawnPackage {
    let entry: S0HChildEntry
    let environment: [String: String]
    let inherited: [(source: Int32, target: Int32, kind: S0HResourceKind)]
    let resourceLedger: S0HResourceLedger
    private unowned let fixture: S0HStageReadyFixture
    private var duplicates: [(owner: S0HOwnedDescriptor, target: Int32)] = []
    private var retainedOriginalMappings: [(source: Int32, target: Int32)] = []
    private var launchObservation: S0HOwnedDescriptor?
    private var launchIdentity: S0HIdentity?
    init(entry: S0HChildEntry, fixture: S0HStageReadyFixture,
         environment: [String: String], inherited: [(Int32, Int32, S0HResourceKind)],
         launchIdentity: S0HIdentity?,
         launchObservation: S0HOwnedDescriptor? = nil,
         resourceLedger: S0HResourceLedger? = nil,
         retainOriginalTargets: Set<Int32> = []) throws {
        self.entry = entry; self.fixture = fixture; self.environment = environment
        self.inherited = inherited; self.launchIdentity = launchIdentity
        self.launchObservation = launchObservation
        self.resourceLedger = resourceLedger ?? fixture.ledger
        do {
            guard retainOriginalTargets.isEmpty
                    || retainOriginalTargets == [249] else {
                throw S0HError.descriptorMismatch
            }
            try S0HSpawnDescriptorPolicy.validate(entry: entry, inherited: inherited)
            for item in inherited {
                if retainOriginalTargets.contains(item.1) {
                    guard fcntl(item.0, F_GETFD) >= 0 else {
                        throw S0HError.descriptorMismatch
                    }
                    retainedOriginalMappings.append((item.0, item.1))
                    continue
                }
                let duplicate = try S0HDescriptorDuplicate.make(
                    source: item.0, kind: item.2,
                    ledger: self.resourceLedger)
                duplicates.append((duplicate, item.1))
            }
        } catch {
            let primary = error
            do { try closeAfterJoin(removeLaunch: false) }
            catch { throw error }
            throw primary
        }
    }
    func closeAfterJoin(removeLaunch: Bool = true) throws {
        var retained: [(owner: S0HOwnedDescriptor, target: Int32)] = []
        var firstError: Error?
        for (owner, target) in duplicates {
            do { try owner.closeAfterUse() }
            catch {
                retained.append((owner, target))
                if firstError == nil { firstError = error }
            }
        }
        duplicates = retained
        if firstError == nil, let launchObservation {
            do {
                try launchObservation.closeAfterUse()
                self.launchObservation = nil
            } catch { firstError = error }
        }
        if firstError == nil, removeLaunch, let identity = launchIdentity {
            do {
                try fixture.removeControlLaunchAfterJoin(
                    expected: identity, operationLedger: resourceLedger)
                launchIdentity = nil
            } catch { firstError = error }
        }
        if let firstError { throw firstError }
    }

    var spawnMappings: [(source: Int32, target: Int32)] {
        duplicates.map { ($0.owner.fd, $0.target) } + retainedOriginalMappings
    }
}

private struct S0HChildExit: Equatable {
    let waitedPID: pid_t
    let rawStatus: Int32
    let exited: Bool
    let status: Int32
    let terminatingSignal: Int32

    init(waitedPID: pid_t, rawStatus: Int32) {
        self.waitedPID = waitedPID
        self.rawStatus = rawStatus
        terminatingSignal = rawStatus & 0x7f
        exited = terminatingSignal == 0
        status = exited ? (rawStatus >> 8) & 0xff : -1
    }
}
private final class S0HRunningChild {
    let pid: pid_t
    private let package: S0HSpawnPackage, childLease: S0HResourceLease
    private unowned let fixture: S0HStageReadyFixture
    private var joined = false
    private(set) var waitReceipt: S0HChildExit?
    private var waitTimedOut = false
    private var waitSignalError: S0HError?
    init(pid: pid_t, package: S0HSpawnPackage, childLease: S0HResourceLease,
         fixture: S0HStageReadyFixture) {
        self.pid = pid; self.package = package; self.childLease = childLease; self.fixture = fixture
    }
    func join(timeout: TimeInterval = S0HLimits.childTimeout) throws -> S0HChildExit {
        guard !joined else { throw S0HError.stale }
        if let receipt = waitReceipt {
            return try finishReapedChild(receipt)
        }
        let deadline = DispatchTime.now().uptimeNanoseconds
            + UInt64(timeout * 1_000_000_000)
        var timedOut = false
        var signalError: S0HError?
        var status: Int32 = 0
        var waited: pid_t = 0
        func pollUntil(_ deadline: UInt64) {
            while waited == 0 {
                waited = waitpid(pid, &status, WNOHANG)
                if waited == pid { return }
                if waited < 0, errno == EINTR {
                    waited = 0
                    continue
                }
                if waited < 0 || DispatchTime.now().uptimeNanoseconds >= deadline {
                    return
                }
                Darwin.usleep(10_000)
            }
        }
        pollUntil(deadline)
        if waited == 0 {
            timedOut = true
            if kill(pid, SIGTERM) != 0, errno != ESRCH {
                signalError = .system(errno)
            }
            let terminationDeadline = DispatchTime.now().uptimeNanoseconds
                + UInt64(S0HLimits.terminationGrace * 1_000_000_000)
            pollUntil(terminationDeadline)
            if waited == 0 {
                if kill(pid, SIGKILL) != 0, errno != ESRCH,
                   signalError == nil {
                    signalError = .system(errno)
                }
                repeat { waited = waitpid(pid, &status, 0) }
                while waited < 0 && errno == EINTR
            }
        }
        guard waited == pid else {
            fixture.registry.submit(.childJoinFailed)
            throw S0HError.system(errno)
        }
        let receipt = S0HChildExit(waitedPID: waited, rawStatus: status)
        waitReceipt = receipt
        waitTimedOut = timedOut
        waitSignalError = signalError
        return try finishReapedChild(receipt)
    }

    private func finishReapedChild(
        _ receipt: S0HChildExit
    ) throws -> S0HChildExit {
        do { try package.closeAfterJoin() }
        catch {
            fixture.registry.submit(.descriptorFailed)
            throw error
        }
        joined = true; childLease.releaseAfterJoin()
        fixture.audit.childJoined()
        fixture.registry.submit(.childJoined)
        if let signalError = waitSignalError {
            fixture.registry.submit(.childJoinFailed); throw signalError
        }
        if waitTimedOut {
            fixture.registry.submit(.childJoinFailed)
            throw S0HError.timeout
        }
        guard receipt.exited, receipt.terminatingSignal == 0 else {
            fixture.registry.submit(.childExitUnknown)
            throw S0HError.childFailed
        }
        guard receipt.status == 0 else {
            fixture.registry.submit(.childExitedNonzero)
            throw S0HError.childFailed
        }
        return receipt
    }
}

private enum S0HSpawn {
    private static func reserveChildBeforeSpawn(
        _ ledger: S0HResourceLedger
    ) throws -> S0HResourceLease {
        try ledger.reserve(.child)
    }

    private static func failLaunch(
        _ primary: Error,
        package: S0HSpawnPackage,
        childLease: S0HResourceLease
    ) throws -> Never {
        childLease.releaseAfterJoin()
        do { try package.closeAfterJoin() }
        catch { throw error }
        throw primary
    }

    static func launch(package: S0HSpawnPackage, fixture: S0HStageReadyFixture) throws -> S0HRunningChild {
        let childLease = try reserveChildBeforeSpawn(package.resourceLedger)
        var attributes: posix_spawnattr_t?
        var result = posix_spawnattr_init(&attributes)
        guard result == 0 else {
            try failLaunch(S0HError.system(result), package: package,
                           childLease: childLease)
        }
        defer { posix_spawnattr_destroy(&attributes) }
        result = posix_spawnattr_setflags(&attributes, Int16(POSIX_SPAWN_CLOEXEC_DEFAULT))
        guard result == 0 else {
            try failLaunch(S0HError.system(result), package: package,
                           childLease: childLease)
        }
        var actions: posix_spawn_file_actions_t?
        result = posix_spawn_file_actions_init(&actions)
        guard result == 0 else {
            try failLaunch(S0HError.system(result), package: package,
                           childLease: childLease)
        }
        defer { posix_spawn_file_actions_destroy(&actions) }
        for mapping in package.spawnMappings {
            result = posix_spawn_file_actions_adddup2(
                &actions, mapping.source, mapping.target)
            guard result == 0 else {
                try failLaunch(S0HError.system(result), package: package,
                               childLease: childLease)
            }
        }
        for fd in [STDIN_FILENO, STDOUT_FILENO, STDERR_FILENO] {
            result = posix_spawn_file_actions_addopen(
                &actions, fd, "/dev/null", fd == STDIN_FILENO ? O_RDONLY : O_WRONLY, 0)
            guard result == 0 else {
                try failLaunch(S0HError.system(result), package: package,
                               childLease: childLease)
            }
        }
        let selected: String
        switch package.entry {
        case .reader: selected = "testAdmissionRaceSelectedReader"
        case .contender: selected = "testAdmissionRaceSelectedContender"
        case .adversary: selected = "testAdmissionRaceSelectedAdversary"
        }
        let executable = "/usr/bin/xcrun"
        let arguments = [executable, "xctest", "-XCTest",
                         "FusionMacTests.SourceSaveAdmissionRaceTests/\(selected)",
                         Bundle(for: SourceSaveAdmissionRaceTests.self).bundleURL.path]
        var environment = ProcessInfo.processInfo.environment.filter { !$0.key.hasPrefix("FUSION_S0H_") }
        package.environment.forEach { environment[$0.key] = $0.value }
        environment[S0HChildEnvironment.selected] = "1"
        environment[S0HChildEnvironment.entry] = package.entry.rawValue
        let environmentStrings = environment.keys.sorted().map { "\($0)=\(environment[$0]!)" }
        var pid: pid_t = 0
        result = withCStringArray(arguments) { argv in
            withCStringArray(environmentStrings) { envp in
                executable.withCString { posix_spawn(&pid, $0, &actions, &attributes, argv, envp) }
            }
        }
        guard result == 0, pid > 0 else {
            try failLaunch(S0HError.system(result), package: package,
                           childLease: childLease)
        }
        fixture.audit.childLaunched()
        fixture.registry.submit(.childLaunched)
        return .init(pid: pid, package: package, childLease: childLease, fixture: fixture)
    }
    private static func withCStringArray<T>(_ values: [String],
                                            _ body: (UnsafeMutablePointer<UnsafeMutablePointer<CChar>?>) -> T) -> T {
        let allocated = values.map { strdup($0) }
        defer { allocated.forEach { free($0) } }
        var pointers = allocated + [nil]
        return pointers.withUnsafeMutableBufferPointer { body($0.baseAddress!) }
    }
}

private struct S0HAuthenticatedLaunch {
    let launch: S0HChildLaunchV1, control: S0HOwnedDescriptor
    var controlFD: Int32 { control.fd }
    func withAuthenticatedControl<T>(
        _ body: (S0HAuthenticatedLaunch) throws -> T
    ) throws -> T {
        do {
            let value = try body(self)
            try control.closeAfterUse()
            return value
        } catch {
            let primary = error
            do { try control.closeAfterUse() }
            catch { throw error }
            throw primary
        }
    }
}

private enum S0HSelectedChild {
    private static let ledger = S0HResourceLedger()

    static func runIfSelected(entry expected: S0HChildEntry) throws {
        let environment = ProcessInfo.processInfo.environment
        guard let selected = environment[S0HChildEnvironment.selected] else { return }
        guard selected == "1", environment[S0HChildEnvironment.entry] == expected.rawValue else {
            throw S0HError.noncanonical
        }
        let inherited: [(Int32, S0HResourceKind)]
        ledger.enter(.childLaunchAuthentication)
        switch expected {
        case .reader:
            inherited = [(0, .harnessFD), (1, .harnessFD), (2, .harnessFD),
                         (200, .transactionFD), (224, .transactionFD),
                         (248, .harnessFD), (249, .harnessFD)]
        case .contender:
            inherited = [(0, .harnessFD), (1, .harnessFD), (2, .harnessFD),
                         (224, .transactionFD), (248, .harnessFD),
                         (249, .harnessFD)]
        case .adversary:
            inherited = [(0, .harnessFD), (1, .harnessFD), (2, .harnessFD),
                         (200, .transactionFD), (248, .harnessFD),
                         (249, .harnessFD), (250, .transactionFD),
                         (264, .transactionFD)]
        }
        let inheritedLeases = try inherited.map {
            try ledger.registerExisting($0.0, kind: $0.1)
        }
        defer { inheritedLeases.forEach { $0.releaseAfterJoin() } }
        if let rawFault = environment[S0HChildEnvironment.fault] {
            guard let fault = S0HSelectedChildFault(rawValue: rawFault) else {
                throw S0HError.noncanonical
            }
            guard expected == .reader else { throw S0HError.noncanonical }
            try authenticateCompleteReaderStateForFault(environment)
            // The fault is reachable only after the launch record, fixed FD
            // set, both pipe endpoints, selection, complete StageReady graph,
            // source and replacement leaf have all authenticated. Close every
            // inherited/std descriptor before releasing its child-side lease.
            for ((fd, _), lease) in zip(inherited, inheritedLeases) {
                guard Darwin.close(fd) == 0 else {
                    throw S0HError.system(errno)
                }
                lease.releaseAfterJoin()
            }
            switch fault {
            case .nonzero:
                Darwin._exit(7)
            case .signal:
                guard Darwin.kill(Darwin.getpid(), SIGKILL) == 0 else {
                    Darwin._exit(126)
                }
                Darwin._exit(127)
            case .timeout:
                while true { _ = Darwin.pause() }
            }
        }
        switch expected {
        case .reader, .contender:
            guard environment[S0HChildEnvironment.selectorPath] == nil,
                  environment[S0HChildEnvironment.selectorHash] == nil,
                  environment[S0HChildEnvironment.selectorIdentity] == nil else {
                throw S0HError.noncanonical
            }
            if expected == .reader { try runReader(environment) }
            else { try runContender(environment) }
        case .adversary:
            guard environment[S0HChildEnvironment.launchPath] == nil,
                  environment[S0HChildEnvironment.launchHash] == nil,
                  environment[S0HChildEnvironment.launchIdentity] == nil else {
                throw S0HError.noncanonical
            }
            try S0HTransactionCapabilityRegistry.runSelectedAdversaryProcess(
                environment, ledger: ledger)
        }
        for (fd, _) in inherited {
            guard Darwin.close(fd) == 0 else {
                throw S0HError.system(errno)
            }
        }
    }

    private static func authenticateCompleteReaderStateForFault(
        _ environment: [String: String]
    ) throws {
        let authenticated = try authenticatedLaunch(
            environment, expected: .reader)
        try authenticated.withAuthenticatedControl { authenticated in
            guard authenticated.launch.checkpoint.value
                    == .stageReadyReader,
                  let source = authenticated.launch.sourceParent,
                  fcntl(Int32(source.fd), F_GETFD) >= 0,
                  fcntl(Int32(authenticated.launch.recoveryRoot.fd), F_GETFD)
                    >= 0,
                  fcntl(248, F_GETFD) >= 0,
                  fcntl(249, F_GETFD) >= 0,
                  try S0HFS.identity(fd: Int32(source.fd))
                    == source.identity,
                  try S0HFS.identity(
                    fd: Int32(authenticated.launch.recoveryRoot.fd))
                    == authenticated.launch.recoveryRoot.identity else {
                throw S0HError.descriptorMismatch
            }
            try requireReservedDescriptors(exact: [
                Int32(source.fd),
                Int32(authenticated.launch.recoveryRoot.fd), 248, 249,
            ])
            try S0HChildStageReadyReader.validate(
                authenticated, ledger: ledger)
        }
    }

    private static func authenticatedLaunch(_ environment: [String: String],
                                            expected: S0HChildRole) throws -> S0HAuthenticatedLaunch {
        guard let path = environment[S0HChildEnvironment.launchPath], path.utf8.count < Int(PATH_MAX),
              URL(fileURLWithPath: path).lastPathComponent == "child-launch.v1.json",
              let expectedHash = environment[S0HChildEnvironment.launchHash],
              let launchIdentityData = environment[S0HChildEnvironment.launchIdentity]
                .flatMap({ Data(base64Encoded: $0) }),
              let controlIdentityData = environment[S0HChildEnvironment.controlIdentity]
                .flatMap({ Data(base64Encoded: $0) }),
              let runToken = environment[S0HChildEnvironment.runToken] else { throw S0HError.noncanonical }
        try S0HWireValidation.hash(expectedHash)
        guard S0HWireValidation.canonicalUUID(runToken) else { throw S0HError.noncanonical }
        let expectedLaunch = try S0HRecordWire.decode(S0HIdentity.self, bytes: launchIdentityData, maximum: 512)
        let expectedControl = try S0HRecordWire.decode(S0HIdentity.self, bytes: controlIdentityData, maximum: 512)
        let url = URL(fileURLWithPath: path)
        let control = try S0HFS.openDirectory(
            path: url.deletingLastPathComponent().path, ledger: ledger)
        let controlFD = control.fd
        do {
            let actualControl = try S0HFS.identity(fd: controlFD)
            guard actualControl == expectedControl, actualControl.kind == .directory,
                  actualControl.owner == UInt64(geteuid()),
                  actualControl.permissions == 0o700, actualControl.flags == 0 else {
                throw S0HError.descriptorMismatch
            }
            let before = try S0HFS.identity(parent: controlFD, name: S0HNames.launch)
            guard before == expectedLaunch, before.kind == .regular, before.linkCount == 1,
                  before.owner == UInt64(geteuid()), before.permissions == 0o600,
                  before.flags == 0 else {
                throw S0HError.descriptorMismatch
            }
            let bytes = try readChildFile(controlFD, S0HNames.launch,
                                          maximum: S0HLimits.launchBytes)
            let after = try S0HFS.identity(parent: controlFD, name: S0HNames.launch)
            guard after == before, S0HFS.hash(bytes) == expectedHash else { throw S0HError.changed }
            let launch = try S0HLaunchWire.decode(bytes)
            guard launch.role == expected, launch.runToken == runToken,
                  launch.controlDirectoryIdentity.matches(expectedControl),
                  launch.recoveryRoot.identity
                    .matches(launch.bootstrap.recoveryRootIdentity) else {
                throw S0HError.descriptorMismatch
            }
            return .init(launch: launch, control: control)
        } catch {
            let primary = error
            do { try control.closeAfterUse() }
            catch { throw error }
            throw primary
        }
    }

    private static func runReader(_ environment: [String: String]) throws {
        let authenticated = try authenticatedLaunch(environment, expected: .reader)
        try authenticated.withAuthenticatedControl { authenticated in
            guard authenticated.launch.checkpoint.value
                    == .stageReadyReader else { throw S0HError.noncanonical }
            guard let source = authenticated.launch.sourceParent,
                  fcntl(Int32(source.fd), F_GETFD) >= 0,
                  fcntl(Int32(authenticated.launch.recoveryRoot.fd), F_GETFD) >= 0,
                  try S0HFS.identity(fd: Int32(source.fd)) == source.identity,
                  try S0HFS.identity(fd: Int32(authenticated.launch.recoveryRoot.fd))
                    == authenticated.launch.recoveryRoot.identity else {
                throw S0HError.descriptorMismatch
            }
            try requireReservedDescriptors(exact: [
                Int32(source.fd), Int32(authenticated.launch.recoveryRoot.fd),
                248, 249,
            ])
            try S0HChildStageReadyReader.validate(authenticated, ledger: ledger)
            ledger.enter(.readerChild)
            try waitForParentRelease()
            try S0HAuthenticatedChildEventWriter.write(.childDone)
        }
    }

    private static func runContender(_ environment: [String: String]) throws {
        let authenticated = try authenticatedLaunch(environment, expected: .contender)
        try authenticated.withAuthenticatedControl { authenticated in
            let recovery = Int32(authenticated.launch.recoveryRoot.fd)
            guard fcntl(recovery, F_GETFD) >= 0,
                  try S0HFS.identity(fd: recovery)
                    .matches(authenticated.launch.recoveryRoot.identity) else {
                throw S0HError.descriptorMismatch
            }
            try requireReservedDescriptors(exact: [recovery, 248, 249])
            let checkpoint = authenticated.launch.checkpoint.value
            let expectedControlNames: Set<Data>
            switch checkpoint {
            case .some(.contention(.winnerHolding)):
                expectedControlNames = [S0HNames.selection, S0HNames.launch]
            case .some(.contention(.laterBlocked)):
                expectedControlNames = [
                    S0HNames.selection, S0HNames.launch,
                    S0HNames.selector, S0HNames.adversaryWire,
                ]
            default:
                expectedControlNames = [S0HNames.selection, S0HNames.launch]
            }
            guard try S0HFS.names(authenticated.controlFD, ledger: ledger)
                    == expectedControlNames else { throw S0HError.changed }
            let selectionBefore = try S0HFS.identity(
                parent: authenticated.controlFD, name: S0HNames.selection)
            let selectionBytes = try readChildFile(
                authenticated.controlFD, S0HNames.selection,
                maximum: S0HLimits.recordBytes)
            let selectionAfter = try S0HFS.identity(
                parent: authenticated.controlFD, name: S0HNames.selection)
            let trustedSelection = try S0HRecordWire.decode(
                S0HTrustedSelectionV1.self, bytes: selectionBytes)
            guard selectionBefore == selectionAfter,
                  selectionBefore.kind == .regular,
                  selectionBefore.linkCount == 1,
                  selectionBefore.owner == UInt64(geteuid()),
                  selectionBefore.permissions == 0o600,
                  trustedSelection.transaction.profileID
                    == authenticated.launch.bootstrap.profileID,
                  trustedSelection.slot.recoveryRootIdentity
                    == authenticated.launch.recoveryRoot.identity,
                  trustedSelection.slot.lockIdentity
                    == authenticated.launch.bootstrap.lockIdentity else {
                throw S0HError.changed
            }
            try authenticated.control.closeAfterUse()
            try waitForParentRelease()
            let childPhase: S0HResourcePhase =
                checkpoint == .classifyBlocked
                ? .classifierChild : .contenderChild
            ledger.enter(childPhase)
            if checkpoint == .classifyAvailable {
                let first = try S0HFS.names(recovery, ledger: ledger)
                guard first == [S0HNames.lock],
                      try S0HFS.optionalIdentity(
                        parent: recovery, name: S0HNames.active) == nil else {
                    throw S0HError.changed
                }
                try S0HFS.sync(recovery)
                guard try S0HFS.names(recovery, ledger: ledger) == first else {
                    throw S0HError.changed
                }
            }
            let lockDescriptor = try S0HFixedRecoveryLockDescriptor.openAuthenticated(
                recoveryFD: recovery,
                expectedRecovery: trustedSelection.slot.recoveryRootIdentity,
                expectedLock: trustedSelection.slot.lockIdentity,
                ledger: ledger)
            try lockDescriptor.withDescriptor { lockFD in
                let expectedLock = trustedSelection.slot.lockIdentity
                guard try S0HFS.identity(fd: lockFD) == expectedLock,
                      try S0HFS.identity(parent: recovery,
                                         name: S0HNames.lock)
                        == expectedLock else {
                    throw S0HError.changed
                }
                switch checkpoint {
                case .some(.contention(.acquireRace)):
                    guard flock(lockFD, LOCK_EX | LOCK_NB) == -1,
                          errno == EWOULDBLOCK else { throw S0HError.policy }
                case .some(.contention(.winnerHolding)):
                    guard flock(lockFD, LOCK_EX | LOCK_NB) == 0 else {
                        throw S0HError.system(errno)
                    }
                    guard flock(lockFD, LOCK_UN) == 0 else {
                        throw S0HError.system(errno)
                    }
                case .some(.contention(.laterBlocked)):
                    guard flock(lockFD, LOCK_EX | LOCK_NB) == 0 else {
                        throw S0HError.system(errno)
                    }
                    do {
                        guard try S0HFS.names(recovery, ledger: ledger)
                                == [S0HNames.lock, S0HNames.active],
                              try S0HFS.identity(parent: recovery,
                                                 name: S0HNames.active)
                                .matches(trustedSelection.slot.activeIdentity) else {
                            throw S0HError.changed
                        }
                        let active = try S0HFS.openDirectory(
                            parent: recovery, name: S0HNames.active,
                            ledger: ledger)
                        try S0HFS.withDescriptor(active) { activeFD in
                            guard try S0HFS.identity(fd: activeFD)
                                    .matches(trustedSelection.slot.activeIdentity),
                                  try S0HFS.names(activeFD, ledger: ledger)
                                    == [S0HNames.baseline, S0HNames.proposal,
                                        S0HNames.metadata, S0HNames.intent,
                                        S0HNames.stageReady] else {
                                throw S0HError.changed
                            }
                            try validateBlockedSlot(
                                active: activeFD,
                                selection: trustedSelection)
                        }
                    } catch {
                        let primary = error
                        guard flock(lockFD, LOCK_UN) == 0 else {
                            throw S0HError.system(errno)
                        }
                        throw primary
                    }
                    guard flock(lockFD, LOCK_UN) == 0 else {
                        throw S0HError.system(errno)
                    }
                case .some(.creation(_)), .some(.cleanup(_, _)), .none:
                    throw S0HError.noncanonical
                }
            }
            try S0HAuthenticatedChildEventWriter.write(.childDone)
            let expectedPeak: S0HResourceSnapshot = checkpoint == .classifyBlocked
                ? .init(transactionFDs: 4, harnessFDs: 5,
                        tasks: 0, children: 0)
                : .init(transactionFDs: 2, harnessFDs: 5,
                        tasks: 0, children: 0)
            guard ledger.observedPhasePeaks[childPhase] == expectedPeak else {
                throw S0HError.changed
            }
        }
    }

    private static func waitForParentRelease() throws {
        var byte: UInt8 = 0
        guard Darwin.read(249, &byte, 1) == 1, byte == 1 else {
            throw S0HError.childFailed
        }
    }

    private static func validateBlockedSlot(
        active: Int32,
        selection: S0HTrustedSelectionV1
    ) throws {
        let baseline = try childObservation(parent: active,
                                            name: S0HNames.baseline)
        let proposal = try childObservation(parent: active,
                                            name: S0HNames.proposal)
        let metadata = try childObservation(parent: active,
                                            name: S0HNames.metadata)
        let intentIdentityBefore = try S0HFS.identity(
            parent: active, name: S0HNames.intent)
        let intentBytes = try readChildFile(
            active, S0HNames.intent, maximum: S0HLimits.recordBytes)
        let intentIdentityAfter = try S0HFS.identity(
            parent: active, name: S0HNames.intent)
        let stageReadyIdentityBefore = try S0HFS.identity(
            parent: active, name: S0HNames.stageReady)
        let stageReadyBytes = try readChildFile(
            active, S0HNames.stageReady, maximum: S0HLimits.recordBytes)
        let stageReadyIdentityAfter = try S0HFS.identity(
            parent: active, name: S0HNames.stageReady)
        let intent = try S0HRecordWire.decode(
            S0HIntentV1.self, bytes: intentBytes)
        let stageReady = try S0HRecordWire.decode(
            S0HStageReadyV1.self, bytes: stageReadyBytes)

        func matches(_ observed: S0HObjectObservation,
                     _ copy: S0HCopyV1) -> Bool {
            observed.identity == copy.identity
                && observed.byteCount == copy.payload.byteCount
                && observed.sha256 == copy.payload.sha256
                && observed.identity.kind == .regular
                && observed.identity.linkCount == 1
        }

        guard intent.transaction == selection.transaction,
              intent.slot == selection.slot,
              intent.mutationRisk == "mayFollowOrHaveOccurred",
              matches(baseline, intent.copies.baseline),
              matches(proposal, intent.copies.proposal),
              matches(metadata, intent.copies.metadata),
              intent.source.originalIdentity == selection.source.originalIdentity,
              intent.source.parentIdentity == selection.source.parentIdentity,
              intent.source.rawLeaf == selection.source.rawLeaf,
              intentIdentityBefore == intentIdentityAfter,
              stageReadyIdentityBefore == stageReadyIdentityAfter,
              stageReady.transaction == selection.transaction,
              stageReady.slot == selection.slot,
              stageReady.recordLinks.intent.identity == intentIdentityBefore,
              stageReady.recordLinks.intent.sha256 == S0HFS.hash(intentBytes),
              stageReady.stage.metadata == intent.source.metadata,
              stageReady.stage.payload == intent.copies.proposal.payload,
              stageReady.syncEvidence == .allTrue else {
            throw S0HError.changed
        }
    }

    fileprivate static func authenticateSelectedAdversary(
        _ environment: [String: String],
        ledger authenticatedLedger: S0HResourceLedger
    ) throws -> S0HRaceAdversaryWire {
        guard let path = environment[S0HChildEnvironment.selectorPath], path.utf8.count < Int(PATH_MAX),
              URL(fileURLWithPath: path).lastPathComponent == "admission-race.v1.json",
              let expectedHash = environment[S0HChildEnvironment.selectorHash],
              let expectedRunToken = environment[S0HChildEnvironment.runToken],
              let identityData = environment[S0HChildEnvironment.selectorIdentity]
                .flatMap({ Data(base64Encoded: $0) }),
              let controlData = environment[S0HChildEnvironment.controlIdentity]
                .flatMap({ Data(base64Encoded: $0) }) else {
            throw S0HError.noncanonical
        }
        let expectedIdentity = try S0HRecordWire.decode(S0HIdentity.self, bytes: identityData, maximum: 512)
        let expectedControl = try S0HRecordWire.decode(S0HIdentity.self, bytes: controlData, maximum: 512)
        let url = URL(fileURLWithPath: path)
        let control = try S0HFS.openDirectory(
            path: url.deletingLastPathComponent().path,
            ledger: authenticatedLedger)
        let wire = try S0HFS.withDescriptor(control) { controlFD in
        let actualControl = try S0HFS.identity(fd: controlFD)
        let selectorBefore = try S0HFS.identity(parent: controlFD, name: S0HNames.selector)
        let selectorBytes = try readChildFile(controlFD, S0HNames.selector, maximum: S0HLimits.selectorBytes)
        let selectorAfter = try S0HFS.identity(parent: controlFD, name: S0HNames.selector)
        try S0HRaceBinding.validateSelectorEnvelope(
            actualControl: actualControl, expectedControl: expectedControl,
            markerBefore: selectorBefore, expectedMarker: expectedIdentity,
            markerAfter: selectorAfter, bytes: selectorBytes,
            expectedSHA256: expectedHash)
        let selector = try S0HRaceWire.decodeSelector(selectorBytes)
        try S0HRaceBinding.validateSelectorReplay(
            selector, expectedRunToken: expectedRunToken, control: actualControl)
        let wireIdentity = try S0HFS.identity(parent: controlFD, name: S0HNames.adversaryWire)
        let wireBytes = try readChildFile(controlFD, S0HNames.adversaryWire,
                                          maximum: S0HLimits.adversaryWireBytes)
        let wireIdentityAfter = try S0HFS.identity(parent: controlFD, name: S0HNames.adversaryWire)
        let wire = try S0HRaceWire.decodeAdversary(wireBytes)
        try S0HRaceBinding.validateAdversaryEnvelope(
            selector: selector, wireIdentityBefore: wireIdentity,
            wireIdentityAfter: wireIdentityAfter, wireBytes: wireBytes,
            wire: wire, control: actualControl, marker: selectorBefore)
        guard wire.sourceParentFD == 200, wire.eventWriteFD == 248,
              wire.releaseReadFD == 249, wire.replacementParentFD == 250,
              wire.adversaryParentFD == 264 else { throw S0HError.descriptorMismatch }
        return wire
        }
        try requireReservedDescriptors(exact: [200, 248, 249, 250, 264])
        let eventIdentity = try S0HFS.identity(fd: 248)
        let releaseIdentity = try S0HFS.identity(fd: 249)
        guard eventIdentity.device == wire.eventPipeDevice,
              eventIdentity.inode == wire.eventPipeFileID,
              releaseIdentity.device == wire.releasePipeDevice,
              releaseIdentity.inode == wire.releasePipeFileID else {
            throw S0HError.descriptorMismatch
        }
        try validateAdversaryEndpoints(wire)
        return wire
    }

    private static func validateAdversaryEndpoints(_ wire: S0HRaceAdversaryWire) throws {
        guard try S0HFS.identity(fd: 200).device == wire.sourceParentDevice,
              try S0HFS.identity(fd: 200).inode == wire.sourceParentFileID,
              try S0HFS.identity(fd: 250).device == wire.replacementParentDevice,
              try S0HFS.identity(fd: 250).inode == wire.replacementParentFileID,
              try S0HFS.identity(fd: 264).device == wire.adversaryParentDevice,
              try S0HFS.identity(fd: 264).inode == wire.adversaryParentFileID else {
            throw S0HError.descriptorMismatch
        }
        let sourceName = try XCTUnwrap(Data(hex: wire.sourceLeafHex))
        let stageName = try XCTUnwrap(Data(hex: wire.stageLeafHex))
        let adversaryName = try XCTUnwrap(Data(hex: wire.adversaryLeafHex))
        try validateRegular(parent: 200, name: sourceName, device: wire.sourceExpectedDevice,
                            fileID: wire.sourceExpectedFileID, linkCount: wire.sourceExpectedLinkCount,
                            mode: wire.sourceExpectedMode, owner: wire.sourceExpectedOwner,
                            byteCount: wire.sourceExpectedByteCount, hash: wire.sourceExpectedSHA256)
        try validateRegular(parent: 250, name: stageName, device: wire.stageExpectedDevice,
                            fileID: wire.stageExpectedFileID, linkCount: wire.stageExpectedLinkCount,
                            mode: wire.stageExpectedMode, owner: wire.stageExpectedOwner,
                            byteCount: wire.stageExpectedByteCount, hash: wire.stageExpectedSHA256)
        let observed = try childObservation(parent: 264, name: adversaryName)
        guard observed.identity.device == wire.adversaryExpectedDevice,
              observed.identity.inode == wire.adversaryExpectedFileID,
              observed.identity.linkCount == wire.adversaryExpectedLinkCount,
              observed.identity.permissions == wire.adversaryExpectedMode,
              observed.identity.owner == UInt64(wire.adversaryExpectedOwner),
              observed.identity.kind.rawValue == wire.adversaryExpectedKind,
              observed.byteCount == wire.adversaryExpectedByteCount else { throw S0HError.changed }
        switch observed.identity.kind {
        case .regular: guard observed.sha256 == wire.adversaryExpectedSHA256 else { throw S0HError.changed }
        case .symlink:
            guard observed.linkTarget?.lowercaseHex == wire.adversaryExpectedLinkTargetHex else { throw S0HError.changed }
        case .directory:
            guard observed.names == [S0HNames.adversarySentinel],
                  let device = wire.adversaryExpectedSentinelDevice,
                  let inode = wire.adversaryExpectedSentinelFileID else { throw S0HError.changed }
            let directory = try S0HFS.openDirectory(
                parent: 264, name: adversaryName, ledger: ledger)
            try S0HFS.withDescriptor(directory) { directoryFD in
                let sentinel = try S0HFS.identity(
                    parent: directoryFD, name: S0HNames.adversarySentinel)
                guard sentinel.device == device, sentinel.inode == inode else {
                    throw S0HError.changed
                }
            }
        case .other: throw S0HError.changed
        }
    }

    private static func validateRegular(parent: Int32, name: Data, device: UInt64, fileID: UInt64,
                                        linkCount: UInt64, mode: UInt32, owner: UInt32,
                                        byteCount: UInt64, hash: String) throws {
        let observed = try childObservation(parent: parent, name: name)
        guard observed.identity.kind == .regular, observed.identity.device == device,
              observed.identity.inode == fileID, observed.identity.linkCount == linkCount,
              observed.identity.permissions == mode, observed.identity.owner == UInt64(owner),
              observed.byteCount == byteCount, observed.sha256 == hash else { throw S0HError.changed }
    }
    private static func childObservation(parent: Int32, name: Data) throws -> S0HObjectObservation {
        let identity = try S0HFS.identity(parent: parent, name: name)
        switch identity.kind {
        case .regular:
            let fd = try S0HFS.openReadOnlyFile(
                parent: parent, name: name, ledger: ledger)
            return try S0HFS.withDescriptor(fd) { descriptor in
                let bytes = try S0HFS.read(
                    fd: descriptor, maximum: S0HLimits.payloadBytes)
                guard try S0HFS.identity(fd: descriptor) == identity else {
                    throw S0HError.changed
                }
                return .init(
                    identity: identity, byteCount: UInt64(bytes.count),
                    sha256: S0HFS.hash(bytes),
                    metadata: try S0HFS.metadata(fd: descriptor),
                    linkTarget: nil, names: nil)
            }
        case .symlink:
            let target = try S0HFS.readlink(parent: parent, name: name)
            return .init(identity: identity, byteCount: UInt64(target.count),
                         sha256: nil, metadata: nil, linkTarget: target,
                         names: nil)
        case .directory:
            let fd = try S0HFS.openDirectory(parent: parent, name: name,
                                             ledger: ledger)
            return try S0HFS.withDescriptor(fd) { descriptor in
                .init(identity: identity, byteCount: 0, sha256: nil,
                      metadata: nil, linkTarget: nil,
                      names: try S0HFS.names(descriptor, ledger: ledger))
            }
        case .other: throw S0HError.changed
        }
    }
    private static func readChildFile(_ parent: Int32, _ name: Data, maximum: Int) throws -> Data {
        try S0HFS.read(parent: parent, name: name, maximum: maximum,
                       ledger: ledger)
    }
    private static func requireReservedDescriptors(exact expected: Set<Int32>) throws {
        for fd in Int32(200)...Int32(271) {
            let open = fcntl(fd, F_GETFD) >= 0
            guard open == expected.contains(fd) else { throw S0HError.descriptorMismatch }
        }
    }
}

private enum S0HChildStageReadyReader {
    static func validate(_ authenticated: S0HAuthenticatedLaunch,
                         ledger: S0HResourceLedger) throws {
        let launch = authenticated.launch
        guard let selectionBinding = launch.selection,
              let sourceDescriptor = launch.sourceParent else { throw S0HError.noncanonical }
        let selectionIdentity = try S0HFS.identity(
            parent: authenticated.controlFD, name: S0HNames.selection)
        guard selectionIdentity == selectionBinding.identity,
              selectionIdentity.kind == .regular,
              selectionIdentity.linkCount == 1,
              selectionIdentity.owner == UInt64(geteuid()),
              selectionIdentity.permissions == 0o600,
              selectionIdentity.flags == 0 else { throw S0HError.changed }
        let selectionBytes = try childRead(authenticated.controlFD, S0HNames.selection,
                                           S0HLimits.recordBytes, ledger: ledger)
        guard S0HFS.hash(selectionBytes) == selectionBinding.sha256,
              try S0HFS.identity(parent: authenticated.controlFD,
                                 name: S0HNames.selection)
                == selectionIdentity else { throw S0HError.changed }
        let selection = try S0HRecordWire.decode(S0HTrustedSelectionV1.self, bytes: selectionBytes)
        guard selection.source.parentIdentity == sourceDescriptor.identity,
              selection.slot.recoveryRootIdentity == launch.recoveryRoot.identity,
              selection.slot.lockIdentity == launch.bootstrap.lockIdentity,
              selection.transaction.profileID == launch.bootstrap.profileID,
              try S0HFS.identity(fd: Int32(sourceDescriptor.fd))
                == selection.source.parentIdentity,
              try S0HFS.identity(fd: Int32(launch.recoveryRoot.fd))
                .matches(selection.slot.recoveryRootIdentity),
              try S0HFS.identity(parent: Int32(launch.recoveryRoot.fd),
                                 name: S0HNames.lock)
                == selection.slot.lockIdentity else { throw S0HError.changed }
        let recoveryFD = Int32(launch.recoveryRoot.fd)
        let active = try S0HFS.openDirectory(
            parent: recoveryFD, name: S0HNames.active, ledger: ledger)
        try S0HFS.withDescriptor(active) { activeFD in
            guard try S0HFS.identity(fd: activeFD)
                    .matches(selection.slot.activeIdentity),
                  try S0HFS.identity(parent: recoveryFD,
                                     name: S0HNames.active)
                    .matches(selection.slot.activeIdentity),
                  try S0HFS.names(activeFD, ledger: ledger)
                    == [S0HNames.baseline, S0HNames.proposal,
                        S0HNames.metadata, S0HNames.intent,
                        S0HNames.stageReady] else { throw S0HError.changed }

            let baseline = try childObservation(
                parent: activeFD, name: S0HNames.baseline, ledger: ledger)
            let proposal = try childObservation(
                parent: activeFD, name: S0HNames.proposal, ledger: ledger)
            let metadata = try childObservation(
                parent: activeFD, name: S0HNames.metadata, ledger: ledger)
            let metadataBytes = try childRead(
                activeFD, S0HNames.metadata, S0HLimits.metadataBytes,
                ledger: ledger)
            let decodedMetadata = try S0HMetadataBin.decode(metadataBytes)
            let intentIdentity = try S0HFS.identity(
                parent: activeFD, name: S0HNames.intent)
            let intentBytes = try childRead(
                activeFD, S0HNames.intent, S0HLimits.recordBytes,
                ledger: ledger)
            let stageReadyIdentity = try S0HFS.identity(
                parent: activeFD, name: S0HNames.stageReady)
            let stageReadyBytes = try childRead(
                activeFD, S0HNames.stageReady, S0HLimits.recordBytes,
                ledger: ledger)
            guard try S0HFS.identity(parent: activeFD,
                                     name: S0HNames.intent) == intentIdentity,
                  try S0HFS.identity(parent: activeFD,
                                     name: S0HNames.stageReady)
                    == stageReadyIdentity else { throw S0HError.changed }
            let intent = try S0HRecordWire.decode(
                S0HIntentV1.self, bytes: intentBytes)
            let stageReady = try S0HRecordWire.decode(
                S0HStageReadyV1.self, bytes: stageReadyBytes)

            guard let containerPath = String(
                    data: selection.replacement.containerPath,
                    encoding: .utf8),
                  Data(containerPath.utf8)
                    == selection.replacement.containerPath else {
                throw S0HError.noncanonical
            }
            let container = try S0HFS.openDirectory(
                path: containerPath, ledger: ledger)
            try S0HFS.withDescriptor(container) { containerFD in
                guard try S0HFS.identity(fd: containerFD)
                        .matches(selection.replacement.containerIdentity) else {
                    throw S0HError.changed
                }
                let replacement = try S0HFS.openDirectory(
                    parent: containerFD,
                    name: selection.replacement.directoryLeaf,
                    ledger: ledger)
                try S0HFS.withDescriptor(replacement) { replacementFD in
                    guard try S0HFS.identity(fd: replacementFD)
                            .matches(selection.replacement.directoryIdentity),
                          try S0HFS.names(replacementFD, ledger: ledger)
                            == [S0HNames.locator, S0HNames.stage] else {
                        throw S0HError.changed
                    }
                    let locatorIdentity = try S0HFS.identity(
                        parent: replacementFD, name: S0HNames.locator)
                    let locatorBytes = try childRead(
                        replacementFD, S0HNames.locator,
                        S0HLimits.recordBytes, ledger: ledger)
                    let locator = try S0HRecordWire.decode(
                        S0HLocatorV1.self, bytes: locatorBytes)
                    let stage = try childObservation(
                        parent: replacementFD, name: S0HNames.stage,
                        ledger: ledger)
                    let source = try childObservation(
                        parent: Int32(sourceDescriptor.fd),
                        name: selection.source.rawLeaf, ledger: ledger)
                    guard locator.transaction == selection.transaction,
                          locator.slot == selection.slot,
                          locator.source.parentIdentity
                            == selection.source.parentIdentity,
                          locator.source.rawLeaf == selection.source.rawLeaf,
                          locator.replacement.containerIdentity
                            == selection.replacement.containerIdentity,
                          locator.replacement.containerPath
                            == selection.replacement.containerPath,
                          locator.replacement.directoryIdentity
                            == selection.replacement.directoryIdentity,
                          locator.replacement.directoryLeaf
                            == selection.replacement.directoryLeaf,
                          locator.replacement.stageLeaf
                            == selection.replacement.stageLeaf,
                          intent.transaction == selection.transaction,
                          intent.slot == selection.slot,
                          intent.mutationRisk == "mayFollowOrHaveOccurred",
                          intent.replacement.locator.identity == locatorIdentity,
                          intent.replacement.locator.sha256
                            == S0HFS.hash(locatorBytes),
                          intent.replacement.directoryIdentity
                            == selection.replacement.directoryIdentity,
                          intent.replacement.directoryLeaf
                            == selection.replacement.directoryLeaf,
                          intent.replacement.stageLeaf
                            == selection.replacement.stageLeaf,
                          intent.source.originalIdentity
                            == selection.source.originalIdentity,
                          intent.source.parentIdentity
                            == selection.source.parentIdentity,
                          intent.source.rawLeaf == selection.source.rawLeaf,
                          copyMatches(baseline, intent.copies.baseline),
                          copyMatches(proposal, intent.copies.proposal),
                          copyMatches(metadata, intent.copies.metadata),
                          intent.source.baseline
                            == intent.copies.baseline.payload,
                          intent.source.metadata
                            == intent.copies.metadata.payload,
                          stageReady.transaction == selection.transaction,
                          stageReady.slot == selection.slot,
                          stageReady.replacement == intent.replacement,
                          stageReady.source.originalIdentity
                            == selection.source.originalIdentity,
                          stageReady.source.parentIdentity
                            == selection.source.parentIdentity,
                          stageReady.source.rawLeaf
                            == selection.source.rawLeaf,
                          stageReady.recordLinks.intent.identity
                            == intentIdentity,
                          stageReady.recordLinks.intent.sha256
                            == S0HFS.hash(intentBytes),
                          stageReady.stage.identity == stage.identity,
                          stageReady.stage.payload
                            == intent.copies.proposal.payload,
                          stageReady.stage.metadata
                            == intent.copies.metadata.payload,
                          stageReady.syncEvidence == .allTrue,
                          source.identity
                            == selection.source.originalIdentity,
                          source.payloadDigest == intent.copies.baseline.payload,
                          source.metadata == decodedMetadata,
                          stage.payloadDigest == intent.copies.proposal.payload,
                          stage.metadata == decodedMetadata else {
                        throw S0HError.changed
                    }
                }
            }
        }
    }

    private static func copyMatches(
        _ observed: S0HObjectObservation, _ copy: S0HCopyV1
    ) -> Bool {
        observed.identity == copy.identity
            && observed.payloadDigest == copy.payload
            && observed.identity.kind == .regular
            && observed.identity.linkCount == 1
    }

    private static func childObservation(
        parent: Int32, name: Data, ledger: S0HResourceLedger
    ) throws -> S0HObjectObservation {
        let identity = try S0HFS.identity(parent: parent, name: name)
        guard identity.kind == .regular, identity.linkCount == 1 else {
            throw S0HError.changed
        }
        let descriptor = try S0HFS.openReadOnlyFile(
            parent: parent, name: name, ledger: ledger)
        return try S0HFS.withDescriptor(descriptor) { fd in
            let bytes = try S0HFS.read(fd: fd, maximum: S0HLimits.payloadBytes)
            guard try S0HFS.identity(fd: fd) == identity else {
                throw S0HError.changed
            }
            return .init(
                identity: identity, byteCount: UInt64(bytes.count),
                sha256: S0HFS.hash(bytes), metadata: try S0HFS.metadata(fd: fd),
                linkTarget: nil, names: nil)
        }
    }
    private static func childRead(_ parent: Int32, _ name: Data, _ maximum: Int,
                                  ledger: S0HResourceLedger) throws -> Data {
        try S0HFS.read(parent: parent, name: name, maximum: maximum,
                       ledger: ledger)
    }
}

private struct S0HOwnedObject {
    let identity: S0HIdentity
    let bytes: Data?
    let linkTarget: Data?
    var directoryChildren: [Data: S0HIdentity]?
}
private struct S0HRetentionSnapshot: Equatable {
    let active: [Data: S0HObjectObservation]
    let locator: S0HObjectObservation
    let selection: S0HObjectObservation
    let unrelated: S0HObjectObservation
    let activeIdentity: S0HIdentity
    let recoveryIdentity: S0HIdentity
    let recoveryNames: Set<Data>
    let lock: S0HObjectObservation
    let replacementContainerIdentity: S0HIdentity
    let replacementContainerNames: Set<Data>
    let replacementIdentity: S0HIdentity
    let replacementNames: Set<Data>
    let controlIdentity: S0HIdentity
    let selectedScopeActive: Bool
    let replacementScopeActive: Bool
    let processGateHeld: Bool
    let logicalEnvelopeHeld: Bool
    let resourceCapacityHeld: Bool
}
private struct S0HExchangeLocations {
    let source: S0HObjectObservation
    let stage: S0HObjectObservation
    let adversary: S0HObjectObservation?
    let unracedExchange: Bool
    let lateSubstitution: Bool
}
private struct S0HLateLaunchControl {
    let runToken: String
    let environment: [String: String]
}
private enum S0HContenderOutcome: String { case lockBusy, available, blocked }

private struct S0HFoundationErrorClassification: Equatable {
    let domain: String
    let code: Int
    let userInfoValueKinds: [String]
    let underlyingDomain: String?
    let underlyingCode: Int?

    init(_ error: NSError) {
        domain = error.domain
        code = error.code
        userInfoValueKinds = error.userInfo.keys.sorted().map { key in
            let value = error.userInfo[key]
            let kind: String
            switch value {
            case is URL: kind = "URL"
            case is String: kind = "String"
            case is NSError: kind = "NSError"
            case is NSNumber: kind = "NSNumber"
            case is Data: kind = "Data"
            case is [Any]: kind = "Array"
            case is [AnyHashable: Any]: kind = "Dictionary"
            case nil: kind = "nil"
            default: kind = "Other"
            }
            return "\(key):\(kind)"
        }
        let underlying = error.userInfo[NSUnderlyingErrorKey] as? NSError
        underlyingDomain = underlying?.domain
        underlyingCode = underlying?.code
    }
}

private enum S0HFoundationOuterResult: Equatable {
    case returnedWithoutError
    case returnedError(S0HFoundationErrorClassification)
}
private enum S0HFoundationCancellationReturn: Equatable {
    case beforeAccessorReturn
    case afterAccessorReturn
}
private struct S0HFoundationResult: Equatable {
    let outer: S0HFoundationOuterResult
    let cancellationReturn: S0HFoundationCancellationReturn
}

private struct S0HOwnerLifetimeProof: Equatable {
    let sourceParent: S0HIdentity
    let recoveryRoot: S0HIdentity
    let active: S0HIdentity
    let replacementContainer: S0HIdentity
    let replacement: S0HIdentity
    let lock: S0HIdentity
    let ledger: S0HResourceSnapshot
    let processGateHeld: Bool
    let logicalEnvelopeHeld: Bool
    let resourceCapacityHeld: Bool
    let selectedScopeActive: Bool
    let replacementScopeActive: Bool
}

private final class S0HStageReadyFixture: @unchecked Sendable {
    let scenario: S0HScenario
    let ledger: S0HResourceLedger
    let audit = S0HAudit()
    let selectedScope = S0HScopeLease()
    let replacementScope = S0HScopeLease()
    let baselineBytes = Data("baseline-source\n".utf8)
    let proposalBytes = Data("proposal-source\n".utf8)
    let unrelatedBytes = Data("unrelated-sentinel\n".utf8)
    let adversaryBytes = Data("unexpected-regular\n".utf8)
    let victimBytes = Data("victim-must-not-change\n".utf8)
    let linkTarget = Data("victim".utf8)
    let rootURL: URL
    let sourceURL: URL
    private let rootParentIdentity: S0HIdentity
    private let rootLeaf: Data
    private var rootParent: S0HOwnedDescriptor?
    private var root: S0HOwnedDescriptor?
    private let rootIdentity: S0HIdentity
    private let sourceParent: S0HOwnedDescriptor
    private let sourceParentIdentity: S0HIdentity
    private var control: S0HOwnedDescriptor?
    private let controlIdentity: S0HIdentity
    private var adversaryParent: S0HOwnedDescriptor?
    private let adversaryParentIdentity: S0HIdentity
    private var recovery: S0HOwnedDescriptor?
    private var active: S0HOwnedDescriptor?
    private var replacementContainer: S0HOwnedDescriptor?
    private var replacement: S0HOwnedDescriptor?
    private var lockDescriptor: S0HFixedRecoveryLockDescriptor?
    private var sourceObservationDescriptor: S0HOwnedDescriptor?
    private var preparedStageDescriptor: S0HOwnedDescriptor?
    private var selectionDescriptor: S0HOwnedDescriptor?
    private var stageReadyDescriptor: S0HOwnedDescriptor?
    private var admissionEnvelopeLease: S0HAdmissionEnvelopeLease?
    private var standardDescriptorLeases: [S0HResourceLease] = []
    private(set) var registry: S0HTransactionCapabilityRegistry!
    private(set) var transaction: S0HTransactionV1!
    private(set) var slot: S0HSlotV1!
    private(set) var selection: S0HTrustedSelectionV1!
    private(set) var copies: S0HCopiesV1!
    private var evidence: S0HStageReadyEvidence!
    private let sourceOriginal: S0HIdentity
    private let sourceMetadata: S0HMetadata
    private let unrelatedIdentity: S0HIdentity
    private let unrelatedMetadata: S0HMetadata
    private let victimIdentity: S0HIdentity
    private let victimMetadata: S0HMetadata
    private var replacementContainerIdentity: S0HIdentity?
    private var replacementIdentity: S0HIdentity?
    private var recoveryOwnedIdentity: S0HIdentity?
    private var activeIdentity: S0HIdentity?
    private var lockIdentity: S0HIdentity?
    private var stageIdentity: S0HIdentity?
    private var baselineIdentity: S0HIdentity?
    private var proposalIdentity: S0HIdentity?
    private var metadataIdentity: S0HIdentity?
    private var locatorIdentity: S0HIdentity?
    private var intentIdentity: S0HIdentity?
    private var stageReadyIdentity: S0HIdentity?
    private var verifiedIdentity: S0HIdentity?
    private var selectionIdentity: S0HIdentity?
    private var launchIdentity: S0HIdentity?
    private var selectorIdentity: S0HIdentity?
    private var adversaryWireIdentity: S0HIdentity?
    private var selectorBytes: Data?
    private var adversaryWireBytes: Data?
    private var adversaryIdentity: S0HIdentity?
    private var adversaryMetadata: S0HMetadata?
    private var adversarySentinelIdentity: S0HIdentity?
    private var adversarySentinelMetadata: S0HMetadata?
    private var selectionBytes: Data?
    private var locatorBytes: Data?
    private var intentBytes: Data?
    private var stageReadyBytes: Data?
    private var verifiedBytes: Data?
    private var capturedMetadataBytes: Data?
    private let stateLock = NSLock()
    private var callbackQuiescent = false
    private var accessorReturned = false
    private var outerReturned = false
    private var contenderTasksJoined = false
    private var ownerResourcesReleased = false
    private var freshBaselineMatched = false
    private var lockReleased = false
    private var prepared = false
    private var tornDown = false
    private var abortRemoved = Set<S0HAbortStep>()
    private var owned: [S0HIdentity: S0HOwnedObject] = [:]
    private var foundationOuterResultStorage: S0HFoundationOuterResult?
    private var foundationCancellationReturnStorage:
        S0HFoundationCancellationReturn?
    private var registrySuccessorGate: S0HRegistrySuccessorGate?
    private var borrowedOperationLifecycleChannels:
        S0HLateLifecycleChannels?
    private var admissionLifecyclePrepared = false
    private var armedPostCommitFault: S0HPostCommitFault?
    private let durableVerifiedPublicationAudit =
        S0HDurableVerifiedPublication.Audit()

    var rootFD: Int32 { root!.fd }
    var sourceParentFD: Int32 { sourceParent.fd }
    var recoveryFD: Int32 { recovery!.fd }
    var activeFD: Int32 { active!.fd }
    var replacementContainerFD: Int32 { replacementContainer!.fd }
    var replacementFD: Int32 { replacement!.fd }
    var controlFD: Int32 { control!.fd }
    var adversaryFD: Int32 { adversaryParent!.fd }
    var foundationResult: S0HFoundationResult? {
        stateLock.withLock {
            guard let outer = foundationOuterResultStorage,
                  let cancellationReturn =
                    foundationCancellationReturnStorage else { return nil }
            return .init(
                outer: outer, cancellationReturn: cancellationReturn)
        }
    }
    var foundationOuterResult: S0HFoundationOuterResult? {
        stateLock.withLock { foundationOuterResultStorage }
    }
    var ownerResourcesMayRelease: Bool {
        stateLock.withLock {
            callbackQuiescent && accessorReturned && outerReturned
                && contenderTasksJoined && ownerResourcesReleased
                && registry.terminal == .finishedCleanCancellation
        }
    }

    func cancelCurrentAdmission() throws -> S0HCancelResult {
        try registry.cancelCoordinatedAdmission(
            transactionID: transaction.transactionID,
            attemptID: transaction.attemptID,
            operationGeneration: 1)
    }

    func commitCurrentAdmission() throws -> S0HCommitResult {
        try registry.commitCoordinatedAdmission(
            transactionID: transaction.transactionID,
            attemptID: transaction.attemptID,
            operationGeneration: 1)
    }

    func armPostCommitFault(_ fault: S0HPostCommitFault) throws {
        try stateLock.withLock {
            guard armedPostCommitFault == nil else { throw S0HError.policy }
            armedPostCommitFault = fault
        }
    }

    func consumePostCommitFault(_ fault: S0HPostCommitFault) -> Bool {
        stateLock.withLock {
            guard armedPostCommitFault == fault else { return false }
            armedPostCommitFault = nil
            return true
        }
    }

    var hasArmedPostCommitFault: Bool {
        stateLock.withLock { armedPostCommitFault != nil }
    }

    var durableVerifiedPublicationAuditSnapshot:
        S0HDurableVerifiedPublication.AuditSnapshot {
        durableVerifiedPublicationAudit.snapshot
    }

    func produceActualEndpointObservationFailure() throws {
        _ = try S0HFS.observation(
            parent: sourceParentFD,
            name: S0HNames.endpointFaultProbe,
            ledger: ledger)
    }

    init(scenario: S0HScenario) throws {
        guard let reservedAdmissionEnvelope = S0HGlobalAdmissionEnvelope.reserve(
                logicalBytes: S0HLimits.logicalEnvelopeBytes,
                transactionFDs: 30, harnessFDs: 24, tasks: 4, children: 2) else {
            throw S0HError.policy
        }
        let resourceLedger = S0HResourceLedger(
            capacityToken: reservedAdmissionEnvelope.capacityToken,
            retainedAdmissionEnvelope: reservedAdmissionEnvelope)
        ledger = resourceLedger
        self.scenario = scenario
        let inheritedStandardDescriptorLeases = try [
            STDIN_FILENO, STDOUT_FILENO, STDERR_FILENO,
        ].map {
            try resourceLedger.registerExisting($0, kind: .harnessFD)
        }
        let fixtureParent: URL
        if scenario == .realCoordinatorDrain {
            // Constrained SwiftPM runners can grant the test process POSIX
            // access to /tmp while the Foundation coordination service still
            // refuses that namespace with NSCocoaErrorDomain 512. Keep this
            // real coordinator row on SwiftPM's already-created, writable
            // package artifact volume; the fixture remains uniquely named and
            // is removed by the same identity-bounded teardown.
            fixtureParent = URL(fileURLWithPath: #filePath)
                .deletingLastPathComponent()
                .deletingLastPathComponent()
                .deletingLastPathComponent()
                .deletingLastPathComponent()
                .appendingPathComponent(".build", isDirectory: true)
        } else {
            fixtureParent = FileManager.default.temporaryDirectory
        }
        let url = fixtureParent
            .appendingPathComponent("fusion-s0h-\(UUID().uuidString)", isDirectory: true)
        rootURL = url
        rootLeaf = Data(url.lastPathComponent.utf8)
        let initialRootParent = try S0HFS.openDirectory(
            path: url.deletingLastPathComponent().path,
            kind: .harnessFD, ledger: resourceLedger)
        rootParentIdentity = try S0HFS.identity(fd: initialRootParent.fd)
        guard S0HParentFixtureRootMutation.create(.init(
            parentFD: initialRootParent.fd, rawName: rootLeaf)) == 0 else {
            throw S0HError.system(errno)
        }
        try S0HFS.sync(initialRootParent.fd)
        let initialRoot = try S0HFS.openDirectory(
            parent: initialRootParent.fd, name: rootLeaf,
            kind: .harnessFD, ledger: resourceLedger)
        rootIdentity = try S0HFS.identity(fd: initialRoot.fd)
        try S0HFS.requireLocalAPFS(initialRoot.fd)
        try initialRootParent.closeAfterUse()
        let sourcePair = try S0HFS.mintDirectory(
            parent: initialRoot.fd, name: S0HNames.sourceDirectory,
            ledger: resourceLedger)
        sourceParent = sourcePair.0
        sourceParentIdentity = sourcePair.1
        let initialAdversaryPair = try S0HFS.mintDirectory(
            parent: initialRoot.fd, name: S0HNames.adversaryDirectory,
            kind: .harnessFD, ledger: resourceLedger)
        adversaryParentIdentity = initialAdversaryPair.1
        victimIdentity = try S0HFS.mintAuthorizedFile(
            S0HNewFileAuthority.fixedSchemaLeaf(
                parent: initialAdversaryPair.0,
                expectedParent: initialAdversaryPair.1,
                leaf: .victim, bytes: victimBytes),
            ledger: resourceLedger)
        try S0HFS.sync(initialAdversaryPair.0.fd)
        try initialAdversaryPair.0.closeAfterUse()
        let controlPair = try S0HFS.mintDirectory(
            parent: initialRoot.fd, name: S0HNames.controlDirectory,
            kind: .harnessFD, ledger: resourceLedger)
        control = controlPair.0
        controlIdentity = controlPair.1
        sourceOriginal = try S0HFS.mintAuthorizedFile(
            .initialSource(parent: sourceParent,
                           expectedParent: sourceParentIdentity,
                           bytes: baselineBytes),
            ledger: resourceLedger)
        sourceURL = try S0HFS.url(
            directoryFD: sourceParent.fd, rawLeaf: S0HNames.source)
        unrelatedIdentity = try S0HFS.mintAuthorizedFile(
            S0HNewFileAuthority.fixedSchemaLeaf(
                parent: sourceParent,
                expectedParent: sourceParentIdentity,
                leaf: .unrelatedSentinel,
                bytes: unrelatedBytes),
            ledger: resourceLedger)
        try S0HFS.sync(initialRoot.fd)
        try initialRoot.closeAfterUse()
        let reopenedAdversaryParent = try S0HFS.openDirectory(
            path: rootURL.appendingPathComponent("adversary-private").path,
            kind: .harnessFD, ledger: resourceLedger)
        adversaryParent = reopenedAdversaryParent
        guard try S0HFS.identity(fd: reopenedAdversaryParent.fd)
                .matches(adversaryParentIdentity) else {
            throw S0HError.changed
        }
        let sourceRead = try S0HFS.openReadOnlyFile(
            parent: sourceParent.fd, name: S0HNames.source,
            ledger: resourceLedger)
        sourceMetadata = try S0HFS.metadata(fd: sourceRead.fd)
        try sourceRead.closeAfterUse()
        unrelatedMetadata = try S0HFS.metadata(
            parent: sourceParent.fd, name: S0HNames.unrelatedSentinel,
            ledger: resourceLedger)
        victimMetadata = try S0HFS.metadata(
            parent: reopenedAdversaryParent.fd, name: S0HNames.victim,
            ledger: resourceLedger)
        try S0HFS.sync(sourceParent.fd); try S0HFS.sync(controlFD)
        try S0HFS.sync(adversaryFD)
        recordOwned(sourceOriginal, bytes: baselineBytes)
        recordOwned(unrelatedIdentity, bytes: unrelatedBytes)
        recordOwned(victimIdentity, bytes: victimBytes)
        recordOwned(sourcePair.1, directoryChildren: [
            S0HNames.source: sourceOriginal, S0HNames.unrelatedSentinel: unrelatedIdentity])
        recordOwned(controlPair.1, directoryChildren: [:])
        recordOwned(adversaryParentIdentity, directoryChildren: [
            S0HNames.victim: victimIdentity,
        ])
        recordOwned(rootIdentity, directoryChildren: [
            S0HNames.sourceDirectory: sourcePair.1,
            S0HNames.controlDirectory: controlPair.1,
            S0HNames.adversaryDirectory: adversaryParentIdentity,
        ])
        admissionEnvelopeLease = reservedAdmissionEnvelope
        standardDescriptorLeases = inheritedStandardDescriptorLeases
    }

    func prepareThroughStageReady() throws {
        guard !prepared else { throw S0HError.stale }
        ledger.enter(.parentPreflight)
        let firstPreflight = try validateSupportedSourcePreflight()
        guard admissionEnvelopeLease != nil else {
            throw S0HError.policy
        }
        ledger.enter(.parentStageReady)
        rootParent = try S0HFS.openDirectory(
            path: rootURL.deletingLastPathComponent().path,
            kind: .harnessFD, ledger: ledger)
        root = try S0HFS.openDirectory(
            path: rootURL.path, kind: .harnessFD, ledger: ledger)
        guard try S0HFS.identity(fd: rootParent!.fd)
                .matches(rootParentIdentity),
              try S0HFS.identity(fd: rootFD).matches(rootIdentity) else {
            throw S0HError.changed
        }
        do {
            let recoveryPair = try S0HFS.mintDirectory(parent: rootFD,
                                                       name: S0HNames.recoveryDirectory, ledger: ledger)
            recovery = recoveryPair.0; recordOwned(recoveryPair.1, directoryChildren: [:])
            recoveryOwnedIdentity = recoveryPair.1
            bindOwnedChild(parent: rootIdentity, name: S0HNames.recoveryDirectory,
                           child: recoveryPair.1)
            let lockValue = try S0HFS.mintAuthorizedFile(
                S0HNewFileAuthority.fixedSchemaLeaf(
                    parent: recoveryPair.0,
                    expectedParent: recoveryPair.1,
                    leaf: .lock, bytes: Data()),
                ledger: ledger)
            lockIdentity = lockValue; recordOwned(lockValue, bytes: Data())
            bindOwnedChild(parent: recoveryPair.1, name: S0HNames.lock,
                           child: lockValue)
            let lockFD = try S0HFixedRecoveryLockDescriptor.openAuthenticated(
                recoveryFD: recoveryFD,
                expectedRecovery: recoveryPair.1,
                expectedLock: lockValue,
                ledger: ledger)
            guard flock(lockFD.fd, LOCK_EX | LOCK_NB) == 0 else { throw S0HError.system(errno) }
            lockDescriptor = lockFD
            guard try S0HFS.names(recoveryFD, ledger: ledger) == [S0HNames.lock],
                  try S0HFS.optionalIdentity(parent: recoveryFD, name: S0HNames.active) == nil else {
                throw S0HError.changed
            }
            try S0HFS.sync(recoveryFD)
            guard try S0HFS.names(recoveryFD, ledger: ledger) == [S0HNames.lock],
                  try S0HFS.identity(parent: recoveryFD, name: S0HNames.lock) == lockValue else {
                throw S0HError.changed
            }
            let activePair = try S0HFS.mintDirectory(parent: recoveryFD, name: S0HNames.active, ledger: ledger)
            active = activePair.0; activeIdentity = activePair.1
            recordOwned(activePair.1, directoryChildren: [:]); try S0HFS.sync(recoveryFD)
            bindOwnedChild(parent: recoveryPair.1, name: S0HNames.active,
                           child: activePair.1)

            let containerPair = try S0HFS.mintDirectory(parent: rootFD,
                                                        name: S0HNames.replacementContainer, ledger: ledger)
            replacementContainer = containerPair.0; replacementContainerIdentity = containerPair.1
            recordOwned(containerPair.1, directoryChildren: [:])
            bindOwnedChild(parent: rootIdentity, name: S0HNames.replacementContainer,
                           child: containerPair.1)
            let replacementPair = try S0HFS.mintDirectory(parent: containerPair.0.fd,
                                                          name: S0HNames.replacementDirectory, ledger: ledger)
            replacement = replacementPair.0; replacementIdentity = replacementPair.1
            recordOwned(replacementPair.1, directoryChildren: [:])
            bindOwnedChild(parent: containerPair.1,
                           name: S0HNames.replacementDirectory,
                           child: replacementPair.1)
            replacementContainerIdentity = try S0HFS.identity(
                fd: containerPair.0.fd)
            try selectedScope.bindExactFileAccess(
                descriptor: sourceParentFD, identity: sourceParentIdentity)
            try replacementScope.bindExactFileAccess(
                descriptor: replacementFD, identity: replacementPair.1)
            try S0HFS.sync(replacementContainerFD); try S0HFS.sync(rootFD)
            guard try S0HFS.identity(fd: recoveryFD).device == sourceOriginal.device,
                  try S0HFS.identity(fd: replacementFD).device == sourceOriginal.device else {
                throw S0HError.unsupported
            }
            let secondPreflight = try validateSupportedSourcePreflight()
            guard firstPreflight == secondPreflight else { throw S0HError.changed }
            try buildDurableStageReady(preflight: firstPreflight)
            try buildLateAdversaryIfNeeded()
            registry = S0HTransactionCapabilityRegistry(
                evidence: evidence, fixture: self, audit: audit)
            prepared = true
        } catch {
            throw error
        }
    }

    private struct Preflight: Equatable {
        let bytes: Data, metadata: S0HMetadata, metadataBytes: Data
        let identity: S0HIdentity
    }

    private func validateSupportedSourcePreflight() throws -> Preflight {
        let source = try S0HFS.openReadOnlyFile(
            parent: sourceParent.fd, name: S0HNames.source, ledger: ledger)
        return try S0HFS.withDescriptor(source) { sourceFD in
            let identity = try S0HFS.identity(fd: sourceFD)
            let bytes = try S0HFS.read(
                fd: sourceFD, maximum: S0HLimits.payloadBytes)
            let metadata = try S0HFS.metadata(fd: sourceFD)
            let metadataBytes = try S0HMetadataBin.encode(metadata)
            guard try S0HFS.names(sourceParent.fd, ledger: ledger)
                    == [S0HNames.source, S0HNames.unrelatedSentinel],
                  try S0HFS.identity(
                    parent: sourceParent.fd, name: S0HNames.source)
                    == sourceOriginal,
                  identity == sourceOriginal,
                  sourceOriginal.kind == .regular,
                  sourceOriginal.linkCount == 1,
                  sourceOriginal.owner == UInt64(geteuid()),
                  sourceOriginal.permissions == 0o644,
                  bytes == baselineBytes, metadata == sourceMetadata,
                  try S0HMetadataBin.decode(metadataBytes) == metadata,
                  try S0HFS.identity(fd: sourceFD) == identity,
                  try S0HFS.identity(
                    parent: sourceParent.fd,
                    name: S0HNames.unrelatedSentinel) == unrelatedIdentity else {
                throw S0HError.changed
            }
            return .init(bytes: bytes, metadata: metadata,
                         metadataBytes: metadataBytes, identity: identity)
        }
    }

    private func buildDurableStageReady(preflight: Preflight) throws {
        let sourceParentIdentity = try S0HFS.identity(fd: sourceParent.fd)
        let transactionValue = S0HTransactionV1(
            attemptID: UUID().uuidString.lowercased(),
            profileID: UUID().uuidString.lowercased(),
            transactionID: UUID().uuidString.lowercased())
        let slotValue = S0HSlotV1(
            activeIdentity: activeIdentity!, lockIdentity: lockIdentity!,
            recoveryRootIdentity: try S0HFS.identity(fd: recoveryFD),
            slotGeneration: UUID().uuidString.lowercased())
        transaction = transactionValue; slot = slotValue
        let replacementValue = S0HSelectionReplacementV1(
            containerIdentity: replacementContainerIdentity!,
            containerPath: Data(rootURL.appendingPathComponent("replacement").path.utf8),
            directoryIdentity: replacementIdentity!,
            directoryLeaf: S0HNames.replacementDirectory, stageLeaf: S0HNames.stage)
        let sourceValue = S0HSelectionSourceV1(
            originalIdentity: sourceOriginal, parentIdentity: sourceParentIdentity,
            rawLeaf: S0HNames.source)
        let selectionValue = S0HTrustedSelectionV1(
            schemaVersion: 1, recordKind: "trustedTransactionSelection",
            transaction: transactionValue, slot: slotValue,
            source: sourceValue, replacement: replacementValue)
        let selectionRecord = try createRecord(selectionValue, parent: controlFD,
                                                name: S0HNames.selection)
        selection = selectionValue; selectionIdentity = selectionRecord.identity
        selectionBytes = selectionRecord.bytes

        let metadataBytes = preflight.metadataBytes
        capturedMetadataBytes = metadataBytes
        let baselineValue = try createSyncedCopy(S0HNames.baseline, baselineBytes)
        let proposalValue = try createSyncedCopy(S0HNames.proposal, proposalBytes)
        let metadataValue = try createSyncedCopy(S0HNames.metadata, metadataBytes)
        baselineIdentity = baselineValue; proposalIdentity = proposalValue
        metadataIdentity = metadataValue
        let copiesValue = S0HCopiesV1(
            baseline: copy(identity: baselineValue, leaf: "baseline.bytes", bytes: baselineBytes),
            metadata: copy(identity: metadataValue, leaf: "metadata.bin", bytes: metadataBytes),
            proposal: copy(identity: proposalValue, leaf: "proposal.bytes", bytes: proposalBytes))
        copies = copiesValue; try S0HFS.sync(activeFD)

        let locator = S0HLocatorV1(schemaVersion: 1, recordKind: "replacementLocator",
                                   transaction: transactionValue, slot: slotValue,
                                   source: .init(parentIdentity: sourceParentIdentity,
                                                 rawLeaf: S0HNames.source),
                                   replacement: .init(
                                    containerIdentity: replacementValue.containerIdentity,
                                    containerPath: replacementValue.containerPath,
                                    directoryIdentity: replacementValue.directoryIdentity,
                                    directoryLeaf: replacementValue.directoryLeaf,
                                    stageLeaf: replacementValue.stageLeaf))
        let locatorRecord = try createRecord(locator, parent: replacementFD, name: S0HNames.locator)
        locatorIdentity = locatorRecord.identity; locatorBytes = locatorRecord.bytes
        try S0HFS.sync(replacementFD)
        let locatorLink = S0HLocatorLinkV1(identity: locatorRecord.identity,
                                           leaf: "locator.v1.json", sha256: S0HFS.hash(locatorRecord.bytes))
        let recordReplacement = S0HRecordReplacementV1(
            containerIdentity: replacementValue.containerIdentity,
            containerPath: replacementValue.containerPath,
            directoryIdentity: replacementValue.directoryIdentity,
            directoryLeaf: replacementValue.directoryLeaf,
            locator: locatorLink, stageLeaf: replacementValue.stageLeaf)
        let intent = S0HIntentV1(schemaVersion: 1, recordKind: "intent",
                                 transaction: transactionValue, slot: slotValue,
                                 mutationRisk: "mayFollowOrHaveOccurred", copies: copiesValue,
                                 source: .init(
                                    baseline: digest(baselineBytes), metadata: digest(metadataBytes),
                                    originalIdentity: sourceOriginal,
                                    parentIdentity: sourceParentIdentity,
                                    rawLeaf: S0HNames.source),
                                 replacement: recordReplacement)
        let intentRecord = try createRecord(intent, parent: activeFD, name: S0HNames.intent)
        intentIdentity = intentRecord.identity; intentBytes = intentRecord.bytes
        try S0HFS.sync(activeFD)
        let intentLink = S0HRecordLinkV1(identity: intentRecord.identity,
                                         leaf: "intent.v1.json", sha256: S0HFS.hash(intentRecord.bytes))

        let stageDescriptor = try S0HExclusiveStageDescriptor.create(for: self)
        try stageDescriptor.withDescriptor { stageDescriptor in
            let stageFD = stageDescriptor.fd
            let source = try S0HFS.openReadOnlyFile(
                parent: sourceParentFD, name: S0HNames.source, ledger: ledger)
            try S0HFS.withDescriptor(source) { sourceFD in
                let initialStage = try S0HFS.identity(fd: stageFD)
                guard try S0HFS.identity(fd: sourceFD) == preflight.identity,
                      initialStage.device == preflight.identity.device,
                      initialStage.inode != preflight.identity.inode,
                      try S0HFS.read(
                        fd: sourceFD, maximum: S0HLimits.payloadBytes)
                        == preflight.bytes,
                      try S0HFS.metadata(fd: sourceFD)
                        == preflight.metadata else { throw S0HError.changed }
                try S0HPreparedStageFinalization.finish(
                    S0HPreparedStageFinalization.mintForNewStage(
                        stageDescriptor, proposalBytes: proposalBytes,
                        capturedSourceMetadata: preflight.metadata))
                guard try S0HFS.identity(fd: sourceFD) == preflight.identity,
                      try S0HFS.read(
                        fd: sourceFD, maximum: S0HLimits.payloadBytes)
                        == preflight.bytes,
                      try S0HFS.metadata(fd: sourceFD) == preflight.metadata,
                      try S0HFS.identity(fd: stageFD)
                        .isSameObject(as: initialStage),
                      try S0HFS.read(
                        fd: stageFD, maximum: S0HLimits.payloadBytes)
                        == proposalBytes,
                      try S0HFS.metadata(fd: stageFD)
                        == preflight.metadata else { throw S0HError.changed }
                try S0HFS.sync(stageFD)
                let stageValue = try S0HFS.identity(fd: stageFD)
                guard stageValue.kind == .regular,
                      stageValue.linkCount == 1,
                      try S0HFS.metadata(fd: stageFD)
                        == preflight.metadata else { throw S0HError.changed }
                stageIdentity = stageValue
                recordOwned(stageValue, bytes: proposalBytes)
                bindOwnedChild(
                    parent: replacementIdentity!, name: S0HNames.stage,
                    child: stageValue)
            }
        }
        try S0HFS.sync(replacementFD)

        let stageReady = S0HStageReadyV1(
            schemaVersion: 1, recordKind: "stageReady", transaction: transactionValue,
            slot: slotValue, recordLinks: .init(intent: intentLink),
            source: .init(originalIdentity: sourceOriginal,
                          parentIdentity: sourceParentIdentity,
                          rawLeaf: S0HNames.source),
            replacement: recordReplacement,
            stage: .init(identity: stageIdentity!, metadata: digest(metadataBytes),
                         payload: digest(proposalBytes)),
            syncEvidence: .allTrue)
        let stageReadyRecord = try createRecord(stageReady, parent: activeFD, name: S0HNames.stageReady)
        stageReadyIdentity = stageReadyRecord.identity; stageReadyBytes = stageReadyRecord.bytes
        try S0HFS.sync(activeFD)
        evidence = S0HStageReadyEvidence(
            transactionID: transactionValue.transactionID,
            attemptID: transactionValue.attemptID, operationGeneration: 1,
            stageReadyIdentity: stageReadyRecord.identity,
            stageReadySHA256: S0HFS.hash(stageReadyRecord.bytes))
        sourceObservationDescriptor = try S0HFS.openReadOnlyFile(
            parent: sourceParentFD, name: S0HNames.source, ledger: ledger)
        preparedStageDescriptor = try S0HFS.openReadOnlyFile(
            parent: replacementFD, name: S0HNames.stage, ledger: ledger)
        selectionDescriptor = try S0HFS.openReadOnlyFile(
            parent: controlFD, name: S0HNames.selection, ledger: ledger)
        stageReadyDescriptor = try S0HFS.openReadOnlyFile(
            parent: activeFD, name: S0HNames.stageReady, ledger: ledger)
        guard try S0HFS.identity(fd: sourceObservationDescriptor!.fd)
                == sourceOriginal,
              try S0HFS.identity(fd: preparedStageDescriptor!.fd)
                == stageIdentity,
              try S0HFS.identity(fd: selectionDescriptor!.fd)
                == selectionIdentity,
              try S0HFS.identity(fd: stageReadyDescriptor!.fd)
                == stageReadyIdentity,
              try S0HFS.names(activeFD, ledger: ledger) == [
                S0HNames.baseline, S0HNames.proposal, S0HNames.metadata,
                S0HNames.intent, S0HNames.stageReady,
              ] else { throw S0HError.changed }
    }

    private func createSyncedCopy(_ name: Data, _ bytes: Data) throws -> S0HIdentity {
        let leaf: S0HNewFileLeaf
        switch name {
        case S0HNames.baseline: leaf = .baseline
        case S0HNames.proposal: leaf = .proposal
        case S0HNames.metadata: leaf = .metadata
        default: throw S0HError.policy
        }
        let identity = try S0HFS.mintAuthorizedFile(
            S0HNewFileAuthority.fixedSchemaLeaf(
                parent: active!, expectedParent: activeIdentity!,
                leaf: leaf, bytes: bytes),
            ledger: ledger)
        recordOwned(identity, bytes: bytes)
        bindOwnedChild(parent: activeIdentity!, name: name, child: identity)
        return identity
    }
    private func copy(identity: S0HIdentity, leaf: String, bytes: Data) -> S0HCopyV1 {
        .init(identity: identity, leaf: leaf, payload: digest(bytes))
    }
    private func digest(_ bytes: Data) -> S0HDigestV1 {
        .init(byteCount: UInt64(bytes.count), sha256: S0HFS.hash(bytes))
    }
    private func createRecord<T: Encodable>(_ value: T, parent: Int32, name: Data)
        throws -> (identity: S0HIdentity, bytes: Data) {
        let leaf: S0HNewFileLeaf
        switch (parent, name) {
        case (controlFD, S0HNames.selection): leaf = .selection
        case (replacementFD, S0HNames.locator): leaf = .locator
        case (activeFD, S0HNames.intent): leaf = .intent
        case (activeFD, S0HNames.stageReady): leaf = .stageReady
        default: throw S0HError.policy
        }
        let bytes = try S0HRecordWire.encode(value)
        let expectedParent: S0HIdentity
        if parent == controlFD { expectedParent = controlIdentity }
        else if parent == activeFD { expectedParent = activeIdentity! }
        else if parent == replacementFD { expectedParent = replacementIdentity! }
        else { throw S0HError.policy }
        let identity = try S0HFS.mintAuthorizedFile(
            S0HNewFileAuthority.fixedSchemaLeaf(
                parent: try fixedOwnedDirectoryDescriptor(forOpenFD: parent),
                expectedParent: expectedParent,
                leaf: leaf, bytes: bytes),
            ledger: ledger)
        recordOwned(identity, bytes: bytes)
        if parent == controlFD {
            bindOwnedChild(parent: controlIdentity, name: name, child: identity)
        } else if parent == activeFD {
            bindOwnedChild(parent: activeIdentity!, name: name, child: identity)
        } else if parent == replacementFD {
            bindOwnedChild(parent: replacementIdentity!, name: name, child: identity)
        } else {
            preconditionFailure("S0h record parent was not fixed")
        }
        try S0HFS.sync(parent)
        return (identity, bytes)
    }

    private func buildLateAdversaryIfNeeded() throws {
        guard scenario.endpoint != .none else { return }
        let value: S0HIdentity
        switch scenario.objectKind {
        case .regular:
            value = try S0HFS.mintAuthorizedFile(
                S0HNewFileAuthority.fixedSchemaLeaf(
                    parent: adversaryParent!,
                    expectedParent: adversaryParentIdentity,
                    leaf: .adversary, bytes: adversaryBytes),
                ledger: ledger)
            adversaryMetadata = try S0HFS.metadata(
                parent: adversaryFD, name: S0HNames.adversary, ledger: ledger)
            recordOwned(value, bytes: adversaryBytes)
        case .symlink:
            value = try S0HFS.mintSymlink(parent: adversaryFD, name: S0HNames.adversary,
                                          target: linkTarget)
            recordOwned(value, linkTarget: linkTarget)
        case .directory:
            let pair = try S0HFS.mintDirectory(parent: adversaryFD, name: S0HNames.adversary, ledger: ledger)
            let sentinel = try S0HFS.mintAuthorizedFile(
                S0HNewFileAuthority.fixedSchemaLeaf(
                    parent: pair.0, expectedParent: pair.1,
                    leaf: .adversarySentinel,
                    bytes: Data("sentinel\n".utf8)),
                ledger: ledger)
            adversarySentinelMetadata = try S0HFS.metadata(
                parent: pair.0.fd, name: S0HNames.adversarySentinel,
                ledger: ledger)
            try S0HFS.sync(pair.0.fd); try pair.0.closeAfterUse()
            value = try S0HFS.identity(parent: adversaryFD, name: S0HNames.adversary)
            adversarySentinelIdentity = sentinel
            recordOwned(sentinel, bytes: Data("sentinel\n".utf8))
            recordOwned(value, directoryChildren: [S0HNames.adversarySentinel: sentinel])
        case .none: throw S0HError.policy
        }
        adversaryIdentity = value; try S0HFS.sync(adversaryFD)
        bindOwnedChild(parent: adversaryParentIdentity,
                       name: S0HNames.adversary, child: value)
    }

    func createLateLaunchControl(
        eventWriteFD: Int32, releaseReadFD: Int32,
        identityCorruption: S0HAdversaryIdentityCorruption? = nil
    ) throws -> S0HLateLaunchControl {
        guard scenario.endpoint != .none, selectorIdentity == nil,
              adversaryWireIdentity == nil, let stageIdentity,
              let adversaryIdentity else { throw S0HError.policy }
        let runToken = UUID().uuidString.lowercased()
        let selectorOwner = try S0HExclusiveSelectorDescriptor.create(for: self)
        let selectorFD = selectorOwner.fd
        do {
            let markerIdentity = selectorOwner.initialIdentity
            recordOwned(markerIdentity, bytes: Data())

            let controlIdentity = try S0HFS.identity(fd: controlFD)
            let sourceParentIdentity = try S0HFS.identity(fd: sourceParentFD)
            let replacementParentIdentity = try S0HFS.identity(fd: replacementFD)
            let adversaryParentIdentity = try S0HFS.identity(fd: adversaryFD)
            let eventIdentity = try S0HFS.identity(fd: eventWriteFD)
            let releaseIdentity = try S0HFS.identity(fd: releaseReadFD)
            let adversaryObservation = try S0HFS.observation(
                parent: adversaryFD, name: S0HNames.adversary, ledger: ledger)
            guard adversaryObservation.identity == adversaryIdentity else {
                throw S0HError.changed
            }
            let wire = S0HRaceAdversaryWire(
                adversaryExpectedByteCount: adversaryObservation.byteCount,
                adversaryExpectedDevice: adversaryIdentity.device,
                adversaryExpectedFileID: adversaryIdentity.inode,
                adversaryExpectedKind: adversaryIdentity.kind.rawValue,
                adversaryExpectedLinkCount: adversaryIdentity.linkCount,
                adversaryExpectedLinkTargetHex: adversaryObservation.linkTarget?.lowercaseHex,
                adversaryExpectedMode: adversaryIdentity.permissions,
                adversaryExpectedOwner: UInt32(adversaryIdentity.owner),
                adversaryExpectedSHA256: adversaryObservation.sha256,
                adversaryExpectedSentinelDevice: adversarySentinelIdentity?.device,
                adversaryExpectedSentinelFileID: adversarySentinelIdentity?.inode,
                adversaryExpectedSentinelLeafHex: scenario.objectKind == .directory
                    ? S0HNames.adversarySentinel.lowercaseHex : nil,
                adversaryLeafHex: S0HNames.adversary.lowercaseHex,
                adversaryParentDevice: adversaryParentIdentity.device,
                adversaryParentFD: 264,
                adversaryParentFileID: adversaryParentIdentity.inode,
                attemptID: transaction.attemptID,
                controlMarkerDevice: markerIdentity.device,
                controlMarkerFileID: markerIdentity.inode,
                controlParentDevice: controlIdentity.device,
                controlParentFileID: controlIdentity.inode,
                endpoint: scenario.endpoint.rawValue,
                eventPipeDevice: eventIdentity.device,
                eventPipeFileID: eventIdentity.inode,
                eventWriteFD: 248,
                objectKind: scenario.objectKind.rawValue,
                operationGeneration: 1,
                recordKind: "raceAdversary",
                releasePipeDevice: releaseIdentity.device,
                releasePipeFileID: releaseIdentity.inode,
                releaseReadFD: 249,
                replacementParentDevice: replacementParentIdentity.device,
                replacementParentFD: 250,
                replacementParentFileID: replacementParentIdentity.inode,
                runToken: runToken,
                scenario: scenario.rawValue,
                schemaVersion: 1,
                sourceExpectedByteCount: UInt64(baselineBytes.count),
                sourceExpectedDevice: sourceOriginal.device,
                sourceExpectedFileID: sourceOriginal.inode,
                sourceExpectedKind: S0HKind.regular.rawValue,
                sourceExpectedLinkCount: sourceOriginal.linkCount,
                sourceExpectedMode: sourceOriginal.permissions,
                sourceExpectedOwner: UInt32(sourceOriginal.owner),
                sourceExpectedSHA256: S0HFS.hash(baselineBytes),
                sourceLeafHex: S0HNames.source.lowercaseHex,
                sourceParentDevice: sourceParentIdentity.device,
                sourceParentFD: 200,
                sourceParentFileID: sourceParentIdentity.inode,
                stageExpectedByteCount: UInt64(proposalBytes.count),
                stageExpectedDevice: stageIdentity.device,
                stageExpectedFileID: stageIdentity.inode,
                stageExpectedKind: S0HKind.regular.rawValue,
                stageExpectedLinkCount: stageIdentity.linkCount,
                stageExpectedMode: stageIdentity.permissions,
                stageExpectedOwner: UInt32(stageIdentity.owner),
                stageExpectedSHA256: S0HFS.hash(proposalBytes),
                stageLeafHex: S0HNames.stage.lowercaseHex,
                transactionID: transaction.transactionID)
            let canonicalWireBytes = try S0HRaceWire.encodeAdversary(wire)
            let wireBytes: Data
            if let identityCorruption {
                wireBytes = try identityCorruption
                    .replacingIdentityInCanonicalWire(canonicalWireBytes)
            } else {
                wireBytes = canonicalWireBytes
            }
            let wireRecord = try createCanonicalControlRecord(
                bytes: wireBytes, name: S0HNames.adversaryWire)
            adversaryWireIdentity = wireRecord
            adversaryWireBytes = wireBytes

            let selector = S0HAdmissionRaceSelector(
                schemaVersion: 1, recordKind: "admissionRace",
                runToken: runToken, transactionID: transaction.transactionID,
                attemptID: transaction.attemptID, operationGeneration: 1,
                scenario: scenario, endpoint: scenario.endpoint,
                objectKind: scenario.objectKind,
                adversaryWireParentDevice: controlIdentity.device,
                adversaryWireParentFileID: controlIdentity.inode,
                adversaryWireDevice: wireRecord.device,
                adversaryWireFileID: wireRecord.inode,
                adversaryWireSHA256: S0HFS.hash(wireBytes))
            let selectorBytes = try S0HRaceWire.encodeSelector(selector)
            try S0HSelectorRecordFinalization.finish(
                S0HSelectorRecordFinalization.mintForNewSelector(
                    selectorOwner, canonicalBytes: selectorBytes))
            guard fsync(selectorFD) == 0,
                  try S0HFS.identity(fd: selectorFD) == markerIdentity else {
                throw S0HError.system(errno == 0 ? EIO : errno)
            }
            try S0HFS.sync(controlFD)
            recordOwned(markerIdentity, bytes: selectorBytes)
            bindOwnedChild(parent: controlIdentity, name: S0HNames.selector,
                           child: markerIdentity)
            selectorIdentity = markerIdentity
            self.selectorBytes = selectorBytes
            try selectorOwner.closeAfterUse()

            let markerIdentityBytes = try S0HRecordWire.encode(
                markerIdentity, maximum: 512)
            let controlIdentityBytes = try S0HRecordWire.encode(
                controlIdentity, maximum: 512)
            return .init(runToken: runToken, environment: [
                S0HChildEnvironment.entry: S0HChildEntry.adversary.rawValue,
                S0HChildEnvironment.selectorPath: rootURL
                    .appendingPathComponent("control/admission-race.v1.json").path,
                S0HChildEnvironment.selectorHash: S0HFS.hash(selectorBytes),
                S0HChildEnvironment.selectorIdentity:
                    markerIdentityBytes.base64EncodedString(),
                S0HChildEnvironment.controlIdentity:
                    controlIdentityBytes.base64EncodedString(),
                S0HChildEnvironment.runToken: runToken,
            ])
        } catch {
            let primary = error
            do { try selectorOwner.closeAfterUse() }
            catch { throw error }
            throw primary
        }
    }

    private func createCanonicalControlRecord(
        bytes: Data,
        name: Data,
        operationLedger: S0HResourceLedger? = nil
    ) throws -> S0HIdentity {
        let maximum: Int
        let leaf: S0HNewFileLeaf
        switch name {
        case S0HNames.adversaryWire:
            maximum = S0HLimits.adversaryWireBytes
            leaf = .adversaryWire
        case S0HNames.launch:
            maximum = S0HLimits.launchBytes
            leaf = .launch
        default:
            throw S0HError.policy
        }
        guard bytes.count <= maximum else { throw S0HError.oversized }
        let identity = try S0HFS.mintAuthorizedFile(
            S0HNewFileAuthority.fixedSchemaLeaf(
                parent: control!, expectedParent: controlIdentity,
                leaf: leaf, bytes: bytes),
            ledger: operationLedger ?? ledger)
        recordOwned(identity, bytes: bytes)
        bindOwnedChild(parent: controlIdentity, name: name, child: identity)
        try S0HFS.sync(controlFD)
        return identity
    }

    private func recordOwned(_ identity: S0HIdentity, bytes: Data? = nil,
                             linkTarget: Data? = nil,
                             directoryChildren: [Data: S0HIdentity]? = nil) {
        owned[identity.namespaceStable] = .init(
            identity: identity, bytes: bytes, linkTarget: linkTarget,
            directoryChildren: directoryChildren)
    }

    private func bindOwnedChild(parent: S0HIdentity, name: Data,
                                child: S0HIdentity) {
        let key = parent.namespaceStable
        guard var object = owned[key], object.directoryChildren != nil else {
            preconditionFailure("S0h ownership parent was not pre-recorded")
        }
        object.directoryChildren?[name] = child
        owned[key] = object
    }

    private func unbindOwnedChild(parent: S0HIdentity, name: Data) {
        let key = parent.namespaceStable
        guard var object = owned[key], object.directoryChildren != nil else {
            preconditionFailure("S0h ownership parent was not pre-recorded")
        }
        object.directoryChildren?.removeValue(forKey: name)
        owned[key] = object
    }

    private func swapOwnedChildren(firstParent: S0HIdentity, firstName: Data,
                                   secondParent: S0HIdentity, secondName: Data) {
        let firstKey = firstParent.namespaceStable
        let secondKey = secondParent.namespaceStable
        guard var first = owned[firstKey], var second = owned[secondKey],
              let firstIdentity = first.directoryChildren?[firstName],
              let secondIdentity = second.directoryChildren?[secondName] else {
            preconditionFailure("S0h exchange ownership was not pre-recorded")
        }
        first.directoryChildren?[firstName] = secondIdentity
        second.directoryChildren?[secondName] = firstIdentity
        owned[firstKey] = first
        owned[secondKey] = second
    }

    func noteExchangePlacementForTeardown() {
        if scenario.endpoint == .source {
            swapOwnedChildren(firstParent: sourceParentIdentity,
                              firstName: S0HNames.source,
                              secondParent: adversaryParentIdentity,
                              secondName: S0HNames.adversary)
        } else if scenario.endpoint == .stage, let replacementIdentity {
            swapOwnedChildren(firstParent: replacementIdentity,
                              firstName: S0HNames.stage,
                              secondParent: adversaryParentIdentity,
                              secondName: S0HNames.adversary)
        }
        if let replacementIdentity {
            swapOwnedChildren(firstParent: sourceParentIdentity,
                              firstName: S0HNames.source,
                              secondParent: replacementIdentity,
                              secondName: S0HNames.stage)
        }
    }

    func noteAdversaryPlacementForTeardown() {
        if scenario.endpoint == .source {
            swapOwnedChildren(firstParent: sourceParentIdentity,
                              firstName: S0HNames.source,
                              secondParent: adversaryParentIdentity,
                              secondName: S0HNames.adversary)
        } else if scenario.endpoint == .stage, let replacementIdentity {
            swapOwnedChildren(firstParent: replacementIdentity,
                              firstName: S0HNames.stage,
                              secondParent: adversaryParentIdentity,
                              secondName: S0HNames.adversary)
        }
    }

    func finalPrecommitValidation() throws {
        try verifyCompleteStageReadyFixture()
        let source = try S0HFS.openReadOnlyFile(
            parent: sourceParentFD, name: S0HNames.source, ledger: ledger)
        try S0HFS.withDescriptor(source) { sourceFD in
            let stage = try S0HFS.openReadOnlyFile(
                parent: replacementFD, name: S0HNames.stage, ledger: ledger)
            try S0HFS.withDescriptor(stage) { stageFD in
                guard try S0HFS.identity(fd: sourceFD) == sourceOriginal,
                      try S0HFS.read(
                        fd: sourceFD, maximum: S0HLimits.payloadBytes)
                        == baselineBytes,
                      try S0HFS.metadata(fd: sourceFD) == sourceMetadata,
                      try S0HFS.identity(fd: stageFD) == stageIdentity,
                      try S0HFS.read(
                        fd: stageFD, maximum: S0HLimits.payloadBytes)
                        == proposalBytes,
                      try S0HFS.metadata(fd: stageFD) == sourceMetadata,
                      try S0HFS.identity(
                        parent: sourceParentFD, name: S0HNames.source)
                        == sourceOriginal,
                      try S0HFS.identity(
                        parent: replacementFD, name: S0HNames.stage)
                        == stageIdentity else { throw S0HError.changed }
            }
        }
    }

    func authenticateFreshStageReadyEvidence() throws -> S0HStageReadyEvidence {
        guard let stageReadyIdentity, let stageIdentity, let intentIdentity,
              let capturedMetadataBytes, let intentBytes, let evidence else {
            throw S0HError.policy
        }
        try verifyCompleteStageReadyFixture()
        let identityBefore = try S0HFS.identity(
            parent: activeFD, name: S0HNames.stageReady)
        let bytes = try S0HFS.read(
            parent: activeFD, name: S0HNames.stageReady,
            maximum: S0HLimits.recordBytes, ledger: ledger)
        let identityAfter = try S0HFS.identity(
            parent: activeFD, name: S0HNames.stageReady)
        let decoded = try S0HRecordWire.decode(
            S0HStageReadyV1.self, bytes: bytes)
        guard identityBefore == identityAfter,
              identityBefore == stageReadyIdentity,
              decoded.transaction == transaction,
              decoded.slot == slot,
              decoded.stage.identity == stageIdentity,
              decoded.stage.payload == digest(proposalBytes),
              decoded.stage.metadata == digest(capturedMetadataBytes),
              decoded.recordLinks.intent.identity == intentIdentity,
              decoded.recordLinks.intent.sha256 == S0HFS.hash(intentBytes),
              decoded.syncEvidence == .allTrue else {
            throw S0HError.changed
        }
        return .init(
            transactionID: decoded.transaction.transactionID,
            attemptID: decoded.transaction.attemptID,
            operationGeneration: evidence.operationGeneration,
            stageReadyIdentity: identityBefore,
            stageReadySHA256: S0HFS.hash(bytes))
    }

    func finalPrecommitValidation(accessorURL: URL) throws {
        let authority = try S0HCoordinatorAliasAuthority(
            target: sourceURL, accessor: accessorURL,
            inheritedParent: sourceParentFD,
            expectedParent: sourceParentIdentity,
            trustedRawLeaf: S0HNames.source, ledger: ledger)
        do {
            try authority.revalidate()
            try finalPrecommitValidation()
            try authority.revalidate()
            try authority.close()
        } catch {
            let primary = error
            do { try authority.close() }
            catch { throw error }
            throw primary
        }
    }

    func recordFoundationResult(_ error: NSError?) {
        stateLock.withLock {
            if let error {
                foundationOuterResultStorage = .returnedError(
                    .init(error))
            } else {
                foundationOuterResultStorage = .returnedWithoutError
            }
        }
    }

    func recordCancellationCallReturnBeforeAccessor() {
        let accessorStillRunning = stateLock.withLock { !accessorReturned }
        stateLock.withLock {
            foundationCancellationReturnStorage = accessorStillRunning
                ? .beforeAccessorReturn : .afterAccessorReturn
        }
        registry.submit(.cancellationCallReturned(
            accessorStillRunning: accessorStillRunning))
    }

    func ownerLifetimeProof() throws -> S0HOwnerLifetimeProof {
        guard activeIdentity != nil, replacementContainerIdentity != nil,
              replacementIdentity != nil, lockIdentity != nil,
              fcntl(sourceParentFD, F_GETFD) >= 0,
              fcntl(recoveryFD, F_GETFD) >= 0,
              fcntl(activeFD, F_GETFD) >= 0,
              fcntl(replacementContainerFD, F_GETFD) >= 0,
              fcntl(replacementFD, F_GETFD) >= 0,
              let lockDescriptor, fcntl(lockDescriptor.fd, F_GETFD) >= 0 else {
            throw S0HError.descriptorMismatch
        }
        return .init(
            sourceParent: try S0HFS.identity(fd: sourceParentFD),
            recoveryRoot: try S0HFS.identity(fd: recoveryFD),
            active: try S0HFS.identity(fd: activeFD).namespaceStable,
            replacementContainer: try S0HFS.identity(fd: replacementContainerFD)
                .namespaceStable,
            replacement: try S0HFS.identity(fd: replacementFD).namespaceStable,
            lock: try S0HFS.identity(fd: lockDescriptor.fd),
            ledger: ledger.snapshot,
            processGateHeld: S0HGlobalAdmissionEnvelope.isHeld,
            logicalEnvelopeHeld: S0HGlobalAdmissionEnvelope.isHeld,
            resourceCapacityHeld: S0HGlobalAdmissionEnvelope.isHeld,
            selectedScopeActive: selectedScope.isActive,
            replacementScopeActive: replacementScope.isActive)
    }

    func assertOwnerLifetimeReleased(after proof: S0HOwnerLifetimeProof) throws {
        let flags = stateLock.withLock {
            (ownerResourcesReleased, lockReleased, callbackQuiescent,
             accessorReturned, outerReturned, contenderTasksJoined)
        }
        guard flags.0, flags.1, flags.2, flags.3, flags.4, flags.5,
              proof.processGateHeld, proof.logicalEnvelopeHeld,
              proof.resourceCapacityHeld,
              !S0HGlobalAdmissionEnvelope.isHeld,
              !selectedScope.isActive, !replacementScope.isActive,
              foundationResult != nil else { throw S0HError.changed }
    }

    private func verifyCompleteStageReadyFixture() throws {
        guard prepared, let baselineIdentity, let proposalIdentity, let metadataIdentity,
              let locatorIdentity, let intentIdentity, let stageReadyIdentity,
              let stageIdentity, let selectionIdentity, let activeIdentity,
              let replacementIdentity, let replacementContainerIdentity,
              let lockIdentity, let selectionBytes, let locatorBytes,
              let intentBytes, let stageReadyBytes, let capturedMetadataBytes,
              let copies, let selection else { throw S0HError.policy }
        let lifetimeLockHeld = stateLock.withLock { !lockReleased }
        let lateControlReady = selectorIdentity != nil
            && adversaryWireIdentity != nil
        let expectedControlNames: Set<Data> = lateControlReady
            ? [S0HNames.selection, S0HNames.selector, S0HNames.adversaryWire]
            : [S0HNames.selection]
        let recoveryNames = try S0HFS.names(recoveryFD, ledger: ledger)
        let activeNames = try S0HFS.names(activeFD, ledger: ledger)
        let replacementContainerNames = try S0HFS.names(
            replacementContainerFD, ledger: ledger)
        let replacementNames = try S0HFS.names(replacementFD, ledger: ledger)
        let controlNames = try S0HFS.names(controlFD, ledger: ledger)
        let verifiedAbsent = try S0HFS.optionalIdentity(
            parent: activeFD, name: S0HNames.verified) == nil
        guard lifetimeLockHeld, let lockDescriptor,
              try S0HFS.identity(fd: lockDescriptor.fd) == lockIdentity,
              try S0HFS.identity(fd: recoveryFD).matches(slot.recoveryRootIdentity),
              try S0HFS.identity(parent: recoveryFD, name: S0HNames.lock) == lockIdentity,
              recoveryNames == [S0HNames.lock, S0HNames.active],
              try S0HFS.identity(parent: recoveryFD, name: S0HNames.active).matches(activeIdentity),
              try S0HFS.identity(fd: activeFD).matches(activeIdentity),
              activeNames == [S0HNames.baseline, S0HNames.proposal,
                                             S0HNames.metadata, S0HNames.intent,
                                             S0HNames.stageReady],
              replacementContainerNames == [S0HNames.replacementDirectory],
              try S0HFS.identity(fd: replacementContainerFD).matches(replacementContainerIdentity),
              try S0HFS.identity(parent: replacementContainerFD,
                                 name: S0HNames.replacementDirectory).matches(replacementIdentity),
              try S0HFS.identity(fd: replacementFD).matches(replacementIdentity),
              replacementNames == [S0HNames.locator, S0HNames.stage],
              controlNames == expectedControlNames,
              verifiedAbsent else {
            throw S0HError.changed
        }
        try verifyRegular(parent: activeFD, name: S0HNames.baseline,
                          identity: baselineIdentity, bytes: baselineBytes,
                          maximum: S0HLimits.payloadBytes)
        try verifyRegular(parent: activeFD, name: S0HNames.proposal,
                          identity: proposalIdentity, bytes: proposalBytes,
                          maximum: S0HLimits.payloadBytes)
        try verifyRegular(parent: activeFD, name: S0HNames.metadata,
                          identity: metadataIdentity, bytes: capturedMetadataBytes,
                          maximum: S0HLimits.metadataBytes)
        guard try S0HMetadataBin.decode(capturedMetadataBytes) == sourceMetadata else {
            throw S0HError.changed
        }
        try verifyRegular(parent: replacementFD, name: S0HNames.locator,
                          identity: locatorIdentity, bytes: locatorBytes,
                          maximum: S0HLimits.recordBytes)
        try verifyRegular(parent: activeFD, name: S0HNames.intent,
                          identity: intentIdentity, bytes: intentBytes,
                          maximum: S0HLimits.recordBytes)
        try verifyRegular(parent: activeFD, name: S0HNames.stageReady,
                          identity: stageReadyIdentity, bytes: stageReadyBytes,
                          maximum: S0HLimits.recordBytes)
        try verifyRegular(parent: controlFD, name: S0HNames.selection,
                          identity: selectionIdentity, bytes: selectionBytes,
                          maximum: S0HLimits.recordBytes)
        if lateControlReady {
            guard let selectorIdentity, let adversaryWireIdentity,
                  let selectorBytes, let adversaryWireBytes else {
                throw S0HError.changed
            }
            try verifyRegular(parent: controlFD, name: S0HNames.selector,
                              identity: selectorIdentity, bytes: selectorBytes,
                              maximum: S0HLimits.selectorBytes)
            try verifyRegular(parent: controlFD, name: S0HNames.adversaryWire,
                              identity: adversaryWireIdentity,
                              bytes: adversaryWireBytes,
                              maximum: S0HLimits.adversaryWireBytes)
        }
        try verifyRegular(parent: replacementFD, name: S0HNames.stage,
                          identity: stageIdentity, bytes: proposalBytes,
                          maximum: S0HLimits.payloadBytes, metadata: sourceMetadata)
        let decodedSelection = try S0HRecordWire.decode(
            S0HTrustedSelectionV1.self, bytes: selectionBytes)
        let locator = try S0HRecordWire.decode(S0HLocatorV1.self, bytes: locatorBytes)
        let intent = try S0HRecordWire.decode(S0HIntentV1.self, bytes: intentBytes)
        let stageReady = try S0HRecordWire.decode(S0HStageReadyV1.self, bytes: stageReadyBytes)
        guard decodedSelection == selection, intent.copies == copies,
              locator.transaction == transaction, locator.slot == slot,
              intent.transaction == transaction, intent.slot == slot,
              stageReady.transaction == transaction, stageReady.slot == slot,
              stageReady.replacement == intent.replacement,
              stageReady.recordLinks.intent.identity == intentIdentity,
              stageReady.recordLinks.intent.sha256 == S0HFS.hash(intentBytes),
              stageReady.stage.identity == stageIdentity,
              stageReady.stage.metadata == digest(capturedMetadataBytes),
              stageReady.stage.payload == digest(proposalBytes),
              stageReady.syncEvidence == .allTrue,
              evidence.stageReadyIdentity == stageReadyIdentity,
              evidence.stageReadySHA256 == S0HFS.hash(stageReadyBytes),
              evidence.transactionID == transaction.transactionID,
              evidence.attemptID == transaction.attemptID else { throw S0HError.changed }
        try verifyFreshSourceAndSentinel()
    }

    private func verifyFreshSourceAndSentinel() throws {
        guard try S0HFS.names(sourceParentFD, ledger: ledger) == [S0HNames.source, S0HNames.unrelatedSentinel],
              try S0HFS.identity(parent: sourceParentFD, name: S0HNames.source) == sourceOriginal,
              try S0HFS.read(parent: sourceParentFD, name: S0HNames.source,
                             maximum: S0HLimits.payloadBytes, ledger: ledger) == baselineBytes,
              try S0HFS.metadata(parent: sourceParentFD, name: S0HNames.source,
                                 ledger: ledger) == sourceMetadata,
              try S0HFS.identity(parent: sourceParentFD,
                                 name: S0HNames.unrelatedSentinel) == unrelatedIdentity,
              try S0HFS.read(parent: sourceParentFD, name: S0HNames.unrelatedSentinel,
                             maximum: S0HLimits.payloadBytes, ledger: ledger) == unrelatedBytes else {
            throw S0HError.changed
        }
    }

    private func verifyRegular(parent: Int32, name: Data, identity: S0HIdentity,
                               bytes: Data, maximum: Int,
                               metadata: S0HMetadata? = nil) throws {
        let before = try S0HFS.identity(parent: parent, name: name)
        let current = try S0HFS.read(parent: parent, name: name,
                                     maximum: maximum, ledger: ledger)
        guard before == identity, before.kind == .regular, before.linkCount == 1,
              before.owner == UInt64(geteuid()), current == bytes,
              try S0HFS.identity(parent: parent, name: name) == before else {
            throw S0HError.changed
        }
        if let metadata {
            guard try S0HFS.metadata(parent: parent, name: name,
                                     ledger: ledger) == metadata else {
                throw S0HError.changed
            }
        }
    }

    func verifyCompleteAbortPreflight() throws {
        let lifetime = stateLock.withLock {
            accessorReturned && outerReturned && callbackQuiescent
                && contenderTasksJoined && !ownerResourcesReleased
        }
        guard lifetime, audit.snapshot.exchangeAttempts == 0,
              audit.snapshot.exchangeEntries == 0,
              registry.terminal == .running else { throw S0HError.policy }
        try verifyCompleteStageReadyFixture()
    }

    func cleanupTarget(for step: S0HAbortStep) throws -> S0HCleanupTarget {
        guard let stageIdentity, let locatorIdentity, let replacementIdentity,
              let stageReadyIdentity, let intentIdentity, let metadataIdentity,
              let proposalIdentity, let baselineIdentity, let activeIdentity else {
            throw S0HError.policy
        }
        switch step {
        case .a1:
            return .init(parentFD: replacementFD, name: S0HNames.stage,
                         expectedIdentity: stageIdentity,
                         expectedParentNames: [S0HNames.locator, S0HNames.stage],
                         directory: false, syncParentFD: replacementFD,
                         requireTargetEmpty: false, requireStageAbsent: false,
                         fileLeaf: .stage)
        case .a2:
            return .init(parentFD: replacementFD, name: S0HNames.locator,
                         expectedIdentity: locatorIdentity,
                         expectedParentNames: [S0HNames.locator],
                         directory: false, syncParentFD: replacementFD,
                         requireTargetEmpty: false, requireStageAbsent: true,
                         fileLeaf: .locator)
        case .a3:
            return .init(parentFD: replacementContainerFD,
                         name: S0HNames.replacementDirectory,
                         expectedIdentity: replacementIdentity,
                         expectedParentNames: [S0HNames.replacementDirectory],
                         directory: true, syncParentFD: replacementContainerFD,
                         requireTargetEmpty: true, requireStageAbsent: false,
                         fileLeaf: nil)
        case .a4:
            return activeCleanupTarget(name: S0HNames.stageReady,
                                       identity: stageReadyIdentity,
                                       names: [S0HNames.baseline, S0HNames.proposal,
                                               S0HNames.metadata, S0HNames.intent,
                                               S0HNames.stageReady])
        case .a5:
            return activeCleanupTarget(name: S0HNames.intent, identity: intentIdentity,
                                       names: [S0HNames.baseline, S0HNames.proposal,
                                               S0HNames.metadata, S0HNames.intent])
        case .a6:
            return activeCleanupTarget(name: S0HNames.metadata, identity: metadataIdentity,
                                       names: [S0HNames.baseline, S0HNames.proposal,
                                               S0HNames.metadata])
        case .a7:
            return activeCleanupTarget(name: S0HNames.proposal, identity: proposalIdentity,
                                       names: [S0HNames.baseline, S0HNames.proposal])
        case .a8:
            return activeCleanupTarget(name: S0HNames.baseline, identity: baselineIdentity,
                                       names: [S0HNames.baseline])
        case .a9:
            return .init(parentFD: recoveryFD, name: S0HNames.active,
                         expectedIdentity: activeIdentity,
                         expectedParentNames: [S0HNames.lock, S0HNames.active],
                         directory: true, syncParentFD: recoveryFD,
                         requireTargetEmpty: true, requireStageAbsent: false,
                         fileLeaf: nil)
        }
    }

    private func activeCleanupTarget(name: Data, identity: S0HIdentity,
                                     names: Set<Data>) -> S0HCleanupTarget {
        let leaf: S0HNewFileLeaf
        switch name {
        case S0HNames.stageReady: leaf = .stageReady
        case S0HNames.intent: leaf = .intent
        case S0HNames.metadata: leaf = .metadata
        case S0HNames.proposal: leaf = .proposal
        case S0HNames.baseline: leaf = .baseline
        default: preconditionFailure("S0h cleanup target was not fixed")
        }
        return .init(parentFD: activeFD, name: name,
                     expectedIdentity: identity,
                     expectedParentNames: names, directory: false,
                     syncParentFD: activeFD, requireTargetEmpty: false,
                     requireStageAbsent: false, fileLeaf: leaf)
    }

    func noteAbortRemoval(_ step: S0HAbortStep) {
        switch step {
        case .a1: unbindOwnedChild(parent: replacementIdentity!, name: S0HNames.stage)
        case .a2: unbindOwnedChild(parent: replacementIdentity!, name: S0HNames.locator)
        case .a3:
            unbindOwnedChild(parent: replacementContainerIdentity!,
                             name: S0HNames.replacementDirectory)
        case .a4: unbindOwnedChild(parent: activeIdentity!, name: S0HNames.stageReady)
        case .a5: unbindOwnedChild(parent: activeIdentity!, name: S0HNames.intent)
        case .a6: unbindOwnedChild(parent: activeIdentity!, name: S0HNames.metadata)
        case .a7: unbindOwnedChild(parent: activeIdentity!, name: S0HNames.proposal)
        case .a8: unbindOwnedChild(parent: activeIdentity!, name: S0HNames.baseline)
        case .a9:
            unbindOwnedChild(parent: recoveryOwnedIdentity!,
                             name: S0HNames.active)
        }
        _ = stateLock.withLock { abortRemoved.insert(step) }
    }

    func verifyFreshSourceBaselineAfterAbort() throws {
        try verifyFreshSourceAndSentinel()
        guard try S0HFS.names(recoveryFD, ledger: ledger) == [S0HNames.lock],
              try S0HFS.optionalIdentity(parent: recoveryFD, name: S0HNames.active) == nil,
              try S0HFS.names(replacementContainerFD, ledger: ledger).isEmpty,
              stateLock.withLock({ abortRemoved == Set(S0HAbortStep.allCases) }) else {
            throw S0HError.changed
        }
        stateLock.withLock { freshBaselineMatched = true }
    }

    func releaseCleanReservationsAfterJoinedAbort() throws {
        if let active { try active.closeAfterUse(); self.active = nil }
        if let replacement { try replacement.closeAfterUse(); self.replacement = nil }
        if let lockDescriptor {
            guard flock(lockDescriptor.fd, LOCK_UN) == 0 else {
                throw S0HError.system(errno)
            }
            try lockDescriptor.closeAfterUse(); self.lockDescriptor = nil
        }
        selectedScope.stopAfterJoin(); replacementScope.stopAfterJoin()
        admissionEnvelopeLease?.release(); admissionEnvelopeLease = nil
        stateLock.withLock {
            lockReleased = true; ownerResourcesReleased = true
        }
    }

    func noteAccessorReturned() {
        stateLock.withLock { accessorReturned = true }
        registry.submit(.accessorReturned)
    }
    func noteOuterReturned() {
        stateLock.withLock { outerReturned = true }
        registry.submit(.outerReturned)
    }
    func noteContenderTasksJoined() {
        stateLock.withLock { contenderTasksJoined = true }
        registry.submit(.contenderTasksJoined)
    }
    @discardableResult
    func noteCallbackDomainQuiescent() -> Bool {
        let valid = stateLock.withLock { () -> Bool in
            guard accessorReturned, outerReturned, contenderTasksJoined else { return false }
            callbackQuiescent = true; return true
        }
        if valid {
            registry.submit(.callbackDomainQuiescent)
            return audit.event(.callbackDomainQuiescent)
        } else {
            registry.submit(.callbackJoinFailed)
            return false
        }
    }

    func inject(_ mutation: S0HCleanupRaceMutation,
                immediatelyBefore step: S0HAbortStep) throws {
        let target = try cleanupTarget(for: step)
        let current = try S0HFS.identity(parent: target.parentFD, name: target.name)
        guard current.matches(target.expectedIdentity),
              try S0HFS.optionalIdentity(parent: target.parentFD,
                                         name: S0HNames.injectedInterior) == nil,
              try S0HFS.optionalIdentity(parent: target.parentFD,
                                         name: S0HNames.cleanupExtra) == nil else {
            throw S0HError.changed
        }
        if target.directory,
           mutation == .wrongTypeOrNonemptyDirectory {
            let directory = try S0HFS.openDirectory(parent: target.parentFD,
                                                    name: target.name, ledger: ledger)
            try S0HFS.withDescriptor(directory) { directoryFD in
                let bytes = Data("cleanup-interior\n".utf8)
                let injected = try S0HFS.mintAuthorizedFile(
                    S0HNewFileAuthority.fixedSchemaLeaf(
                        parent: directory,
                        expectedParent: target.expectedIdentity,
                        leaf: .injectedInterior,
                        bytes: bytes),
                    ledger: ledger)
                recordOwned(injected, bytes: bytes)
                bindOwnedChild(parent: target.expectedIdentity,
                               name: S0HNames.injectedInterior,
                               child: injected)
                try S0HFS.sync(directoryFD)
            }
            return
        }
        if mutation == .extraEntry {
            let recordedParent = try fixedOwnedDirectoryIdentity(
                forOpenFD: target.parentFD)
            let extraBytes = Data("cleanup-extra\n".utf8)
            let extra = try S0HFS.mintAuthorizedFile(
                S0HNewFileAuthority.fixedSchemaLeaf(
                    parent: try fixedOwnedDirectoryDescriptor(
                        forOpenFD: target.parentFD),
                    expectedParent: recordedParent,
                    leaf: .cleanupExtra,
                    bytes: extraBytes),
                ledger: ledger)
            recordOwned(extra, bytes: extraBytes)
            bindOwnedChild(parent: recordedParent, name: S0HNames.cleanupExtra,
                           child: extra)
            try S0HFS.sync(target.parentFD)
            return
        }
        let moved = S0HCleanupInjectionMutation.move(
            S0HCleanupInjectionMutation.mint(
                parentFD: target.parentFD, originalName: target.name,
                retainedName: S0HNames.injectedInterior))
        guard moved == 0 else { throw S0HError.system(errno) }
        let parentIdentity = try fixedOwnedDirectoryIdentity(
            forOpenFD: target.parentFD)
        unbindOwnedChild(parent: parentIdentity, name: target.name)
        bindOwnedChild(parent: parentIdentity, name: S0HNames.injectedInterior,
                       child: current)
        switch mutation {
        case .missing:
            break
        case .wrongIdentity:
            if target.directory {
                let replacement = try S0HFS.mintDirectory(
                    parent: target.parentFD, name: target.name, ledger: ledger)
                recordOwned(replacement.1, directoryChildren: [:])
                bindOwnedChild(parent: parentIdentity, name: target.name,
                               child: replacement.1)
                try replacement.0.closeAfterUse()
            } else {
                guard let fileLeaf = target.fileLeaf else {
                    throw S0HError.policy
                }
                let bytes = Data("same-kind-wrong-identity\n".utf8)
                let value = try S0HFS.mintAuthorizedFile(
                    S0HNewFileAuthority.fixedSchemaLeaf(
                        parent: try fixedOwnedDirectoryDescriptor(
                            forOpenFD: target.parentFD),
                        expectedParent: parentIdentity,
                        leaf: fileLeaf, bytes: bytes,
                        mode: mode_t(target.expectedIdentity.permissions)),
                    ledger: ledger)
                recordOwned(value, bytes: bytes)
                bindOwnedChild(parent: parentIdentity, name: target.name,
                               child: value)
            }
        case .symlink:
            let link = Data("fixture-owned-no-follow".utf8)
            let value = try S0HFS.mintSymlink(parent: target.parentFD,
                                              name: target.name, target: link)
            recordOwned(value, linkTarget: link)
            bindOwnedChild(parent: parentIdentity, name: target.name, child: value)
        case .wrongTypeOrNonemptyDirectory:
            let replacement = try S0HFS.mintDirectory(
                parent: target.parentFD, name: target.name, ledger: ledger)
            let bytes = Data("cleanup-interior\n".utf8)
            let child = try S0HFS.mintAuthorizedFile(
                S0HNewFileAuthority.fixedSchemaLeaf(
                    parent: replacement.0,
                    expectedParent: replacement.1,
                    leaf: .cleanupExtra,
                    bytes: bytes),
                ledger: ledger)
            recordOwned(child, bytes: bytes)
            recordOwned(replacement.1,
                        directoryChildren: [S0HNames.cleanupExtra: child])
            bindOwnedChild(parent: parentIdentity, name: target.name,
                           child: replacement.1)
            try S0HFS.sync(replacement.0.fd); try replacement.0.closeAfterUse()
        case .extraEntry:
            throw S0HError.policy
        }
        try S0HFS.sync(target.parentFD)
    }

    private func fixedOwnedDirectoryIdentity(forOpenFD fd: Int32) throws -> S0HIdentity {
        if fd == rootFD { return rootIdentity }
        if fd == sourceParentFD { return sourceParentIdentity }
        if fd == controlFD { return controlIdentity }
        if fd == adversaryFD { return adversaryParentIdentity }
        if recovery?.fd == fd, let recoveryOwnedIdentity { return recoveryOwnedIdentity }
        if active?.fd == fd, let activeIdentity { return activeIdentity }
        if replacementContainer?.fd == fd, let replacementContainerIdentity {
            return replacementContainerIdentity
        }
        if replacement?.fd == fd, let replacementIdentity { return replacementIdentity }
        throw S0HError.changed
    }

    private func fixedOwnedDirectoryDescriptor(
        forOpenFD fd: Int32
    ) throws -> S0HOwnedDescriptor {
        if fd == sourceParentFD { return sourceParent }
        if control?.fd == fd, let control { return control }
        if adversaryParent?.fd == fd, let adversaryParent {
            return adversaryParent
        }
        if recovery?.fd == fd, let recovery { return recovery }
        if active?.fd == fd, let active { return active }
        if replacementContainer?.fd == fd, let replacementContainer {
            return replacementContainer
        }
        if replacement?.fd == fd, let replacement { return replacement }
        if root?.fd == fd, let root { return root }
        throw S0HError.changed
    }

    func retentionSnapshot() throws -> S0HRetentionSnapshot {
        var activeObjects: [Data: S0HObjectObservation] = [:]
        for name in try S0HFS.names(activeFD, ledger: ledger) {
            activeObjects[name] = try S0HFS.observation(parent: activeFD,
                                                        name: name, ledger: ledger)
        }
        return .init(
            active: activeObjects,
            locator: try S0HFS.observation(parent: replacementFD,
                                            name: S0HNames.locator, ledger: ledger),
            selection: try S0HFS.observation(parent: controlFD,
                                              name: S0HNames.selection, ledger: ledger),
            unrelated: try S0HFS.observation(parent: sourceParentFD,
                                              name: S0HNames.unrelatedSentinel,
                                              ledger: ledger),
            activeIdentity: try S0HFS.identity(fd: activeFD).namespaceStable,
            recoveryIdentity: try S0HFS.identity(fd: recoveryFD).namespaceStable,
            recoveryNames: try S0HFS.names(recoveryFD, ledger: ledger),
            lock: try S0HFS.observation(parent: recoveryFD,
                                        name: S0HNames.lock, ledger: ledger),
            replacementContainerIdentity: try S0HFS.identity(
                fd: replacementContainerFD).namespaceStable,
            replacementContainerNames: try S0HFS.names(replacementContainerFD, ledger: ledger),
            replacementIdentity: try S0HFS.identity(
                fd: replacementFD).namespaceStable,
            replacementNames: try S0HFS.names(replacementFD, ledger: ledger),
            controlIdentity: try S0HFS.identity(fd: controlFD).namespaceStable,
            selectedScopeActive: selectedScope.isActive,
            replacementScopeActive: replacementScope.isActive,
            processGateHeld: admissionEnvelopeLease != nil,
            logicalEnvelopeHeld: admissionEnvelopeLease != nil,
            resourceCapacityHeld: admissionEnvelopeLease != nil)
    }

    func observeExchangeLocationsAfterAttempt() throws -> S0HExchangeLocations {
        let source = try S0HFS.observation(parent: sourceParentFD,
                                           name: S0HNames.source, ledger: ledger)
        let stage = try S0HFS.observation(parent: replacementFD,
                                          name: S0HNames.stage, ledger: ledger)
        let adversary: S0HObjectObservation?
        if scenario.endpoint == .none {
            adversary = nil
        } else {
            adversary = try S0HFS.optionalIdentity(
                parent: adversaryFD, name: S0HNames.adversary).map { _ in
                try S0HFS.observation(
                    parent: adversaryFD, name: S0HNames.adversary,
                    ledger: ledger)
            }
        }
        let unraced = source.identity == stageIdentity && stage.identity == sourceOriginal
        let late: Bool
        switch scenario.endpoint {
        case .source:
            late = source.identity == stageIdentity
                && stage.identity == adversaryIdentity
                && adversary?.identity == sourceOriginal
        case .stage:
            late = source.identity == adversaryIdentity
                && stage.identity == sourceOriginal
                && adversary?.identity == stageIdentity
        case .none:
            late = false
        }
        return .init(source: source, stage: stage, adversary: adversary,
                     unracedExchange: unraced, lateSubstitution: late)
    }

    func publishAndAuthenticateDurableVerified(
        locations: S0HExchangeLocations
    ) throws {
        guard stateLock.withLock({
            accessorReturned && outerReturned && contenderTasksJoined
                && callbackQuiescent
        }) else { throw S0HError.policy }
        guard scenario == .commitWins, let locatorBytes, let locatorIdentity,
              let intentBytes, let intentIdentity, let stageReadyBytes,
              let stageReadyIdentity, let capturedMetadataBytes else {
            throw S0HError.policy
        }
        guard locations.unracedExchange else { throw S0HError.changed }
        // The exchange is not complete until both objects and both namespace
        // parents are durably synchronized. These are real descriptors for the
        // post-swap endpoints, not an in-memory proof substitute.
        let committed = try S0HFS.openReadOnlyFile(
            parent: sourceParentFD, name: S0HNames.source, ledger: ledger)
        try S0HFS.withDescriptor(committed) { fd in
            guard try S0HFS.identity(fd: fd) == locations.source.identity,
                  try S0HFS.read(fd: fd, maximum: S0HLimits.payloadBytes)
                    == proposalBytes,
                  try S0HFS.metadata(fd: fd) == sourceMetadata else {
                throw S0HError.changed
            }
            if consumePostCommitFault(.committedFileSync) {
                throw S0HError.injected
            }
            try S0HFS.sync(fd)
        }
        let displaced = try S0HFS.openReadOnlyFile(
            parent: replacementFD, name: S0HNames.stage, ledger: ledger)
        try S0HFS.withDescriptor(displaced) { fd in
            guard try S0HFS.identity(fd: fd) == locations.stage.identity,
                  try S0HFS.read(fd: fd, maximum: S0HLimits.payloadBytes)
                    == baselineBytes,
                  try S0HFS.metadata(fd: fd) == sourceMetadata else {
                throw S0HError.changed
            }
            if consumePostCommitFault(.displacedFileSync) {
                throw S0HError.injected
            }
            try S0HFS.sync(fd)
        }
        if consumePostCommitFault(.sourceParentSync) {
            throw S0HError.injected
        }
        try S0HFS.sync(sourceParentFD)
        if consumePostCommitFault(.replacementParentSync) {
            throw S0HError.injected
        }
        try S0HFS.sync(replacementFD)

        let metadataDigest = digest(capturedMetadataBytes)
        // Cross-record corruption is published as a real, canonical Verified
        // record with one deliberately wrong authenticated digest.  The fresh
        // reopen/authentication pass below must discover it; the fault is not
        // represented by a synthetic reducer fact or an injected throw.
        let injectCrossRecordFailure = consumePostCommitFault(.crossRecord)
        let verified = S0HVerifiedV1(
            schemaVersion: 1, recordKind: "verified",
            cleanupPolicyVersion: 1, transaction: transaction,
            slot: slot, copies: copies,
            recordLinks: .init(
                intent: .init(identity: intentIdentity,
                              leaf: "intent.v1.json",
                              sha256: injectCrossRecordFailure
                                ? String(repeating: "0", count: 64)
                                : S0HFS.hash(intentBytes)),
                stageReady: .init(identity: stageReadyIdentity,
                                  leaf: "stage-ready.v1.json",
                                  sha256: S0HFS.hash(stageReadyBytes))),
            source: .init(
                committed: .init(identity: locations.source.identity,
                                 metadata: metadataDigest,
                                 payload: digest(proposalBytes)),
                original: .init(identity: locations.stage.identity,
                                metadata: metadataDigest,
                                payload: digest(baselineBytes)),
                parentIdentity: selection.source.parentIdentity,
                rawLeaf: selection.source.rawLeaf),
            replacement: .init(
                containerIdentity: selection.replacement.containerIdentity,
                containerPath: selection.replacement.containerPath,
                directoryIdentity: selection.replacement.directoryIdentity,
                directoryLeaf: selection.replacement.directoryLeaf,
                locator: .init(identity: locatorIdentity,
                               leaf: "locator.v1.json",
                               sha256: S0HFS.hash(locatorBytes)),
                stage: .init(identity: locations.stage.identity,
                             leaf: selection.replacement.stageLeaf,
                             metadata: metadataDigest,
                             payload: digest(baselineBytes))),
            syncEvidence: .allTrue)
        let publicationFault: S0HPostCommitFault? = [
            .verifiedCreate, .verifiedWrite, .verifiedFileSync,
            .verifiedParentSync,
        ].first(where: consumePostCommitFault)
        let record: S0HDurableVerifiedPublication.Result
        do {
            record = try S0HDurableVerifiedPublication.publish(
                S0HDurableVerifiedPublication.mintForPostExchangeVerified(
                    fixture: self, value: verified),
                ledger: ledger, fault: publicationFault,
                audit: durableVerifiedPublicationAudit)
        } catch {
            // O_EXCL creation is an owned mutation even when the write or
            // file-sync barrier fails. Adopt that exact identity solely for
            // bounded fixture teardown; it is never treated as Verified.
            let publication = durableVerifiedPublicationAudit.snapshot
            if let identity = publication.createdIdentity,
               let storedBytes = publication.storedBytes {
                recordOwned(identity, bytes: storedBytes)
                bindOwnedChild(
                    parent: activeIdentity!, name: S0HNames.verified,
                    child: identity)
            }
            throw error
        }
        recordOwned(record.identity, bytes: record.storedBytes)
        bindOwnedChild(
            parent: activeIdentity!, name: S0HNames.verified,
            child: record.identity)
        verifiedIdentity = record.identity
        verifiedBytes = record.storedBytes
        if record.injectedFault != nil { throw S0HError.injected }
        // createRecord writes and fsyncs the new file and then fsyncs active.
        // Reopen it by its fixed parent/name and authenticate both identity and
        // bytes before accepting the durable transition.
        if consumePostCommitFault(.verifiedReopen) {
            _ = try reopenStableRegular(
                parent: activeFD, name: S0HNames.verifiedFaultProbe,
                expected: record.identity, maximum: S0HLimits.recordBytes)
        }
        let reopened = try S0HFS.openReadOnlyFile(
            parent: activeFD, name: S0HNames.verified, ledger: ledger)
        let authenticatedBytes = try S0HFS.withDescriptor(reopened) { fd -> Data in
            guard try S0HFS.identity(fd: fd) == record.identity else {
                throw S0HError.changed
            }
            let bytes = try S0HFS.read(fd: fd, maximum: S0HLimits.recordBytes)
            guard bytes == record.canonicalBytes else {
                throw S0HError.changed
            }
            try S0HFS.sync(fd)
            return bytes
        }
        try S0HFS.sync(activeFD)
        guard try S0HRecordWire.decode(
            S0HVerifiedV1.self, bytes: authenticatedBytes) == verified else {
            throw S0HError.changed
        }
        try authenticateDurableVerifiedGraph()
        try durablyResyncVerifiedAfterCoordinatorDrain()
    }

    private func durablyResyncVerifiedAfterCoordinatorDrain() throws {
        guard let verifiedIdentity else { throw S0HError.policy }
        let before = try reopenStableRegular(
            parent: activeFD, name: S0HNames.verified,
            expected: verifiedIdentity, maximum: S0HLimits.recordBytes)
        if consumePostCommitFault(.postDrainVerifiedSync) {
            throw S0HError.injected
        }
        let verified = try S0HFS.openReadOnlyFile(
            parent: activeFD, name: S0HNames.verified, ledger: ledger)
        try S0HFS.withDescriptor(verified) { fd in
            guard try S0HFS.identity(fd: fd) == before.identity else {
                throw S0HError.changed
            }
            try S0HFS.sync(fd)
            guard try S0HFS.identity(fd: fd) == before.identity else {
                throw S0HError.changed
            }
        }
        if consumePostCommitFault(.postDrainActiveSync) {
            throw S0HError.injected
        }
        try S0HFS.sync(activeFD)
        if consumePostCommitFault(.postDrainReopen) {
            _ = try reopenStableRegular(
                parent: activeFD, name: S0HNames.verifiedFaultProbe,
                expected: verifiedIdentity, maximum: S0HLimits.recordBytes)
        }
        let after = try reopenStableRegular(
            parent: activeFD, name: S0HNames.verified,
            expected: verifiedIdentity, maximum: S0HLimits.recordBytes)
        guard after == before else { throw S0HError.changed }
        try authenticateDurableVerifiedGraph()
    }

    func validateDurableVerifiedCrossRecordEvidence() throws {
        try authenticateDurableVerifiedGraph()
    }

    private func authenticateDurableVerifiedGraph() throws {
        guard let verifiedIdentity, let verifiedBytes,
              let selectionIdentity, let locatorIdentity,
              let intentIdentity, let stageReadyIdentity,
              let baselineIdentity, let proposalIdentity,
              let metadataIdentity, let capturedMetadataBytes,
              let copies, let activeIdentity, let replacementIdentity else {
            throw S0HError.policy
        }
        guard try S0HFS.identity(fd: activeFD).matches(activeIdentity),
              try S0HFS.identity(fd: replacementFD)
                .matches(replacementIdentity),
              try S0HFS.names(activeFD, ledger: ledger) == [
                S0HNames.baseline, S0HNames.proposal, S0HNames.metadata,
                S0HNames.intent, S0HNames.stageReady, S0HNames.verified,
              ],
              try S0HFS.names(replacementFD, ledger: ledger) == [
                S0HNames.locator, S0HNames.stage,
              ] else {
            throw S0HError.changed
        }

        let selectionRecord = try reopenStableRegular(
            parent: controlFD, name: S0HNames.selection,
            expected: selectionIdentity, maximum: S0HLimits.recordBytes)
        let locatorRecord = try reopenStableRegular(
            parent: replacementFD, name: S0HNames.locator,
            expected: locatorIdentity, maximum: S0HLimits.recordBytes)
        let intentRecord = try reopenStableRegular(
            parent: activeFD, name: S0HNames.intent,
            expected: intentIdentity, maximum: S0HLimits.recordBytes)
        let stageReadyRecord = try reopenStableRegular(
            parent: activeFD, name: S0HNames.stageReady,
            expected: stageReadyIdentity, maximum: S0HLimits.recordBytes)
        let verifiedRecord = try reopenStableRegular(
            parent: activeFD, name: S0HNames.verified,
            expected: verifiedIdentity, maximum: S0HLimits.recordBytes)
        let baselineRecord = try reopenStableRegular(
            parent: activeFD, name: S0HNames.baseline,
            expected: baselineIdentity, maximum: S0HLimits.payloadBytes)
        let proposalRecord = try reopenStableRegular(
            parent: activeFD, name: S0HNames.proposal,
            expected: proposalIdentity, maximum: S0HLimits.payloadBytes)
        let metadataRecord = try reopenStableRegular(
            parent: activeFD, name: S0HNames.metadata,
            expected: metadataIdentity, maximum: S0HLimits.metadataBytes)

        guard verifiedRecord.bytes == verifiedBytes,
              baselineRecord.bytes == baselineBytes,
              proposalRecord.bytes == proposalBytes,
              metadataRecord.bytes == capturedMetadataBytes,
              try S0HMetadataBin.decode(metadataRecord.bytes)
                == sourceMetadata else {
            throw S0HError.changed
        }
        let freshSelection = try S0HRecordWire.decode(
            S0HTrustedSelectionV1.self, bytes: selectionRecord.bytes)
        let freshLocator = try S0HRecordWire.decode(
            S0HLocatorV1.self, bytes: locatorRecord.bytes)
        let freshIntent = try S0HRecordWire.decode(
            S0HIntentV1.self, bytes: intentRecord.bytes)
        let freshStageReady = try S0HRecordWire.decode(
            S0HStageReadyV1.self, bytes: stageReadyRecord.bytes)
        let freshVerified = try S0HRecordWire.decode(
            S0HVerifiedV1.self, bytes: verifiedRecord.bytes)
        let committed = try S0HFS.observation(
            parent: sourceParentFD, name: S0HNames.source, ledger: ledger)
        let displaced = try S0HFS.observation(
            parent: replacementFD, name: S0HNames.stage, ledger: ledger)

        guard freshSelection == selection,
              freshLocator.source.parentIdentity
                == freshSelection.source.parentIdentity,
              freshLocator.source.rawLeaf == freshSelection.source.rawLeaf,
              freshLocator.replacement.containerIdentity
                == freshSelection.replacement.containerIdentity,
              freshLocator.replacement.containerPath
                == freshSelection.replacement.containerPath,
              freshLocator.replacement.directoryIdentity
                == freshSelection.replacement.directoryIdentity,
              freshLocator.replacement.directoryLeaf
                == freshSelection.replacement.directoryLeaf,
              freshLocator.replacement.stageLeaf
                == freshSelection.replacement.stageLeaf,
              freshIntent.copies == copies,
              copies.baseline.identity == baselineIdentity,
              copies.baseline.leaf == "baseline.bytes",
              copies.baseline.payload == digest(baselineRecord.bytes),
              copies.proposal.identity == proposalIdentity,
              copies.proposal.leaf == "proposal.bytes",
              copies.proposal.payload == digest(proposalRecord.bytes),
              copies.metadata.identity == metadataIdentity,
              copies.metadata.leaf == "metadata.bin",
              copies.metadata.payload == digest(metadataRecord.bytes),
              freshIntent.source.originalIdentity == sourceOriginal,
              freshIntent.source.parentIdentity
                == freshSelection.source.parentIdentity,
              freshIntent.source.rawLeaf == freshSelection.source.rawLeaf,
              freshIntent.source.baseline == digest(baselineRecord.bytes),
              freshIntent.source.metadata == digest(metadataRecord.bytes),
              freshStageReady.source.originalIdentity == sourceOriginal,
              freshStageReady.source.parentIdentity
                == freshSelection.source.parentIdentity,
              freshStageReady.source.rawLeaf
                == freshSelection.source.rawLeaf else {
            throw S0HError.changed
        }
        try S0HVerifiedCrossRecordValidator.validate(
            freshVerified, selection: freshSelection,
            locator: freshLocator, locatorIdentity: locatorRecord.identity,
            locatorBytes: locatorRecord.bytes,
            intent: freshIntent, intentIdentity: intentRecord.identity,
            intentBytes: intentRecord.bytes,
            stageReady: freshStageReady,
            stageReadyIdentity: stageReadyRecord.identity,
            stageReadyBytes: stageReadyRecord.bytes,
            committed: committed, displaced: displaced,
            metadata: sourceMetadata, metadataBytes: metadataRecord.bytes)
    }

    private func reopenStableRegular(
        parent: Int32, name: Data, expected: S0HIdentity, maximum: Int
    ) throws -> (identity: S0HIdentity, bytes: Data) {
        let namedBefore = try S0HFS.identity(parent: parent, name: name)
        let descriptor = try S0HFS.openReadOnlyFile(
            parent: parent, name: name, ledger: ledger)
        return try S0HFS.withDescriptor(descriptor) { fd in
            let openedBefore = try S0HFS.identity(fd: fd)
            let bytes = try S0HFS.read(fd: fd, maximum: maximum)
            let openedAfter = try S0HFS.identity(fd: fd)
            let namedAfter = try S0HFS.identity(parent: parent, name: name)
            guard namedBefore == expected, openedBefore == expected,
                  openedAfter == expected, namedAfter == expected,
                  expected.kind == .regular, expected.linkCount == 1,
                  expected.owner == UInt64(geteuid()) else {
                throw S0HError.changed
            }
            return (openedAfter, bytes)
        }
    }

    func assertExactLatePlacement() throws {
        let locations = try observeExchangeLocationsAfterAttempt()
        let unrelated = try S0HFS.observation(
            parent: sourceParentFD, name: S0HNames.unrelatedSentinel,
            ledger: ledger)
        let victim = try S0HFS.observation(
            parent: adversaryFD, name: S0HNames.victim, ledger: ledger)
        guard locations.lateSubstitution,
              unrelated.identity == unrelatedIdentity,
              unrelated.byteCount == UInt64(unrelatedBytes.count),
              unrelated.sha256 == S0HFS.hash(unrelatedBytes),
              unrelated.metadata == unrelatedMetadata,
              victim.identity == victimIdentity,
              victim.byteCount == UInt64(victimBytes.count),
              victim.sha256 == S0HFS.hash(victimBytes),
              victim.metadata == victimMetadata else {
            throw S0HError.changed
        }
        switch scenario.endpoint {
        case .source:
            guard locations.source.identity == stageIdentity,
                  locations.source.byteCount == UInt64(proposalBytes.count),
                  locations.source.sha256 == S0HFS.hash(proposalBytes),
                  locations.source.metadata == sourceMetadata,
                  locations.stage.identity == adversaryIdentity,
                  locations.adversary?.identity == sourceOriginal,
                  locations.adversary?.byteCount == UInt64(baselineBytes.count),
                  locations.adversary?.sha256 == S0HFS.hash(baselineBytes),
                  locations.adversary?.metadata == sourceMetadata else {
                throw S0HError.changed
            }
            try assertExactAdversaryObject(
                locations.stage, parent: replacementFD, name: S0HNames.stage)
        case .stage:
            guard locations.source.identity == adversaryIdentity,
                  locations.stage.identity == sourceOriginal,
                  locations.stage.byteCount == UInt64(baselineBytes.count),
                  locations.stage.sha256 == S0HFS.hash(baselineBytes),
                  locations.stage.metadata == sourceMetadata,
                  locations.adversary?.identity == stageIdentity,
                  locations.adversary?.byteCount == UInt64(proposalBytes.count),
                  locations.adversary?.sha256 == S0HFS.hash(proposalBytes),
                  locations.adversary?.metadata == sourceMetadata else {
                throw S0HError.changed
            }
            try assertExactAdversaryObject(
                locations.source, parent: sourceParentFD, name: S0HNames.source)
        case .none:
            throw S0HError.policy
        }
        guard let selectorIdentity, let selectorBytes,
              let adversaryWireIdentity, let adversaryWireBytes,
              try S0HFS.names(controlFD, ledger: ledger)
                == [S0HNames.selection, S0HNames.selector,
                    S0HNames.adversaryWire] else {
            throw S0HError.changed
        }
        try verifyRegular(parent: controlFD, name: S0HNames.selector,
                          identity: selectorIdentity, bytes: selectorBytes,
                          maximum: S0HLimits.selectorBytes)
        try verifyRegular(parent: controlFD, name: S0HNames.adversaryWire,
                          identity: adversaryWireIdentity,
                          bytes: adversaryWireBytes,
                          maximum: S0HLimits.adversaryWireBytes)
    }

    private func assertExactAdversaryObject(
        _ object: S0HObjectObservation,
        parent: Int32,
        name: Data
    ) throws {
        guard object.identity == adversaryIdentity else {
            throw S0HError.changed
        }
        switch scenario.objectKind {
        case .regular:
            guard object.byteCount == UInt64(adversaryBytes.count),
                  object.sha256 == S0HFS.hash(adversaryBytes),
                  object.metadata == adversaryMetadata,
                  object.linkTarget == nil, object.names == nil else {
                throw S0HError.changed
            }
        case .symlink:
            guard object.byteCount == UInt64(linkTarget.count),
                  object.sha256 == nil, object.metadata == nil,
                  object.linkTarget == linkTarget, object.names == nil else {
                throw S0HError.changed
            }
        case .directory:
            guard object.byteCount == 0, object.sha256 == nil,
                  object.metadata == nil, object.linkTarget == nil,
                  object.names == [S0HNames.adversarySentinel],
                  let adversarySentinelIdentity,
                  let adversarySentinelMetadata else {
                throw S0HError.changed
            }
            let directory = try S0HFS.openDirectory(
                parent: parent, name: name, ledger: ledger)
            try S0HFS.withDescriptor(directory) { directoryFD in
                let sentinel = try S0HFS.observation(
                    parent: directoryFD, name: S0HNames.adversarySentinel,
                    ledger: ledger)
                let sentinelBytes = Data("sentinel\n".utf8)
                guard sentinel.identity == adversarySentinelIdentity,
                      sentinel.byteCount == UInt64(sentinelBytes.count),
                      sentinel.sha256 == S0HFS.hash(sentinelBytes),
                      sentinel.metadata == adversarySentinelMetadata else {
                    throw S0HError.changed
                }
            }
        case .none:
            throw S0HError.policy
        }
    }

    func assertRetainedTransaction(equalTo before: S0HRetentionSnapshot) throws {
        guard try retentionSnapshot() == before else { throw S0HError.changed }
    }

    func reserveSecondSave() throws {
        guard case .postMutationUncertain = registry.terminal else {
            throw S0HError.policy
        }
        let envelope = S0HGlobalAdmissionEnvelope.reserve(
            logicalBytes: S0HLimits.logicalEnvelopeBytes,
            transactionFDs: 30, harnessFDs: 24, tasks: 4, children: 2)
        defer {
            envelope?.release()
        }
        guard envelope == nil else {
            throw S0HError.changed
        }
        throw S0HError.policy
    }

    func releaseLockAfterTerminalForClassifier() throws {
        guard registry.terminal != .running else { throw S0HError.policy }
        if let lockDescriptor {
            guard flock(lockDescriptor.fd, LOCK_UN) == 0 else {
                throw S0HError.system(errno)
            }
            try lockDescriptor.closeAfterUse(); self.lockDescriptor = nil
        }
        stateLock.withLock { lockReleased = true }
    }

    func runAuthenticatedReader() throws {
        try finishStageReadyPhaseForOperation(
            releaseSourceAndStageObservations: true)
        guard let lockIdentity, let selectionIdentity, let selectionBytes else {
            throw S0HError.policy
        }
        let runToken = UUID().uuidString.lowercased()
        let launch = S0HChildLaunchV1(
            schemaVersion: 1, recordKind: "childLaunch", runToken: runToken,
            role: .reader,
            controlDirectoryIdentity: try S0HFS.identity(fd: controlFD),
            bootstrap: .init(lockIdentity: lockIdentity,
                             profileID: transaction.profileID,
                             recoveryRootIdentity: slot.recoveryRootIdentity),
            recoveryRoot: .init(fd: 224, identity: slot.recoveryRootIdentity),
            sourceParent: .init(
                fd: 200, identity: try S0HFS.identity(fd: sourceParentFD)),
            selection: .init(identity: selectionIdentity,
                             sha256: S0HFS.hash(selectionBytes)),
            checkpoint: .stageReadyReader)
        let launchBytes = try S0HLaunchWire.encode(launch)
        let launchRecordIdentity = try createCanonicalControlRecord(
            bytes: launchBytes, name: S0HNames.launch)
        launchIdentity = launchRecordIdentity
        let eventPipe = try S0HPipe(ledger: ledger)
        let releasePipe = try S0HPipe(ledger: ledger)
        let environment = try childEnvironment(
            entry: .reader, runToken: runToken,
            recordIdentity: launchRecordIdentity, recordBytes: launchBytes)
        let package = try S0HSpawnPackage(
            entry: .reader, fixture: self, environment: environment,
            inherited: [(sourceParentFD, 200, .transactionFD),
                        (recoveryFD, 224, .transactionFD),
                        (eventPipe.writeFD, 248, .harnessFD),
                        (releasePipe.readFD, 249, .harnessFD)],
            launchIdentity: launchRecordIdentity)
        let child = try S0HSpawn.launch(package: package, fixture: self)
        let events = S0HEventChannel(fd: eventPipe.readFD, mode: .reader)
        var firstError: Error?
        do {
            try releasePipe.writeRelease()
            guard try events.read() == .childDone else {
                throw S0HError.childFailed
            }
            try events.requireComplete()
        } catch { firstError = error }
        var exit: S0HChildExit?
        do { exit = try child.join() }
        catch { if firstError == nil { firstError = error } }
        do { try eventPipe.closeWriteAfterJoin() }
        catch { if firstError == nil { firstError = error } }
        do { try releasePipe.closeReadAfterJoin() }
        catch { if firstError == nil { firstError = error } }
        do { try releasePipe.closeWriteAfterJoin() }
        catch { if firstError == nil { firstError = error } }
        do { try events.requireEOF() }
        catch { if firstError == nil { firstError = error } }
        do { try eventPipe.closeReadAfterJoin() }
        catch { if firstError == nil { firstError = error } }
        if let firstError { throw firstError }
        let joined = try XCTUnwrap(exit)
        guard joined.waitedPID == child.pid, joined.exited,
              joined.status == 0, joined.terminatingSignal == 0,
              child.waitReceipt == joined else { throw S0HError.childFailed }
    }

    func runAuthenticatedReaderWithAmbiguousSpawnPackageClose() throws {
        try finishStageReadyPhaseForOperation()
        guard let lockIdentity, let selectionIdentity, let selectionBytes else {
            throw S0HError.policy
        }
        let runToken = UUID().uuidString.lowercased()
        let launch = S0HChildLaunchV1(
            schemaVersion: 1, recordKind: "childLaunch", runToken: runToken,
            role: .reader,
            controlDirectoryIdentity: try S0HFS.identity(fd: controlFD),
            bootstrap: .init(
                lockIdentity: lockIdentity, profileID: transaction.profileID,
                recoveryRootIdentity: slot.recoveryRootIdentity),
            recoveryRoot: .init(fd: 224, identity: slot.recoveryRootIdentity),
            sourceParent: .init(
                fd: 200, identity: try S0HFS.identity(fd: sourceParentFD)),
            selection: .init(
                identity: selectionIdentity,
                sha256: S0HFS.hash(selectionBytes)),
            checkpoint: .stageReadyReader)
        let launchBytes = try S0HLaunchWire.encode(launch)
        let launchRecordIdentity = try createCanonicalControlRecord(
            bytes: launchBytes, name: S0HNames.launch)
        launchIdentity = launchRecordIdentity
        let eventPipe = try S0HPipe(ledger: ledger)
        let releasePipe = try S0HPipe(ledger: ledger)
        let environment = try childEnvironment(
            entry: .reader, runToken: runToken,
            recordIdentity: launchRecordIdentity, recordBytes: launchBytes)
        let package = try S0HSpawnPackage(
            entry: .reader, fixture: self, environment: environment,
            inherited: [
                (sourceParentFD, 200, .transactionFD),
                (recoveryFD, 224, .transactionFD),
                (eventPipe.writeFD, 248, .harnessFD),
                (releasePipe.readFD, 249, .harnessFD),
            ],
            launchIdentity: launchRecordIdentity)
        let child = try S0HSpawn.launch(package: package, fixture: self)
        let events = S0HEventChannel(fd: eventPipe.readFD, mode: .reader)
        try releasePipe.writeRelease()
        guard try events.read() == .childDone else {
            throw S0HError.childFailed
        }
        try events.requireComplete()

        try S0HCloseFaultInjection.armOnce(.descriptor)
        XCTAssertThrowsError(try child.join())
        let retainedReceipt = try XCTUnwrap(child.waitReceipt)
        guard retainedReceipt.waitedPID == child.pid,
              retainedReceipt.exited, retainedReceipt.status == 0,
              S0HAmbiguousCloseRetentionVault.retainedCount == 1,
              ledger.snapshot.children == 1 else {
            throw S0HError.policy
        }
        try S0HAmbiguousCloseRetentionVault.drainInjectedCompletedCloses()
        guard S0HAmbiguousCloseRetentionVault.retainedCount == 0 else {
            throw S0HError.policy
        }
        // The second join consumes the cached wait receipt. A second waitpid
        // would fail because the exact child was already reaped above.
        let joined = try child.join()
        guard joined == retainedReceipt, child.waitReceipt == retainedReceipt,
              ledger.snapshot.children == 0 else {
            throw S0HError.childFailed
        }
        XCTAssertThrowsError(try child.join())

        try eventPipe.closeWriteAfterJoin()
        try releasePipe.closeReadAfterJoin()
        try releasePipe.closeWriteAfterJoin()
        try events.requireEOF()
        try eventPipe.closeReadAfterJoin()
        guard audit.snapshot.childrenLaunched == 1,
              audit.snapshot.childrenJoined == 1,
              ledger.snapshot.tasks == 0,
              ledger.snapshot.children == 0 else {
            throw S0HError.policy
        }
    }

    func exerciseStageAndSelectorCloseAmbiguity() throws {
        guard let stage = preparedStageDescriptor,
              let selector = selectionDescriptor else {
            throw S0HError.policy
        }
        let beforeStage = ledger.snapshot
        try S0HCloseFaultInjection.armOnce(.descriptor)
        XCTAssertThrowsError(try stage.closeAfterUse())
        guard S0HAmbiguousCloseRetentionVault.retainedCount == 1,
              ledger.snapshot == beforeStage else {
            throw S0HError.policy
        }
        try S0HAmbiguousCloseRetentionVault.drainInjectedCompletedCloses()
        try stage.closeAfterUse()
        preparedStageDescriptor = nil
        guard S0HAmbiguousCloseRetentionVault.retainedCount == 0,
              ledger.snapshot.transactionFDs
                == beforeStage.transactionFDs - 1 else {
            throw S0HError.policy
        }

        let beforeSelector = ledger.snapshot
        try S0HCloseFaultInjection.armOnce(.descriptor)
        XCTAssertThrowsError(try selector.closeAfterUse())
        guard S0HAmbiguousCloseRetentionVault.retainedCount == 1,
              ledger.snapshot == beforeSelector else {
            throw S0HError.policy
        }
        try S0HAmbiguousCloseRetentionVault.drainInjectedCompletedCloses()
        try selector.closeAfterUse()
        selectionDescriptor = nil
        guard S0HAmbiguousCloseRetentionVault.retainedCount == 0,
              ledger.snapshot.transactionFDs
                == beforeSelector.transactionFDs - 1 else {
            throw S0HError.policy
        }
    }

    func runSimultaneousAuthenticatedContenders() throws {
        try finishStageReadyPhaseForOperation()
        ledger.enter(.contenderOverlap)
        guard let lockIdentity else { throw S0HError.policy }
        let ownerAlias = try S0HFS.openDirectory(
            path: sourceURL.deletingLastPathComponent().path,
            ledger: ledger)
        let expectedSourceParent = try S0HFS.identity(fd: sourceParentFD)
        guard try S0HFS.identity(fd: ownerAlias.fd)
                == expectedSourceParent else {
            throw S0HError.descriptorMismatch
        }
        let recoveryAlias = try S0HFS.openDirectory(
            path: rootURL.appendingPathComponent("recovery").path,
            ledger: ledger)
        guard try S0HFS.identity(fd: recoveryAlias.fd)
                .matches(slot.recoveryRootIdentity) else {
            throw S0HError.descriptorMismatch
        }
        let runToken = UUID().uuidString.lowercased()
        let launch = S0HChildLaunchV1(
            schemaVersion: 1, recordKind: "childLaunch", runToken: runToken,
            role: .contender,
            controlDirectoryIdentity: try S0HFS.identity(fd: controlFD),
            bootstrap: .init(
                lockIdentity: lockIdentity,
                profileID: transaction.profileID,
                recoveryRootIdentity: slot.recoveryRootIdentity),
            recoveryRoot: .init(fd: 224,
                                identity: slot.recoveryRootIdentity),
            sourceParent: nil, selection: nil,
            checkpoint: .init(.lockBusy))
        let launchBytes = try S0HLaunchWire.encode(launch)
        let launchRecordIdentity = try createCanonicalControlRecord(
            bytes: launchBytes, name: S0HNames.launch)
        launchIdentity = launchRecordIdentity
        func openAuthenticatedLaunchObservation() throws
            -> S0HOwnedDescriptor {
            let descriptor = try S0HFS.openReadOnlyFile(
                parent: controlFD, name: S0HNames.launch, ledger: ledger)
            do {
                guard try S0HFS.identity(fd: descriptor.fd)
                            == launchRecordIdentity,
                      try S0HFS.read(
                            fd: descriptor.fd,
                            maximum: S0HLimits.launchBytes) == launchBytes else {
                    throw S0HError.changed
                }
                return descriptor
            } catch {
                let primaryError = error
                try descriptor.closeAfterUse()
                throw primaryError
            }
        }
        let firstLaunchObservation = try openAuthenticatedLaunchObservation()
        let secondLaunchObservation: S0HOwnedDescriptor
        do { secondLaunchObservation = try openAuthenticatedLaunchObservation() }
        catch {
            let primaryError = error
            try firstLaunchObservation.closeAfterUse()
            throw primaryError
        }
        let eventPipe = try S0HPipe(ledger: ledger)
        let releasePipe = try S0HPipe(ledger: ledger)
        let environment = try childEnvironment(
            entry: .contender, runToken: runToken,
            recordIdentity: launchRecordIdentity, recordBytes: launchBytes)
        let inherited: [(Int32, Int32, S0HResourceKind)] = [
            (recoveryFD, 224, .transactionFD),
            (eventPipe.writeFD, 248, .harnessFD),
            (releasePipe.readFD, 249, .harnessFD),
        ]
        let firstPackage = try S0HSpawnPackage(
            entry: .contender, fixture: self, environment: environment,
            inherited: inherited, launchIdentity: nil,
            launchObservation: firstLaunchObservation,
            retainOriginalTargets: [249])
        let first = try S0HSpawn.launch(
            package: firstPackage, fixture: self)
        let secondPackage = try S0HSpawnPackage(
            entry: .contender, fixture: self, environment: environment,
            inherited: inherited, launchIdentity: nil,
            launchObservation: secondLaunchObservation,
            retainOriginalTargets: [249])
        let second = try S0HSpawn.launch(
            package: secondPackage, fixture: self)
        let firstExit = S0HResultBox<S0HChildExit>()
        let secondExit = S0HResultBox<S0HChildExit>()
        let firstError = S0HResultBox<Error>()
        let secondError = S0HResultBox<Error>()
        let firstJoin = try S0HTaskHandle(ledger: ledger) {
            do { firstExit.store(try first.join()) }
            catch { firstError.store(error) }
        }
        let secondJoin = try S0HTaskHandle(ledger: ledger) {
            do { secondExit.store(try second.join()) }
            catch { secondError.store(error) }
        }
        XCTAssertEqual(
            ledger.observedPhasePeaks[.contenderOverlap],
            .init(transactionFDs: 13, harnessFDs: 13,
                  tasks: 2, children: 2))
        try releasePipe.writeRelease(count: 2)
        let firstEvents = S0HEventChannel(
            fd: eventPipe.readFD, mode: .contender)
        let secondEvents = S0HEventChannel(
            fd: eventPipe.readFD, mode: .contender)
        guard try firstEvents.read() == .childDone,
              try secondEvents.read() == .childDone else {
            throw S0HError.childFailed
        }
        try firstEvents.requireComplete()
        try secondEvents.requireComplete()
        try firstJoin.join()
        try secondJoin.join()
        guard firstError.value == nil, secondError.value == nil,
              let firstReceipt = firstExit.value,
              let secondReceipt = secondExit.value,
              firstReceipt.waitedPID == first.pid,
              secondReceipt.waitedPID == second.pid,
              firstReceipt.exited, secondReceipt.exited,
              firstReceipt.status == 0, secondReceipt.status == 0 else {
            throw S0HError.childFailed
        }
        try eventPipe.closeWriteAfterJoin()
        try releasePipe.closeReadAfterJoin()
        try releasePipe.closeWriteAfterJoin()
        try firstEvents.requireEOF()
        try eventPipe.closeReadAfterJoin()
        try removeControlLaunchAfterJoin(expected: launchRecordIdentity)
        try recoveryAlias.closeAfterUse()
        try ownerAlias.closeAfterUse()
    }

    func runFaultingSelectedChild(_ fault: S0HSelectedChildFault) throws {
        guard let lockIdentity, let selectionIdentity, let selectionBytes else {
            throw S0HError.policy
        }
        let runToken = UUID().uuidString.lowercased()
        let launch = S0HChildLaunchV1(
            schemaVersion: 1, recordKind: "childLaunch", runToken: runToken,
            role: .reader,
            controlDirectoryIdentity: try S0HFS.identity(fd: controlFD),
            bootstrap: .init(lockIdentity: lockIdentity,
                             profileID: transaction.profileID,
                             recoveryRootIdentity: slot.recoveryRootIdentity),
            recoveryRoot: .init(fd: 224, identity: slot.recoveryRootIdentity),
            sourceParent: .init(
                fd: 200, identity: try S0HFS.identity(fd: sourceParentFD)),
            selection: .init(identity: selectionIdentity,
                             sha256: S0HFS.hash(selectionBytes)),
            checkpoint: .stageReadyReader)
        let launchBytes = try S0HLaunchWire.encode(launch)
        let launchRecordIdentity = try createCanonicalControlRecord(
            bytes: launchBytes, name: S0HNames.launch)
        launchIdentity = launchRecordIdentity
        let eventPipe = try S0HPipe(ledger: ledger)
        let releasePipe = try S0HPipe(ledger: ledger)
        var environment = try childEnvironment(
            entry: .reader, runToken: runToken,
            recordIdentity: launchRecordIdentity, recordBytes: launchBytes)
        environment[S0HChildEnvironment.fault] = fault.rawValue
        let package = try S0HSpawnPackage(
            entry: .reader, fixture: self, environment: environment,
            inherited: [(sourceParentFD, 200, .transactionFD),
                        (recoveryFD, 224, .transactionFD),
                        (eventPipe.writeFD, 248, .harnessFD),
                        (releasePipe.readFD, 249, .harnessFD)],
            launchIdentity: launchRecordIdentity)
        let child = try S0HSpawn.launch(package: package, fixture: self)
        let joinError = S0HResultBox<Error>()
        do {
            _ = try child.join(timeout: fault == .timeout ? 0.05 : 2)
        } catch { joinError.store(error) }
        guard joinError.value != nil, let receipt = child.waitReceipt,
              receipt.waitedPID == child.pid else { throw S0HError.policy }
        switch fault {
        case .nonzero:
            guard receipt.exited, receipt.status == 7,
                  registry.terminal == .retainedNonquiescent(.childExit) else {
                throw S0HError.changed
            }
        case .signal:
            guard !receipt.exited, receipt.terminatingSignal == SIGKILL,
                  registry.terminal == .retainedNonquiescent(.childExit) else {
                throw S0HError.changed
            }
        case .timeout:
            guard !receipt.exited,
                  receipt.terminatingSignal == SIGTERM
                    || receipt.terminatingSignal == SIGKILL,
                  registry.terminal == .retainedNonquiescent(.childJoin) else {
                throw S0HError.changed
            }
        }
        try eventPipe.closeWriteAfterJoin()
        try releasePipe.closeReadAfterJoin()
        try releasePipe.closeWriteAfterJoin()
        try eventPipe.closeReadAfterJoin()
        guard audit.snapshot.childrenLaunched == 1,
              audit.snapshot.childrenJoined == 1,
              ledger.snapshot.tasks == 0,
              ledger.snapshot.children == 0 else { throw S0HError.policy }
    }

    func runInvalidAdversaryIdentityLaunch(
        _ corruption: S0HAdversaryIdentityCorruption
    ) throws {
        guard scenario == .lateSourceDirectory else {
            throw S0HError.policy
        }
        try finishStageReadyPhaseForOperation()
        ledger.enter(.adversaryPrelaunch)
        let lifecycle = try S0HLateLifecycleChannels(ledger: ledger)
        let eventPipe = lifecycle.eventPipe
        let releasePipe = lifecycle.releasePipe
        let control = try createLateLaunchControl(
            eventWriteFD: eventPipe.writeFD,
            releaseReadFD: releasePipe.readFD,
            identityCorruption: corruption)
        let before = try observeExchangeLocationsAfterAttempt()
        let package = try S0HSpawnPackage(
            entry: .adversary, fixture: self,
            environment: control.environment,
            inherited: [
                (sourceParentFD, 200, .transactionFD),
                (eventPipe.writeFD, 248, .harnessFD),
                (releasePipe.readFD, 249, .harnessFD),
                (replacementFD, 250, .transactionFD),
                (adversaryFD, 264, .transactionFD),
            ],
            launchIdentity: nil)
        let child = try S0HSpawn.launch(package: package, fixture: self)
        var rejected = false
        do { _ = try child.join(timeout: 2) }
        catch { rejected = true }
        guard rejected, let receipt = child.waitReceipt,
              receipt.waitedPID == child.pid,
              (!receipt.exited || receipt.status != 0) else {
            throw S0HError.policy
        }

        let events = S0HEventChannel(
            fd: eventPipe.readFD, mode: .adversary)
        try eventPipe.closeWriteAfterJoin()
        try releasePipe.closeReadAfterJoin()
        try releasePipe.closeWriteAfterJoin()
        try events.requireEOF()
        try eventPipe.closeReadAfterJoin()

        let after = try observeExchangeLocationsAfterAttempt()
        guard after.source == before.source,
              after.stage == before.stage,
              after.adversary == before.adversary,
              audit.snapshot.exchangeAttempts == 0,
              audit.snapshot.exchangeEntries == 0,
              audit.snapshot.adversaryExchanges == 0,
              audit.snapshot.cleanupMutations == 0,
              audit.snapshot.childrenLaunched == 1,
              audit.snapshot.childrenJoined == 1,
              ledger.snapshot.tasks == 0,
              ledger.snapshot.children == 0 else {
            throw S0HError.changed
        }
    }

    func runInvalidSelectedChildLaunch(
        _ corruption: S0HInvalidChildLaunchCase
    ) throws {
        guard let lockIdentity, let selectionIdentity, let selectionBytes else {
            throw S0HError.policy
        }
        func changed(_ identity: S0HIdentity) -> S0HIdentity {
            .init(
                device: identity.device, inode: identity.inode &+ 1,
                generation: identity.generation, kind: identity.kind,
                linkCount: identity.linkCount, owner: identity.owner,
                group: identity.group, permissions: identity.permissions,
                flags: identity.flags)
        }
        let runToken = UUID().uuidString.lowercased()
        let recoveryIdentity = corruption == .wrongRecoveryIdentity
            ? changed(slot.recoveryRootIdentity) : slot.recoveryRootIdentity
        let sourceIdentity = try S0HFS.identity(fd: sourceParentFD)
        let launch = S0HChildLaunchV1(
            schemaVersion: 1, recordKind: "childLaunch", runToken: runToken,
            role: corruption == .wrongRole ? .contender : .reader,
            controlDirectoryIdentity: try S0HFS.identity(fd: controlFD),
            bootstrap: .init(
                lockIdentity: lockIdentity, profileID: transaction.profileID,
                recoveryRootIdentity: recoveryIdentity),
            recoveryRoot: .init(fd: 224, identity: recoveryIdentity),
            sourceParent: corruption == .wrongRole ? nil : .init(
                fd: 200,
                identity: corruption == .wrongSourceIdentity
                    ? changed(sourceIdentity) : sourceIdentity),
            selection: corruption == .wrongRole ? nil : .init(
                identity: selectionIdentity,
                sha256: corruption == .wrongSelectionHash
                    ? String(repeating: "0", count: 64)
                    : S0HFS.hash(selectionBytes)),
            checkpoint: corruption == .wrongRole
                ? .init(.lockBusy) : .stageReadyReader)
        let launchBytes = try S0HLaunchWire.encode(launch)
        let launchRecordIdentity = try createCanonicalControlRecord(
            bytes: launchBytes, name: S0HNames.launch)
        launchIdentity = launchRecordIdentity
        let eventPipe = try S0HPipe(ledger: ledger)
        let releasePipe = try S0HPipe(ledger: ledger)
        var environment = try childEnvironment(
            entry: .reader, runToken: runToken,
            recordIdentity: launchRecordIdentity, recordBytes: launchBytes)
        switch corruption {
        case .wrongHash:
            environment[S0HChildEnvironment.launchHash]
                = String(repeating: "0", count: 64)
        case .malformedIdentity:
            environment[S0HChildEnvironment.launchIdentity]
                = Data([0]).base64EncodedString()
        case .foreignRunToken:
            environment[S0HChildEnvironment.runToken]
                = UUID().uuidString.lowercased()
        case .wrongRole, .wrongSelectionHash, .wrongSourceIdentity,
             .wrongRecoveryIdentity:
            break
        }
        let package = try S0HSpawnPackage(
            entry: .reader, fixture: self, environment: environment,
            inherited: [
                (sourceParentFD, 200, .transactionFD),
                (recoveryFD, 224, .transactionFD),
                (eventPipe.writeFD, 248, .harnessFD),
                (releasePipe.readFD, 249, .harnessFD),
            ],
            launchIdentity: launchRecordIdentity)
        let child = try S0HSpawn.launch(package: package, fixture: self)
        var joinFailed = false
        do { _ = try child.join(timeout: 2) }
        catch { joinFailed = true }
        guard joinFailed, let receipt = child.waitReceipt,
              receipt.waitedPID == child.pid,
              (!receipt.exited || receipt.status != 0) else {
            throw S0HError.policy
        }
        let events = S0HEventChannel(fd: eventPipe.readFD, mode: .reader)
        try eventPipe.closeWriteAfterJoin()
        try releasePipe.closeReadAfterJoin()
        try releasePipe.closeWriteAfterJoin()
        try events.requireEOF()
        try eventPipe.closeReadAfterJoin()
        guard audit.snapshot.childrenLaunched == 1,
              audit.snapshot.childrenJoined == 1,
              ledger.snapshot.tasks == 0,
              ledger.snapshot.children == 0,
              registry.terminal == .retainedNonquiescent(.childExit) else {
            throw S0HError.policy
        }
    }

    func runAuthenticatedContender(_ checkpoint: S0HChildCheckpoint) throws -> S0HContenderOutcome {
        try finishStageReadyPhaseForOperation()
        let freshEnvelope: S0HAdmissionEnvelopeLease?
        let operationLedger: S0HResourceLedger
        if checkpoint != .lockBusy, !S0HGlobalAdmissionEnvelope.isHeld {
            guard let envelope = S0HGlobalAdmissionEnvelope.reserve(
                logicalBytes: S0HLimits.logicalEnvelopeBytes,
                transactionFDs: 30, harnessFDs: 24,
                tasks: 4, children: 2) else {
                throw S0HError.policy
            }
            freshEnvelope = envelope
            operationLedger = S0HResourceLedger(
                capacityToken: envelope.capacityToken,
                retainedAdmissionEnvelope: envelope)
        } else {
            freshEnvelope = nil
            operationLedger = ledger
        }
        operationLedger.enter(
            checkpoint == .lockBusy ? .contenderOverlap : .classifierChild)
        guard checkpoint == .lockBusy || checkpoint == .classifyAvailable
                || checkpoint == .classifyBlocked,
              let lockIdentity, let selectionIdentity, let selectionBytes else {
            throw S0HError.policy
        }
        let runToken = UUID().uuidString.lowercased()
        let launch = S0HChildLaunchV1(
            schemaVersion: 1, recordKind: "childLaunch", runToken: runToken,
            role: .contender,
            controlDirectoryIdentity: try S0HFS.identity(fd: controlFD),
            bootstrap: .init(lockIdentity: lockIdentity,
                             profileID: transaction.profileID,
                             recoveryRootIdentity: slot.recoveryRootIdentity),
            recoveryRoot: .init(fd: 224, identity: slot.recoveryRootIdentity),
            sourceParent: nil,
            selection: nil,
            checkpoint: .init(checkpoint))
        _ = selectionIdentity; _ = selectionBytes
        let launchBytes = try S0HLaunchWire.encode(launch)
        let launchRecordIdentity = try createCanonicalControlRecord(
            bytes: launchBytes, name: S0HNames.launch,
            operationLedger: operationLedger)
        launchIdentity = launchRecordIdentity
        let eventPipe = try S0HPipe(ledger: operationLedger)
        let releasePipe = try S0HPipe(ledger: operationLedger)
        let environment = try childEnvironment(
            entry: .contender, runToken: runToken,
            recordIdentity: launchRecordIdentity, recordBytes: launchBytes)
        let package = try S0HSpawnPackage(
            entry: .contender, fixture: self, environment: environment,
            inherited: [(recoveryFD, 224, .transactionFD),
                        (eventPipe.writeFD, 248, .harnessFD),
                        (releasePipe.readFD, 249, .harnessFD)],
            launchIdentity: launchRecordIdentity,
            resourceLedger: operationLedger)
        let child = try S0HSpawn.launch(package: package, fixture: self)
        let events = S0HEventChannel(fd: eventPipe.readFD, mode: .contender)
        var firstError: Error?
        do {
            try releasePipe.writeRelease()
            guard try events.read() == .childDone else { throw S0HError.childFailed }
            try events.requireComplete()
        } catch { firstError = error }
        var exit: S0HChildExit?
        do { exit = try child.join() }
        catch { if firstError == nil { firstError = error } }
        do { try eventPipe.closeWriteAfterJoin() }
        catch { if firstError == nil { firstError = error } }
        do { try releasePipe.closeReadAfterJoin() }
        catch { if firstError == nil { firstError = error } }
        do { try releasePipe.closeWriteAfterJoin() }
        catch { if firstError == nil { firstError = error } }
        do { try events.requireEOF() }
        catch { if firstError == nil { firstError = error } }
        do { try eventPipe.closeReadAfterJoin() }
        catch { if firstError == nil { firstError = error } }
        if let firstError { throw firstError }
        let joinedExit = try XCTUnwrap(exit)
        guard joinedExit.waitedPID == child.pid, joinedExit.exited,
              joinedExit.status == 0, joinedExit.terminatingSignal == 0,
              child.waitReceipt == joinedExit else { throw S0HError.childFailed }
        let outcome: S0HContenderOutcome
        switch checkpoint {
        case .contention(.acquireRace): outcome = .lockBusy
        case .contention(.winnerHolding): outcome = .available
        case .contention(.laterBlocked): outcome = .blocked
        case .creation, .cleanup: throw S0HError.policy
        }
        if let freshEnvelope {
            guard operationLedger.snapshot == .zero else {
                throw S0HError.policy
            }
            freshEnvelope.release()
        }
        return outcome
    }

    private func childEnvironment(entry: S0HChildEntry, runToken: String,
                                  recordIdentity: S0HIdentity,
                                  recordBytes: Data) throws -> [String: String] {
        let identity = try S0HRecordWire.encode(recordIdentity, maximum: 512)
        let controlIdentity = try S0HRecordWire.encode(
            S0HFS.identity(fd: controlFD), maximum: 512)
        return [
            S0HChildEnvironment.entry: entry.rawValue,
            S0HChildEnvironment.launchPath: rootURL
                .appendingPathComponent("control/child-launch.v1.json").path,
            S0HChildEnvironment.launchHash: S0HFS.hash(recordBytes),
            S0HChildEnvironment.launchIdentity: identity.base64EncodedString(),
            S0HChildEnvironment.controlIdentity: controlIdentity.base64EncodedString(),
            S0HChildEnvironment.runToken: runToken,
        ]
    }

    func removeControlLaunchAfterJoin(
        expected: S0HIdentity,
        operationLedger: S0HResourceLedger? = nil
    ) throws {
        let names = try S0HFS.names(
            controlFD, ledger: operationLedger ?? ledger)
        guard names.contains(S0HNames.selection), names.contains(S0HNames.launch),
              try S0HFS.identity(parent: controlFD, name: S0HNames.launch) == expected else {
            throw S0HError.changed
        }
        let immediatelyBefore = try S0HFS.identity(parent: controlFD, name: S0HNames.launch)
        guard immediatelyBefore == expected else { throw S0HError.changed }
        let result = S0HParentFixtureTeardownMutation.remove(
            S0HParentFixtureTeardownMutation.mint(
            parentFD: controlFD, name: S0HNames.launch,
            directory: false))
        guard result == 0 else { throw S0HError.system(errno) }
        try S0HFS.sync(controlFD)
        unbindOwnedChild(parent: controlIdentity, name: S0HNames.launch)
        launchIdentity = nil
    }

    func tearDownExact() throws {
        guard !tornDown else { return }
        let resources = ledger.snapshot
        guard resources.tasks == 0, resources.children == 0,
              audit.snapshot.childrenLaunched == audit.snapshot.childrenJoined else {
            throw S0HError.policy
        }
        if !S0HGlobalAdmissionEnvelope.isHeld {
            try ledger.enterBoundedTeardownAfterEnvelopeRelease()
        }
        try reopenHarnessParentsForFixtureTeardown()
        try releaseDurableObservationDescriptorsAfterJoin()
        if let lockDescriptor {
            guard flock(lockDescriptor.fd, LOCK_UN) == 0 else {
                throw S0HError.system(errno)
            }
            try lockDescriptor.closeAfterUse(); self.lockDescriptor = nil
        }

        // Fixed, bounded fixture topology. Each retained parent is authenticated
        // by its pre-recorded identity and exact current raw-name set. The only
        // permitted nested directories are one-level test-owned substitutions.
        if let active, let activeIdentity {
            try emptyExactOwnedParent(active.fd, activeIdentity)
            try active.closeAfterUse(); self.active = nil
        }
        if let replacement, let replacementIdentity {
            try emptyExactOwnedParent(replacement.fd, replacementIdentity)
            try replacement.closeAfterUse(); self.replacement = nil
        }
        if let recovery, let recoveryOwnedIdentity {
            try emptyExactOwnedParent(recovery.fd, recoveryOwnedIdentity)
            try recovery.closeAfterUse(); self.recovery = nil
        }
        if let replacementContainer, let replacementContainerIdentity {
            try emptyExactOwnedParent(
                replacementContainer.fd, replacementContainerIdentity)
            try replacementContainer.closeAfterUse()
            self.replacementContainer = nil
        }

        try emptyExactOwnedParent(sourceParent.fd, sourceParentIdentity)
        try sourceParent.closeAfterUse()
        guard let control, let adversaryParent else { throw S0HError.policy }
        try emptyExactOwnedParent(control.fd, controlIdentity)
        try control.closeAfterUse(); self.control = nil
        try emptyExactOwnedParent(adversaryParent.fd, adversaryParentIdentity)
        try adversaryParent.closeAfterUse(); self.adversaryParent = nil
        try emptyExactOwnedParent(rootFD, rootIdentity)
        guard try S0HFS.names(rootFD, maximum: 64, ledger: ledger).isEmpty else {
            throw S0HError.changed
        }

        selectedScope.stopAfterJoin(); replacementScope.stopAfterJoin()
        admissionEnvelopeLease?.release(); admissionEnvelopeLease = nil
        try root!.closeAfterUse(); root = nil
        guard let rootParent else { throw S0HError.policy }
        guard try S0HFS.identity(fd: rootParent.fd).matches(rootParentIdentity)
                else { throw S0HError.changed }
        let immediatelyBefore = try S0HFS.identity(parent: rootParent.fd, name: rootLeaf)
        guard immediatelyBefore.matches(rootIdentity),
              try S0HFS.identity(fd: rootParent.fd).matches(rootParentIdentity) else {
            throw S0HError.changed
        }
        let result = S0HParentFixtureTeardownMutation.remove(
            S0HParentFixtureTeardownMutation.mint(
            parentFD: rootParent.fd, name: rootLeaf, directory: true))
        guard result == 0 else { throw S0HError.system(errno) }
        try S0HFS.sync(rootParent.fd)
        guard try S0HFS.identity(fd: rootParent.fd).matches(rootParentIdentity)
                else { throw S0HError.changed }
        try rootParent.closeAfterUse(); self.rootParent = nil
        standardDescriptorLeases.forEach { $0.releaseAfterJoin() }
        standardDescriptorLeases.removeAll()
        let finalLedger = ledger.snapshot
        let retainedAmbiguousCloses = S0HAmbiguousCloseRetentionVault.retainedCount
        guard finalLedger == .zero, retainedAmbiguousCloses == 0 else {
            XCTFail("final teardown ledger \(finalLedger), ambiguous closes \(retainedAmbiguousCloses)")
            throw S0HError.policy
        }
        tornDown = true
    }

    func releaseDurableObservationDescriptorsAfterJoin() throws {
        for keyPath in [
            \S0HStageReadyFixture.sourceObservationDescriptor,
            \S0HStageReadyFixture.preparedStageDescriptor,
            \S0HStageReadyFixture.selectionDescriptor,
            \S0HStageReadyFixture.stageReadyDescriptor,
        ] {
            if let descriptor = self[keyPath: keyPath] {
                try descriptor.closeAfterUse()
                self[keyPath: keyPath] = nil
            }
        }
    }

    func finishStageReadyPhaseForOperation(
        releaseSourceAndStageObservations: Bool = false
    ) throws {
        if let descriptor = selectionDescriptor {
            try descriptor.closeAfterUse()
            selectionDescriptor = nil
        }
        if releaseSourceAndStageObservations {
            if let descriptor = sourceObservationDescriptor {
                try descriptor.closeAfterUse()
                sourceObservationDescriptor = nil
            }
            if let descriptor = preparedStageDescriptor {
                try descriptor.closeAfterUse()
                preparedStageDescriptor = nil
            }
        }
    }

    // The frozen admission row has seven harness descriptors: the inherited
    // standard streams and both ends of the operation's framed event/release
    // pipes. StageReady reaches seven with four retained parent-directory
    // handles instead. Close those exact authenticated handles before creating
    // the lifecycle channel; only the control directory is reopened, as a
    // transaction authority, while the operation is live.
    func closeStageReadyHarnessParentsForAdmissionChannel() throws {
        guard let rootParent, let root, let control, let adversaryParent,
              try S0HFS.identity(fd: rootParent.fd).matches(rootParentIdentity),
              try S0HFS.identity(fd: root.fd).matches(rootIdentity),
              try S0HFS.identity(fd: control.fd).matches(controlIdentity),
              try S0HFS.identity(fd: adversaryParent.fd)
                .matches(adversaryParentIdentity) else {
            throw S0HError.changed
        }
        try rootParent.closeAfterUse(); self.rootParent = nil
        try root.closeAfterUse(); self.root = nil
        try control.closeAfterUse(); self.control = nil
        try adversaryParent.closeAfterUse(); self.adversaryParent = nil
    }

    func activateInstalledAdmissionLifecycleChannel() throws {
        guard audit.hasLiveBarrier else { return }
        guard !stateLock.withLock({ admissionLifecyclePrepared }) else {
            return
        }
        try closeStageReadyHarnessParentsForAdmissionChannel()
        try audit.activateAdmissionChannelIfInstalled(ledger: ledger)
        let reopenedRoot = try S0HFS.openDirectory(
            path: rootURL.path, kind: .transactionFD, ledger: ledger)
        guard try S0HFS.identity(fd: reopenedRoot.fd).matches(rootIdentity)
                else {
            try reopenedRoot.closeAfterUse()
            throw S0HError.changed
        }
        root = reopenedRoot
        let reopenedControl = try S0HFS.openDirectory(
            path: rootURL.appendingPathComponent("control").path,
            kind: .transactionFD, ledger: ledger)
        guard try S0HFS.identity(fd: reopenedControl.fd)
                .matches(controlIdentity)
                else {
            try reopenedControl.closeAfterUse()
            throw S0HError.changed
        }
        control = reopenedControl
        stateLock.withLock { admissionLifecyclePrepared = true }
    }

    func beginDeterministicAdmissionOperation() throws {
        guard !stateLock.withLock({ admissionLifecyclePrepared }) else {
            return
        }
        try finishStageReadyPhaseForOperation()
        ledger.enter(.deterministicAdmission)
        try activateInstalledAdmissionLifecycleChannel()
    }

    func prepareAdmissionOperationLifecycleChannels() throws
        -> S0HLateLifecycleChannels {
        try prepareOperationLifecycleChannels(
            phase: .deterministicAdmission,
            acknowledgeSuccessorRelease: true,
            reopenRoot: true,
            reopenControl: true,
            reopenAdversary: true,
            releaseStageReadyObservation: true)
    }

    func prepareRealFoundationOperationLifecycleChannels() throws
        -> S0HLateLifecycleChannels {
        try prepareOperationLifecycleChannels(
            phase: .realFoundation,
            acknowledgeSuccessorRelease: false,
            reopenRoot: false,
            reopenControl: true,
            reopenAdversary: false,
            releaseStageReadyObservation: true)
    }

    private func prepareOperationLifecycleChannels(
        phase: S0HResourcePhase,
        acknowledgeSuccessorRelease: Bool,
        reopenRoot: Bool,
        reopenControl: Bool,
        reopenAdversary: Bool,
        releaseStageReadyObservation: Bool
    ) throws -> S0HLateLifecycleChannels {
        guard !stateLock.withLock({ admissionLifecyclePrepared }) else {
            throw S0HError.stale
        }
        try finishStageReadyPhaseForOperation(
            releaseSourceAndStageObservations: true)
        if releaseStageReadyObservation, let stageReadyDescriptor {
            try stageReadyDescriptor.closeAfterUse()
            self.stageReadyDescriptor = nil
        }
        try closeStageReadyHarnessParentsForAdmissionChannel()
        let channels = try S0HLateLifecycleChannels(
            ledger: ledger,
            acknowledgeSuccessorRelease: acknowledgeSuccessorRelease)
        try audit.attachLiveBarrierToBorrowedChannelIfInstalled(
            eventPipe: channels.eventPipe,
            commandPipe: channels.releasePipe,
            acknowledgeSuccessorRelease: acknowledgeSuccessorRelease)
        try installBorrowedOperationLifecycleChannels(channels)
        do {
            if reopenRoot {
                let reopenedRoot = try S0HFS.openDirectory(
                    path: rootURL.path,
                    kind: .transactionFD,
                    ledger: ledger)
                guard try S0HFS.identity(fd: reopenedRoot.fd)
                        .matches(rootIdentity) else {
                    try reopenedRoot.closeAfterUse()
                    throw S0HError.changed
                }
                root = reopenedRoot
            }
            if reopenControl {
                let reopenedControl = try S0HFS.openDirectory(
                    path: rootURL.appendingPathComponent("control").path,
                    kind: .transactionFD,
                    ledger: ledger)
                guard try S0HFS.identity(fd: reopenedControl.fd)
                        .matches(controlIdentity) else {
                    try reopenedControl.closeAfterUse()
                    throw S0HError.changed
                }
                control = reopenedControl
            }
            if reopenAdversary {
                let reopenedAdversary = try S0HFS.openDirectory(
                    path: rootURL.appendingPathComponent(
                        "adversary-private").path,
                    kind: .transactionFD,
                    ledger: ledger)
                guard try S0HFS.identity(fd: reopenedAdversary.fd)
                        .matches(adversaryParentIdentity) else {
                    try reopenedAdversary.closeAfterUse()
                    throw S0HError.changed
                }
                adversaryParent = reopenedAdversary
            }
            ledger.enter(phase)
            stateLock.withLock { admissionLifecyclePrepared = true }
            return channels
        } catch {
            let primaryError = error
            do { try channels.closeAdmissionChannelsAfterOwnerJoin() }
            catch { throw error }
            do { try removeBorrowedOperationLifecycleChannels(channels) }
            catch { throw error }
            throw primaryError
        }
    }

    func restoreHarnessParentsAfterOperationChannelJoin() throws {
        if let control {
            try control.closeAfterUse()
            self.control = nil
        }
        try reopenHarnessParentsForFixtureTeardown()
    }

    private func reopenHarnessParentsForFixtureTeardown() throws {
        if rootParent == nil {
            let reopened = try S0HFS.openDirectory(
                path: rootURL.deletingLastPathComponent().path,
                kind: .harnessFD, ledger: ledger)
            guard try S0HFS.identity(fd: reopened.fd)
                    .matches(rootParentIdentity) else {
                try reopened.closeAfterUse()
                throw S0HError.changed
            }
            rootParent = reopened
        }
        if root == nil {
            let reopened = try S0HFS.openDirectory(
                path: rootURL.path, kind: .harnessFD, ledger: ledger)
            guard try S0HFS.identity(fd: reopened.fd).matches(rootIdentity)
                    else {
                try reopened.closeAfterUse()
                throw S0HError.changed
            }
            root = reopened
        }
        if control == nil {
            let reopened = try S0HFS.openDirectory(
                path: rootURL.appendingPathComponent("control").path,
                kind: .harnessFD, ledger: ledger)
            guard try S0HFS.identity(fd: reopened.fd).matches(controlIdentity)
                    else {
                try reopened.closeAfterUse()
                throw S0HError.changed
            }
            control = reopened
        }
        if adversaryParent == nil {
            let reopened = try S0HFS.openDirectory(
                path: rootURL.appendingPathComponent("adversary-private").path,
                kind: .harnessFD, ledger: ledger)
            guard try S0HFS.identity(fd: reopened.fd)
                    .matches(adversaryParentIdentity) else {
                try reopened.closeAfterUse()
                throw S0HError.changed
            }
            adversaryParent = reopened
        }
    }

    func prepareRegistryOwnedSuccessorGate() throws {
        if audit.hasLiveBarrier
            || stateLock.withLock({ borrowedOperationLifecycleChannels != nil }) {
            return
        }
        try stateLock.withLock {
            guard registrySuccessorGate == nil else { throw S0HError.stale }
            registrySuccessorGate = try S0HRegistrySuccessorGate(ledger: ledger)
        }
    }

    func waitAtRegistryOwnedSuccessorGate() throws {
        if try audit.registryStopAtLiveSuccessorGateIfInstalled() { return }
        if let channels = stateLock.withLock({
            borrowedOperationLifecycleChannels
        }) {
            try channels.registryStopBeforeFixedSuccessor()
            return
        }
        let gate = try stateLock.withLock {
            guard let registrySuccessorGate else { throw S0HError.policy }
            return registrySuccessorGate
        }
        try gate.registryStopBeforeFixedSuccessor()
    }

    func controllerWaitForRegistryRiskLatch() throws {
        if try audit.controllerWaitForLiveSuccessorIfInstalled() { return }
        if let channels = stateLock.withLock({
            borrowedOperationLifecycleChannels
        }) {
            try channels.controllerWaitForSuccessorObservation()
            return
        }
        let gate = try stateLock.withLock {
            guard let registrySuccessorGate else { throw S0HError.policy }
            return registrySuccessorGate
        }
        try gate.controllerWaitForRiskLatch()
    }

    func controllerReleaseRegistrySuccessor() throws {
        if try audit.controllerReleaseLiveSuccessorIfInstalled() { return }
        if let channels = stateLock.withLock({
            borrowedOperationLifecycleChannels
        }) {
            try channels.controllerReleaseSuccessor()
            return
        }
        let gate = try stateLock.withLock {
            guard let registrySuccessorGate else { throw S0HError.policy }
            return registrySuccessorGate
        }
        try gate.controllerReleaseFixedSuccessor()
    }

    func closeRegistrySuccessorGateAfterCommitJoin() throws {
        if audit.hasLiveBarrier
            || stateLock.withLock({ borrowedOperationLifecycleChannels != nil }) {
            return
        }
        let gate = try stateLock.withLock {
            guard let registrySuccessorGate else { throw S0HError.policy }
            return registrySuccessorGate
        }
        try gate.closeAfterRegistryJoin()
        stateLock.withLock { registrySuccessorGate = nil }
    }

    func installBorrowedOperationLifecycleChannels(
        _ channels: S0HLateLifecycleChannels
    ) throws {
        try stateLock.withLock {
            guard borrowedOperationLifecycleChannels == nil else {
                throw S0HError.stale
            }
            borrowedOperationLifecycleChannels = channels
        }
    }

    func removeBorrowedOperationLifecycleChannels(
        _ channels: S0HLateLifecycleChannels
    ) throws {
        try stateLock.withLock {
            guard borrowedOperationLifecycleChannels === channels else {
                throw S0HError.stale
            }
            borrowedOperationLifecycleChannels = nil
        }
    }

    private func emptyExactOwnedParent(
        _ parentFD: Int32,
        _ expectedParent: S0HIdentity
    ) throws {
        guard try S0HFS.identity(fd: parentFD).matches(expectedParent),
              let parent = owned[expectedParent.namespaceStable],
              let originalChildren = parent.directoryChildren,
              try S0HFS.names(parentFD, maximum: 64, ledger: ledger)
                == Set(originalChildren.keys) else { throw S0HError.changed }

        for name in originalChildren.keys.sorted(by: {
            $0.lexicographicallyPrecedes($1)
        }) {
            guard let currentParent = owned[expectedParent.namespaceStable],
                  let currentChildren = currentParent.directoryChildren,
                  try S0HFS.names(parentFD, maximum: 64, ledger: ledger)
                    == Set(currentChildren.keys),
                  let childIdentity = currentChildren[name],
                  try S0HFS.identity(parent: parentFD, name: name)
                    .matches(childIdentity),
                  let child = owned[childIdentity.namespaceStable] else {
                throw S0HError.changed
            }
            if childIdentity.kind == .directory {
                let descriptor = try S0HFS.openDirectory(
                    parent: parentFD, name: name, ledger: ledger)
                try S0HFS.withDescriptor(descriptor) { childFD in
                    try emptyExactOwnedLeafParent(childFD, childIdentity)
                }
                guard try S0HFS.identity(fd: parentFD).matches(expectedParent),
                      try S0HFS.identity(parent: parentFD, name: name)
                        .matches(childIdentity),
                      S0HParentFixtureTeardownMutation.remove(
                        S0HParentFixtureTeardownMutation.mint(
                        parentFD: parentFD, name: name,
                        directory: true)) == 0 else {
                    throw S0HError.system(errno == 0 ? EIO : errno)
                }
            } else {
                try authenticateExactOwnedLeaf(
                    parentFD: parentFD, name: name,
                    identity: childIdentity, object: child)
                guard try S0HFS.identity(parent: parentFD, name: name)
                        .matches(childIdentity),
                      S0HParentFixtureTeardownMutation.remove(
                        S0HParentFixtureTeardownMutation.mint(
                        parentFD: parentFD, name: name,
                        directory: false)) == 0 else {
                    throw S0HError.system(errno == 0 ? EIO : errno)
                }
            }
            try S0HFS.sync(parentFD)
            unbindOwnedChild(parent: expectedParent, name: name)
        }
        guard try S0HFS.identity(fd: parentFD).matches(expectedParent),
              try S0HFS.names(parentFD, maximum: 64, ledger: ledger).isEmpty
                else { throw S0HError.changed }
    }

    private func emptyExactOwnedLeafParent(
        _ parentFD: Int32,
        _ expectedParent: S0HIdentity
    ) throws {
        guard try S0HFS.identity(fd: parentFD).matches(expectedParent),
              let parent = owned[expectedParent.namespaceStable],
              let originalChildren = parent.directoryChildren,
              try S0HFS.names(parentFD, maximum: 64, ledger: ledger)
                == Set(originalChildren.keys),
              originalChildren.values.allSatisfy({ $0.kind != .directory }) else {
            throw S0HError.changed
        }
        for name in originalChildren.keys.sorted(by: {
            $0.lexicographicallyPrecedes($1)
        }) {
            guard let currentParent = owned[expectedParent.namespaceStable],
                  let currentChildren = currentParent.directoryChildren,
                  try S0HFS.names(parentFD, maximum: 64, ledger: ledger)
                    == Set(currentChildren.keys),
                  let identity = currentChildren[name],
                  let object = owned[identity.namespaceStable] else {
                throw S0HError.changed
            }
            try authenticateExactOwnedLeaf(
                parentFD: parentFD, name: name,
                identity: identity, object: object)
            guard try S0HFS.identity(parent: parentFD, name: name)
                    .matches(identity),
                  S0HParentFixtureTeardownMutation.remove(
                    S0HParentFixtureTeardownMutation.mint(
                    parentFD: parentFD, name: name,
                    directory: false)) == 0 else {
                throw S0HError.system(errno == 0 ? EIO : errno)
            }
            try S0HFS.sync(parentFD)
            unbindOwnedChild(parent: expectedParent, name: name)
        }
        guard try S0HFS.names(parentFD, maximum: 64, ledger: ledger).isEmpty
                else { throw S0HError.changed }
    }

    private func authenticateExactOwnedLeaf(
        parentFD: Int32,
        name: Data,
        identity: S0HIdentity,
        object: S0HOwnedObject
    ) throws {
        guard try S0HFS.identity(parent: parentFD, name: name)
                .matches(identity) else { throw S0HError.changed }
        switch identity.kind {
        case .regular:
            guard let bytes = object.bytes,
                  try S0HFS.read(
                    parent: parentFD, name: name,
                    maximum: S0HLimits.logicalEnvelopeBytes,
                    ledger: ledger) == bytes else { throw S0HError.changed }
        case .symlink:
            guard try S0HFS.readlink(parent: parentFD, name: name)
                    == object.linkTarget else { throw S0HError.changed }
        case .directory, .other:
            throw S0HError.changed
        }
    }
}

private final class S0HLateLifecycleChannels: @unchecked Sendable {
    let eventPipe: S0HPipe
    let releasePipe: S0HPipe
    private let acknowledgeSuccessorRelease: Bool
    private let successorLock = NSLock()
    private var successorObserved = false
    private var successorReleased = false

    init(
        ledger: S0HResourceLedger,
        acknowledgeSuccessorRelease: Bool = false
    ) throws {
        self.acknowledgeSuccessorRelease = acknowledgeSuccessorRelease
        eventPipe = try S0HPipe(ledger: ledger, duplex: true)
        do {
            releasePipe = try S0HPipe(ledger: ledger, duplex: true)
        } catch {
            try eventPipe.closeReadAfterJoin()
            try eventPipe.closeWriteAfterJoin()
            throw error
        }
    }

    func registryStopBeforeFixedSuccessor() throws {
        try eventPipe.writeProtocolFailureBytes(Data("SUCCESSOR_GATE\n".utf8))
        guard try readBoundedLine(from: releasePipe.writeFD)
                == Data("SUCCESSOR_RELEASE".utf8) else {
            throw S0HError.noncanonical
        }
        if acknowledgeSuccessorRelease {
            try eventPipe.writeProtocolFailureBytes(
                Data("SUCCESSOR_RELEASE_CONSUMED\n".utf8))
        }
    }

    func controllerWaitForSuccessorObservation() throws {
        guard try readBoundedLine(from: eventPipe.readFD)
                == Data("SUCCESSOR_GATE".utf8) else {
            throw S0HError.noncanonical
        }
        try successorLock.withLock {
            guard !successorObserved else { throw S0HError.stale }
            successorObserved = true
        }
    }

    func controllerReleaseSuccessor() throws {
        try successorLock.withLock {
            guard successorObserved, !successorReleased else {
                throw S0HError.stale
            }
            successorReleased = true
        }
        try releasePipe.writeControllerProtocolFailureBytes(
            Data("SUCCESSOR_RELEASE\n".utf8))
        if acknowledgeSuccessorRelease {
            guard try readBoundedLine(from: eventPipe.readFD)
                    == Data("SUCCESSOR_RELEASE_CONSUMED".utf8) else {
                throw S0HError.noncanonical
            }
        }
    }

    func operationPublishAccessorBoundary(_ event: S0HEvent) throws {
        guard event == .accessorEntered
                || event == .accessorPrecommitValidated else {
            throw S0HError.policy
        }
        try releasePipe.writeControllerProtocolFailureBytes(
            Data((event.rawValue + "\n").utf8))
    }

    func operationPublishFoundationInvocationStarted() throws {
        try releasePipe.writeControllerProtocolFailureBytes(
            Data("FOUNDATION_INVOCATION_STARTED\n".utf8))
    }

    func controllerObserveFoundationInvocationStarted(
        timeout: TimeInterval = S0HLimits.childTimeout
    ) throws {
        guard try readBoundedLine(from: releasePipe.writeFD, timeout: timeout)
                == Data("FOUNDATION_INVOCATION_STARTED".utf8) else {
            throw S0HError.noncanonical
        }
    }

    func operationPublishRealCoordinatorAbortWaitReady() throws {
        try releasePipe.writeControllerProtocolFailureBytes(
            Data("REAL_COORDINATOR_ABORT_WAIT_READY\n".utf8))
    }

    func controllerObserveRealCoordinatorAbortWaitReady(
        timeout: TimeInterval = S0HLimits.childTimeout
    ) throws {
        guard try readBoundedLine(from: releasePipe.writeFD, timeout: timeout)
                == Data("REAL_COORDINATOR_ABORT_WAIT_READY".utf8) else {
            throw S0HError.noncanonical
        }
    }

    func operationPublishFoundationOuterReturned() throws {
        try releasePipe.writeControllerProtocolFailureBytes(
            Data("FOUNDATION_OUTER_RETURNED\n".utf8))
    }

    func controllerObserveFoundationAccessorOrOuterReturned(
        timeout: TimeInterval = S0HLimits.childTimeout
    ) throws -> Bool {
        let frame = try readBoundedLine(
            from: releasePipe.writeFD, timeout: timeout)
        if frame == Data(S0HEvent.accessorEntered.rawValue.utf8) {
            return true
        }
        guard frame == Data("FOUNDATION_OUTER_RETURNED".utf8) else {
            throw S0HError.noncanonical
        }
        return false
    }

    func controllerObserveFoundationOuterReturned(
        timeout: TimeInterval = S0HLimits.childTimeout
    ) throws {
        guard try readBoundedLine(from: releasePipe.writeFD, timeout: timeout)
                == Data("FOUNDATION_OUTER_RETURNED".utf8) else {
            throw S0HError.noncanonical
        }
    }

    func controllerAbortRealCoordinatorOwner() throws {
        try eventPipe.writeProtocolFailureBytes(
            Data("REAL_COORDINATOR_ABORT\n".utf8))
    }

    func operationWaitForRealCoordinatorAbort(
        timeout: TimeInterval = S0HLimits.childTimeout
    ) throws {
        guard try readBoundedLine(from: eventPipe.readFD, timeout: timeout)
                == Data("REAL_COORDINATOR_ABORT".utf8) else {
            throw S0HError.noncanonical
        }
    }

    func controllerObserveAccessorBoundary(_ event: S0HEvent) throws {
        guard event == .accessorEntered
                || event == .accessorPrecommitValidated,
              try readBoundedLine(from: releasePipe.writeFD)
                == Data(event.rawValue.utf8) else {
            throw S0HError.noncanonical
        }
    }

    func operationPublishAdmissionAttemptCompleted() throws {
        try releasePipe.writeControllerProtocolFailureBytes(
            Data("ADMISSION_ATTEMPT_COMPLETED\n".utf8))
    }

    func controllerObserveAdmissionAttemptCompleted() throws {
        guard try readBoundedLine(from: releasePipe.writeFD)
                == Data("ADMISSION_ATTEMPT_COMPLETED".utf8) else {
            throw S0HError.noncanonical
        }
    }

    func controllerObserveAdmissionAttemptAfterEntry() throws {
        var frame = try readBoundedLine(from: releasePipe.writeFD)
        if frame == Data(S0HEvent.accessorPrecommitValidated.rawValue.utf8) {
            frame = try readBoundedLine(from: releasePipe.writeFD)
        }
        guard frame == Data("ADMISSION_ATTEMPT_COMPLETED".utf8) else {
            throw S0HError.noncanonical
        }
    }

    func operationPublishAdmissionAccessorReady() throws {
        try releasePipe.writeControllerProtocolFailureBytes(
            Data("ADMISSION_ACCESSOR_READY\n".utf8))
    }

    func operationWaitForAdmissionReadyAcknowledgement() throws {
        let frame = try readBoundedLine(from: eventPipe.readFD)
        if frame == Data("REAL_COORDINATOR_ABORT".utf8) {
            throw S0HError.timeout
        }
        guard frame == Data("ADMISSION_READY_ACKNOWLEDGED".utf8) else {
            throw S0HError.noncanonical
        }
    }

    func controllerAcknowledgeAdmissionAccessorReady() throws {
        try eventPipe.writeProtocolFailureBytes(
            Data("ADMISSION_READY_ACKNOWLEDGED\n".utf8))
    }

    func operationPublishAdmissionAccessorEndedEarly() throws {
        try releasePipe.writeControllerProtocolFailureBytes(
            Data("ADMISSION_ACCESSOR_ENDED_EARLY\n".utf8))
    }

    func controllerObserveAdmissionAccessorReadyAfterEntry(
        timeout: TimeInterval = S0HLimits.childTimeout
    ) throws -> Bool {
        var frame = try readBoundedLine(
            from: releasePipe.writeFD, timeout: timeout)
        if frame == Data("ADMISSION_ACCESSOR_ENDED_EARLY".utf8) {
            return false
        }
        guard frame
                == Data(S0HEvent.accessorPrecommitValidated.rawValue.utf8) else {
            throw S0HError.noncanonical
        }
            frame = try readBoundedLine(
                from: releasePipe.writeFD, timeout: timeout)
        if frame == Data("ADMISSION_ACCESSOR_ENDED_EARLY".utf8) {
            return false
        }
        guard frame == Data("ADMISSION_ACCESSOR_READY".utf8) else {
            throw S0HError.noncanonical
        }
        return true
    }

    func operationWaitForAccessorRelease() throws {
        let frame = try readBoundedLine(from: eventPipe.readFD)
        if frame == Data("REAL_COORDINATOR_ABORT".utf8) {
            throw S0HError.timeout
        }
        guard frame == Data("ACCESSOR_RELEASE".utf8) else {
            throw S0HError.noncanonical
        }
    }

    func controllerReleaseAccessor() throws {
        try eventPipe.writeProtocolFailureBytes(
            Data("ACCESSOR_RELEASE\n".utf8))
    }

    func operationPublishInternalContenderCompletion(cancel: Bool) throws {
        let frame = cancel
            ? Data("CANCEL_CONTENDER_RETURNED\n".utf8)
            : Data("COMMIT_CONTENDER_RETURNED\n".utf8)
        try eventPipe.writeProtocolFailureBytes(frame)
    }

    func operationObserveInternalContenderCompletion(cancel: Bool) throws
        -> Bool {
        let expected = cancel
            ? Data("CANCEL_CONTENDER_RETURNED".utf8)
            : Data("COMMIT_CONTENDER_RETURNED".utf8)
        let first = try readBoundedLine(from: eventPipe.readFD)
        if first == expected { return false }
        guard try readBoundedLine(from: eventPipe.readFD) == expected else {
            throw S0HError.noncanonical
        }
        return true
    }

    func operationPublishBarrierContenderCompletion(cancel: Bool) throws {
        let frame = cancel
            ? Data("BARRIER_CANCEL_CONTENDER_RETURNED\n".utf8)
            : Data("BARRIER_COMMIT_CONTENDER_RETURNED\n".utf8)
        try releasePipe.writeControllerProtocolFailureBytes(frame)
    }

    func operationObserveBarrierContenderCompletion(cancel: Bool) throws {
        let expected = cancel
            ? Data("BARRIER_CANCEL_CONTENDER_RETURNED".utf8)
            : Data("BARRIER_COMMIT_CONTENDER_RETURNED".utf8)
        guard try readBoundedLine(from: releasePipe.writeFD) == expected else {
            throw S0HError.noncanonical
        }
    }

    func operationPublishCombinedContendersCompleted() throws {
        try releasePipe.writeControllerProtocolFailureBytes(
            Data("COMBINED_CONTENDERS_RETURNED\n".utf8))
    }

    func operationObserveCombinedContendersCompleted() throws {
        let expected = Data("COMBINED_CONTENDERS_RETURNED".utf8)
        guard try readBoundedLine(from: releasePipe.writeFD) == expected else {
            throw S0HError.noncanonical
        }
    }

    func operationPublishAdmissionAccessorCompleted() throws {
        try releasePipe.writeControllerProtocolFailureBytes(
            Data("ADMISSION_ACCESSOR_COMPLETED\n".utf8))
    }

    func controllerObserveAdmissionAccessorCompleted(
        timeout: TimeInterval = S0HLimits.childTimeout
    ) throws {
        guard try readBoundedLine(
                from: releasePipe.writeFD, timeout: timeout)
                == Data("ADMISSION_ACCESSOR_COMPLETED".utf8) else {
            throw S0HError.noncanonical
        }
    }

    func closeAdmissionChannelsAfterOwnerJoin() throws {
        var firstError: Error?
        do { try eventPipe.closeWriteAfterJoin() }
        catch { firstError = error }
        if firstError == nil {
            var byte: UInt8 = 0
            if Darwin.read(eventPipe.readFD, &byte, 1) != 0 {
                firstError = S0HError.noncanonical
            }
        }
        do { try eventPipe.closeReadAfterJoin() }
        catch { if firstError == nil { firstError = error } }
        do { try releasePipe.closeReadAfterJoin() }
        catch { if firstError == nil { firstError = error } }
        if firstError == nil {
            var byte: UInt8 = 0
            if Darwin.read(releasePipe.writeFD, &byte, 1) != 0 {
                firstError = S0HError.noncanonical
            }
        }
        do { try releasePipe.closeWriteAfterJoin() }
        catch { if firstError == nil { firstError = error } }
        if let firstError { throw firstError }
    }

    func closeAdmissionChannelsAfterRetainedOwnerJoin() throws {
        var firstError: Error?
        do { try eventPipe.closeWriteAfterJoin() }
        catch { firstError = error }
        do { try drainBoundedToEOF(from: eventPipe.readFD) }
        catch { if firstError == nil { firstError = error } }
        do { try eventPipe.closeReadAfterJoin() }
        catch { if firstError == nil { firstError = error } }
        do { try releasePipe.closeReadAfterJoin() }
        catch { if firstError == nil { firstError = error } }
        do { try drainBoundedToEOF(from: releasePipe.writeFD) }
        catch { if firstError == nil { firstError = error } }
        do { try releasePipe.closeWriteAfterJoin() }
        catch { if firstError == nil { firstError = error } }
        if let firstError { throw firstError }
    }

    private func drainBoundedToEOF(from fd: Int32) throws {
        let maximum = S0HLimits.eventBytes * 16
        var total = 0
        var buffer = [UInt8](repeating: 0, count: 256)
        while total <= maximum {
            var descriptor = pollfd(
                fd: fd, events: Int16(POLLIN | POLLHUP), revents: 0)
            let milliseconds = Int32(S0HLimits.terminationGrace * 1_000)
            let pollResult = Darwin.poll(&descriptor, 1, milliseconds)
            if pollResult < 0, errno == EINTR { continue }
            guard pollResult > 0,
                  descriptor.revents & Int16(POLLIN | POLLHUP) != 0,
                  descriptor.revents & Int16(POLLNVAL) == 0 else {
                throw pollResult == 0 ? S0HError.timeout : S0HError.childFailed
            }
            let count = Darwin.read(fd, &buffer, buffer.count)
            if count < 0, errno == EINTR { continue }
            guard count >= 0 else { throw S0HError.system(errno) }
            if count == 0 { return }
            total += count
        }
        throw S0HError.oversized
    }

    private func readBoundedLine(
        from fd: Int32,
        timeout: TimeInterval = S0HLimits.childTimeout
    ) throws -> Data {
        let deadline = DispatchTime.now().uptimeNanoseconds
            &+ UInt64(max(0, timeout) * 1_000_000_000)
        var bytes = Data()
        while bytes.count <= S0HLimits.eventBytes {
            let now = DispatchTime.now().uptimeNanoseconds
            guard now < deadline else { throw S0HError.timeout }
            var descriptor = pollfd(
                fd: fd, events: Int16(POLLIN | POLLHUP), revents: 0)
            let remaining = deadline - now
            let milliseconds = Int32(min(
                (remaining + 999_999) / 1_000_000,
                UInt64(Int32.max)))
            let result = Darwin.poll(&descriptor, 1, milliseconds)
            if result < 0, errno == EINTR { continue }
            guard result > 0,
                  descriptor.revents & Int16(POLLIN) != 0,
                  descriptor.revents & Int16(POLLNVAL) == 0 else {
                throw result == 0 ? S0HError.timeout : S0HError.childFailed
            }
            var byte: UInt8 = 0
            let count = Darwin.read(fd, &byte, 1)
            if count < 0, errno == EINTR { continue }
            guard count == 1 else { throw S0HError.childFailed }
            if byte == 10 { return bytes }
            bytes.append(byte)
        }
        throw S0HError.oversized
    }
}

private final class S0HLateRaceHarness {
    private unowned let fixture: S0HStageReadyFixture
    private let preparedLifecycleChannels: S0HLateLifecycleChannels?
    init(
        fixture: S0HStageReadyFixture,
        preparedLifecycleChannels: S0HLateLifecycleChannels? = nil
    ) {
        self.fixture = fixture
        self.preparedLifecycleChannels = preparedLifecycleChannels
    }
    func run() throws {
        if preparedLifecycleChannels == nil {
            try fixture.finishStageReadyPhaseForOperation()
            fixture.ledger.enter(.adversaryPrelaunch)
        }
        guard fixture.scenario.endpoint != .none else { throw S0HError.policy }
        let lifecycleChannels: S0HLateLifecycleChannels
        if let preparedLifecycleChannels {
            lifecycleChannels = preparedLifecycleChannels
        } else {
            lifecycleChannels = try S0HLateLifecycleChannels(
                ledger: fixture.ledger)
            try fixture.audit.attachLiveBarrierToBorrowedChannelIfInstalled(
                eventPipe: lifecycleChannels.eventPipe,
                commandPipe: lifecycleChannels.releasePipe)
        }
        let eventPipe = lifecycleChannels.eventPipe
        let releasePipe = lifecycleChannels.releasePipe
        try fixture.installBorrowedOperationLifecycleChannels(
            lifecycleChannels)
        try fixture.prepareRegistryOwnedSuccessorGate()
        let control = try fixture.createLateLaunchControl(
            eventWriteFD: eventPipe.writeFD, releaseReadFD: releasePipe.readFD)
        let package = try S0HSpawnPackage(
            entry: .adversary, fixture: fixture,
            environment: control.environment,
            inherited: [
                (fixture.sourceParentFD, 200, .transactionFD),
                (eventPipe.writeFD, 248, .harnessFD),
                (releasePipe.readFD, 249, .harnessFD),
                (fixture.replacementFD, 250, .transactionFD),
                (fixture.adversaryFD, 264, .transactionFD),
            ],
            launchIdentity: nil)
        let child = try S0HSpawn.launch(package: package, fixture: fixture)
        let events = S0HEventChannel(fd: eventPipe.readFD, mode: .adversary)
        let domain = S0HCallbackDomain(ledger: fixture.ledger, registry: fixture.registry)
        let adapter = S0HInjectedCoordinatorAdapter(fixture: fixture, domain: domain)
        let accessorError = S0HResultBox<Error>()
        var outer: S0HTaskHandle?
        var childWasJoined = false
        var releaseIssued = false
        var followupReleaseIssued = false
        var substitutionObserved = false
        var successorGateObserved = false
        var successorGateReleased = false
        var firstError: Error?

        do {
            guard try events.read() == .adversaryReady else { throw S0HError.childFailed }
            if fixture.audit.event(.adversaryReady) {
                throw S0HError.noncanonical
            }
            outer = try adapter.coordinate {
                let publishAttemptCompletion = self.fixture.audit
                    .liveBarrierTargetsBeforeRegistryGate
                defer {
                    if publishAttemptCompletion {
                        do {
                            try lifecycleChannels
                                .operationPublishAdmissionAttemptCompleted()
                        } catch {
                            accessorError.store(error)
                            self.fixture.registry.submit(.pipeFailed)
                        }
                    }
                }
                defer {
                    if self.fixture.audit.event(.accessorReturned) {
                        accessorError.store(S0HError.noncanonical)
                    }
                    self.fixture.noteAccessorReturned()
                }
                do {
                    let stoppedAtEntry = self.fixture.audit
                        .event(.accessorEntered)
                    try lifecycleChannels.operationPublishAccessorBoundary(
                        .accessorEntered)
                    if stoppedAtEntry { throw S0HError.noncanonical }
                    try self.fixture.finalPrecommitValidation()
                    let stoppedAtPrecommit = self.fixture.audit
                        .event(.accessorPrecommitValidated)
                    try lifecycleChannels.operationPublishAccessorBoundary(
                        .accessorPrecommitValidated)
                    if stoppedAtPrecommit {
                        throw S0HError.noncanonical
                    }
                    let admitted = try self.fixture.commitCurrentAdmission()
                    guard admitted == .commitWonRiskLatched(1) else { throw S0HError.policy }
                } catch {
                    accessorError.store(error)
                    self.fixture.registry.submit(.protocolFailed)
                }
            }
            try lifecycleChannels.controllerObserveAccessorBoundary(
                .accessorEntered)
            if fixture.audit.liveBarrierTargetsBeforeRegistryGate {
                try lifecycleChannels
                    .controllerObserveAdmissionAttemptAfterEntry()
                if let error = accessorError.value { throw error }
            } else {
                try lifecycleChannels.controllerObserveAccessorBoundary(
                    .accessorPrecommitValidated)
                if let error = accessorError.value { throw error }
                try fixture.controllerWaitForRegistryRiskLatch()
                successorGateObserved = true
            }

            try releasePipe.writeRelease()
            releaseIssued = true
            fixture.registry.submit(.adversaryReleased)
            guard try events.read() == .substitutionReturned else {
                throw S0HError.childFailed
            }
            substitutionObserved = true
            if fixture.audit.event(.substitutionReturned) {
                throw S0HError.noncanonical
            }
            try releasePipe.writeFollowupRelease()
            followupReleaseIssued = true
            guard try events.read() == .childDone else { throw S0HError.childFailed }
            if fixture.audit.event(.childDone) {
                throw S0HError.noncanonical
            }
            try events.requireComplete()
            let exit = try child.join()
            childWasJoined = true
            guard exit.exited, exit.status == 0 else { throw S0HError.childFailed }
            fixture.noteContenderTasksJoined()

            fixture.audit.adversaryExchanged()
            try fixture.controllerReleaseRegistrySuccessor()
            successorGateReleased = true

            try outer?.join()
            try fixture.closeRegistrySuccessorGateAfterCommitJoin()
            try domain.closeAdmissionAndJoinCallbacks()
            if fixture.noteCallbackDomainQuiescent() {
                throw S0HError.noncanonical
            }
            if let error = accessorError.value { throw error }
            guard fixture.registry.terminal
                    == .postMutationUncertain(.lateNamespaceSubstitution) else {
                throw S0HError.changed
            }
            if fixture.audit.event(.uncertaintyRetained) {
                throw S0HError.noncanonical
            }
            // Parent originals and the spawn-time fixed duplicates are retained
            // through the exact child and registry/callback joins. EOF is
            // checked only after every possible writer has quiesced.
            try eventPipe.closeWriteAfterJoin()
            try releasePipe.closeReadAfterJoin()
            try releasePipe.closeWriteAfterJoin()
            try events.requireEOF()
            try eventPipe.closeReadAfterJoin()
            try fixture.removeBorrowedOperationLifecycleChannels(
                lifecycleChannels)
        } catch {
            firstError = error
            if !releaseIssued || !followupReleaseIssued {
                do {
                    // The child is blocked on this exact registered lifecycle
                    // channel. A non-release frame makes that same read fail
                    // closed and lets the exact PID reach its join funnel
                    // without waiting for the child timeout.
                    try releasePipe.writeProtocolFailureBytes(Data([0]))
                    if !releaseIssued {
                        releaseIssued = true
                    } else {
                        followupReleaseIssued = true
                    }
                } catch {
                    fixture.registry.submit(.pipeFailed)
                    if firstError == nil { firstError = error }
                }
                fixture.registry.submit(.protocolFailed)
            }
            if !childWasJoined {
                do { _ = try child.join(); childWasJoined = true }
                catch {
                    // A nonzero child after consuming the injected protocol
                    // fault is nevertheless reaped and package-close joined;
                    // only a missing wait receipt is a join failure.
                    if child.waitReceipt == nil {
                        fixture.registry.submit(.childJoinFailed)
                    } else {
                        childWasJoined = true
                    }
                    if firstError == nil { firstError = error }
                }
            }
            if substitutionObserved, !successorGateReleased {
                fixture.noteAdversaryPlacementForTeardown()
            }
            if successorGateObserved, !successorGateReleased {
                do {
                    try fixture.controllerReleaseRegistrySuccessor()
                    successorGateReleased = true
                } catch {
                    fixture.registry.submit(.protocolFailed)
                    if firstError == nil { firstError = error }
                }
            }
            do { try outer?.join() }
            catch {
                fixture.registry.submit(.taskJoinFailed)
                if firstError == nil { firstError = error }
            }
            do { try domain.closeAdmissionAndJoinCallbacks() }
            catch {
                fixture.registry.submit(.callbackJoinFailed)
                if firstError == nil { firstError = error }
            }
            do { try eventPipe.closeWriteAfterJoin() }
            catch {
                fixture.registry.submit(.descriptorFailed)
                if firstError == nil { firstError = error }
            }
            do { try releasePipe.closeReadAfterJoin() }
            catch {
                fixture.registry.submit(.descriptorFailed)
                if firstError == nil { firstError = error }
            }
            do { try releasePipe.closeWriteAfterJoin() }
            catch {
                fixture.registry.submit(.descriptorFailed)
                if firstError == nil { firstError = error }
            }
            do { try events.requireEOF() }
            catch {
                fixture.registry.submit(.pipeFailed)
                if firstError == nil { firstError = error }
            }
            do { try eventPipe.closeReadAfterJoin() }
            catch {
                fixture.registry.submit(.descriptorFailed)
                if firstError == nil { firstError = error }
            }
            do {
                try fixture.removeBorrowedOperationLifecycleChannels(
                    lifecycleChannels)
            } catch {
                fixture.registry.submit(.protocolFailed)
                if firstError == nil { firstError = error }
            }
        }
        if let firstError { throw firstError }
    }
}
