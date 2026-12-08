import CryptoKit
import Darwin
import Foundation
import XCTest

final class SourceSaveImmutableRecoveryTests: XCTestCase {
    // S0f is disposable, synthetic, test-only process-exit evidence. It does not
    // select a production primitive or claim repair, power-loss durability,
    // signed-sandbox authority, hostile-writer CAS, or metadata preservation.

    func testFreshProcessesReadImmutableCreationAndUnverifiedUncertaintyWithoutRepair() throws {
        for boundary in [
            S0FCreationBoundary.locatorParentSyncReturned,
            .intentParentSyncReturned,
            .stageReadyParentSyncReturned,
            .postExchangeUnverifiedObserved,
        ] {
            try runCreationBoundary(boundary)
        }
    }

    func testEveryVerifiedCleanupMutationAndSyncPrefixClassifiesAndResumesExactly() throws {
        for prefix in 0...8 {
            for subBoundary in S0FCleanupSubBoundary.allCases where prefix != 0 || subBoundary == .beforeMutation {
                let fixture = try S0FFixture()
                addTeardownBlock { try fixture.cleanupIfNeeded() }
                try fixture.prepareVerifiedState()
                try fixture.stopCleanup(at: prefix, subBoundary: subBoundary)
                let classification = try fixture.classify()
                let completedPrefix = subBoundary == .beforeMutation ? max(0, prefix - 1) : prefix
                XCTAssertEqual(classification,
                               completedPrefix == 0 ? .verifiedNeedsDurableResync : .cleanupPrefix(completedPrefix))
                let runner = S0FChildRunner(testCase: self, fixture: fixture)
                let reader = try runner.run(role: .reader,
                                            checkpoint: .cleanup(prefix: UInt64(prefix), subBoundary: subBoundary))
                XCTAssertEqual(reader.terminationStatus, 0)
                XCTAssertEqual(reader.constantLines, ["S0F_CLEANUP_PREFIX_RETAINED"])
                let resumer = try runner.run(role: .cleanupResumer,
                                             checkpoint: .cleanup(prefix: UInt64(prefix), subBoundary: subBoundary))
                XCTAssertEqual(resumer.terminationStatus, 0)
                XCTAssertEqual(resumer.constantLines, [S0FOutcome.cleanupComplete])
                XCTAssertEqual(try fixture.classify(), .available)
                try fixture.cleanupIfNeeded()
            }
        }
        for subBoundary in [S0FCleanupSubBoundary.mutationReturned, .parentSyncReturned] {
            let fixture = try S0FFixture()
            addTeardownBlock { try fixture.cleanupIfNeeded() }
            try fixture.prepareVerifiedState()
            try fixture.stopCleanup(at: 10, subBoundary: subBoundary)
            XCTAssertEqual(try fixture.classify(), .available)
            let reader = try S0FChildRunner(testCase: self, fixture: fixture)
                .run(role: .reader, checkpoint: .cleanup(prefix: 10, subBoundary: subBoundary))
            XCTAssertEqual(reader.terminationStatus, 0)
            XCTAssertEqual(reader.constantLines, ["S0F_AVAILABLE"])
            let reacquire = try S0FContentionHarness(fixture: fixture, testCase: self).run()
            XCTAssertEqual(reacquire.winner, S0FOutcome.slotCreatedLockHeld)
            XCTAssertEqual(reacquire.simultaneousLoser, S0FOutcome.lockBusy)
            XCTAssertEqual(reacquire.laterHolder, S0FOutcome.slotBlocked)
            try fixture.cleanupIfNeeded()
        }
        let fixture = try S0FFixture()
        addTeardownBlock { try fixture.cleanupIfNeeded() }
        try fixture.prepareVerifiedState()
        try fixture.stopCleanup(at: 10, subBoundary: .beforeMutation)
        XCTAssertEqual(try fixture.classify(), .partialSlotRetained)
        let reader = try S0FChildRunner(testCase: self, fixture: fixture)
            .run(role: .reader, checkpoint: .cleanup(prefix: 10, subBoundary: .beforeMutation))
        XCTAssertEqual(reader.terminationStatus, 0)
        XCTAssertEqual(reader.constantLines, ["S0F_PARTIAL_SLOT_RETAINED"])
        try fixture.cleanupIfNeeded()
    }

    func testVerifiedRemovalLastLeavesInterruptedEmptySlotBlocked() throws {
        do {
            let fixture = try S0FFixture()
            addTeardownBlock { try fixture.cleanupIfNeeded() }
            try fixture.prepareVerifiedState()
            try fixture.stopCleanup(at: 9, subBoundary: .beforeMutation)
            XCTAssertEqual(try fixture.classify(), .cleanupPrefix(8))
            let runner = S0FChildRunner(testCase: self, fixture: fixture)
            let reader = try runner.run(role: .reader,
                                        checkpoint: .cleanup(prefix: 9, subBoundary: .beforeMutation))
            XCTAssertEqual(reader.constantLines, ["S0F_CLEANUP_PREFIX_RETAINED"])
            let resumer = try runner.run(role: .cleanupResumer,
                                         checkpoint: .cleanup(prefix: 9, subBoundary: .beforeMutation))
            XCTAssertEqual(resumer.constantLines, [S0FOutcome.cleanupComplete])
            XCTAssertEqual(try fixture.classify(), .available)
            try fixture.cleanupIfNeeded()
        }
        for subBoundary in [S0FCleanupSubBoundary.mutationReturned, .parentSyncReturned] {
            let fixture = try S0FFixture()
            addTeardownBlock { try fixture.cleanupIfNeeded() }
            try fixture.prepareVerifiedState()
            try fixture.stopCleanup(at: 9, subBoundary: subBoundary)
            XCTAssertEqual(try fixture.classify(), .partialSlotRetained)
            let reader = try S0FChildRunner(testCase: self, fixture: fixture)
                .run(role: .reader, checkpoint: .cleanup(prefix: 9, subBoundary: subBoundary))
            XCTAssertEqual(reader.terminationStatus, 0)
            XCTAssertEqual(reader.constantLines, ["S0F_PARTIAL_SLOT_RETAINED"])
            XCTAssertThrowsError(try fixture.resumeVerifiedCleanup()) { error in
                XCTAssertEqual(error as? S0FError, .verifiedMissing)
            }
            XCTAssertEqual(try fixture.classify(), .partialSlotRetained)
            try fixture.cleanupIfNeeded()
        }
    }

    func testPartialCorruptUnknownMixedAndOutOfOrderStatesRemainByteExactAndBlocked() throws {
        try exerciseRecordWireCorruptionMatrix()
        for mutation in S0FCorruptRecordCase.allCases {
            try XCTContext.runActivity(named: mutation.rawValue) { _ in
                let fixture = try S0FFixture()
                addTeardownBlock { try fixture.cleanupIfNeeded() }
                try fixture.prepareStageReadyState()
                let before = try fixture.snapshot()
                try fixture.installCorruptCase(mutation)
                let changed = try fixture.snapshot()
                XCTAssertTrue(try fixture.classify().isRetainedBlock)
                let child = try S0FChildRunner(testCase: self, fixture: fixture)
                    .run(role: .reader, checkpoint: .creation(.stageReadyParentSyncReturned))
                XCTAssertNotEqual(child.terminationStatus, 0)
                XCTAssertFalse(child.overflow)
                XCTAssertEqual(try fixture.snapshot(), changed)
                XCTAssertEqual(changed.sourceBytes, before.sourceBytes)
                XCTAssertEqual(changed.sentinelBytes, before.sentinelBytes)
                try fixture.cleanupIfNeeded()
            }
        }
        for removal in S0FOutOfOrderRemoval.allCases {
            let fixture = try S0FFixture()
            addTeardownBlock { try fixture.cleanupIfNeeded() }
            try fixture.prepareVerifiedState()
            let before = try fixture.snapshot()
            try fixture.installOutOfOrderRemoval(removal)
            let changed = try fixture.snapshot()
            XCTAssertTrue(try fixture.classify().isRetainedBlock)
            let child = try S0FChildRunner(testCase: self, fixture: fixture)
                .run(role: .reader, checkpoint: .cleanup(prefix: 0, subBoundary: .beforeMutation))
            XCTAssertNotEqual(child.terminationStatus, 0)
            XCTAssertFalse(child.overflow)
            XCTAssertEqual(try fixture.snapshot(), changed)
            XCTAssertEqual(changed.sourceBytes, before.sourceBytes)
            XCTAssertEqual(changed.sentinelBytes, before.sentinelBytes)
            try fixture.cleanupIfNeeded()
        }

        let activeNames = [S0FNames.baseline, S0FNames.proposal, S0FNames.metadata,
                           S0FNames.intent, S0FNames.stageReady, S0FNames.verified]
        let fullMask = UInt64((1 << activeNames.count) - 1)
        let legalActiveSuffixMasks: Set<UInt64> = [
            0b11_1111, 0b11_1110, 0b11_1100, 0b11_1000,
            0b11_0000, 0b10_0000, 0,
        ]
        for replacementPrefix in 0...3 {
            let legalMasks = replacementPrefix == 3
                ? legalActiveSuffixMasks : Set([fullMask])
            for mask in UInt64(0)..<UInt64(1 << activeNames.count)
                where !legalMasks.contains(mask) {
                try XCTContext.runActivity(
                    named: "invalid-cross-namespace-p\(replacementPrefix)-mask-\(mask)"
                ) { _ in
                    let fixture = try S0FFixture()
                    addTeardownBlock { try fixture.cleanupIfNeeded() }
                    try fixture.prepareVerifiedState()
                    if replacementPrefix > 0 {
                        try fixture.stopCleanup(
                            at: replacementPrefix,
                            subBoundary: .parentSyncReturned
                        )
                    }
                    try fixture.installActiveNameMask(
                        mask,
                        orderedNames: activeNames
                    )
                    let changed = try fixture.snapshot()
                    XCTAssertTrue(try fixture.classify().isRetainedBlock)
                    let child = try S0FChildRunner(
                        testCase: self,
                        fixture: fixture
                    ).run(
                        role: .reader,
                        checkpoint: .cleanup(
                            prefix: UInt64(replacementPrefix + 1),
                            subBoundary: .beforeMutation
                        )
                    )
                    XCTAssertNotEqual(child.terminationStatus, 0)
                    XCTAssertFalse(child.overflow)
                    XCTAssertTrue(child.constantLines.isEmpty)
                    XCTAssertEqual(try fixture.snapshot(), changed)
                    try fixture.cleanupIfNeeded()
                }
            }
        }
        for mask in UInt64(0)..<UInt64(1 << activeNames.count) {
            try XCTContext.runActivity(
                named: "invalid-cross-namespace-stage-only-mask-\(mask)"
            ) { _ in
                let fixture = try S0FFixture()
                addTeardownBlock { try fixture.cleanupIfNeeded() }
                try fixture.prepareVerifiedState()
                try fixture.installOutOfOrderRemoval(.locator)
                try fixture.installActiveNameMask(
                    mask,
                    orderedNames: activeNames
                )
                let changed = try fixture.snapshot()
                XCTAssertTrue(try fixture.classify().isRetainedBlock)
                let child = try S0FChildRunner(
                    testCase: self,
                    fixture: fixture
                ).run(
                    role: .reader,
                    checkpoint: .cleanup(
                        prefix: 1,
                        subBoundary: .beforeMutation
                    )
                )
                XCTAssertNotEqual(child.terminationStatus, 0)
                XCTAssertFalse(child.overflow)
                XCTAssertTrue(child.constantLines.isEmpty)
                XCTAssertEqual(try fixture.snapshot(), changed)
                try fixture.cleanupIfNeeded()
            }
        }

        let empty = try S0FFixture()
        addTeardownBlock { try empty.cleanupIfNeeded() }
        try empty.installEmptyActiveState()
        XCTAssertEqual(try empty.classify(), .partialSlotRetained)
        let emptySnapshot = try empty.snapshot()
        let reader = try S0FChildRunner(testCase: self, fixture: empty)
            .run(role: .reader, checkpoint: .cleanup(prefix: 10, subBoundary: .beforeMutation))
        XCTAssertEqual(reader.terminationStatus, 0)
        XCTAssertEqual(reader.constantLines, ["S0F_PARTIAL_SLOT_RETAINED"])
        XCTAssertEqual(try empty.snapshot(), emptySnapshot)
        try empty.cleanupIfNeeded()
    }

    func testLocatorIdentityMarkerAndNameSetMismatchesRemainBlockedWithoutSourceMutation() throws {
        for mismatch in S0FLocatorMismatch.allCases {
            let fixture = try S0FFixture()
            addTeardownBlock { try fixture.cleanupIfNeeded() }
            if mismatch.requiresStageReady { try fixture.prepareStageReadyState() }
            else { try fixture.prepareIntentState() }
            let before = try fixture.snapshot()
            try fixture.installLocatorMismatch(mismatch)
            let changed = try fixture.snapshot()
            XCTAssertTrue(try fixture.classify().isRetainedBlock)
            let child = try S0FChildRunner(testCase: self, fixture: fixture)
                .run(role: .reader, checkpoint: mismatch.requiresStageReady
                     ? .creation(.stageReadyParentSyncReturned)
                     : .creation(.intentParentSyncReturned))
            let diagnostic = "mismatch=\(String(describing: mismatch)) " +
                "reason=\(child.terminationReason) status=\(child.terminationStatus) " +
                "constantLines=\(child.constantLines)"
            XCTAssertNotEqual(child.terminationStatus, 0, diagnostic)
            XCTAssertFalse(child.overflow, diagnostic)
            XCTAssertEqual(try fixture.snapshot(), changed, diagnostic)
            XCTAssertEqual(changed.sourceBytes, before.sourceBytes, diagnostic)
            XCTAssertEqual(changed.sentinelBytes, before.sentinelBytes, diagnostic)
            try fixture.cleanupIfNeeded()
        }
    }

    func testFilesystemPreflightRequiresLocalAPFSBeforeTransactionMutation() throws {
        let fixture = try S0FFixture(createTransactionState: false)
        addTeardownBlock { try fixture.cleanupIfNeeded() }
        do {
            try fixture.requireLocalAPFS()
        } catch S0FError.unsupportedVolume {
            XCTAssertEqual(try fixture.recoveryRootNames(), Set([S0FNames.lock]))
            throw XCTSkip("S0f immutable recovery evidence requires a local APFS fixture")
        }
        XCTAssertEqual(try fixture.recoveryRootNames(), Set([S0FNames.lock]))
        try fixture.cleanupIfNeeded()
    }

    func testAvailableAcquireRejectsUnknownRecoveryRootEntriesBeforeAndAfterSync() throws {
        XCTAssertTrue(s0fShouldIgnoreDirectoryName(Data(".".utf8)))
        XCTAssertTrue(s0fShouldIgnoreDirectoryName(Data("..".utf8)))
        XCTAssertFalse(s0fShouldIgnoreDirectoryName(Data("...".utf8)))
        XCTAssertFalse(s0fShouldIgnoreDirectoryName(Data([0xFF])))
        XCTAssertFalse(s0fShouldIgnoreDirectoryName(Data("．".utf8)))
        for timing in S0FUnknownInsertionTiming.allCases {
            let fixture = try S0FFixture(createTransactionState: false)
            addTeardownBlock { try fixture.cleanupIfNeeded() }
            try fixture.createOwnedUnknownRecoveryEntry(timing == .beforeFirstEnumeration)
            XCTAssertThrowsError(try fixture.acquireSlot(afterRootSync: {
                if timing == .afterRootSync { try fixture.createOwnedUnknownRecoveryEntry(true) }
            })) { error in
                XCTAssertEqual(error as? S0FError, .unknownEntry)
            }
            XCTAssertNil(try fixture.object(at: fixture.recoveryFD, name: S0FNames.active))
            XCTAssertTrue(try fixture.recoveryRootNames().contains(S0FNames.unknown))
            try fixture.cleanupIfNeeded()
        }
    }

    func testSimultaneousLoserGetsEWOULDBLOCKWhileWinnerHoldsThenLaterHolderSeesBlocked() throws {
        let fixture = try S0FFixture(createTransactionState: false)
        addTeardownBlock { try fixture.cleanupIfNeeded() }
        try fixture.requireLocalAPFSOrSkip()
        let result = try S0FContentionHarness(fixture: fixture, testCase: self).run()
        XCTAssertEqual(result.winner, S0FOutcome.slotCreatedLockHeld)
        XCTAssertEqual(result.simultaneousLoser, S0FOutcome.lockBusy)
        XCTAssertEqual(result.laterHolder, S0FOutcome.slotBlocked)
        let active = try XCTUnwrap(fixture.object(at: fixture.recoveryFD, name: S0FNames.active))
        XCTAssertEqual(active.identity.kind, .directory)
        XCTAssertEqual(active.identity.owner, UInt64(geteuid()))
        XCTAssertEqual(active.identity.permissions, 0o700)
        try fixture.cleanupIfNeeded()
    }

    func testTrustedSelectionExactSchemaCorruptionAndMismatchRemainInert() throws {
        for corruption in S0FSelectionCorruption.allCases {
            let fixture = try S0FFixture()
            addTeardownBlock { try fixture.cleanupIfNeeded() }
            if corruption.requiresIntentObservation { try fixture.prepareIntentState() }
            else { try fixture.createLocator() }
            let valid = try fixture.selectionBytes()
            let before = try fixture.snapshot()
            let bytes = try corruption.apply(to: valid)
            if corruption.isWireCorruption {
                XCTAssertThrowsError(try S0FWire.decode(S0FTrustedSelectionV1.self, from: bytes, cap: S0FLimits.recordBytes))
            } else {
                XCTAssertNoThrow(try S0FWire.decode(S0FTrustedSelectionV1.self, from: bytes, cap: S0FLimits.recordBytes))
            }
            try fixture.installAuthenticatedSelectionBytes(bytes)
            let child = try S0FChildRunner(testCase: self, fixture: fixture)
                .run(role: .reader, checkpoint: corruption.requiresIntentObservation
                     ? .creation(.intentParentSyncReturned)
                     : .creation(.locatorWriteReturned))
            XCTAssertNotEqual(child.terminationStatus, 0)
            XCTAssertFalse(child.overflow)
            let after = try fixture.snapshot()
            XCTAssertEqual(after, before)
            try fixture.cleanupIfNeeded()
        }
        let schemaFixture = try S0FFixture()
        addTeardownBlock { try schemaFixture.cleanupIfNeeded() }
        try schemaFixture.createLocator()
        let validSelection = try schemaFixture.selectionBytes()
        let unchangedSelectionState = try schemaFixture.snapshot()
        for (label, bytes) in try s0fSelectionSchemaMutations(validSelection) {
            try XCTContext.runActivity(named: "selection-schema-\(label)") { _ in
                XCTAssertThrowsError(try S0FWire.decode(S0FTrustedSelectionV1.self,
                                                        from: bytes,
                                                        cap: S0FLimits.recordBytes))
                try schemaFixture.installAuthenticatedSelectionBytes(bytes)
                let child = try S0FChildRunner(testCase: self, fixture: schemaFixture)
                    .run(role: .reader, checkpoint: .creation(.locatorWriteReturned))
                XCTAssertNotEqual(child.terminationStatus, 0)
                XCTAssertFalse(child.overflow)
                XCTAssertTrue(child.constantLines.isEmpty)
                XCTAssertEqual(try schemaFixture.snapshot(), unchangedSelectionState)
                try schemaFixture.installAuthenticatedSelectionBytes(validSelection)
            }
        }
        try schemaFixture.cleanupIfNeeded()
        for corruption in S0FSelectionFilesystemCorruption.allCases {
            let fixture = try S0FFixture()
            addTeardownBlock { try fixture.cleanupIfNeeded() }
            try fixture.createLocator()
            let valid = try fixture.selectionBytes()
            let before = try fixture.snapshot()
            try fixture.installSelectionFilesystemCorruption(corruption, originalBytes: valid)
            let child = try S0FChildRunner(testCase: self, fixture: fixture)
                .run(role: .reader, checkpoint: .creation(.locatorWriteReturned))
            XCTAssertNotEqual(child.terminationStatus, 0)
            XCTAssertFalse(child.overflow)
            XCTAssertTrue(child.constantLines.isEmpty)
            XCTAssertEqual(try fixture.snapshot(), before)
            try fixture.restoreSelectionFilesystemCorruption(corruption, originalBytes: valid)
            try fixture.cleanupIfNeeded()
        }
        let fixture = try S0FFixture()
        addTeardownBlock { try fixture.cleanupIfNeeded() }
        let valid = try fixture.selectionBytes()
        XCTAssertNoThrow(try S0FWire.decode(S0FTrustedSelectionV1.self, from: valid, cap: S0FLimits.recordBytes))
        XCTAssertEqual(try fixture.classify(), .emptySlot)
        try fixture.cleanupIfNeeded()
    }

    func testInheritedSourceAndRecoveryRootDescriptorsAreExactAndPathIndependent() throws {
        let fixture = try S0FFixture()
        addTeardownBlock { try fixture.cleanupIfNeeded() }
        let inherited = try fixture.makeInheritedDescriptors()
        defer { inherited.close() }
        XCTAssertTrue(try inherited.validate(source: fixture.tuple.source.parentIdentity,
                                             recovery: fixture.tuple.slot.recoveryRootIdentity))
        XCTAssertNotEqual(inherited.sourceParentFD, inherited.recoveryRootFD)
        XCTAssertTrue((200...223).contains(Int(inherited.sourceParentFD)))
        XCTAssertTrue((224...247).contains(Int(inherited.recoveryRootFD)))
        let changed = S0FIdentityV1.syntheticRegular(inode: fixture.tuple.source.parentIdentity.inode &+ 1)
        XCTAssertThrowsError(try inherited.validate(source: changed, recovery: fixture.tuple.slot.recoveryRootIdentity))
        let package = try fixture.makeLaunch(role: .worker, checkpoint: .creation(.locatorWriteReturned))
        defer { package.closeAfterJoin() }
        XCTAssertNoThrow(try S0FWire.decode(S0FChildLaunchV1.self,
                                            from: S0FWire.encode(package.launch), cap: S0FLimits.launchBytes))
        XCTAssertThrowsError(try S0FWire.decode(S0FChildLaunchV1.self,
                                                from: Data(repeating: 0x20, count: S0FLimits.launchBytes + 1),
                                                cap: S0FLimits.launchBytes))
        let invalidContender = S0FChildLaunchV1(runToken: package.launch.runToken, role: .contender,
                                                controlDirectoryIdentity: package.launch.controlDirectoryIdentity,
                                                bootstrap: package.launch.bootstrap,
                                                recoveryRoot: package.launch.recoveryRoot,
                                                sourceParent: package.launch.sourceParent,
                                                selection: package.launch.selection,
                                                checkpoint: S0FCheckpointV1(.contention(.acquireRace)))
        XCTAssertThrowsError(try S0FWire.validateSemantic(invalidContender))
        let invalidFD = S0FChildLaunchV1(runToken: package.launch.runToken, role: .worker,
                                         controlDirectoryIdentity: package.launch.controlDirectoryIdentity,
                                         bootstrap: package.launch.bootstrap,
                                         recoveryRoot: S0FLaunchDescriptorV1(fd: 248,
                                                                              identity: package.launch.recoveryRoot.identity),
                                         sourceParent: package.launch.sourceParent,
                                         selection: package.launch.selection,
                                         checkpoint: S0FCheckpointV1(.creation(.locatorWriteReturned)))
        XCTAssertThrowsError(try S0FWire.validateSemantic(invalidFD))
        let invalidPrefix = S0FChildLaunchV1(runToken: package.launch.runToken, role: .cleanupResumer,
                                             controlDirectoryIdentity: package.launch.controlDirectoryIdentity,
                                             bootstrap: package.launch.bootstrap,
                                             recoveryRoot: package.launch.recoveryRoot,
                                             sourceParent: package.launch.sourceParent,
                                             selection: package.launch.selection,
                                             checkpoint: S0FCheckpointV1(kind: "cleanup", boundary: nil,
                                                                         prefix: 0, subBoundary: "parentSyncReturned"))
        XCTAssertThrowsError(try S0FWire.validateSemantic(invalidPrefix))
        let launchMutationLabels = try s0fLaunchMutations(
            S0FChildLaunchV1(runToken: package.launch.runToken, role: .reader,
                             controlDirectoryIdentity: package.launch.controlDirectoryIdentity,
                             bootstrap: package.launch.bootstrap,
                             recoveryRoot: package.launch.recoveryRoot,
                             sourceParent: package.launch.sourceParent,
                             selection: package.launch.selection,
                             checkpoint: S0FCheckpointV1(.creation(.locatorWriteReturned))))
            .map(\.0)
        let cleanupCheckpointSignature = "kind,prefix,subBoundary"
        for mutation in ["unknown", "null", "wrong-type"] {
            XCTAssertTrue(launchMutationLabels.contains(
                "cleanup-checkpoint-nested-\(mutation)-\(cleanupCheckpointSignature)"))
        }
        for key in ["kind", "prefix", "subBoundary"] {
            for mutation in ["missing", "duplicate", "null-field", "wrong-field"] {
                XCTAssertTrue(launchMutationLabels.contains(
                    "cleanup-checkpoint-nested-\(mutation)-\(cleanupCheckpointSignature)-\(key)"))
            }
        }
        package.closeAfterJoin()
        let before = try fixture.snapshot()
        let runner = S0FChildRunner(testCase: self, fixture: fixture)
        for (index, label) in launchMutationLabels.enumerated() {
            let child = try runner.run(role: .reader,
                                       checkpoint: .creation(.locatorWriteReturned),
                                       launchMutationIndex: index,
                                       expectedMutationLabel: label)
            XCTAssertNotEqual(child.terminationStatus, 0, label)
            XCTAssertFalse(child.overflow, label)
            XCTAssertTrue(child.constantLines.isEmpty, label)
            XCTAssertEqual(try fixture.snapshot(), before, label)
        }
        try fixture.cleanupIfNeeded()

        for corruption in S0FLaunchFilesystemCorruption.allCases {
            let corruptFixture = try S0FFixture()
            addTeardownBlock { try corruptFixture.cleanupIfNeeded() }
            let unchanged = try corruptFixture.snapshot()
            let child = try S0FChildRunner(testCase: self, fixture: corruptFixture)
                .run(role: .reader, checkpoint: .creation(.locatorWriteReturned),
                     filesystemCorruption: corruption)
            XCTAssertNotEqual(child.terminationStatus, 0)
            XCTAssertFalse(child.overflow)
            XCTAssertTrue(child.constantLines.isEmpty)
            XCTAssertEqual(try corruptFixture.snapshot(), unchanged)
            try corruptFixture.cleanupIfNeeded()
        }
        for corruption in S0FLaunchEnvironmentCorruption.allCases {
            let corruptFixture = try S0FFixture()
            addTeardownBlock { try corruptFixture.cleanupIfNeeded() }
            let unchanged = try corruptFixture.snapshot()
            let child = try S0FChildRunner(testCase: self, fixture: corruptFixture)
                .run(role: .reader, checkpoint: .creation(.locatorWriteReturned),
                     environmentCorruption: corruption)
            XCTAssertNotEqual(child.terminationStatus, 0)
            XCTAssertFalse(child.overflow)
            XCTAssertTrue(child.constantLines.isEmpty)
            XCTAssertEqual(try corruptFixture.snapshot(), unchanged)
            try corruptFixture.cleanupIfNeeded()
        }
    }

    func testRecordCreationIsExclusiveAndNeverRewritesExistingBytes() throws {
        let fixture = try S0FFixture()
        addTeardownBlock { try fixture.cleanupIfNeeded() }
        try fixture.createLocator()
        let before = try fixture.readReplacementFile(S0FNames.locator, maximum: S0FLimits.recordBytes)
        XCTAssertThrowsError(try fixture.createLocator())
        XCTAssertEqual(try fixture.readReplacementFile(S0FNames.locator, maximum: S0FLimits.recordBytes), before)
        try fixture.createIntent()
        let intent = try fixture.readActiveFile(S0FNames.intent, maximum: S0FLimits.recordBytes)
        XCTAssertThrowsError(try fixture.createIntent())
        XCTAssertEqual(try fixture.readActiveFile(S0FNames.intent, maximum: S0FLimits.recordBytes), intent)
        let selection = try fixture.selectionBytes()
        XCTAssertThrowsError(try fixture.proveSelectionExclusiveCreation())
        XCTAssertEqual(try fixture.selectionBytes(), selection)
        let launchPackage = try fixture.makeLaunch(role: .reader,
                                                    checkpoint: .creation(.intentParentSyncReturned))
        let launchBytes = try s0fReadFile(parentFD: launchPackage.childDirectoryFD,
                                          name: S0FNames.launch,
                                          maximum: S0FLimits.launchBytes)
        XCTAssertThrowsError(try fixture.proveLaunchExclusiveCreation(in: launchPackage))
        XCTAssertEqual(try s0fReadFile(parentFD: launchPackage.childDirectoryFD,
                                       name: S0FNames.launch,
                                       maximum: S0FLimits.launchBytes), launchBytes)
        launchPackage.closeAfterJoin()
        try fixture.cleanupIfNeeded()

        let stageFixture = try S0FFixture()
        addTeardownBlock { try stageFixture.cleanupIfNeeded() }
        try stageFixture.prepareStageReadyState()
        let stageReady = try stageFixture.readActiveFile(S0FNames.stageReady, maximum: S0FLimits.recordBytes)
        XCTAssertThrowsError(try stageFixture.createStageReady())
        XCTAssertEqual(try stageFixture.readActiveFile(S0FNames.stageReady,
                                                       maximum: S0FLimits.recordBytes), stageReady)
        try stageFixture.cleanupIfNeeded()

        let verifiedFixture = try S0FFixture()
        addTeardownBlock { try verifiedFixture.cleanupIfNeeded() }
        try verifiedFixture.prepareVerifiedState()
        let verified = try verifiedFixture.readActiveFile(S0FNames.verified, maximum: S0FLimits.recordBytes)
        XCTAssertThrowsError(try verifiedFixture.createVerified())
        XCTAssertEqual(try verifiedFixture.readActiveFile(S0FNames.verified,
                                                          maximum: S0FLimits.recordBytes), verified)
        try verifiedFixture.cleanupIfNeeded()
    }

    func testWorstCaseCanonicalRecordsAndLocatorHaveExactArithmeticAndCaps() throws {
        let maxima = try S0FMaximumShapes.encodedSizes()
        XCTAssertEqual(maxima.locator, 4_220)
        XCTAssertEqual(maxima.intent, 6_190)
        XCTAssertEqual(maxima.stageReady, 5_688)
        XCTAssertEqual(maxima.verified, 7_904)
        XCTAssertEqual(maxima.launch, 1_838)
        XCTAssertLessThanOrEqual(maxima.locator, S0FLimits.recordBytes)
        XCTAssertLessThanOrEqual(maxima.verified, S0FLimits.recordBytes)
        XCTAssertLessThanOrEqual(maxima.selection, S0FLimits.recordBytes)
        XCTAssertLessThanOrEqual(maxima.launch, S0FLimits.launchBytes)
        XCTAssertEqual(2_514_944 + 1_056_768, 3_571_712)
        let oversizedRecord = Data(repeating: 0x20, count: S0FLimits.recordBytes + 1)
        XCTAssertThrowsError(try S0FWire.decode(S0FLocatorV1.self, from: oversizedRecord,
                                                cap: S0FLimits.recordBytes))
        XCTAssertThrowsError(try S0FWire.decode(S0FIntentV1.self, from: oversizedRecord,
                                                cap: S0FLimits.recordBytes))
        XCTAssertThrowsError(try S0FWire.decode(S0FStageReadyV1.self, from: oversizedRecord,
                                                cap: S0FLimits.recordBytes))
        XCTAssertThrowsError(try S0FWire.decode(S0FVerifiedV1.self, from: oversizedRecord,
                                                cap: S0FLimits.recordBytes))
        XCTAssertThrowsError(try S0FWire.decode(S0FTrustedSelectionV1.self, from: oversizedRecord,
                                                cap: S0FLimits.recordBytes))
        XCTAssertThrowsError(try S0FWire.decode(S0FChildLaunchV1.self,
                                                from: Data(repeating: 0x20,
                                                           count: S0FLimits.launchBytes + 1),
                                                cap: S0FLimits.launchBytes))
        var tooManyKeys = S0FJSONScanner(Data(("{" + (0...32).map { "\"k\($0)\":0" }.joined(separator: ",") + "}").utf8))
        XCTAssertThrowsError(try tooManyKeys.validate())
        let fixture = try S0FFixture()
        addTeardownBlock { try fixture.cleanupIfNeeded() }
        let selection = fixture.tuple.selection
        XCTAssertLessThanOrEqual(try S0FWire.encode(selection).count, S0FLimits.recordBytes)
        var launchCheckpoints: [(S0FRole, S0FCheckpoint)] = []
        for boundary in S0FCreationBoundary.allCases {
            launchCheckpoints.append((.worker, .creation(boundary)))
            launchCheckpoints.append((.reader, .creation(boundary)))
        }
        for prefix in 0...10 {
            for subBoundary in S0FCleanupSubBoundary.allCases
                where prefix != 0 || subBoundary == .beforeMutation {
                let checkpoint = S0FCheckpoint.cleanup(prefix: UInt64(prefix), subBoundary: subBoundary)
                launchCheckpoints.append((.reader, checkpoint))
                launchCheckpoints.append((.cleanupResumer, checkpoint))
            }
        }
        for boundary in [S0FContentionBoundary.acquireRace, .winnerHolding, .laterBlocked] {
            launchCheckpoints.append((.contender, .contention(boundary)))
        }
        for (role, checkpoint) in launchCheckpoints {
            let package = try fixture.makeLaunch(role: role, checkpoint: checkpoint)
            let bytes = try S0FWire.encode(package.launch)
            XCTAssertLessThanOrEqual(bytes.count, S0FLimits.launchBytes)
            XCTAssertEqual(try S0FWire.decode(S0FChildLaunchV1.self, from: bytes,
                                              cap: S0FLimits.launchBytes), package.launch)
            package.closeAfterJoin()
        }
        let tooLongPath = S0FTrustedSelectionV1(
            schemaVersion: selection.schemaVersion, recordKind: selection.recordKind,
            transaction: selection.transaction, slot: selection.slot, source: selection.source,
            replacement: S0FSelectionReplacementV1(
                containerIdentity: selection.replacement.containerIdentity,
                containerPath: Data(repeating: UInt8(ascii: "p"), count: 1_025),
                directoryIdentity: selection.replacement.directoryIdentity,
                directoryLeaf: selection.replacement.directoryLeaf,
                stageLeaf: selection.replacement.stageLeaf))
        XCTAssertThrowsError(try S0FWire.validateSemantic(tooLongPath))
        let tooLongLeaf = S0FTrustedSelectionV1(
            schemaVersion: selection.schemaVersion, recordKind: selection.recordKind,
            transaction: selection.transaction, slot: selection.slot,
            source: S0FSelectionSourceV1(originalIdentity: selection.source.originalIdentity,
                                          parentIdentity: selection.source.parentIdentity,
                                          rawLeaf: Data(repeating: UInt8(ascii: "s"), count: 256)),
            replacement: selection.replacement)
        XCTAssertThrowsError(try S0FWire.validateSemantic(tooLongLeaf))
        try fixture.proveMaximumPlusOneReadsRejectBeforeDecode()
        try fixture.cleanupIfNeeded()
    }

    func testEveryRecordWriteFileSyncAndParentSyncBoundaryHasFreshEvidence() throws {
        for boundary in S0FCreationBoundary.allCases where boundary != .postExchangeUnverifiedObserved {
            try runCreationBoundary(boundary)
        }
    }

    func testVisibleVerifiedMustDurablyResyncBeforeCleanupCapability() throws {
        let fixture = try S0FFixture()
        addTeardownBlock { try fixture.cleanupIfNeeded() }
        try fixture.prepareVerifiedState()
        fixture.audit.failNextVerifiedFileSync = true
        XCTAssertThrowsError(try fixture.resumeVerifiedCleanup())
        XCTAssertEqual(try fixture.classify(), .verifiedNeedsDurableResync)
        XCTAssertEqual(fixture.audit.removalCount, 0)
        fixture.audit.failNextVerifiedFileSync = false
        fixture.audit.failNextActiveDirectorySync = true
        XCTAssertThrowsError(try fixture.resumeVerifiedCleanup())
        XCTAssertEqual(try fixture.classify(), .verifiedNeedsDurableResync)
        XCTAssertEqual(fixture.audit.removalCount, 0)
        fixture.audit.failNextActiveDirectorySync = false
        let audit = try fixture.resumeVerifiedCleanup()
        XCTAssertEqual(audit.verifiedFileSyncCount, 2)
        XCTAssertGreaterThan(audit.directorySyncCount, 0)
        try fixture.cleanupIfNeeded()
    }

    func testVerifiedRequiresRealPostExchangeFileAndBothParentSyncs() throws {
        let fixture = try S0FFixture()
        addTeardownBlock { try fixture.cleanupIfNeeded() }
        try fixture.preparePostExchangeUnverifiedState()
        XCTAssertEqual(try fixture.classify(), .postExchangeUnverifiedUncertain)
        var value = try fixture.makeVerified(syncEvidence: .allTrue)
        value = S0FVerifiedV1(schemaVersion: value.schemaVersion, recordKind: value.recordKind,
                              cleanupPolicyVersion: value.cleanupPolicyVersion,
                              transaction: value.transaction, slot: value.slot, copies: value.copies,
                              recordLinks: value.recordLinks, source: value.source,
                              replacement: value.replacement,
                              syncEvidence: S0FVerifiedSyncEvidence(replacementParentSynced: false,
                                                                   sourceFileSynced: true,
                                                                   sourceParentSynced: true))
        XCTAssertThrowsError(try S0FWire.validateSemantic(value))
        try fixture.createVerified()
        XCTAssertEqual(try fixture.classify(), .verifiedNeedsDurableResync)
        try fixture.cleanupIfNeeded()
    }

    func testEveryPostVerifiedCleanupPathHasZeroSourceWriteOrExchangeCapability() throws {
        let fixture = try S0FFixture()
        addTeardownBlock { try fixture.cleanupIfNeeded() }
        try fixture.prepareVerifiedState()
        let before = try fixture.snapshot()
        let audit = try fixture.resumeVerifiedCleanup()
        let after = try fixture.snapshot()
        XCTAssertEqual(audit.sourceWritableOpenCount, 0)
        XCTAssertEqual(audit.sourceMutationCount, 0)
        XCTAssertEqual(audit.sourceParentMutationCount, 0)
        XCTAssertEqual(audit.exchangeCount, 0)
        XCTAssertEqual(audit.creationCount, 0)
        XCTAssertEqual(before.sourceBytes, after.sourceBytes)
        XCTAssertEqual(before.sourceIdentity, after.sourceIdentity)
        XCTAssertEqual(before.sentinelBytes, after.sentinelBytes)
        try fixture.cleanupIfNeeded()
    }

    func testImmutableRecoverySelectedWorker() throws {
        guard let launch = try S0FSelectedLaunch.load(expectedRole: .worker) else { return }
        defer { launch.closeInheritedDescriptors() }
        try S0FChild(launch: launch).runWorkerAndExit()
        XCTFail("Selected S0f worker returned instead of intentionally exiting")
    }

    func testImmutableRecoverySelectedReader() throws {
        guard let launch = try S0FSelectedLaunch.load(expectedRole: .reader) else { return }
        defer { launch.closeInheritedDescriptors() }
        let outcome = try S0FChild(launch: launch).runReader()
        FileHandle.standardOutput.write(Data((outcome + "\n").utf8))
    }

    func testImmutableRecoverySelectedCleanupResumer() throws {
        guard let launch = try S0FSelectedLaunch.load(expectedRole: .cleanupResumer) else { return }
        defer { launch.closeInheritedDescriptors() }
        let outcome = try S0FChild(launch: launch).runCleanupResumer()
        FileHandle.standardOutput.write(Data((outcome + "\n").utf8))
    }

    func testImmutableRecoverySelectedContender() throws {
        guard let launch = try S0FSelectedLaunch.load(expectedRole: .contender) else { return }
        defer { launch.closeInheritedDescriptors() }
        let outcome = try S0FChild(launch: launch).runContender()
        if !outcome.isEmpty { FileHandle.standardOutput.write(Data((outcome + "\n").utf8)) }
    }

    private func runCreationBoundary(_ boundary: S0FCreationBoundary) throws {
        let fixture = try S0FFixture()
        addTeardownBlock { try fixture.cleanupIfNeeded() }
        try fixture.prepareForWorker(boundary)
        let runner = S0FChildRunner(testCase: self, fixture: fixture)
        let worker = try runner.run(role: .worker, checkpoint: .creation(boundary))
        XCTAssertEqual(worker.terminationReason, .exit)
        XCTAssertEqual(worker.terminationStatus, S0FLimits.intentionalExit)
        XCTAssertFalse(worker.overflow)
        XCTAssertTrue(worker.constantLines.isEmpty)
        guard worker.terminationReason == .exit,
              worker.terminationStatus == S0FLimits.intentionalExit else {
            let output = String(decoding: worker.output, as: UTF8.self)
            XCTFail("S0f worker did not exit normally with status \(S0FLimits.intentionalExit); " +
                    "reason=\(worker.terminationReason) status=\(worker.terminationStatus) " +
                    "overflow=\(worker.overflow) output=\(output)")
            throw S0FError.childFailed
        }
        try fixture.adoptWorkerBoundary(boundary)
        let reader = try runner.run(role: .reader, checkpoint: .creation(boundary))
        XCTAssertEqual(reader.terminationReason, .exit)
        XCTAssertEqual(reader.terminationStatus, 0)
        XCTAssertFalse(reader.overflow)
        XCTAssertEqual(reader.constantLines.count, 1)
        XCTAssertTrue(reader.constantLines[0].hasPrefix("S0F_"))
        if boundary.record == .verified {
            let resumer = try runner.run(role: .cleanupResumer,
                                         checkpoint: .cleanup(prefix: 0, subBoundary: .beforeMutation))
            XCTAssertEqual(resumer.terminationStatus, 0)
            XCTAssertEqual(resumer.constantLines, [S0FOutcome.cleanupComplete])
            XCTAssertEqual(try fixture.classify(), .available)
            let finalReader = try runner.run(
                role: .reader,
                checkpoint: .cleanup(prefix: 10, subBoundary: .parentSyncReturned)
            )
            XCTAssertEqual(finalReader.terminationStatus, 0)
            XCTAssertFalse(finalReader.overflow)
            XCTAssertEqual(finalReader.constantLines, ["S0F_AVAILABLE"])
        }
        print("S0F_BOUNDARY_VERIFIED=\(boundary.rawValue)")
        try fixture.cleanupIfNeeded()
    }

    private func exerciseRecordWireCorruptionMatrix() throws {
        for target in S0FRecordWireTarget.allCases {
            let fixture = try S0FFixture()
            addTeardownBlock { try fixture.cleanupIfNeeded() }
            try fixture.prepareRecordWireTarget(target)
            let valid = try fixture.recordWireBytes(target)
            for (label, mutation) in try s0fRecordWireMutations(valid) {
                try XCTContext.runActivity(named: "\(target.rawValue)-\(label)") { _ in
                    target.assertDecodeRejects(mutation)
                    try fixture.replaceRecordWireTarget(target, bytes: mutation)
                    let changed = try fixture.snapshot()
                    let child = try S0FChildRunner(testCase: self, fixture: fixture)
                        .run(role: .reader, checkpoint: target.checkpoint)
                    XCTAssertNotEqual(child.terminationStatus, 0)
                    XCTAssertFalse(child.overflow)
                    XCTAssertTrue(child.constantLines.isEmpty)
                    XCTAssertEqual(try fixture.snapshot(), changed)
                    try fixture.replaceRecordWireTarget(target, bytes: valid)
                }
            }
            try fixture.cleanupIfNeeded()
        }

        for mismatch in S0FRecordLinkMismatch.allCases {
            let mismatchFixture = try S0FFixture()
            addTeardownBlock { try mismatchFixture.cleanupIfNeeded() }
            try mismatchFixture.prepareRecordLinkMismatch(mismatch)
            let before = try mismatchFixture.snapshot()
            try mismatchFixture.installRecordLinkMismatch(mismatch)
            let changed = try mismatchFixture.snapshot()
            let child = try S0FChildRunner(testCase: self, fixture: mismatchFixture)
                .run(role: .reader, checkpoint: mismatch.checkpoint)
            XCTAssertNotEqual(child.terminationStatus, 0)
            XCTAssertFalse(child.overflow)
            XCTAssertTrue(child.constantLines.isEmpty)
            XCTAssertEqual(try mismatchFixture.snapshot(), changed)
            XCTAssertEqual(changed.sourceBytes, before.sourceBytes)
            XCTAssertEqual(changed.sentinelBytes, before.sentinelBytes)
            try mismatchFixture.cleanupIfNeeded()
        }

        let fixture = try S0FFixture()
        addTeardownBlock { try fixture.cleanupIfNeeded() }
        try fixture.prepareVerifiedState()

        let stageReady = try S0FWire.decode(S0FStageReadyV1.self,
                                            from: fixture.readActiveFile(S0FNames.stageReady,
                                                                         maximum: S0FLimits.recordBytes),
                                            cap: S0FLimits.recordBytes)
        let falseStageSync = S0FStageReadyV1(
            schemaVersion: stageReady.schemaVersion, recordKind: stageReady.recordKind,
            transaction: stageReady.transaction, slot: stageReady.slot,
            recordLinks: stageReady.recordLinks, source: stageReady.source,
            replacement: stageReady.replacement, stage: stageReady.stage,
            syncEvidence: S0FStageReadySyncEvidence(replacementDirectorySynced: false,
                                                     stageFileSynced: true))
        XCTAssertThrowsError(try S0FWire.validateSemantic(falseStageSync))

        let verified = try S0FWire.decode(S0FVerifiedV1.self,
                                          from: fixture.readActiveFile(S0FNames.verified,
                                                                       maximum: S0FLimits.recordBytes),
                                          cap: S0FLimits.recordBytes)
        let falseVerifiedSync = S0FVerifiedV1(
            schemaVersion: verified.schemaVersion, recordKind: verified.recordKind,
            cleanupPolicyVersion: verified.cleanupPolicyVersion,
            transaction: verified.transaction, slot: verified.slot, copies: verified.copies,
            recordLinks: verified.recordLinks, source: verified.source,
            replacement: verified.replacement,
            syncEvidence: S0FVerifiedSyncEvidence(replacementParentSynced: true,
                                                   sourceFileSynced: false,
                                                   sourceParentSynced: true))
        XCTAssertThrowsError(try S0FWire.validateSemantic(falseVerifiedSync))
        try fixture.cleanupIfNeeded()
    }
}

private enum S0FLimits {
    static let payloadBytes = 1_048_576
    static let metadataBytes = 393_216
    static let recordBytes = 8_192
    static let launchBytes = 4_096
    static let childOutputBytes = 2_048
    static let directoryEntries = 16
    static let intentionalExit: Int32 = 73
    static let childTimeout: TimeInterval = 10
    static let terminationGrace: TimeInterval = 2
}

private enum S0FNames {
    static let lock = Data(".recovery.lock".utf8)
    static let active = Data("active".utf8)
    static let sourceDirectory = Data("source".utf8)
    static let recoveryDirectory = Data("recovery".utf8)
    static let replacementContainer = Data("replacement".utf8)
    static let replacementDirectory = Data("replacement-item".utf8)
    static let replacementDirectoryOriginal = Data("replacement-item.original".utf8)
    static let replacementContainerAlias = Data("replacement-container.alias".utf8)
    static let controlDirectory = Data("control".utf8)
    static let source = Data("source.txt".utf8)
    static let sentinel = Data("unrelated.bin".utf8)
    static let baseline = Data("baseline.bytes".utf8)
    static let proposal = Data("proposal.bytes".utf8)
    static let metadata = Data("metadata.bin".utf8)
    static let intent = Data("intent.v1.json".utf8)
    static let stageReady = Data("stage-ready.v1.json".utf8)
    static let verified = Data("verified.v1.json".utf8)
    static let locator = Data("locator.v1.json".utf8)
    static let stage = Data("prepared.stage".utf8)
    static let selection = Data("trusted-selection.v1.json".utf8)
    static let selectionAlias = Data("trusted-selection.alias".utf8)
    static let launch = Data("child-launch.v1.json".utf8)
    static let launchAlias = Data("child-launch.alias".utf8)
    static let unknown = Data("unexpected-entry".utf8)
}

private enum S0FOutcome {
    static let worker = "S0F_WORKER_BOUNDARY"
    static let visible = "S0F_VISIBLE_RETAINED"
    static let durableResync = "S0F_VERIFIED_DURABLE_RESYNC_REQUIRED"
    static let postExchangeUnverified = "S0F_POST_EXCHANGE_UNVERIFIED_RETAINED"
    static let cleanupComplete = "S0F_CLEANUP_COMPLETE"
    static let lockBusy = "S0F_LOCK_BUSY"
    static let slotCreatedLockHeld = "S0F_SLOT_CREATED_LOCK_HELD"
    static let slotBlocked = "S0F_SLOT_BLOCKED"
    static let ready = "S0F_READY"
}

private enum S0FRole: String, Codable {
    case worker, reader, cleanupResumer, contender
}

private enum S0FCreationBoundary: String, Codable, CaseIterable {
    case locatorWriteReturned, locatorFileSyncReturned, locatorParentSyncReturned
    case intentWriteReturned, intentFileSyncReturned, intentParentSyncReturned
    case stageReadyWriteReturned, stageReadyFileSyncReturned, stageReadyParentSyncReturned
    case postExchangeUnverifiedObserved
    case verifiedWriteReturned, verifiedFileSyncReturned, verifiedParentSyncReturned

    var record: S0FRecordKind? {
        switch self {
        case .locatorWriteReturned, .locatorFileSyncReturned, .locatorParentSyncReturned: return .locator
        case .intentWriteReturned, .intentFileSyncReturned, .intentParentSyncReturned: return .intent
        case .stageReadyWriteReturned, .stageReadyFileSyncReturned, .stageReadyParentSyncReturned: return .stageReady
        case .verifiedWriteReturned, .verifiedFileSyncReturned, .verifiedParentSyncReturned: return .verified
        case .postExchangeUnverifiedObserved: return nil
        }
    }

    var step: S0FCreationStep {
        switch self {
        case .locatorWriteReturned, .intentWriteReturned, .stageReadyWriteReturned, .verifiedWriteReturned: return .writeReturned
        case .locatorFileSyncReturned, .intentFileSyncReturned, .stageReadyFileSyncReturned, .verifiedFileSyncReturned: return .fileSyncReturned
        case .locatorParentSyncReturned, .intentParentSyncReturned, .stageReadyParentSyncReturned, .verifiedParentSyncReturned: return .parentSyncReturned
        case .postExchangeUnverifiedObserved: return .observed
        }
    }
}

private enum S0FCreationStep { case writeReturned, fileSyncReturned, parentSyncReturned, observed }
private enum S0FRecordKind { case locator, intent, stageReady, verified }
private enum S0FCleanupSubBoundary: String, Codable, CaseIterable { case beforeMutation, mutationReturned, parentSyncReturned }

private enum S0FCheckpoint: Equatable {
    case creation(S0FCreationBoundary)
    case cleanup(prefix: UInt64, subBoundary: S0FCleanupSubBoundary)
    case contention(S0FContentionBoundary)
}

private enum S0FContentionBoundary: String, Codable { case acquireRace, winnerHolding, laterBlocked }

private enum S0FClassification: Equatable {
    case available, emptySlot, locatorVisible, intentArmed, stageReadyPreExchange
    case postExchangeUnverifiedUncertain, verifiedNeedsDurableResync
    case cleanupPrefix(Int), partialSlotRetained
    case corruptRetained, unsupportedRetained, unknownRetained, mismatchedRetained

    var isRetainedBlock: Bool {
        switch self {
        case .available: return false
        default: return true
        }
    }
}

private enum S0FUnknownInsertionTiming: CaseIterable { case beforeFirstEnumeration, afterRootSync }
private enum S0FCorruptRecordCase: String, CaseIterable { case truncatedIntent, unknownSchema, mixedGeneration, outOfOrderStageReady, unknownActiveEntry }
private enum S0FLocatorMismatch: CaseIterable {
    case markerHash, wrongTransaction, replacedLocatorIdentity, changedLocatorBytes
    case containerIdentity, containerPathSymlink, replacementDirectoryIdentity
    case unexpectedStage, missingStage, wrongStageBytes
    case extraReplacementEntry

    var requiresStageReady: Bool {
        switch self {
        case .missingStage, .wrongStageBytes: return true
        default: return false
        }
    }
}
private enum S0FOutOfOrderRemoval: CaseIterable {
    case locator, baseline, proposal, metadata, intent, stageReady, verified
}
private enum S0FRecordLinkMismatch: CaseIterable, Equatable {
    case stageReadyIntent, verifiedIntent, verifiedStageReady

    var checkpoint: S0FCheckpoint {
        switch self {
        case .stageReadyIntent: return .creation(.stageReadyParentSyncReturned)
        case .verifiedIntent, .verifiedStageReady: return .creation(.verifiedParentSyncReturned)
        }
    }
}
private enum S0FRecordWireTarget: String, CaseIterable {
    case locator, intent, stageReady, verified

    var checkpoint: S0FCheckpoint {
        switch self {
        case .locator: return .creation(.locatorParentSyncReturned)
        case .intent: return .creation(.intentParentSyncReturned)
        case .stageReady: return .creation(.stageReadyParentSyncReturned)
        case .verified: return .creation(.verifiedParentSyncReturned)
        }
    }

    func assertDecodeRejects(_ bytes: Data, file: StaticString = #filePath,
                             line: UInt = #line) {
        switch self {
        case .locator:
            XCTAssertThrowsError(try S0FWire.decode(S0FLocatorV1.self, from: bytes,
                                                    cap: S0FLimits.recordBytes), file: file, line: line)
        case .intent:
            XCTAssertThrowsError(try S0FWire.decode(S0FIntentV1.self, from: bytes,
                                                    cap: S0FLimits.recordBytes), file: file, line: line)
        case .stageReady:
            XCTAssertThrowsError(try S0FWire.decode(S0FStageReadyV1.self, from: bytes,
                                                    cap: S0FLimits.recordBytes), file: file, line: line)
        case .verified:
            XCTAssertThrowsError(try S0FWire.decode(S0FVerifiedV1.self, from: bytes,
                                                    cap: S0FLimits.recordBytes), file: file, line: line)
        }
    }
}

private enum S0FSelectionFilesystemCorruption: CaseIterable {
    case replacedIdentity, changedHash, wrongMode, hardLink, symbolicLink
}

private enum S0FLaunchFilesystemCorruption: CaseIterable {
    case replacedMarkerIdentity, changedMarkerHash, wrongMarkerMode, hardLinkMarker, symbolicLinkMarker
    case missingLock, substitutedLock, replacedControlDirectory
}

private enum S0FLaunchEnvironmentCorruption: CaseIterable {
    case launchIdentity, launchHash, launchControlIdentity, selectionControlIdentity
    case runToken, role, launchPathLeaf, selectionPathLeaf
    case sourceClosedOnExec, recoveryClosedOnExec
}

private enum S0FSelectionCorruption: CaseIterable, Equatable {
    case zero, truncated, malformed, duplicateKey, unknownKey, missingKey
    case schemaTwo, wrongKind, wrongType, noncanonicalBase64, noncanonicalUUID, noncanonicalNumber, capPlusOne
    case attemptIDMismatch, profileIDMismatch, transactionIDMismatch
    case activeIdentityMismatch, lockIdentityMismatch, recoveryRootMismatch, slotGenerationMismatch
    case originalSourceIdentityMismatch, sourceParentMismatch, rawSourceLeafMismatch
    case replacementContainerMismatch, replacementContainerPathMismatch
    case replacementDirectoryIdentityMismatch, replacementDirectoryLeafMismatch, stageLeafMismatch

    var isWireCorruption: Bool {
        switch self {
        case .attemptIDMismatch, .profileIDMismatch, .transactionIDMismatch,
             .activeIdentityMismatch, .lockIdentityMismatch, .recoveryRootMismatch, .slotGenerationMismatch,
             .originalSourceIdentityMismatch, .sourceParentMismatch, .rawSourceLeafMismatch,
             .replacementContainerMismatch, .replacementContainerPathMismatch,
             .replacementDirectoryIdentityMismatch, .replacementDirectoryLeafMismatch, .stageLeafMismatch:
            return false
        default: return true
        }
    }

    var requiresIntentObservation: Bool { self == .originalSourceIdentityMismatch }

    func apply(to valid: Data) throws -> Data {
        func differentUUID(from value: String) -> String {
            let first = "00000000-0000-0000-0000-000000000001"
            return value == first ? "00000000-0000-0000-0000-000000000002" : first
        }
        func encode(_ value: S0FTrustedSelectionV1,
                    transaction: S0FTransactionV1? = nil,
                    slot: S0FSlotV1? = nil,
                    source: S0FSelectionSourceV1? = nil,
                    replacement: S0FSelectionReplacementV1? = nil) throws -> Data {
            try S0FWire.encode(S0FTrustedSelectionV1(
                schemaVersion: value.schemaVersion, recordKind: value.recordKind,
                transaction: transaction ?? value.transaction, slot: slot ?? value.slot,
                source: source ?? value.source, replacement: replacement ?? value.replacement))
        }
        func changedTransaction(_ value: S0FTrustedSelectionV1,
                                attemptID: String? = nil, profileID: String? = nil,
                                transactionID: String? = nil) -> S0FTransactionV1 {
            S0FTransactionV1(attemptID: attemptID ?? value.transaction.attemptID,
                             profileID: profileID ?? value.transaction.profileID,
                             transactionID: transactionID ?? value.transaction.transactionID)
        }
        func changedSlot(_ value: S0FTrustedSelectionV1,
                         active: S0FIdentityV1? = nil, lock: S0FIdentityV1? = nil,
                         recovery: S0FIdentityV1? = nil, generation: String? = nil) -> S0FSlotV1 {
            S0FSlotV1(activeIdentity: active ?? value.slot.activeIdentity,
                      lockIdentity: lock ?? value.slot.lockIdentity,
                      recoveryRootIdentity: recovery ?? value.slot.recoveryRootIdentity,
                      slotGeneration: generation ?? value.slot.slotGeneration)
        }
        func changedSource(_ value: S0FTrustedSelectionV1,
                           original: S0FIdentityV1? = nil, parent: S0FIdentityV1? = nil,
                           leaf: Data? = nil) -> S0FSelectionSourceV1 {
            S0FSelectionSourceV1(originalIdentity: original ?? value.source.originalIdentity,
                                 parentIdentity: parent ?? value.source.parentIdentity,
                                 rawLeaf: leaf ?? value.source.rawLeaf)
        }
        func changedReplacement(_ value: S0FTrustedSelectionV1,
                                container: S0FIdentityV1? = nil, path: Data? = nil,
                                directory: S0FIdentityV1? = nil, directoryLeaf: Data? = nil,
                                stageLeaf: Data? = nil) -> S0FSelectionReplacementV1 {
            S0FSelectionReplacementV1(
                containerIdentity: container ?? value.replacement.containerIdentity,
                containerPath: path ?? value.replacement.containerPath,
                directoryIdentity: directory ?? value.replacement.directoryIdentity,
                directoryLeaf: directoryLeaf ?? value.replacement.directoryLeaf,
                stageLeaf: stageLeaf ?? value.replacement.stageLeaf)
        }

        switch self {
        case .zero: return Data()
        case .truncated: return Data(valid.dropLast())
        case .malformed: return Data("{".utf8)
        case .duplicateKey:
            guard var text = String(data: valid, encoding: .utf8) else { throw S0FError.invalidWire }
            text = text.replacingOccurrences(of: "{", with: "{\"schemaVersion\":1,", options: [], range: text.startIndex..<text.index(after: text.startIndex))
            return Data(text.utf8)
        case .unknownKey:
            var text = String(decoding: valid, as: UTF8.self)
            text.insert(contentsOf: "\"unknown\":1,", at: text.index(after: text.startIndex))
            return Data(text.utf8)
        case .missingKey:
            return Data(String(decoding: valid, as: UTF8.self)
                .replacingOccurrences(of: "\"recordKind\":\"trustedTransactionSelection\",", with: "").utf8)
        case .schemaTwo: return Data(String(decoding: valid, as: UTF8.self).replacingOccurrences(of: "\"schemaVersion\":1", with: "\"schemaVersion\":2").utf8)
        case .wrongKind: return Data(String(decoding: valid, as: UTF8.self).replacingOccurrences(of: "trustedTransactionSelection", with: "wrong").utf8)
        case .wrongType:
            return Data(String(decoding: valid, as: UTF8.self)
                .replacingOccurrences(of: "\"schemaVersion\":1", with: "\"schemaVersion\":\"1\"").utf8)
        case .noncanonicalBase64:
            let value = try JSONDecoder().decode(S0FTrustedSelectionV1.self, from: valid)
            let canonical = value.source.rawLeaf.base64EncodedString()
            guard canonical.hasSuffix("=") else { throw S0FError.invalidWire }
            return Data(String(decoding: valid, as: UTF8.self)
                .replacingOccurrences(of: canonical, with: String(canonical.dropLast())).utf8)
        case .noncanonicalUUID:
            let decoded = try JSONDecoder().decode(S0FTrustedSelectionV1.self, from: valid)
            return Data(String(decoding: valid, as: UTF8.self)
                .replacingOccurrences(of: decoded.transaction.attemptID,
                                      with: decoded.transaction.attemptID.uppercased()).utf8)
        case .noncanonicalNumber:
            return Data(String(decoding: valid, as: UTF8.self)
                .replacingOccurrences(of: "\"schemaVersion\":1", with: "\"schemaVersion\":01").utf8)
        case .capPlusOne: return Data(repeating: 0x20, count: S0FLimits.recordBytes + 1)
        case .attemptIDMismatch:
            let value = try JSONDecoder().decode(S0FTrustedSelectionV1.self, from: valid)
            return try encode(value, transaction: changedTransaction(
                value, attemptID: differentUUID(from: value.transaction.attemptID)))
        case .profileIDMismatch:
            let value = try JSONDecoder().decode(S0FTrustedSelectionV1.self, from: valid)
            return try encode(value, transaction: changedTransaction(
                value, profileID: differentUUID(from: value.transaction.profileID)))
        case .transactionIDMismatch:
            let value = try JSONDecoder().decode(S0FTrustedSelectionV1.self, from: valid)
            return try encode(value, transaction: changedTransaction(
                value, transactionID: differentUUID(from: value.transaction.transactionID)))
        case .activeIdentityMismatch:
            let value = try JSONDecoder().decode(S0FTrustedSelectionV1.self, from: valid)
            return try encode(value, slot: changedSlot(
                value, active: value.slot.activeIdentity.changingInode()))
        case .lockIdentityMismatch:
            let value = try JSONDecoder().decode(S0FTrustedSelectionV1.self, from: valid)
            return try encode(value, slot: changedSlot(
                value, lock: value.slot.lockIdentity.changingInode()))
        case .sourceParentMismatch:
            let value = try JSONDecoder().decode(S0FTrustedSelectionV1.self, from: valid)
            return try encode(value, source: changedSource(
                value, parent: value.source.parentIdentity.changingInode()))
        case .recoveryRootMismatch:
            let value = try JSONDecoder().decode(S0FTrustedSelectionV1.self, from: valid)
            return try encode(value, slot: changedSlot(
                value, recovery: value.slot.recoveryRootIdentity.changingInode()))
        case .slotGenerationMismatch:
            let value = try JSONDecoder().decode(S0FTrustedSelectionV1.self, from: valid)
            return try encode(value, slot: changedSlot(
                value, generation: differentUUID(from: value.slot.slotGeneration)))
        case .originalSourceIdentityMismatch:
            let value = try JSONDecoder().decode(S0FTrustedSelectionV1.self, from: valid)
            return try encode(value, source: changedSource(
                value, original: value.source.originalIdentity.changingInode()))
        case .rawSourceLeafMismatch:
            let value = try JSONDecoder().decode(S0FTrustedSelectionV1.self, from: valid)
            return try encode(value, source: changedSource(value, leaf: Data("different.txt".utf8)))
        case .replacementContainerMismatch:
            let value = try JSONDecoder().decode(S0FTrustedSelectionV1.self, from: valid)
            return try encode(value, replacement: changedReplacement(
                value, container: value.replacement.containerIdentity.changingInode()))
        case .replacementContainerPathMismatch:
            let value = try JSONDecoder().decode(S0FTrustedSelectionV1.self, from: valid)
            return try encode(value, replacement: changedReplacement(
                value, path: Data("/private/tmp/different-container".utf8)))
        case .replacementDirectoryIdentityMismatch:
            let value = try JSONDecoder().decode(S0FTrustedSelectionV1.self, from: valid)
            return try encode(value, replacement: changedReplacement(
                value, directory: value.replacement.directoryIdentity.changingInode()))
        case .replacementDirectoryLeafMismatch:
            let value = try JSONDecoder().decode(S0FTrustedSelectionV1.self, from: valid)
            return try encode(value, replacement: changedReplacement(
                value, directoryLeaf: Data("different-replacement".utf8)))
        case .stageLeafMismatch:
            let value = try JSONDecoder().decode(S0FTrustedSelectionV1.self, from: valid)
            return try encode(value, replacement: changedReplacement(
                value, stageLeaf: Data("different.stage".utf8)))
        }
    }
}

private func s0fSelectionSchemaMutations(_ valid: Data) throws -> [(String, Data)] {
    guard let root = try JSONSerialization.jsonObject(with: valid) as? [String: Any] else {
        throw S0FError.invalidWire
    }
    func canonical(_ object: Any) throws -> Data {
        try JSONSerialization.data(withJSONObject: object,
                                   options: [.sortedKeys, .withoutEscapingSlashes, .fragmentsAllowed])
    }
    func replacingFirst(_ input: Data, _ needle: Data, with replacement: Data) throws -> Data {
        guard let range = input.range(of: needle) else { throw S0FError.invalidWire }
        var result = input
        result.replaceSubrange(range, with: replacement)
        return result
    }

    var result = [(String, Data)]()
    var seen = Set<Data>()
    var visitedObjects = Set<Data>()
    func append(_ label: String, _ bytes: Data) {
        guard bytes != valid, seen.insert(bytes).inserted else { return }
        result.append((label, bytes))
    }
    func visit(_ object: Any) throws {
        guard let dictionary = object as? [String: Any] else { return }
        let keys = dictionary.keys.sorted()
        let signature = keys.joined(separator: ",")
        let original = try canonical(dictionary)
        if visitedObjects.insert(original).inserted, !keys.isEmpty {
            guard valid.range(of: original) != nil else { throw S0FError.invalidWire }
            var unknown = dictionary; unknown["unknown"] = 1
            append("unknown-\(signature)",
                   try replacingFirst(valid, original, with: canonical(unknown)))
            append("null-object-\(signature)",
                   try replacingFirst(valid, original, with: Data("null".utf8)))
            append("wrong-object-\(signature)",
                   try replacingFirst(valid, original, with: Data("\"wrong\"".utf8)))
            for key in keys {
                guard let field = dictionary[key] else { throw S0FError.invalidWire }
                var missing = dictionary; missing.removeValue(forKey: key)
                append("missing-\(signature)-\(key)",
                       try replacingFirst(valid, original, with: canonical(missing)))
                let fieldValue = try canonical(field)
                let duplicate = Data("{\"\(key)\":".utf8) + fieldValue +
                    Data(",".utf8) + Data(original.dropFirst())
                append("duplicate-\(signature)-\(key)",
                       try replacingFirst(valid, original, with: duplicate))
                var nullField = dictionary; nullField[key] = NSNull()
                append("null-field-\(signature)-\(key)",
                       try replacingFirst(valid, original, with: canonical(nullField)))
                var wrongField = dictionary; wrongField[key] = "wrong"
                append("wrong-field-\(signature)-\(key)",
                       try replacingFirst(valid, original, with: canonical(wrongField)))
            }
        }
        for key in keys {
            guard let child = dictionary[key] else { throw S0FError.invalidWire }
            try visit(child)
        }
    }
    try visit(root)
    return result
}

private func s0fRecordWireMutations(_ valid: Data) throws -> [(String, Data)] {
    guard let root = try JSONSerialization.jsonObject(with: valid) as? [String: Any],
          let recordKind = root["recordKind"] as? String,
          let transaction = root["transaction"] as? [String: Any],
          let attemptID = transaction["attemptID"] as? String,
          let source = root["source"] as? [String: Any],
          let rawLeaf = source["rawLeaf"] as? String,
          let replacement = root["replacement"] as? [String: Any],
          let containerPath = replacement["containerPath"] as? String else {
        throw S0FError.invalidWire
    }

    func canonical(_ object: Any) throws -> Data {
        try JSONSerialization.data(withJSONObject: object,
                                   options: [.sortedKeys, .withoutEscapingSlashes, .fragmentsAllowed])
    }
    func replacingFirst(_ input: Data, _ needle: Data, with replacement: Data) throws -> Data {
        guard let range = input.range(of: needle) else { throw S0FError.invalidWire }
        var result = input
        result.replaceSubrange(range, with: replacement)
        return result
    }

    var result = [(String, Data)]()
    var seen = Set<Data>()
    func append(_ label: String, _ bytes: Data) {
        guard bytes != valid, seen.insert(bytes).inserted else { return }
        result.append((label, bytes))
    }

    append("zero", Data())
    append("truncated", Data(valid.dropLast()))
    append("malformed", Data("{".utf8))
    append("duplicate-top", Data("{\"schemaVersion\":1,".utf8) + Data(valid.dropFirst()))
    var unknownTop = root
    unknownTop["unknown"] = 1
    append("unknown-top", try canonical(unknownTop))
    var missingTop = root
    missingTop.removeValue(forKey: "recordKind")
    append("missing-top", try canonical(missingTop))
    append("schema-two", Data(String(decoding: valid, as: UTF8.self)
        .replacingOccurrences(of: "\"schemaVersion\":1", with: "\"schemaVersion\":2").utf8))
    append("wrong-kind", Data(String(decoding: valid, as: UTF8.self)
        .replacingOccurrences(of: "\"recordKind\":\"\(recordKind)\"",
                              with: "\"recordKind\":\"unknown\"").utf8))
    append("wrong-type", Data(String(decoding: valid, as: UTF8.self)
        .replacingOccurrences(of: "\"schemaVersion\":1", with: "\"schemaVersion\":\"1\"").utf8))
    append("noncanonical-number", Data(String(decoding: valid, as: UTF8.self)
        .replacingOccurrences(of: "\"schemaVersion\":1", with: "\"schemaVersion\":01").utf8))
    append("noncanonical-uuid", Data(String(decoding: valid, as: UTF8.self)
        .replacingOccurrences(of: attemptID, with: attemptID.uppercased()).utf8))
    if rawLeaf.hasSuffix("=") {
        append("noncanonical-base64", Data(String(decoding: valid, as: UTF8.self)
            .replacingOccurrences(of: rawLeaf, with: String(rawLeaf.dropLast())).utf8))
    }
    append("raw-leaf-max-plus-one", Data(String(decoding: valid, as: UTF8.self)
        .replacingOccurrences(of: rawLeaf,
                              with: Data(repeating: UInt8(ascii: "r"), count: 256)
                                .base64EncodedString()).utf8))
    append("path-max-plus-one", Data(String(decoding: valid, as: UTF8.self)
        .replacingOccurrences(of: containerPath,
                              with: Data(repeating: UInt8(ascii: "p"), count: 1_025)
                                .base64EncodedString()).utf8))
    var numericText = String(decoding: valid, as: UTF8.self)
    if let marker = numericText.range(of: "\"byteCount\":" ) {
        let start = marker.upperBound
        var end = start
        while end < numericText.endIndex, numericText[end].isNumber {
            end = numericText.index(after: end)
        }
        numericText.replaceSubrange(start..<end, with: String(S0FLimits.payloadBytes + 1))
        append("payload-count-max-plus-one", Data(numericText.utf8))
    }
    let fixedLeaves = ["baseline.bytes", "proposal.bytes", "metadata.bin",
                       "intent.v1.json", "stage-ready.v1.json", "locator.v1.json"]
    if let fixedLeaf = fixedLeaves.first(where: { String(decoding: valid, as: UTF8.self).contains($0) }) {
        append("wrong-fixed-leaf", Data(String(decoding: valid, as: UTF8.self)
            .replacingOccurrences(of: fixedLeaf, with: "wrong-fixed-leaf").utf8))
    }
    for evidenceKey in ["replacementDirectorySynced", "stageFileSynced",
                        "replacementParentSynced", "sourceFileSynced", "sourceParentSynced"] {
        let token = "\"\(evidenceKey)\":true"
        if String(decoding: valid, as: UTF8.self).contains(token) {
            append("false-sync-\(evidenceKey)", Data(String(decoding: valid, as: UTF8.self)
                .replacingOccurrences(of: token, with: "\"\(evidenceKey)\":false").utf8))
        }
    }
    append("cap-plus-one", Data(repeating: 0x20, count: S0FLimits.recordBytes + 1))

    var visitedObjects = Set<Data>()
    func visit(_ object: Any) throws {
        if let dictionary = object as? [String: Any] {
            let keys = dictionary.keys.sorted()
            let signature = keys.joined(separator: ",")
            let original = try canonical(dictionary)
            if visitedObjects.insert(original).inserted, !keys.isEmpty {
                guard valid.range(of: original) != nil else { throw S0FError.invalidWire }

                var unknown = dictionary
                unknown["unknown"] = 1
                append("nested-unknown-\(signature)",
                       try replacingFirst(valid, original, with: canonical(unknown)))
                append("nested-null-\(signature)",
                       try replacingFirst(valid, original, with: Data("null".utf8)))
                append("nested-wrong-type-\(signature)",
                       try replacingFirst(valid, original, with: Data("\"wrong\"".utf8)))

                for key in keys {
                    guard let field = dictionary[key] else { throw S0FError.invalidWire }
                    var missing = dictionary
                    missing.removeValue(forKey: key)
                    append("nested-missing-\(signature)-\(key)",
                           try replacingFirst(valid, original, with: canonical(missing)))

                    let fieldValue = try canonical(field)
                    let duplicate = Data("{\"\(key)\":".utf8) + fieldValue +
                        Data(",".utf8) + Data(original.dropFirst())
                    append("nested-duplicate-\(signature)-\(key)",
                           try replacingFirst(valid, original, with: duplicate))

                    var nullField = dictionary
                    nullField[key] = NSNull()
                    append("nested-null-field-\(signature)-\(key)",
                           try replacingFirst(valid, original, with: canonical(nullField)))

                    var wrongField = dictionary
                    wrongField[key] = "wrong"
                    append("nested-wrong-field-\(signature)-\(key)",
                           try replacingFirst(valid, original, with: canonical(wrongField)))

                    if key == "byteCount" {
                        var tooLarge = dictionary
                        let isMetadataDigest = dictionary["sha256"] as? String ==
                            s0fDigest(S0FFixture.metadataBytes).sha256
                        tooLarge[key] = (isMetadataDigest ? S0FLimits.metadataBytes
                                          : S0FLimits.payloadBytes) + 1
                        append("nested-\(isMetadataDigest ? "metadata" : "payload")-count-max-plus-one-\(signature)",
                               try replacingFirst(valid, original, with: canonical(tooLarge)))
                    }
                    if ["rawLeaf", "directoryLeaf", "stageLeaf", "leaf"].contains(key) {
                        var tooLong = dictionary
                        tooLong[key] = Data(repeating: UInt8(ascii: "n"), count: 256)
                            .base64EncodedString()
                        append("nested-leaf-max-plus-one-\(signature)-\(key)",
                               try replacingFirst(valid, original, with: canonical(tooLong)))
                    }
                    if key == "containerPath" {
                        var tooLong = dictionary
                        tooLong[key] = Data(repeating: UInt8(ascii: "p"), count: 1_025)
                            .base64EncodedString()
                        append("nested-path-max-plus-one-\(signature)",
                               try replacingFirst(valid, original, with: canonical(tooLong)))
                    }
                }
            }
            for key in keys {
                guard let child = dictionary[key] else { throw S0FError.invalidWire }
                try visit(child)
            }
        } else if let array = object as? [Any] {
            for value in array { try visit(value) }
        }
    }
    try visit(root)
    return result
}

private func s0fLaunchMutations(_ valid: S0FChildLaunchV1) throws -> [(String, Data)] {
    let validBytes = try S0FWire.encode(valid)
    guard let root = try JSONSerialization.jsonObject(with: validBytes) as? [String: Any],
          let source = valid.sourceParent, let selection = valid.selection else {
        throw S0FError.invalidWire
    }

    func canonical(_ object: Any) throws -> Data {
        try JSONSerialization.data(withJSONObject: object,
                                   options: [.sortedKeys, .withoutEscapingSlashes, .fragmentsAllowed])
    }
    func replacingFirst(_ input: Data, _ needle: Data, with replacement: Data) throws -> Data {
        guard let range = input.range(of: needle) else { throw S0FError.invalidWire }
        var result = input
        result.replaceSubrange(range, with: replacement)
        return result
    }
    func differentUUID(_ value: String) -> String {
        let first = "00000000-0000-0000-0000-000000000001"
        return value == first ? "00000000-0000-0000-0000-000000000002" : first
    }
    func launch(role: S0FRole? = nil,
                control: S0FIdentityV1? = nil,
                bootstrap: S0FLaunchBootstrapV1? = nil,
                recovery: S0FLaunchDescriptorV1? = nil,
                sourceParent: S0FLaunchDescriptorV1?,
                selection launchSelection: S0FLaunchSelectionV1?,
                checkpoint: S0FCheckpointV1) -> S0FChildLaunchV1 {
        S0FChildLaunchV1(runToken: valid.runToken, role: role ?? valid.role,
                         controlDirectoryIdentity: control ?? valid.controlDirectoryIdentity,
                         bootstrap: bootstrap ?? valid.bootstrap,
                         recoveryRoot: recovery ?? valid.recoveryRoot,
                         sourceParent: sourceParent, selection: launchSelection,
                         checkpoint: checkpoint)
    }

    enum MutationScope: Hashable { case launch, cleanupCheckpoint }
    var result = [(String, Data)]()
    var seenByScope = [MutationScope: Set<Data>]()
    func append(_ label: String, _ bytes: Data, scope: MutationScope = .launch) {
        var seen = seenByScope[scope, default: Set<Data>()]
        guard bytes != validBytes, seen.insert(bytes).inserted else { return }
        seenByScope[scope] = seen
        result.append((label, bytes))
    }
    func append(_ label: String, _ value: S0FChildLaunchV1) throws {
        append(label, try S0FWire.encode(value))
    }

    append("zero", Data())
    append("truncated", Data(validBytes.dropLast()))
    append("malformed", Data("{".utf8))
    append("cap-plus-one", Data(repeating: 0x20, count: S0FLimits.launchBytes + 1))
    append("duplicate-top", Data("{\"schemaVersion\":1,".utf8) + Data(validBytes.dropFirst()))
    var unknownTop = root; unknownTop["unknown"] = 1
    append("unknown-top", try canonical(unknownTop))
    var missingTop = root; missingTop.removeValue(forKey: "recordKind")
    append("missing-top", try canonical(missingTop))
    append("schema-two", Data(String(decoding: validBytes, as: UTF8.self)
        .replacingOccurrences(of: "\"schemaVersion\":1", with: "\"schemaVersion\":2").utf8))
    append("wrong-kind", Data(String(decoding: validBytes, as: UTF8.self)
        .replacingOccurrences(of: "\"recordKind\":\"childLaunch\"",
                              with: "\"recordKind\":\"unknown\"").utf8))
    append("wrong-schema-type", Data(String(decoding: validBytes, as: UTF8.self)
        .replacingOccurrences(of: "\"schemaVersion\":1", with: "\"schemaVersion\":\"1\"").utf8))
    append("noncanonical-number", Data(String(decoding: validBytes, as: UTF8.self)
        .replacingOccurrences(of: "\"schemaVersion\":1", with: "\"schemaVersion\":01").utf8))
    append("noncanonical-run-token", Data(String(decoding: validBytes, as: UTF8.self)
        .replacingOccurrences(of: valid.runToken, with: valid.runToken.uppercased()).utf8))
    append("unknown-role", Data(String(decoding: validBytes, as: UTF8.self)
        .replacingOccurrences(of: "\"role\":\"\(valid.role.rawValue)\"",
                              with: "\"role\":\"unknown\"").utf8))

    var visitedObjects = Set<Data>()
    func visit(_ object: Any, using baseBytes: Data, labelScope: String? = nil) throws {
        guard let dictionary = object as? [String: Any] else { return }
        let keys = dictionary.keys.sorted()
        let signature = keys.joined(separator: ",")
        let original = try canonical(dictionary)
        if visitedObjects.insert(original).inserted, !keys.isEmpty {
            guard baseBytes.range(of: original) != nil else { throw S0FError.invalidWire }
            let prefix = labelScope.map { "\($0)-" } ?? ""
            let mutationScope: MutationScope = labelScope == nil ? .launch : .cleanupCheckpoint
            var unknown = dictionary; unknown["unknown"] = 1
            append("\(prefix)nested-unknown-\(signature)",
                   try replacingFirst(baseBytes, original, with: canonical(unknown)), scope: mutationScope)
            append("\(prefix)nested-null-\(signature)",
                   try replacingFirst(baseBytes, original, with: Data("null".utf8)), scope: mutationScope)
            append("\(prefix)nested-wrong-type-\(signature)",
                   try replacingFirst(baseBytes, original, with: Data("\"wrong\"".utf8)), scope: mutationScope)
            for key in keys {
                guard let field = dictionary[key] else { throw S0FError.invalidWire }
                var missing = dictionary; missing.removeValue(forKey: key)
                append("\(prefix)nested-missing-\(signature)-\(key)",
                       try replacingFirst(baseBytes, original, with: canonical(missing)), scope: mutationScope)
                let fieldValue = try canonical(field)
                let duplicate = Data("{\"\(key)\":".utf8) + fieldValue +
                    Data(",".utf8) + Data(original.dropFirst())
                append("\(prefix)nested-duplicate-\(signature)-\(key)",
                       try replacingFirst(baseBytes, original, with: duplicate), scope: mutationScope)
                var nullField = dictionary; nullField[key] = NSNull()
                append("\(prefix)nested-null-field-\(signature)-\(key)",
                       try replacingFirst(baseBytes, original, with: canonical(nullField)), scope: mutationScope)
                var wrongField = dictionary; wrongField[key] = "wrong"
                append("\(prefix)nested-wrong-field-\(signature)-\(key)",
                       try replacingFirst(baseBytes, original, with: canonical(wrongField)), scope: mutationScope)
            }
        }
        for key in keys {
            guard let child = dictionary[key] else { throw S0FError.invalidWire }
            try visit(child, using: baseBytes, labelScope: labelScope)
        }
    }
    try visit(root, using: validBytes)

    let cleanupSchemaLaunch = launch(
        sourceParent: source,
        selection: selection,
        checkpoint: S0FCheckpointV1(.cleanup(prefix: 1, subBoundary: .beforeMutation)))
    let cleanupSchemaBytes = try S0FWire.encode(cleanupSchemaLaunch)
    guard cleanupSchemaBytes.count <= S0FLimits.launchBytes,
          let cleanupSchemaRoot = try JSONSerialization.jsonObject(with: cleanupSchemaBytes) as? [String: Any],
          let cleanupCheckpoint = cleanupSchemaRoot["checkpoint"] else {
        throw S0FError.invalidWire
    }
    try visit(cleanupCheckpoint, using: cleanupSchemaBytes, labelScope: "cleanup-checkpoint")

    try append("reader-null-source",
               launch(sourceParent: nil, selection: selection, checkpoint: valid.checkpoint))
    try append("reader-null-selection",
               launch(sourceParent: source, selection: nil, checkpoint: valid.checkpoint))
    try append("reader-null-both",
               launch(sourceParent: nil, selection: nil, checkpoint: valid.checkpoint))
    try append("worker-null-source",
               launch(role: .worker, sourceParent: nil, selection: selection,
                      checkpoint: S0FCheckpointV1(.creation(.locatorWriteReturned))))
    try append("worker-null-selection",
               launch(role: .worker, sourceParent: source, selection: nil,
                      checkpoint: S0FCheckpointV1(.creation(.locatorWriteReturned))))
    try append("worker-null-both",
               launch(role: .worker, sourceParent: nil, selection: nil,
                      checkpoint: S0FCheckpointV1(.creation(.locatorWriteReturned))))
    try append("cleanup-null-source",
               launch(role: .cleanupResumer, sourceParent: nil, selection: selection,
                      checkpoint: S0FCheckpointV1(.cleanup(prefix: 1,
                                                            subBoundary: .beforeMutation))))
    try append("cleanup-null-selection",
               launch(role: .cleanupResumer, sourceParent: source, selection: nil,
                      checkpoint: S0FCheckpointV1(.cleanup(prefix: 1,
                                                            subBoundary: .beforeMutation))))
    try append("cleanup-null-both",
               launch(role: .cleanupResumer, sourceParent: nil, selection: nil,
                      checkpoint: S0FCheckpointV1(.cleanup(prefix: 1,
                                                            subBoundary: .beforeMutation))))
    try append("contender-with-authority",
               launch(role: .contender, sourceParent: source, selection: selection,
                      checkpoint: S0FCheckpointV1(.contention(.acquireRace))))
    try append("contender-source-only",
               launch(role: .contender, sourceParent: source, selection: nil,
                      checkpoint: S0FCheckpointV1(.contention(.acquireRace))))
    try append("contender-selection-only",
               launch(role: .contender, sourceParent: nil, selection: selection,
                      checkpoint: S0FCheckpointV1(.contention(.acquireRace))))
    try append("contender-creation",
               launch(role: .contender, sourceParent: nil, selection: nil,
                      checkpoint: S0FCheckpointV1(.creation(.locatorWriteReturned))))
    try append("contender-cleanup",
               launch(role: .contender, sourceParent: nil, selection: nil,
                      checkpoint: S0FCheckpointV1(.cleanup(prefix: 1,
                                                            subBoundary: .beforeMutation))))
    try append("reader-contention",
               launch(sourceParent: source, selection: selection,
                      checkpoint: S0FCheckpointV1(.contention(.acquireRace))))
    try append("worker-cleanup",
               launch(role: .worker, sourceParent: source, selection: selection,
                      checkpoint: S0FCheckpointV1(.cleanup(prefix: 1, subBoundary: .beforeMutation))))
    try append("cleanup-creation",
               launch(role: .cleanupResumer, sourceParent: source, selection: selection,
                      checkpoint: S0FCheckpointV1(.creation(.locatorWriteReturned))))
    try append("worker-contention",
               launch(role: .worker, sourceParent: source, selection: selection,
                      checkpoint: S0FCheckpointV1(.contention(.acquireRace))))
    try append("cleanup-contention",
               launch(role: .cleanupResumer, sourceParent: source, selection: selection,
                      checkpoint: S0FCheckpointV1(.contention(.acquireRace))))
    try append("unknown-boundary",
               launch(sourceParent: source, selection: selection,
                      checkpoint: S0FCheckpointV1(kind: "creation", boundary: "unknown",
                                                  prefix: nil, subBoundary: nil)))
    try append("cleanup-prefix-eleven",
               launch(role: .cleanupResumer, sourceParent: source, selection: selection,
                      checkpoint: S0FCheckpointV1(kind: "cleanup", boundary: nil,
                                                  prefix: 11, subBoundary: "beforeMutation")))
    try append("cleanup-prefix-zero-invalid-sub-boundary",
               launch(role: .cleanupResumer, sourceParent: source, selection: selection,
                      checkpoint: S0FCheckpointV1(kind: "cleanup", boundary: nil,
                                                  prefix: 0, subBoundary: "parentSyncReturned")))
    try append("source-fd-out-of-range",
               launch(sourceParent: S0FLaunchDescriptorV1(fd: 199, identity: source.identity),
                      selection: selection, checkpoint: valid.checkpoint))
    try append("recovery-fd-out-of-range",
               launch(recovery: S0FLaunchDescriptorV1(fd: 248, identity: valid.recoveryRoot.identity),
                      sourceParent: source, selection: selection, checkpoint: valid.checkpoint))
    try append("descriptor-collision",
               launch(sourceParent: S0FLaunchDescriptorV1(fd: valid.recoveryRoot.fd,
                                                          identity: source.identity),
                      selection: selection, checkpoint: valid.checkpoint))
    try append("bootstrap-profile-mismatch",
               launch(bootstrap: S0FLaunchBootstrapV1(
                    lockIdentity: valid.bootstrap.lockIdentity,
                    profileID: differentUUID(valid.bootstrap.profileID),
                    recoveryRootIdentity: valid.bootstrap.recoveryRootIdentity),
                      sourceParent: source, selection: selection, checkpoint: valid.checkpoint))
    try append("bootstrap-lock-mismatch",
               launch(bootstrap: S0FLaunchBootstrapV1(
                    lockIdentity: valid.bootstrap.lockIdentity.changingInode(),
                    profileID: valid.bootstrap.profileID,
                    recoveryRootIdentity: valid.bootstrap.recoveryRootIdentity),
                      sourceParent: source, selection: selection, checkpoint: valid.checkpoint))
    try append("bootstrap-recovery-mismatch",
               launch(bootstrap: S0FLaunchBootstrapV1(
                    lockIdentity: valid.bootstrap.lockIdentity,
                    profileID: valid.bootstrap.profileID,
                    recoveryRootIdentity: valid.bootstrap.recoveryRootIdentity.changingInode()),
                      sourceParent: source, selection: selection, checkpoint: valid.checkpoint))
    try append("launch-recovery-mismatch",
               launch(recovery: S0FLaunchDescriptorV1(fd: valid.recoveryRoot.fd,
                                                       identity: valid.recoveryRoot.identity.changingInode()),
                      sourceParent: source, selection: selection, checkpoint: valid.checkpoint))
    try append("source-identity-mismatch",
               launch(sourceParent: S0FLaunchDescriptorV1(fd: source.fd,
                                                          identity: source.identity.changingInode()),
                      selection: selection, checkpoint: valid.checkpoint))
    try append("selection-identity-mismatch",
               launch(sourceParent: source,
                      selection: S0FLaunchSelectionV1(identity: selection.identity.changingInode(),
                                                       sha256: selection.sha256),
                      checkpoint: valid.checkpoint))
    try append("selection-hash-mismatch",
               launch(sourceParent: source,
                      selection: S0FLaunchSelectionV1(identity: selection.identity,
                                                       sha256: String(repeating: "0", count: 64)),
                      checkpoint: valid.checkpoint))
    try append("control-directory-mismatch",
               launch(control: valid.controlDirectoryIdentity.changingInode(),
                      sourceParent: source, selection: selection, checkpoint: valid.checkpoint))
    return result
}

private enum S0FError: Error, Equatable {
    case activeExists, accessorChanged, childFailed, childOutput, corrupt, descriptorMismatch
    case duplicateEntry, invalidIdentity, invalidName, invalidState, invalidWire, missingEntry
    case noncanonical, oversized, sourceChanged, syncFailed, unexpectedKind, unknownEntry
    case unsupportedSchema, unsupportedVolume, verifiedMissing
}

private enum S0FKind: String, Codable { case regular, directory, symlink, other }

private struct S0FIdentityV1: Codable, Equatable, Hashable {
    let device: UInt64
    let inode: UInt64
    let generation: UInt64
    let kind: S0FKind
    let linkCount: UInt64
    let owner: UInt64
    let group: UInt64
    let permissions: UInt64
    let flags: UInt64

    init(device: UInt64, inode: UInt64, generation: UInt64, kind: S0FKind,
         linkCount: UInt64, owner: UInt64, group: UInt64, permissions: UInt64, flags: UInt64) {
        self.device = device; self.inode = inode; self.generation = generation; self.kind = kind
        self.linkCount = linkCount; self.owner = owner; self.group = group
        self.permissions = permissions; self.flags = flags
    }

    static func syntheticRegular(inode: UInt64 = UInt64.max, linkCount: UInt64 = UInt64.max) -> Self {
        Self(device: .max, inode: inode, generation: .max, kind: .regular, linkCount: linkCount,
             owner: UInt64(UInt32.max), group: UInt64(UInt32.max), permissions: 4_095,
             flags: UInt64(UInt32.max))
    }

    static func syntheticDirectory(inode: UInt64 = UInt64.max) -> Self {
        Self(device: .max, inode: inode, generation: .max, kind: .directory, linkCount: .max,
             owner: UInt64(UInt32.max), group: UInt64(UInt32.max), permissions: 4_095,
             flags: UInt64(UInt32.max))
    }

    var stable: S0FStableIdentity { S0FStableIdentity(device: device, inode: inode, generation: generation, kind: kind) }

    func changingInode() -> Self {
        Self(device: device, inode: inode &+ 1, generation: generation, kind: kind, linkCount: linkCount,
             owner: owner, group: group, permissions: permissions, flags: flags)
    }
}

private struct S0FStableIdentity: Equatable, Hashable {
    let device: UInt64
    let inode: UInt64
    let generation: UInt64
    let kind: S0FKind
}

private struct S0FTransactionV1: Codable, Equatable {
    let attemptID: String
    let profileID: String
    let transactionID: String
}

private struct S0FSlotV1: Codable, Equatable {
    let activeIdentity: S0FIdentityV1
    let lockIdentity: S0FIdentityV1
    let recoveryRootIdentity: S0FIdentityV1
    let slotGeneration: String
}

private struct S0FPayloadDigestV1: Codable, Equatable {
    let byteCount: UInt64
    let sha256: String
}

private struct S0FCopyV1: Codable, Equatable {
    let identity: S0FIdentityV1
    let leaf: String
    let payload: S0FPayloadDigestV1
}

private struct S0FRecordLinkV1: Codable, Equatable {
    let identity: S0FIdentityV1
    let leaf: String
    let sha256: String
}

private struct S0FLocatorLinkV1: Codable, Equatable {
    let identity: S0FIdentityV1
    let leaf: String
    let sha256: String
}

private struct S0FEndpointV1: Codable, Equatable {
    let identity: S0FIdentityV1
    let metadata: S0FPayloadDigestV1
    let payload: S0FPayloadDigestV1
}

private struct S0FSelectionSourceV1: Codable, Equatable {
    let originalIdentity: S0FIdentityV1
    let parentIdentity: S0FIdentityV1
    let rawLeaf: Data
}

private struct S0FSelectionReplacementV1: Codable, Equatable {
    let containerIdentity: S0FIdentityV1
    let containerPath: Data
    let directoryIdentity: S0FIdentityV1
    let directoryLeaf: Data
    let stageLeaf: Data
}

private struct S0FTrustedSelectionV1: Codable, Equatable {
    let schemaVersion: UInt64
    let recordKind: String
    let transaction: S0FTransactionV1
    let slot: S0FSlotV1
    let source: S0FSelectionSourceV1
    let replacement: S0FSelectionReplacementV1
}

private struct S0FLocatorSourceV1: Codable, Equatable {
    let parentIdentity: S0FIdentityV1
    let rawLeaf: Data
}

private struct S0FLocatorReplacementV1: Codable, Equatable {
    let containerIdentity: S0FIdentityV1
    let containerPath: Data
    let directoryIdentity: S0FIdentityV1
    let directoryLeaf: Data
    let stageLeaf: Data
}

private struct S0FLocatorV1: Codable, Equatable {
    let schemaVersion: UInt64
    let recordKind: String
    let transaction: S0FTransactionV1
    let slot: S0FSlotV1
    let source: S0FLocatorSourceV1
    let replacement: S0FLocatorReplacementV1
}

private struct S0FCopiesV1: Codable, Equatable {
    let baseline: S0FCopyV1
    let metadata: S0FCopyV1
    let proposal: S0FCopyV1
}

private struct S0FIntentSourceV1: Codable, Equatable {
    let baseline: S0FPayloadDigestV1
    let metadata: S0FPayloadDigestV1
    let originalIdentity: S0FIdentityV1
    let parentIdentity: S0FIdentityV1
    let rawLeaf: Data
}

private struct S0FRecordReplacementV1: Codable, Equatable {
    let containerIdentity: S0FIdentityV1
    let containerPath: Data
    let directoryIdentity: S0FIdentityV1
    let directoryLeaf: Data
    let locator: S0FLocatorLinkV1
    let stageLeaf: Data
}

private struct S0FIntentV1: Codable, Equatable {
    let schemaVersion: UInt64
    let recordKind: String
    let transaction: S0FTransactionV1
    let slot: S0FSlotV1
    let mutationRisk: String
    let copies: S0FCopiesV1
    let source: S0FIntentSourceV1
    let replacement: S0FRecordReplacementV1
}

private struct S0FStageReadyLinksV1: Codable, Equatable { let intent: S0FRecordLinkV1 }

private struct S0FStageReadySourceV1: Codable, Equatable {
    let originalIdentity: S0FIdentityV1
    let parentIdentity: S0FIdentityV1
    let rawLeaf: Data
}

private struct S0FStageV1: Codable, Equatable {
    let identity: S0FIdentityV1
    let metadata: S0FPayloadDigestV1
    let payload: S0FPayloadDigestV1
}

private struct S0FStageReadySyncEvidence: Codable, Equatable {
    let replacementDirectorySynced: Bool
    let stageFileSynced: Bool
    static let allTrue = Self(replacementDirectorySynced: true, stageFileSynced: true)
}

private struct S0FStageReadyV1: Codable, Equatable {
    let schemaVersion: UInt64
    let recordKind: String
    let transaction: S0FTransactionV1
    let slot: S0FSlotV1
    let recordLinks: S0FStageReadyLinksV1
    let source: S0FStageReadySourceV1
    let replacement: S0FRecordReplacementV1
    let stage: S0FStageV1
    let syncEvidence: S0FStageReadySyncEvidence
}

private struct S0FVerifiedLinksV1: Codable, Equatable {
    let intent: S0FRecordLinkV1
    let stageReady: S0FRecordLinkV1
}

private struct S0FVerifiedSourceV1: Codable, Equatable {
    let committed: S0FEndpointV1
    let original: S0FEndpointV1
    let parentIdentity: S0FIdentityV1
    let rawLeaf: Data
}

private struct S0FVerifiedStageV1: Codable, Equatable {
    let identity: S0FIdentityV1
    let leaf: Data
    let metadata: S0FPayloadDigestV1
    let payload: S0FPayloadDigestV1
}

private struct S0FVerifiedReplacementV1: Codable, Equatable {
    let containerIdentity: S0FIdentityV1
    let containerPath: Data
    let directoryIdentity: S0FIdentityV1
    let directoryLeaf: Data
    let locator: S0FLocatorLinkV1
    let stage: S0FVerifiedStageV1
}

private struct S0FVerifiedSyncEvidence: Codable, Equatable {
    let replacementParentSynced: Bool
    let sourceFileSynced: Bool
    let sourceParentSynced: Bool
    static let allTrue = Self(replacementParentSynced: true, sourceFileSynced: true, sourceParentSynced: true)
}

private struct S0FVerifiedV1: Codable, Equatable {
    let schemaVersion: UInt64
    let recordKind: String
    let cleanupPolicyVersion: UInt64
    let transaction: S0FTransactionV1
    let slot: S0FSlotV1
    let copies: S0FCopiesV1
    let recordLinks: S0FVerifiedLinksV1
    let source: S0FVerifiedSourceV1
    let replacement: S0FVerifiedReplacementV1
    let syncEvidence: S0FVerifiedSyncEvidence
}

private struct S0FLaunchBootstrapV1: Codable, Equatable {
    let lockIdentity: S0FIdentityV1
    let profileID: String
    let recoveryRootIdentity: S0FIdentityV1
}

private struct S0FLaunchDescriptorV1: Codable, Equatable {
    let fd: UInt64
    let identity: S0FIdentityV1
}

private struct S0FLaunchSelectionV1: Codable, Equatable {
    let identity: S0FIdentityV1
    let sha256: String
}

private struct S0FCheckpointV1: Codable, Equatable {
    let kind: String
    let boundary: String?
    let prefix: UInt64?
    let subBoundary: String?

    init(kind: String, boundary: String?, prefix: UInt64?, subBoundary: String?) {
        self.kind = kind; self.boundary = boundary; self.prefix = prefix; self.subBoundary = subBoundary
    }

    init(_ checkpoint: S0FCheckpoint) {
        switch checkpoint {
        case .creation(let value):
            kind = "creation"; boundary = value.rawValue; prefix = nil; subBoundary = nil
        case .cleanup(let value, let sub):
            kind = "cleanup"; boundary = nil; prefix = value; subBoundary = sub.rawValue
        case .contention(let value):
            kind = "contention"; boundary = value.rawValue; prefix = nil; subBoundary = nil
        }
    }

    var value: S0FCheckpoint? {
        switch kind {
        case "creation":
            guard prefix == nil, subBoundary == nil, let boundary,
                  let value = S0FCreationBoundary(rawValue: boundary) else { return nil }
            return .creation(value)
        case "cleanup":
            guard boundary == nil, let prefix, prefix <= 10, let subBoundary,
                  let value = S0FCleanupSubBoundary(rawValue: subBoundary),
                  prefix != 0 || value == .beforeMutation else { return nil }
            return .cleanup(prefix: prefix, subBoundary: value)
        case "contention":
            guard prefix == nil, subBoundary == nil, let boundary,
                  let value = S0FContentionBoundary(rawValue: boundary) else { return nil }
            return .contention(value)
        default: return nil
        }
    }

    private enum CodingKeys: String, CodingKey { case kind, boundary, prefix, subBoundary }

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

private struct S0FChildLaunchV1: Codable, Equatable {
    let schemaVersion: UInt64
    let recordKind: String
    let runToken: String
    let role: S0FRole
    let controlDirectoryIdentity: S0FIdentityV1
    let bootstrap: S0FLaunchBootstrapV1
    let recoveryRoot: S0FLaunchDescriptorV1
    let sourceParent: S0FLaunchDescriptorV1?
    let selection: S0FLaunchSelectionV1?
    let checkpoint: S0FCheckpointV1

    private enum CodingKeys: String, CodingKey {
        case schemaVersion, recordKind, runToken, role, controlDirectoryIdentity
        case bootstrap, recoveryRoot, sourceParent, selection, checkpoint
    }

    init(schemaVersion: UInt64 = 1, recordKind: String = "childLaunch", runToken: String,
         role: S0FRole, controlDirectoryIdentity: S0FIdentityV1,
         bootstrap: S0FLaunchBootstrapV1, recoveryRoot: S0FLaunchDescriptorV1,
         sourceParent: S0FLaunchDescriptorV1?, selection: S0FLaunchSelectionV1?,
         checkpoint: S0FCheckpointV1) {
        self.schemaVersion = schemaVersion; self.recordKind = recordKind; self.runToken = runToken
        self.role = role; self.controlDirectoryIdentity = controlDirectoryIdentity
        self.bootstrap = bootstrap; self.recoveryRoot = recoveryRoot; self.sourceParent = sourceParent
        self.selection = selection; self.checkpoint = checkpoint
    }

    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        schemaVersion = try values.decode(UInt64.self, forKey: .schemaVersion)
        recordKind = try values.decode(String.self, forKey: .recordKind)
        runToken = try values.decode(String.self, forKey: .runToken)
        role = try values.decode(S0FRole.self, forKey: .role)
        controlDirectoryIdentity = try values.decode(S0FIdentityV1.self, forKey: .controlDirectoryIdentity)
        bootstrap = try values.decode(S0FLaunchBootstrapV1.self, forKey: .bootstrap)
        recoveryRoot = try values.decode(S0FLaunchDescriptorV1.self, forKey: .recoveryRoot)
        if try values.decodeNil(forKey: .sourceParent) { sourceParent = nil }
        else { sourceParent = try values.decode(S0FLaunchDescriptorV1.self, forKey: .sourceParent) }
        if try values.decodeNil(forKey: .selection) { selection = nil }
        else { selection = try values.decode(S0FLaunchSelectionV1.self, forKey: .selection) }
        checkpoint = try values.decode(S0FCheckpointV1.self, forKey: .checkpoint)
    }

    func encode(to encoder: Encoder) throws {
        var values = encoder.container(keyedBy: CodingKeys.self)
        try values.encode(schemaVersion, forKey: .schemaVersion)
        try values.encode(recordKind, forKey: .recordKind)
        try values.encode(runToken, forKey: .runToken)
        try values.encode(role, forKey: .role)
        try values.encode(controlDirectoryIdentity, forKey: .controlDirectoryIdentity)
        try values.encode(bootstrap, forKey: .bootstrap)
        try values.encode(recoveryRoot, forKey: .recoveryRoot)
        if let sourceParent { try values.encode(sourceParent, forKey: .sourceParent) }
        else { try values.encodeNil(forKey: .sourceParent) }
        if let selection { try values.encode(selection, forKey: .selection) }
        else { try values.encodeNil(forKey: .selection) }
        try values.encode(checkpoint, forKey: .checkpoint)
    }
}

private struct S0FTransactionTuple: Equatable {
    let transaction: S0FTransactionV1
    let slot: S0FSlotV1
    let source: S0FSelectionSourceV1
    let replacement: S0FSelectionReplacementV1

    var selection: S0FTrustedSelectionV1 {
        S0FTrustedSelectionV1(schemaVersion: 1, recordKind: "trustedTransactionSelection",
                              transaction: transaction, slot: slot, source: source, replacement: replacement)
    }
}

private enum S0FWire {
    private static let allowedKeySets: [Set<String>] = [
        ["device", "inode", "generation", "kind", "linkCount", "owner", "group", "permissions", "flags"],
        ["attemptID", "profileID", "transactionID"],
        ["activeIdentity", "lockIdentity", "recoveryRootIdentity", "slotGeneration"],
        ["byteCount", "sha256"],
        ["identity", "leaf", "payload"],
        ["identity", "leaf", "sha256"],
        ["identity", "metadata", "payload"],
        ["baseline", "metadata", "proposal"],
        ["originalIdentity", "parentIdentity", "rawLeaf"],
        ["containerIdentity", "containerPath", "directoryIdentity", "directoryLeaf", "stageLeaf"],
        ["schemaVersion", "recordKind", "transaction", "slot", "source", "replacement"],
        ["parentIdentity", "rawLeaf"],
        ["baseline", "metadata", "originalIdentity", "parentIdentity", "rawLeaf"],
        ["containerIdentity", "containerPath", "directoryIdentity", "directoryLeaf", "locator", "stageLeaf"],
        ["schemaVersion", "recordKind", "transaction", "slot", "mutationRisk", "copies", "source", "replacement"],
        ["intent"],
        ["replacementDirectorySynced", "stageFileSynced"],
        ["schemaVersion", "recordKind", "transaction", "slot", "recordLinks", "source", "replacement", "stage", "syncEvidence"],
        ["intent", "stageReady"],
        ["committed", "original", "parentIdentity", "rawLeaf"],
        ["identity", "leaf", "metadata", "payload"],
        ["containerIdentity", "containerPath", "directoryIdentity", "directoryLeaf", "locator", "stage"],
        ["replacementParentSynced", "sourceFileSynced", "sourceParentSynced"],
        ["schemaVersion", "recordKind", "cleanupPolicyVersion", "transaction", "slot", "copies", "recordLinks", "source", "replacement", "syncEvidence"],
        ["lockIdentity", "profileID", "recoveryRootIdentity"],
        ["fd", "identity"],
        ["identity", "sha256"],
        ["kind", "boundary"],
        ["kind", "prefix", "subBoundary"],
        ["schemaVersion", "recordKind", "runToken", "role", "controlDirectoryIdentity", "bootstrap", "recoveryRoot", "sourceParent", "selection", "checkpoint"],
    ]

    static func encode<T: Encodable>(_ value: T) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let bytes = try encoder.encode(value)
        guard bytes.count <= S0FLimits.recordBytes || value is S0FChildLaunchV1 else { throw S0FError.oversized }
        return bytes
    }

    static func decode<T: Codable & Equatable>(_ type: T.Type, from data: Data, cap: Int) throws -> T {
        guard data.count <= cap else { throw S0FError.oversized }
        var scanner = S0FJSONScanner(data)
        try scanner.validate()
        let object = try JSONSerialization.jsonObject(with: data)
        try validateObjectKeys(object)
        let decoded: T
        do { decoded = try JSONDecoder().decode(T.self, from: data) }
        catch { throw S0FError.invalidWire }
        guard try encode(decoded) == data else { throw S0FError.noncanonical }
        try validateSemantic(decoded)
        return decoded
    }

    static func validateSemantic<T>(_ value: T) throws {
        switch value {
        case let identity as S0FIdentityV1:
            try validate(identity, expected: nil, singleLink: false)
        case let value as S0FTrustedSelectionV1: try validate(value)
        case let value as S0FLocatorV1: try validate(value)
        case let value as S0FIntentV1: try validate(value)
        case let value as S0FStageReadyV1: try validate(value)
        case let value as S0FVerifiedV1: try validate(value)
        case let value as S0FChildLaunchV1: try validate(value)
        default: break
        }
    }

    private static func validateObjectKeys(_ value: Any) throws {
        if let object = value as? [String: Any] {
            let keys = Set(object.keys)
            guard keys.count <= 32, allowedKeySets.contains(keys) else { throw S0FError.invalidWire }
            for nested in object.values { try validateObjectKeys(nested) }
        } else if let array = value as? [Any] {
            for nested in array { try validateObjectKeys(nested) }
        }
    }

    private static func validate(_ identity: S0FIdentityV1, expected: S0FKind?, singleLink: Bool) throws {
        guard identity.owner <= UInt64(UInt32.max), identity.group <= UInt64(UInt32.max),
              identity.permissions <= 4_095, identity.flags <= UInt64(UInt32.max),
              expected == nil || identity.kind == expected else { throw S0FError.invalidIdentity }
        if singleLink, identity.linkCount != 1 { throw S0FError.invalidIdentity }
    }

    private static func validateUUID(_ value: String) throws {
        guard let parsed = UUID(uuidString: value), parsed.uuidString.lowercased() == value else { throw S0FError.invalidWire }
    }

    private static func validateHash(_ value: String) throws {
        guard value.utf8.count == 64, value.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }) else {
            throw S0FError.invalidWire
        }
    }

    private static func validateLeaf(_ value: Data) throws {
        guard !value.isEmpty, value.count <= 255, !value.contains(0), !value.contains(UInt8(ascii: "/")),
              value != Data(".".utf8), value != Data("..".utf8) else { throw S0FError.invalidName }
    }

    private static func validatePath(_ value: Data) throws {
        guard !value.isEmpty, value.count <= 1_024, !value.contains(0),
              let string = String(data: value, encoding: .utf8), Data(string.utf8) == value else { throw S0FError.invalidName }
    }

    private static func validate(_ transaction: S0FTransactionV1) throws {
        try validateUUID(transaction.attemptID); try validateUUID(transaction.profileID); try validateUUID(transaction.transactionID)
    }

    private static func validate(_ slot: S0FSlotV1) throws {
        try validate(slot.activeIdentity, expected: .directory, singleLink: false)
        try validate(slot.lockIdentity, expected: .regular, singleLink: true)
        try validate(slot.recoveryRootIdentity, expected: .directory, singleLink: false)
        try validateUUID(slot.slotGeneration)
    }

    private static func validate(_ digest: S0FPayloadDigestV1, cap: UInt64) throws {
        guard digest.byteCount <= cap else { throw S0FError.oversized }
        try validateHash(digest.sha256)
    }

    private static func validate(_ copy: S0FCopyV1, leaf: String, cap: UInt64) throws {
        try validate(copy.identity, expected: .regular, singleLink: true)
        guard copy.leaf == leaf else { throw S0FError.invalidWire }
        try validate(copy.payload, cap: cap)
    }

    private static func validate(_ link: S0FRecordLinkV1, leaf: String) throws {
        try validate(link.identity, expected: .regular, singleLink: true)
        guard link.leaf == leaf else { throw S0FError.invalidWire }
        try validateHash(link.sha256)
    }

    private static func validate(_ link: S0FLocatorLinkV1) throws {
        try validate(link.identity, expected: .regular, singleLink: true)
        guard link.leaf == "locator.v1.json" else { throw S0FError.invalidWire }
        try validateHash(link.sha256)
    }

    private static func validate(_ copies: S0FCopiesV1) throws {
        try validate(copies.baseline, leaf: "baseline.bytes", cap: UInt64(S0FLimits.payloadBytes))
        try validate(copies.metadata, leaf: "metadata.bin", cap: UInt64(S0FLimits.metadataBytes))
        try validate(copies.proposal, leaf: "proposal.bytes", cap: UInt64(S0FLimits.payloadBytes))
    }

    private static func validate(_ value: S0FTrustedSelectionV1) throws {
        guard value.schemaVersion == 1, value.recordKind == "trustedTransactionSelection" else { throw S0FError.unsupportedSchema }
        try validate(value.transaction); try validate(value.slot)
        try validate(value.source.originalIdentity, expected: .regular, singleLink: true)
        try validate(value.source.parentIdentity, expected: .directory, singleLink: false)
        try validateLeaf(value.source.rawLeaf)
        try validate(value.replacement.containerIdentity, expected: .directory, singleLink: false)
        try validate(value.replacement.directoryIdentity, expected: .directory, singleLink: false)
        try validatePath(value.replacement.containerPath)
        try validateLeaf(value.replacement.directoryLeaf); try validateLeaf(value.replacement.stageLeaf)
        guard value.replacement.directoryLeaf != value.replacement.stageLeaf else { throw S0FError.invalidName }
    }

    private static func validate(_ value: S0FLocatorV1) throws {
        guard value.schemaVersion == 1, value.recordKind == "replacementLocator" else { throw S0FError.unsupportedSchema }
        try validate(value.transaction); try validate(value.slot)
        try validate(value.source.parentIdentity, expected: .directory, singleLink: false); try validateLeaf(value.source.rawLeaf)
        try validate(value.replacement.containerIdentity, expected: .directory, singleLink: false)
        try validate(value.replacement.directoryIdentity, expected: .directory, singleLink: false)
        try validatePath(value.replacement.containerPath)
        try validateLeaf(value.replacement.directoryLeaf); try validateLeaf(value.replacement.stageLeaf)
        guard value.replacement.directoryLeaf != value.replacement.stageLeaf else { throw S0FError.invalidName }
    }

    private static func validate(_ value: S0FIntentV1) throws {
        guard value.schemaVersion == 1, value.recordKind == "intent", value.mutationRisk == "mayFollowOrHaveOccurred" else {
            throw S0FError.unsupportedSchema
        }
        try validate(value.transaction); try validate(value.slot); try validate(value.copies)
        try validate(value.source.baseline, cap: UInt64(S0FLimits.payloadBytes))
        try validate(value.source.metadata, cap: UInt64(S0FLimits.metadataBytes))
        try validate(value.source.originalIdentity, expected: .regular, singleLink: true)
        try validate(value.source.parentIdentity, expected: .directory, singleLink: false); try validateLeaf(value.source.rawLeaf)
        try validateReplacement(value.replacement)
    }

    private static func validateReplacement(_ value: S0FRecordReplacementV1) throws {
        try validate(value.containerIdentity, expected: .directory, singleLink: false)
        try validate(value.directoryIdentity, expected: .directory, singleLink: false)
        try validatePath(value.containerPath); try validateLeaf(value.directoryLeaf); try validateLeaf(value.stageLeaf)
        guard value.directoryLeaf != value.stageLeaf else { throw S0FError.invalidName }
        try validate(value.locator)
    }

    private static func validate(_ value: S0FStageReadyV1) throws {
        guard value.schemaVersion == 1, value.recordKind == "stageReady",
              value.syncEvidence.replacementDirectorySynced, value.syncEvidence.stageFileSynced else { throw S0FError.unsupportedSchema }
        try validate(value.transaction); try validate(value.slot)
        try validate(value.recordLinks.intent, leaf: "intent.v1.json")
        try validate(value.source.originalIdentity, expected: .regular, singleLink: true)
        try validate(value.source.parentIdentity, expected: .directory, singleLink: false); try validateLeaf(value.source.rawLeaf)
        try validateReplacement(value.replacement)
        try validate(value.stage.identity, expected: .regular, singleLink: true)
        try validate(value.stage.metadata, cap: UInt64(S0FLimits.metadataBytes)); try validate(value.stage.payload, cap: UInt64(S0FLimits.payloadBytes))
    }

    private static func validate(_ value: S0FVerifiedV1) throws {
        guard value.schemaVersion == 1, value.recordKind == "verified", value.cleanupPolicyVersion == 1,
              value.syncEvidence.replacementParentSynced, value.syncEvidence.sourceFileSynced,
              value.syncEvidence.sourceParentSynced else { throw S0FError.unsupportedSchema }
        try validate(value.transaction); try validate(value.slot); try validate(value.copies)
        try validate(value.recordLinks.intent, leaf: "intent.v1.json")
        try validate(value.recordLinks.stageReady, leaf: "stage-ready.v1.json")
        for endpoint in [value.source.committed, value.source.original] {
            try validate(endpoint.identity, expected: .regular, singleLink: true)
            try validate(endpoint.metadata, cap: UInt64(S0FLimits.metadataBytes)); try validate(endpoint.payload, cap: UInt64(S0FLimits.payloadBytes))
        }
        try validate(value.source.parentIdentity, expected: .directory, singleLink: false); try validateLeaf(value.source.rawLeaf)
        try validate(value.replacement.containerIdentity, expected: .directory, singleLink: false)
        try validate(value.replacement.directoryIdentity, expected: .directory, singleLink: false)
        try validatePath(value.replacement.containerPath); try validateLeaf(value.replacement.directoryLeaf)
        try validate(value.replacement.locator)
        try validate(value.replacement.stage.identity, expected: .regular, singleLink: true)
        try validateLeaf(value.replacement.stage.leaf)
        try validate(value.replacement.stage.metadata, cap: UInt64(S0FLimits.metadataBytes))
        try validate(value.replacement.stage.payload, cap: UInt64(S0FLimits.payloadBytes))
    }

    private static func validate(_ value: S0FChildLaunchV1) throws {
        guard value.schemaVersion == 1, value.recordKind == "childLaunch" else { throw S0FError.unsupportedSchema }
        try validateUUID(value.runToken); try validateUUID(value.bootstrap.profileID)
        try validate(value.controlDirectoryIdentity, expected: .directory, singleLink: false)
        try validate(value.bootstrap.lockIdentity, expected: .regular, singleLink: true)
        try validate(value.bootstrap.recoveryRootIdentity, expected: .directory, singleLink: false)
        try validate(value.recoveryRoot.identity, expected: .directory, singleLink: false)
        guard (224...247).contains(value.recoveryRoot.fd), let checkpoint = value.checkpoint.value else { throw S0FError.invalidWire }
        switch value.role {
        case .contender:
            guard value.sourceParent == nil, value.selection == nil,
                  case .contention = checkpoint else { throw S0FError.invalidWire }
        case .worker:
            guard let source = value.sourceParent, let selection = value.selection,
                  (200...223).contains(source.fd), source.fd != value.recoveryRoot.fd,
                  case .creation = checkpoint else { throw S0FError.invalidWire }
            try validate(source.identity, expected: .directory, singleLink: false); try validate(selection.identity, expected: .regular, singleLink: true); try validateHash(selection.sha256)
        case .reader:
            guard let source = value.sourceParent, let selection = value.selection,
                  (200...223).contains(source.fd), source.fd != value.recoveryRoot.fd else { throw S0FError.invalidWire }
            if case .contention = checkpoint { throw S0FError.invalidWire }
            try validate(source.identity, expected: .directory, singleLink: false); try validate(selection.identity, expected: .regular, singleLink: true); try validateHash(selection.sha256)
        case .cleanupResumer:
            guard let source = value.sourceParent, let selection = value.selection,
                  (200...223).contains(source.fd), source.fd != value.recoveryRoot.fd,
                  case .cleanup = checkpoint else { throw S0FError.invalidWire }
            try validate(source.identity, expected: .directory, singleLink: false); try validate(selection.identity, expected: .regular, singleLink: true); try validateHash(selection.sha256)
        }
    }
}

private struct S0FJSONScanner {
    private let bytes: [UInt8]
    private var index = 0
    private let maximumDepth = 16

    init(_ data: Data) { bytes = Array(data) }

    mutating func validate() throws {
        guard !bytes.isEmpty else { throw S0FError.corrupt }
        try value(depth: 0)
        guard index == bytes.count else { throw S0FError.noncanonical }
    }

    private mutating func value(depth: Int) throws {
        guard index < bytes.count else { throw S0FError.corrupt }
        switch bytes[index] {
        case 123: guard depth < maximumDepth else { throw S0FError.corrupt }; try object(depth: depth + 1)
        case 91: guard depth < maximumDepth else { throw S0FError.corrupt }; try array(depth: depth + 1)
        case 34: _ = try string()
        case 116: try literal("true")
        case 102: try literal("false")
        case 110: try literal("null")
        case 48...57: try unsignedInteger()
        default: throw S0FError.corrupt
        }
    }

    private mutating func object(depth: Int) throws {
        index += 1
        if consume(125) { return }
        var keys = Set<String>()
        while true {
            let token = try string()
            guard let key = try JSONSerialization.jsonObject(with: Data(bytes[token]), options: .fragmentsAllowed) as? String,
                  keys.count < 32, keys.insert(key).inserted, consume(58) else { throw S0FError.corrupt }
            try value(depth: depth)
            if consume(125) { return }
            guard consume(44) else { throw S0FError.corrupt }
        }
    }

    private mutating func array(depth: Int) throws {
        index += 1
        if consume(93) { return }
        while true {
            try value(depth: depth)
            if consume(93) { return }
            guard consume(44) else { throw S0FError.corrupt }
        }
    }

    private mutating func string() throws -> Range<Int> {
        let start = index
        guard consume(34) else { throw S0FError.corrupt }
        while index < bytes.count {
            let byte = bytes[index]; index += 1
            if byte == 34 { return start..<index }
            guard byte >= 32 else { throw S0FError.corrupt }
            if byte == 92 {
                guard index < bytes.count else { throw S0FError.corrupt }
                let escaped = bytes[index]; index += 1
                if escaped == 117 {
                    guard index + 4 <= bytes.count, bytes[index..<(index + 4)].allSatisfy({
                        (48...57).contains($0) || (65...70).contains($0) || (97...102).contains($0)
                    }) else { throw S0FError.corrupt }
                    index += 4
                } else if ![34, 47, 92, 98, 102, 110, 114, 116].contains(escaped) { throw S0FError.corrupt }
            }
        }
        throw S0FError.corrupt
    }

    private mutating func unsignedInteger() throws {
        let start = index
        if bytes[index] == 48 { index += 1; guard index == bytes.count || !((48...57).contains(bytes[index])) else { throw S0FError.noncanonical } }
        else { while index < bytes.count, (48...57).contains(bytes[index]) { index += 1 } }
        guard index > start else { throw S0FError.corrupt }
    }

    private mutating func literal(_ value: String) throws {
        let data = Array(value.utf8)
        guard index + data.count <= bytes.count, Array(bytes[index..<(index + data.count)]) == data else { throw S0FError.corrupt }
        index += data.count
    }

    private mutating func consume(_ byte: UInt8) -> Bool {
        guard index < bytes.count, bytes[index] == byte else { return false }
        index += 1; return true
    }
}

private enum S0FMaximumShapes {
    private static let uuid = "ffffffff-ffff-ffff-ffff-ffffffffffff"
    private static let hash = String(repeating: "f", count: 64)
    private static let path = Data(repeating: UInt8(ascii: "p"), count: 1_024)
    private static let sourceLeaf = Data(repeating: UInt8(ascii: "s"), count: 255)
    private static let directoryLeaf = Data(repeating: UInt8(ascii: "d"), count: 255)
    private static let stageLeaf = Data(repeating: UInt8(ascii: "t"), count: 255)
    private static let regular = S0FIdentityV1.syntheticRegular()
    private static let directory = S0FIdentityV1.syntheticDirectory()
    private static let transaction = S0FTransactionV1(attemptID: uuid, profileID: uuid, transactionID: uuid)
    private static let slot = S0FSlotV1(activeIdentity: directory, lockIdentity: regular,
                                        recoveryRootIdentity: directory, slotGeneration: uuid)
    private static let payload = S0FPayloadDigestV1(byteCount: UInt64(S0FLimits.payloadBytes), sha256: hash)
    private static let metadata = S0FPayloadDigestV1(byteCount: UInt64(S0FLimits.metadataBytes), sha256: hash)
    private static let copies = S0FCopiesV1(
        baseline: S0FCopyV1(identity: regular, leaf: "baseline.bytes", payload: payload),
        metadata: S0FCopyV1(identity: regular, leaf: "metadata.bin", payload: metadata),
        proposal: S0FCopyV1(identity: regular, leaf: "proposal.bytes", payload: payload)
    )
    private static let locatorLink = S0FLocatorLinkV1(identity: regular, leaf: "locator.v1.json", sha256: hash)
    private static let replacement = S0FRecordReplacementV1(
        containerIdentity: directory, containerPath: path, directoryIdentity: directory,
        directoryLeaf: directoryLeaf, locator: locatorLink, stageLeaf: stageLeaf
    )

    static func encodedSizes() throws ->
        (locator: Int, intent: Int, stageReady: Int, verified: Int, selection: Int, launch: Int) {
        let locator = S0FLocatorV1(
            schemaVersion: 1, recordKind: "replacementLocator", transaction: transaction, slot: slot,
            source: S0FLocatorSourceV1(parentIdentity: directory, rawLeaf: sourceLeaf),
            replacement: S0FLocatorReplacementV1(containerIdentity: directory, containerPath: path,
                                                  directoryIdentity: directory, directoryLeaf: directoryLeaf,
                                                  stageLeaf: stageLeaf)
        )
        let intent = S0FIntentV1(
            schemaVersion: 1, recordKind: "intent", transaction: transaction, slot: slot,
            mutationRisk: "mayFollowOrHaveOccurred", copies: copies,
            source: S0FIntentSourceV1(baseline: payload, metadata: metadata, originalIdentity: regular,
                                      parentIdentity: directory, rawLeaf: sourceLeaf),
            replacement: replacement
        )
        let intentLink = S0FRecordLinkV1(identity: regular, leaf: "intent.v1.json", sha256: hash)
        let stageReady = S0FStageReadyV1(
            schemaVersion: 1, recordKind: "stageReady", transaction: transaction, slot: slot,
            recordLinks: S0FStageReadyLinksV1(intent: intentLink),
            source: S0FStageReadySourceV1(originalIdentity: regular, parentIdentity: directory, rawLeaf: sourceLeaf),
            replacement: replacement,
            stage: S0FStageV1(identity: regular, metadata: metadata, payload: payload),
            syncEvidence: .allTrue
        )
        let stageLink = S0FRecordLinkV1(identity: regular, leaf: "stage-ready.v1.json", sha256: hash)
        let endpoint = S0FEndpointV1(identity: regular, metadata: metadata, payload: payload)
        let verified = S0FVerifiedV1(
            schemaVersion: 1, recordKind: "verified", cleanupPolicyVersion: 1,
            transaction: transaction, slot: slot, copies: copies,
            recordLinks: S0FVerifiedLinksV1(intent: intentLink, stageReady: stageLink),
            source: S0FVerifiedSourceV1(committed: endpoint, original: endpoint,
                                        parentIdentity: directory, rawLeaf: sourceLeaf),
            replacement: S0FVerifiedReplacementV1(
                containerIdentity: directory, containerPath: path, directoryIdentity: directory,
                directoryLeaf: directoryLeaf, locator: locatorLink,
                stage: S0FVerifiedStageV1(identity: regular, leaf: stageLeaf, metadata: metadata, payload: payload)
            ), syncEvidence: .allTrue
        )
        let selectionValue = S0FTrustedSelectionV1(
            schemaVersion: 1, recordKind: "trustedTransactionSelection",
            transaction: transaction, slot: slot,
            source: S0FSelectionSourceV1(originalIdentity: regular,
                                          parentIdentity: directory, rawLeaf: sourceLeaf),
            replacement: S0FSelectionReplacementV1(
                containerIdentity: directory, containerPath: path,
                directoryIdentity: directory, directoryLeaf: directoryLeaf,
                stageLeaf: stageLeaf))
        let launch = S0FChildLaunchV1(
            runToken: uuid, role: .cleanupResumer, controlDirectoryIdentity: directory,
            bootstrap: S0FLaunchBootstrapV1(lockIdentity: regular, profileID: uuid, recoveryRootIdentity: directory),
            recoveryRoot: S0FLaunchDescriptorV1(fd: 247, identity: directory),
            sourceParent: S0FLaunchDescriptorV1(fd: 223, identity: directory),
            selection: S0FLaunchSelectionV1(identity: regular, sha256: hash),
            checkpoint: S0FCheckpointV1(.cleanup(prefix: 10, subBoundary: .parentSyncReturned))
        )
        for invalid in [locator as Any, intent as Any, stageReady as Any, verified as Any,
                        selectionValue as Any, launch as Any] {
            do {
                try S0FWire.validateSemantic(invalid)
                throw S0FError.invalidState
            } catch S0FError.invalidIdentity {
                // The lexical maximum deliberately has a non-single-link regular identity.
            }
        }
        return (try S0FWire.encode(locator).count, try S0FWire.encode(intent).count,
                try S0FWire.encode(stageReady).count, try S0FWire.encode(verified).count,
                try S0FWire.encode(selectionValue).count,
                try S0FWire.encode(launch).count)
    }

    @discardableResult
    static func requireAcceptedBounds() throws ->
        (locator: Int, intent: Int, stageReady: Int, verified: Int, selection: Int, launch: Int) {
        let sizes = try encodedSizes()
        guard sizes.locator == 4_220, sizes.intent == 6_190,
              sizes.stageReady == 5_688, sizes.verified == 7_904,
              sizes.launch == 1_838,
              sizes.locator <= S0FLimits.recordBytes,
              sizes.intent <= S0FLimits.recordBytes,
              sizes.stageReady <= S0FLimits.recordBytes,
              sizes.verified <= S0FLimits.recordBytes,
              sizes.selection <= S0FLimits.recordBytes,
              sizes.launch <= S0FLimits.launchBytes else {
            throw S0FError.oversized
        }
        return sizes
    }
}

private struct S0FObservation: Equatable {
    let identity: S0FIdentityV1
    let byteCount: Int64
}

private struct S0FSnapshot: Equatable {
    let sourceIdentity: S0FStableIdentity
    let sourceBytes: Data
    let sentinelBytes: Data
    let activeNames: Set<Data>
    let replacementNames: Set<Data>
    let activeFiles: [Data: S0FFileFingerprint]
    let replacementFiles: [Data: S0FFileFingerprint]
}

private struct S0FFileFingerprint: Equatable {
    let identity: S0FStableIdentity
    let byteCount: Int64
    let sha256: String
}

private struct S0FOwnedObjectKey: Hashable {
    let parent: S0FStableIdentity
    let name: Data
}

private final class S0FAudit {
    var sourceWritableOpenCount = 0
    var sourceMutationCount = 0
    var sourceParentMutationCount = 0
    var exchangeCount = 0
    var creationCount = 0
    var removalCount = 0
    var verifiedFileSyncCount = 0
    var directorySyncCount = 0
    var failNextVerifiedFileSync = false
    var failNextActiveDirectorySync = false

    func snapshot() -> S0FAuditSnapshot {
        S0FAuditSnapshot(sourceWritableOpenCount: sourceWritableOpenCount,
                         sourceMutationCount: sourceMutationCount,
                         sourceParentMutationCount: sourceParentMutationCount,
                         exchangeCount: exchangeCount, creationCount: creationCount,
                         removalCount: removalCount, verifiedFileSyncCount: verifiedFileSyncCount,
                         directorySyncCount: directorySyncCount)
    }
}

private struct S0FAuditSnapshot: Equatable {
    let sourceWritableOpenCount: Int
    let sourceMutationCount: Int
    let sourceParentMutationCount: Int
    let exchangeCount: Int
    let creationCount: Int
    let removalCount: Int
    let verifiedFileSyncCount: Int
    let directorySyncCount: Int
}

private enum S0FCleanupRemovalTarget {
    case stage(S0FIdentityV1)
    case locator(S0FIdentityV1)
    case replacementDirectory
    case baseline(S0FIdentityV1)
    case proposal(S0FIdentityV1)
    case metadata(S0FIdentityV1)
    case intent(S0FIdentityV1)
    case stageReady(S0FIdentityV1)
    case verified(S0FIdentityV1)
    case activeDirectory
}

private func s0fCleanupRemovalTarget(_ operation: Int,
                                     validated: S0FValidatedCleanupState) throws -> S0FCleanupRemovalTarget {
    switch operation {
    case 1:
        guard let identity = validated.observed.stage else { throw S0FError.missingEntry }
        return .stage(identity)
    case 2:
        guard let identity = validated.observed.locator else { throw S0FError.missingEntry }
        return .locator(identity)
    case 3: return .replacementDirectory
    case 4:
        guard let identity = validated.observed.baseline else { throw S0FError.missingEntry }
        return .baseline(identity)
    case 5:
        guard let identity = validated.observed.proposal else { throw S0FError.missingEntry }
        return .proposal(identity)
    case 6:
        guard let identity = validated.observed.metadata else { throw S0FError.missingEntry }
        return .metadata(identity)
    case 7:
        guard let identity = validated.observed.intent else { throw S0FError.missingEntry }
        return .intent(identity)
    case 8:
        guard let identity = validated.observed.stageReady else { throw S0FError.missingEntry }
        return .stageReady(identity)
    case 9:
        guard let identity = validated.observed.verified else { throw S0FError.missingEntry }
        return .verified(identity)
    case 10: return .activeDirectory
    default: throw S0FError.invalidState
    }
}

private final class S0FCleanupFilesystem {
    private let audit: S0FAudit
    private let tuple: S0FTransactionTuple
    private let recoveryFD: Int32
    private let activeFD: Int32
    private let replacementContainerFD: Int32
    private let replacementDirectoryFD: Int32

    init(audit: S0FAudit, tuple: S0FTransactionTuple, recoveryFD: Int32, activeFD: Int32,
         replacementContainerFD: Int32, replacementDirectoryFD: Int32) {
        self.audit = audit; self.tuple = tuple; self.recoveryFD = recoveryFD; self.activeFD = activeFD
        self.replacementContainerFD = replacementContainerFD
        self.replacementDirectoryFD = replacementDirectoryFD
    }

    func remove(_ target: S0FCleanupRemovalTarget) throws {
        switch target {
        case .stage(let expected):
            guard replacementDirectoryFD >= 0 else { throw S0FError.missingEntry }
            try s0fRemoveObservedExact(parentFD: replacementDirectoryFD,
                                       name: S0FNames.stage, identity: expected)
        case .locator(let expected):
            guard replacementDirectoryFD >= 0 else { throw S0FError.missingEntry }
            try s0fRemoveObservedExact(parentFD: replacementDirectoryFD,
                                       name: S0FNames.locator, identity: expected)
        case .replacementDirectory:
            guard replacementDirectoryFD >= 0,
                  try s0fDirectoryNames(replacementDirectoryFD, maximum: 1).isEmpty,
                  s0fIdentityMatches(try s0fRequiredObject(replacementContainerFD,
                                                           tuple.replacement.directoryLeaf).identity,
                                     tuple.replacement.directoryIdentity),
                  s0fWithName(tuple.replacement.directoryLeaf, {
                      Darwin.unlinkat(replacementContainerFD, $0, AT_REMOVEDIR)
                  }) == 0 else { throw S0FError.invalidState }
        case .baseline(let expected):
            try s0fRemoveObservedExact(parentFD: activeFD, name: S0FNames.baseline, identity: expected)
        case .proposal(let expected):
            try s0fRemoveObservedExact(parentFD: activeFD, name: S0FNames.proposal, identity: expected)
        case .metadata(let expected):
            try s0fRemoveObservedExact(parentFD: activeFD, name: S0FNames.metadata, identity: expected)
        case .intent(let expected):
            try s0fRemoveObservedExact(parentFD: activeFD, name: S0FNames.intent, identity: expected)
        case .stageReady(let expected):
            try s0fRemoveObservedExact(parentFD: activeFD, name: S0FNames.stageReady, identity: expected)
        case .verified(let expected):
            try s0fRemoveObservedExact(parentFD: activeFD, name: S0FNames.verified, identity: expected)
        case .activeDirectory:
            guard try s0fDirectoryNames(activeFD, maximum: 1).isEmpty,
                  s0fIdentityMatches(try s0fRequiredObject(recoveryFD, S0FNames.active).identity,
                                     tuple.slot.activeIdentity),
                  s0fWithName(S0FNames.active, { Darwin.unlinkat(recoveryFD, $0, AT_REMOVEDIR) }) == 0 else {
                throw S0FError.invalidState
            }
        }
        audit.removalCount += 1
    }

    func syncParent(after operation: Int) throws {
        let descriptor: Int32
        switch operation {
        case 1, 2: descriptor = replacementDirectoryFD
        case 3: descriptor = replacementContainerFD
        case 4...9: descriptor = activeFD
        case 10: descriptor = recoveryFD
        default: throw S0FError.invalidState
        }
        guard descriptor >= 0, Darwin.fsync(descriptor) == 0 else { throw s0fPOSIXError() }
        audit.directorySyncCount += 1
    }

    func assertNoForbiddenCapabilityWasUsed() throws {
        guard audit.sourceWritableOpenCount == 0, audit.sourceMutationCount == 0,
              audit.sourceParentMutationCount == 0, audit.exchangeCount == 0,
              audit.creationCount == 0 else { throw S0FError.invalidState }
    }
}

private final class S0FVerifiedDurableResyncOperation {
    private let audit: S0FAudit
    private let activeFD: Int32
    private let verifiedFD: Int32
    private let expected: S0FIdentityV1
    private var consumed = false

    init(audit: S0FAudit, activeFD: Int32,
         verifiedFD: Int32, expected: S0FIdentityV1) {
        self.audit = audit
        self.activeFD = activeFD
        self.verifiedFD = verifiedFD
        self.expected = expected
    }

    func perform() throws {
        guard !consumed else { throw S0FError.invalidState }
        consumed = true
        guard s0fIdentityMatches(try s0fObservation(verifiedFD).identity,
                                 expected),
              s0fIdentityMatches(try s0fRequiredObject(activeFD,
                                                        S0FNames.verified).identity,
                                 expected) else {
            throw S0FError.invalidIdentity
        }
        if audit.failNextVerifiedFileSync { throw S0FError.syncFailed }
        guard Darwin.fsync(verifiedFD) == 0 else { throw s0fPOSIXError() }
        audit.verifiedFileSyncCount += 1
        guard s0fIdentityMatches(try s0fObservation(verifiedFD).identity,
                                 expected),
              s0fIdentityMatches(try s0fRequiredObject(activeFD,
                                                        S0FNames.verified).identity,
                                 expected) else {
            throw S0FError.invalidIdentity
        }
        if audit.failNextActiveDirectorySync { throw S0FError.syncFailed }
        guard Darwin.fsync(activeFD) == 0 else { throw s0fPOSIXError() }
        audit.directorySyncCount += 1
    }
}

private struct S0FValidatedCleanupState {
    let prefix: Int
    let verified: S0FVerifiedV1
    let verifiedIdentity: S0FStableIdentity
    let observed: S0FCleanupObservedIdentities
}

private struct S0FCleanupObservedIdentities {
    var stage: S0FIdentityV1?
    var locator: S0FIdentityV1?
    var baseline: S0FIdentityV1?
    var proposal: S0FIdentityV1?
    var metadata: S0FIdentityV1?
    var intent: S0FIdentityV1?
    var stageReady: S0FIdentityV1?
    var verified: S0FIdentityV1?
}

private func s0fValidateCleanupState(recoveryFD: Int32, activeFD: Int32, sourceFD: Int32,
                                     replacementContainerFD: Int32,
                                     tuple: S0FTransactionTuple) throws -> S0FValidatedCleanupState {
    let recovery = try s0fCheckedDirectory(recoveryFD).identity
    let active = try s0fCheckedDirectory(activeFD).identity
    let sourceParent = try s0fCheckedDirectory(sourceFD).identity
    let container = try s0fCheckedDirectory(replacementContainerFD).identity
    let lock = try s0fRequiredObject(recoveryFD, S0FNames.lock)
    guard s0fIdentityMatches(recovery, tuple.slot.recoveryRootIdentity),
          s0fIdentityMatches(active, tuple.slot.activeIdentity),
          s0fIdentityMatches(sourceParent, tuple.source.parentIdentity),
          s0fIdentityMatches(container, tuple.replacement.containerIdentity),
          s0fIdentityMatches(lock.identity, tuple.slot.lockIdentity),
          lock.identity.kind == .regular, lock.identity.linkCount == 1,
          lock.identity.owner == UInt64(geteuid()), lock.identity.permissions == 0o600,
          lock.identity.flags == 0, lock.byteCount == 0,
          try s0fDirectoryNames(recoveryFD, maximum: 3) == Set([S0FNames.lock, S0FNames.active]),
          let activeAtName = try s0fObject(recoveryFD, S0FNames.active),
          s0fIdentityMatches(activeAtName.identity, tuple.slot.activeIdentity) else {
        throw S0FError.descriptorMismatch
    }

    let activeNames = try s0fDirectoryNames(activeFD, maximum: 7)
    let fullActive = Set([S0FNames.baseline, S0FNames.proposal, S0FNames.metadata,
                          S0FNames.intent, S0FNames.stageReady, S0FNames.verified])
    let suffixes: [(Set<Data>, Int)] = [
        (Set([S0FNames.proposal, S0FNames.metadata, S0FNames.intent,
              S0FNames.stageReady, S0FNames.verified]), 4),
        (Set([S0FNames.metadata, S0FNames.intent, S0FNames.stageReady, S0FNames.verified]), 5),
        (Set([S0FNames.intent, S0FNames.stageReady, S0FNames.verified]), 6),
        (Set([S0FNames.stageReady, S0FNames.verified]), 7),
        (Set([S0FNames.verified]), 8),
    ]

    let replacementObject = try s0fObject(replacementContainerFD, tuple.replacement.directoryLeaf)
    var replacementFD: Int32 = -1
    var replacementNames = Set<Data>()
    if let replacementObject {
        guard s0fIdentityMatches(replacementObject.identity, tuple.replacement.directoryIdentity) else {
            throw S0FError.descriptorMismatch
        }
        replacementFD = try s0fOpenDirectory(parentFD: replacementContainerFD,
                                               name: tuple.replacement.directoryLeaf)
        replacementNames = try s0fDirectoryNames(replacementFD, maximum: 3)
    }
    defer { if replacementFD >= 0 { Darwin.close(replacementFD) } }

    let prefix: Int
    if activeNames == fullActive {
        if replacementFD >= 0, replacementNames == Set([S0FNames.locator, S0FNames.stage]) { prefix = 0 }
        else if replacementFD >= 0, replacementNames == Set([S0FNames.locator]) { prefix = 1 }
        else if replacementFD >= 0, replacementNames.isEmpty { prefix = 2 }
        else if replacementFD < 0 { prefix = 3 }
        else { throw S0FError.unknownEntry }
    } else if let suffix = suffixes.first(where: { $0.0 == activeNames }), replacementFD < 0 {
        prefix = suffix.1
    } else {
        throw S0FError.invalidState
    }

    let verifiedObject = try s0fRequiredObject(activeFD, S0FNames.verified)
    let verifiedBytes = try s0fReadFile(parentFD: activeFD, name: S0FNames.verified,
                                        maximum: S0FLimits.recordBytes)
    let verified = try S0FWire.decode(S0FVerifiedV1.self, from: verifiedBytes,
                                      cap: S0FLimits.recordBytes)
    guard try s0fRequiredObject(activeFD, S0FNames.verified).identity.stable == verifiedObject.identity.stable,
          verified.transaction == tuple.transaction,
          s0fIdentityMatches(verified.slot.activeIdentity, tuple.slot.activeIdentity),
          s0fIdentityMatches(verified.slot.lockIdentity, tuple.slot.lockIdentity),
          s0fIdentityMatches(verified.slot.recoveryRootIdentity, tuple.slot.recoveryRootIdentity),
          verified.slot.slotGeneration == tuple.slot.slotGeneration,
          s0fIdentityMatches(verified.source.parentIdentity, tuple.source.parentIdentity),
          verified.source.rawLeaf == tuple.source.rawLeaf,
          s0fIdentityMatches(verified.source.original.identity, tuple.source.originalIdentity),
          s0fIdentityMatches(verified.replacement.containerIdentity, tuple.replacement.containerIdentity),
          verified.replacement.containerPath == tuple.replacement.containerPath,
          s0fIdentityMatches(verified.replacement.directoryIdentity, tuple.replacement.directoryIdentity),
          verified.replacement.directoryLeaf == tuple.replacement.directoryLeaf,
          verified.replacement.stage.leaf == tuple.replacement.stageLeaf,
          verified.copies.baseline.payload == s0fDigest(S0FFixture.baselineBytes),
          verified.copies.proposal.payload == s0fDigest(S0FFixture.proposalBytes),
          verified.copies.metadata.payload == s0fDigest(S0FFixture.metadataBytes),
          verified.source.committed.payload == s0fDigest(S0FFixture.proposalBytes),
          verified.source.committed.metadata == s0fDigest(S0FFixture.metadataBytes),
          verified.source.original.payload == s0fDigest(S0FFixture.baselineBytes),
          verified.source.original.metadata == s0fDigest(S0FFixture.metadataBytes),
          verified.replacement.stage.payload == s0fDigest(S0FFixture.baselineBytes),
          verified.replacement.stage.metadata == s0fDigest(S0FFixture.metadataBytes) else {
        throw S0FError.invalidState
    }

    let sourceObject = try s0fRequiredObject(sourceFD, tuple.source.rawLeaf)
    guard s0fIdentityMatches(sourceObject.identity, verified.source.committed.identity),
          try s0fReadFile(parentFD: sourceFD, name: tuple.source.rawLeaf,
                          maximum: S0FLimits.payloadBytes) == S0FFixture.proposalBytes else {
        throw S0FError.sourceChanged
    }

    func requireFile(_ parentFD: Int32, _ name: Data, expected: S0FIdentityV1,
                     maximum: Int, digest: S0FPayloadDigestV1) throws -> S0FIdentityV1 {
        let object = try s0fRequiredObject(parentFD, name)
        let bytes = try s0fReadFile(parentFD: parentFD, name: name, maximum: maximum)
        guard s0fIdentityMatches(object.identity, expected), s0fDigest(bytes) == digest else {
            throw S0FError.invalidIdentity
        }
        return object.identity
    }

    var observed = S0FCleanupObservedIdentities()
    observed.verified = verifiedObject.identity
    if activeNames.contains(S0FNames.baseline) {
        observed.baseline = try requireFile(activeFD, S0FNames.baseline,
                                            expected: verified.copies.baseline.identity,
                                            maximum: S0FLimits.payloadBytes,
                                            digest: verified.copies.baseline.payload)
    }
    if activeNames.contains(S0FNames.proposal) {
        observed.proposal = try requireFile(activeFD, S0FNames.proposal,
                                            expected: verified.copies.proposal.identity,
                                            maximum: S0FLimits.payloadBytes,
                                            digest: verified.copies.proposal.payload)
    }
    if activeNames.contains(S0FNames.metadata) {
        observed.metadata = try requireFile(activeFD, S0FNames.metadata,
                                            expected: verified.copies.metadata.identity,
                                            maximum: S0FLimits.metadataBytes,
                                            digest: verified.copies.metadata.payload)
    }
    if activeNames.contains(S0FNames.intent) {
        let object = try s0fRequiredObject(activeFD, S0FNames.intent)
        let bytes = try s0fReadFile(parentFD: activeFD, name: S0FNames.intent,
                                    maximum: S0FLimits.recordBytes)
        guard s0fIdentityMatches(object.identity, verified.recordLinks.intent.identity),
              s0fHash(bytes) == verified.recordLinks.intent.sha256 else { throw S0FError.invalidIdentity }
        let intent = try S0FWire.decode(S0FIntentV1.self, from: bytes, cap: S0FLimits.recordBytes)
        guard intent.transaction == tuple.transaction,
              s0fIdentityMatches(intent.slot.activeIdentity, tuple.slot.activeIdentity),
              s0fIdentityMatches(intent.slot.lockIdentity, tuple.slot.lockIdentity),
              s0fIdentityMatches(intent.slot.recoveryRootIdentity, tuple.slot.recoveryRootIdentity),
              intent.slot.slotGeneration == tuple.slot.slotGeneration,
              s0fIdentityMatches(intent.source.originalIdentity, tuple.source.originalIdentity),
              s0fIdentityMatches(intent.source.parentIdentity, tuple.source.parentIdentity),
              intent.source.rawLeaf == tuple.source.rawLeaf,
              intent.copies == verified.copies,
              s0fIdentityMatches(intent.replacement.containerIdentity, tuple.replacement.containerIdentity),
              intent.replacement.containerPath == tuple.replacement.containerPath,
              s0fIdentityMatches(intent.replacement.directoryIdentity, tuple.replacement.directoryIdentity),
              intent.replacement.directoryLeaf == tuple.replacement.directoryLeaf,
              intent.replacement.stageLeaf == tuple.replacement.stageLeaf,
              intent.replacement.locator == verified.replacement.locator else {
            throw S0FError.invalidState
        }
        observed.intent = object.identity
    }
    if activeNames.contains(S0FNames.stageReady) {
        let object = try s0fRequiredObject(activeFD, S0FNames.stageReady)
        let bytes = try s0fReadFile(parentFD: activeFD, name: S0FNames.stageReady,
                                    maximum: S0FLimits.recordBytes)
        guard s0fIdentityMatches(object.identity, verified.recordLinks.stageReady.identity),
              s0fHash(bytes) == verified.recordLinks.stageReady.sha256 else { throw S0FError.invalidIdentity }
        let stageReady = try S0FWire.decode(S0FStageReadyV1.self, from: bytes,
                                            cap: S0FLimits.recordBytes)
        guard stageReady.transaction == tuple.transaction,
              s0fIdentityMatches(stageReady.slot.activeIdentity, tuple.slot.activeIdentity),
              s0fIdentityMatches(stageReady.slot.lockIdentity, tuple.slot.lockIdentity),
              s0fIdentityMatches(stageReady.slot.recoveryRootIdentity, tuple.slot.recoveryRootIdentity),
              stageReady.slot.slotGeneration == tuple.slot.slotGeneration,
              s0fIdentityMatches(stageReady.source.originalIdentity, tuple.source.originalIdentity),
              s0fIdentityMatches(stageReady.source.parentIdentity, tuple.source.parentIdentity),
              stageReady.source.rawLeaf == tuple.source.rawLeaf,
              stageReady.recordLinks.intent == verified.recordLinks.intent,
              s0fIdentityMatches(stageReady.replacement.containerIdentity, tuple.replacement.containerIdentity),
              stageReady.replacement.containerPath == tuple.replacement.containerPath,
              s0fIdentityMatches(stageReady.replacement.directoryIdentity, tuple.replacement.directoryIdentity),
              stageReady.replacement.directoryLeaf == tuple.replacement.directoryLeaf,
              stageReady.replacement.stageLeaf == tuple.replacement.stageLeaf,
              stageReady.replacement.locator == verified.replacement.locator,
              s0fIdentityMatches(stageReady.stage.identity,
                                 verified.source.committed.identity),
              stageReady.stage.metadata == verified.source.committed.metadata,
              stageReady.stage.payload == verified.source.committed.payload else {
            throw S0FError.invalidState
        }
        observed.stageReady = object.identity
    }

    if prefix == 0 {
        guard replacementFD >= 0 else { throw S0FError.missingEntry }
        observed.stage = try requireFile(replacementFD, S0FNames.stage,
                                         expected: verified.replacement.stage.identity,
                                         maximum: S0FLimits.payloadBytes,
                                         digest: verified.replacement.stage.payload)
    }
    if prefix <= 1 {
        guard replacementFD >= 0 else { throw S0FError.missingEntry }
        let locatorObject = try s0fRequiredObject(replacementFD, S0FNames.locator)
        let locatorBytes = try s0fReadFile(parentFD: replacementFD, name: S0FNames.locator,
                                           maximum: S0FLimits.recordBytes)
        guard s0fIdentityMatches(locatorObject.identity, verified.replacement.locator.identity),
              s0fHash(locatorBytes) == verified.replacement.locator.sha256 else {
            throw S0FError.invalidIdentity
        }
        let locator = try S0FWire.decode(S0FLocatorV1.self, from: locatorBytes,
                                         cap: S0FLimits.recordBytes)
        guard locator.transaction == tuple.transaction,
              s0fIdentityMatches(locator.slot.activeIdentity, tuple.slot.activeIdentity),
              s0fIdentityMatches(locator.slot.lockIdentity, tuple.slot.lockIdentity),
              s0fIdentityMatches(locator.slot.recoveryRootIdentity, tuple.slot.recoveryRootIdentity),
              locator.slot.slotGeneration == tuple.slot.slotGeneration,
              locator.source.rawLeaf == tuple.source.rawLeaf,
              s0fIdentityMatches(locator.source.parentIdentity, tuple.source.parentIdentity),
              s0fIdentityMatches(locator.replacement.containerIdentity, tuple.replacement.containerIdentity),
              locator.replacement.containerPath == tuple.replacement.containerPath,
              s0fIdentityMatches(locator.replacement.directoryIdentity, tuple.replacement.directoryIdentity),
              locator.replacement.directoryLeaf == tuple.replacement.directoryLeaf,
              locator.replacement.stageLeaf == tuple.replacement.stageLeaf else {
            throw S0FError.invalidState
        }
        observed.locator = locatorObject.identity
    }
    return S0FValidatedCleanupState(prefix: prefix, verified: verified,
                                     verifiedIdentity: verifiedObject.identity.stable,
                                     observed: observed)
}

private struct S0FInheritedDescriptors {
    let sourceParentFD: Int32
    let recoveryRootFD: Int32

    func validate(source: S0FIdentityV1, recovery: S0FIdentityV1) throws -> Bool {
        guard Darwin.fcntl(sourceParentFD, F_GETFD) >= 0, Darwin.fcntl(recoveryRootFD, F_GETFD) >= 0 else {
            throw S0FError.descriptorMismatch
        }
        let actualSource = try s0fObservation(sourceParentFD).identity
        let actualRecovery = try s0fObservation(recoveryRootFD).identity
        guard s0fIdentityMatches(actualSource, source), s0fIdentityMatches(actualRecovery, recovery),
              actualSource.kind == .directory, actualRecovery.kind == .directory else { throw S0FError.descriptorMismatch }
        return true
    }

    func close() { Darwin.close(sourceParentFD); Darwin.close(recoveryRootFD) }
}

private func s0fValidatedActiveCopies(parentFD: Int32,
                                      expected: S0FCopiesV1? = nil) throws -> S0FCopiesV1 {
    func validate(name: Data, leaf: String, expectedBytes: Data,
                  maximum: Int, recorded: S0FCopyV1?) throws -> S0FCopyV1 {
        let object = try s0fRequiredObject(parentFD, name)
        let bytes = try s0fReadFile(parentFD: parentFD, name: name, maximum: maximum)
        let current = try s0fRequiredObject(parentFD, name)
        let payload = s0fDigest(bytes)
        guard current.identity == object.identity,
              bytes == expectedBytes else { throw S0FError.invalidState }
        if let recorded {
            guard recorded.leaf == leaf,
                  recorded.identity == current.identity,
                  recorded.payload == payload else {
                throw S0FError.invalidState
            }
        }
        return S0FCopyV1(identity: current.identity, leaf: leaf, payload: payload)
    }

    return S0FCopiesV1(
        baseline: try validate(name: S0FNames.baseline, leaf: "baseline.bytes",
                               expectedBytes: S0FFixture.baselineBytes,
                               maximum: S0FLimits.payloadBytes,
                               recorded: expected?.baseline),
        metadata: try validate(name: S0FNames.metadata, leaf: "metadata.bin",
                               expectedBytes: S0FFixture.metadataBytes,
                               maximum: S0FLimits.metadataBytes,
                               recorded: expected?.metadata),
        proposal: try validate(name: S0FNames.proposal, leaf: "proposal.bytes",
                               expectedBytes: S0FFixture.proposalBytes,
                               maximum: S0FLimits.payloadBytes,
                               recorded: expected?.proposal)
    )
}

private final class S0FFixture {
    static let baselineBytes = Data([0xEF, 0xBB, 0xBF]) + Data("old\r\nline\nlast\r".utf8)
    static let proposalBytes = Data([0xEF, 0xBB, 0xBF]) + Data("new\nline\r\nlast".utf8)
    static let metadataBytes = Data("synthetic-mode-xattr-resource-metadata".utf8)
    static let sentinelBytes = Data("unrelated-synthetic-sentinel".utf8)

    let rootURL: URL
    private(set) var rootFD: Int32 = -1
    private(set) var sourceFD: Int32 = -1
    private(set) var recoveryFD: Int32 = -1
    private(set) var replacementContainerFD: Int32 = -1
    private(set) var replacementDirectoryFD: Int32 = -1
    private var displacedReplacementDirectoryFD: Int32 = -1
    private(set) var controlFD: Int32 = -1
    private(set) var activeFD: Int32 = -1
    private(set) var tuple: S0FTransactionTuple!
    let audit = S0FAudit()

    private var rootIdentity = S0FStableIdentity(device: 0, inode: 0, generation: 0, kind: .directory)
    private let bootstrapProfileID = UUID().uuidString.lowercased()
    private var childDirectories = Set<Data>()
    private var cleaned = false
    private var swapped = false
    private var ownedUnknown = false
    private var trustedSelectionIdentity: S0FIdentityV1?
    private var trustedSelectionHash: String?
    private var ownedObjects = [S0FOwnedObjectKey: S0FIdentityV1]()

    private func ownedKey(parentFD: Int32, name: Data) throws -> S0FOwnedObjectKey {
        S0FOwnedObjectKey(parent: try s0fObservation(parentFD).identity.stable, name: name)
    }

    private func recordOwned(parentFD: Int32, name: Data, identity: S0FIdentityV1) throws {
        ownedObjects[try ownedKey(parentFD: parentFD, name: name)] = identity
    }

    private func expectedOwned(parentFD: Int32, name: Data) throws -> S0FIdentityV1 {
        guard let identity = ownedObjects[try ownedKey(parentFD: parentFD, name: name)] else {
            throw S0FError.invalidIdentity
        }
        return identity
    }

    @discardableResult
    private func createOwnedFile(parentFD: Int32, name: Data, bytes: Data,
                                 maximum: Int) throws -> S0FObservation {
        let object = try s0fCreateSyncedFile(parentFD: parentFD, name: name,
                                             bytes: bytes, maximum: maximum)
        try recordOwned(parentFD: parentFD, name: name, identity: object.identity)
        return object
    }

    private func createOwnedDirectory(parentFD: Int32, name: Data) throws -> Int32 {
        let descriptor = try s0fCreateDirectory(parentFD: parentFD, name: name)
        do {
            try recordOwned(parentFD: parentFD, name: name,
                            identity: try s0fCheckedDirectory(descriptor).identity)
            return descriptor
        } catch {
            Darwin.close(descriptor)
            throw error
        }
    }

    private func removeOwnedFile(parentFD: Int32, name: Data) throws {
        let expected = try expectedOwned(parentFD: parentFD, name: name)
        let current = try s0fRequiredObject(parentFD, name)
        guard s0fIdentityMatches(current.identity, expected) else { throw S0FError.invalidIdentity }
        try s0fRemoveExact(parentFD: parentFD, name: name, identity: expected.stable)
    }

    func adoptCurrentOwnedDirectory(parentFD: Int32, name: Data) throws {
        let object = try s0fRequiredObject(parentFD, name)
        guard object.identity.kind == .directory, object.identity.owner == UInt64(geteuid()),
              object.identity.permissions == 0o700, object.identity.flags == 0 else {
            throw S0FError.invalidIdentity
        }
        try recordOwned(parentFD: parentFD, name: name, identity: object.identity)
    }

    init(createTransactionState: Bool = true) throws {
        let base = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
        var template = Array(base.appendingPathComponent("fusion-s0f-immutable.XXXXXX").path.utf8CString)
        guard let created = Darwin.mkdtemp(&template) else { throw s0fPOSIXError() }
        rootURL = URL(fileURLWithPath: String(cString: created), isDirectory: true)
        do {
            rootFD = Darwin.open(rootURL.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            guard rootFD >= 0, Darwin.fchmod(rootFD, 0o700) == 0 else { throw s0fPOSIXError() }
            rootIdentity = try s0fCheckedDirectory(rootFD).identity.stable
            sourceFD = try createOwnedDirectory(parentFD: rootFD, name: S0FNames.sourceDirectory)
            recoveryFD = try createOwnedDirectory(parentFD: rootFD, name: S0FNames.recoveryDirectory)
            replacementContainerFD = try createOwnedDirectory(parentFD: rootFD, name: S0FNames.replacementContainer)
            replacementDirectoryFD = try createOwnedDirectory(parentFD: replacementContainerFD,
                                                               name: S0FNames.replacementDirectory)
            controlFD = try createOwnedDirectory(parentFD: rootFD, name: S0FNames.controlDirectory)
            _ = try createOwnedFile(parentFD: recoveryFD, name: S0FNames.lock, bytes: Data(), maximum: 0)
            _ = try createOwnedFile(parentFD: sourceFD, name: S0FNames.source, bytes: Self.baselineBytes,
                                    maximum: S0FLimits.payloadBytes)
            _ = try createOwnedFile(parentFD: sourceFD, name: S0FNames.sentinel, bytes: Self.sentinelBytes,
                                    maximum: S0FLimits.payloadBytes)
            if createTransactionState {
                try requireLocalAPFSOrSkip()
                _ = try S0FMaximumShapes.requireAcceptedBounds()
                try acquireSlot(afterRootSync: {})
            }
        } catch {
            try? cleanupIfNeeded()
            throw error
        }
    }

    func requireLocalAPFSOrSkip() throws {
        do { try requireLocalAPFS() }
        catch S0FError.unsupportedVolume { throw XCTSkip("S0f requires local APFS before transaction mutation") }
    }

    func requireLocalAPFS() throws {
        let sourceFileFD = try s0fOpenRegular(parentFD: sourceFD, name: S0FNames.source, writable: false)
        defer { Darwin.close(sourceFileFD) }
        let descriptors = [rootFD, sourceFD, sourceFileFD, recoveryFD, replacementContainerFD, replacementDirectoryFD]
        let observations = try descriptors.map(s0fFileSystemObservation)
        guard observations.allSatisfy({ $0.isAPFS && $0.isLocal }),
              Set(observations.map(\.filesystemID)).count == 1 else { throw S0FError.unsupportedVolume }
        for path in [rootURL.path,
                     rootURL.appendingPathComponent("source").path,
                     rootURL.appendingPathComponent("source/source.txt").path,
                     rootURL.appendingPathComponent("recovery").path,
                     rootURL.appendingPathComponent("replacement").path,
                     rootURL.appendingPathComponent("replacement/replacement-item").path] {
            let pathObservation = try s0fFileSystemObservation(path)
            guard pathObservation.isAPFS, pathObservation.isLocal,
                  pathObservation.filesystemID == observations[0].filesystemID else { throw S0FError.unsupportedVolume }
        }
    }

    @discardableResult
    func acquireSlot(afterRootSync: () throws -> Void) throws -> S0FIdentityV1 {
        let lockFD = try s0fOpenRegular(parentFD: recoveryFD, name: S0FNames.lock, writable: true)
        defer { _ = flock(lockFD, LOCK_UN); Darwin.close(lockFD) }
        guard flock(lockFD, LOCK_EX | LOCK_NB) == 0 else {
            if errno == EWOULDBLOCK { throw S0FError.activeExists }
            throw s0fPOSIXError()
        }
        try validateAvailableRoot()
        guard Darwin.fsync(recoveryFD) == 0 else { throw s0fPOSIXError() }
        try afterRootSync()
        try validateAvailableRoot()
        activeFD = try createOwnedDirectory(parentFD: recoveryFD, name: S0FNames.active)
        guard Darwin.fsync(recoveryFD) == 0 else { throw s0fPOSIXError() }
        let active = try s0fCheckedDirectory(activeFD).identity
        try establishTuple(activeIdentity: active)
        return active
    }

    private func validateAvailableRoot() throws {
        let names = try s0fDirectoryNames(recoveryFD, maximum: 2)
        guard names == Set([S0FNames.lock]), try object(at: recoveryFD, name: S0FNames.active) == nil else {
            throw names.contains(S0FNames.active) ? S0FError.activeExists : S0FError.unknownEntry
        }
        let lock = try s0fRequiredObject(recoveryFD, S0FNames.lock)
        guard lock.identity.kind == .regular, lock.identity.linkCount == 1,
              lock.identity.permissions == 0o600, lock.byteCount == 0 else { throw S0FError.invalidIdentity }
    }

    private func establishTuple(activeIdentity: S0FIdentityV1) throws {
        let lock = try s0fRequiredObject(recoveryFD, S0FNames.lock).identity
        let source = try s0fRequiredObject(sourceFD, S0FNames.source).identity
        let transaction = S0FTransactionV1(attemptID: UUID().uuidString.lowercased(),
                                            profileID: UUID().uuidString.lowercased(),
                                            transactionID: UUID().uuidString.lowercased())
        let slot = S0FSlotV1(activeIdentity: activeIdentity, lockIdentity: lock,
                             recoveryRootIdentity: try s0fCheckedDirectory(recoveryFD).identity,
                             slotGeneration: UUID().uuidString.lowercased())
        let sourceSelection = S0FSelectionSourceV1(originalIdentity: source,
                                                   parentIdentity: try s0fCheckedDirectory(sourceFD).identity,
                                                   rawLeaf: S0FNames.source)
        let replacement = S0FSelectionReplacementV1(
            containerIdentity: try s0fCheckedDirectory(replacementContainerFD).identity,
            containerPath: Data(rootURL.appendingPathComponent("replacement").path.utf8),
            directoryIdentity: try s0fCheckedDirectory(replacementDirectoryFD).identity,
            directoryLeaf: S0FNames.replacementDirectory, stageLeaf: S0FNames.stage
        )
        tuple = S0FTransactionTuple(transaction: transaction, slot: slot, source: sourceSelection, replacement: replacement)
        _ = try createOwnedFile(parentFD: activeFD, name: S0FNames.baseline, bytes: Self.baselineBytes,
                                maximum: S0FLimits.payloadBytes)
        _ = try createOwnedFile(parentFD: activeFD, name: S0FNames.proposal, bytes: Self.proposalBytes,
                                maximum: S0FLimits.payloadBytes)
        _ = try createOwnedFile(parentFD: activeFD, name: S0FNames.metadata, bytes: Self.metadataBytes,
                                maximum: S0FLimits.metadataBytes)
        let selection = try S0FWire.encode(tuple.selection)
        let selectionObject = try createOwnedFile(parentFD: controlFD, name: S0FNames.selection,
                                                   bytes: selection, maximum: S0FLimits.recordBytes)
        trustedSelectionIdentity = selectionObject.identity
        trustedSelectionHash = s0fHash(selection)
    }

    func createOwnedUnknownRecoveryEntry(_ create: Bool) throws {
        guard create, !ownedUnknown else { return }
        _ = try createOwnedFile(parentFD: recoveryFD, name: S0FNames.unknown,
                                bytes: Data("owned-unknown".utf8), maximum: 64)
        ownedUnknown = true
    }

    func recoveryRootNames() throws -> Set<Data> { try s0fDirectoryNames(recoveryFD, maximum: 3) }

    func object(at parentFD: Int32, name: Data) throws -> S0FObservation? { try s0fObject(parentFD, name) }

    func selectionBytes() throws -> Data {
        try s0fReadFile(parentFD: controlFD, name: S0FNames.selection, maximum: S0FLimits.recordBytes)
    }

    func proveSelectionExclusiveCreation() throws {
        let descriptor = try s0fCreateOpenFile(parentFD: controlFD, name: S0FNames.selection)
        Darwin.close(descriptor)
        throw S0FError.invalidState
    }

    func proveLaunchExclusiveCreation(in package: S0FLaunchPackage) throws {
        let descriptor = try s0fCreateOpenFile(parentFD: package.childDirectoryFD, name: S0FNames.launch)
        Darwin.close(descriptor)
        throw S0FError.invalidState
    }

    func replaceSelectionBytes(_ bytes: Data) throws {
        try removeOwnedFile(parentFD: controlFD, name: S0FNames.selection)
        _ = try createOwnedFile(parentFD: controlFD, name: S0FNames.selection,
                                bytes: bytes, maximum: max(S0FLimits.recordBytes + 1, bytes.count))
    }

    func installAuthenticatedSelectionBytes(_ bytes: Data) throws {
        try replaceSelectionBytes(bytes)
        let object = try s0fRequiredObject(controlFD, S0FNames.selection)
        trustedSelectionIdentity = object.identity
        trustedSelectionHash = s0fHash(bytes)
    }

    func installSelectionFilesystemCorruption(_ corruption: S0FSelectionFilesystemCorruption,
                                              originalBytes: Data) throws {
        let expected = try expectedOwned(parentFD: controlFD, name: S0FNames.selection)
        switch corruption {
        case .replacedIdentity:
            try replaceSelectionBytes(originalBytes)
        case .changedHash:
            let descriptor = try s0fOpenRegular(parentFD: controlFD, name: S0FNames.selection,
                                                 writable: true)
            defer { Darwin.close(descriptor) }
            guard s0fIdentityMatches(try s0fObservation(descriptor).identity, expected),
                  Darwin.ftruncate(descriptor, 0) == 0 else { throw S0FError.invalidIdentity }
            try s0fWriteAll(Data("{}".utf8), descriptor)
            guard Darwin.fsync(descriptor) == 0, Darwin.fsync(controlFD) == 0 else {
                throw s0fPOSIXError()
            }
        case .wrongMode:
            let descriptor = s0fWithName(S0FNames.selection) {
                Darwin.openat(controlFD, $0, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
            }
            guard descriptor >= 0 else { throw s0fPOSIXError() }
            defer { Darwin.close(descriptor) }
            guard try s0fObservation(descriptor).identity.stable == expected.stable,
                  Darwin.fchmod(descriptor, 0o640) == 0 else { throw S0FError.invalidIdentity }
        case .hardLink:
            guard s0fWithTwoNames(S0FNames.selection, S0FNames.selectionAlias, {
                Darwin.linkat(controlFD, $0, controlFD, $1, 0)
            }) == 0 else { throw s0fPOSIXError() }
            let alias = try s0fRequiredObject(controlFD, S0FNames.selectionAlias)
            guard alias.identity.stable == expected.stable, alias.identity.linkCount == 2 else {
                throw S0FError.invalidIdentity
            }
            try recordOwned(parentFD: controlFD, name: S0FNames.selectionAlias,
                            identity: alias.identity)
        case .symbolicLink:
            try removeOwnedFile(parentFD: controlFD, name: S0FNames.selection)
            let target = "../source/source.txt"
            let result = target.withCString { targetPointer in
                s0fWithName(S0FNames.selection) {
                    Darwin.symlinkat(targetPointer, controlFD, $0)
                }
            }
            guard result == 0 else { throw s0fPOSIXError() }
            let link = try s0fRequiredObject(controlFD, S0FNames.selection)
            guard link.identity.kind == .symlink, link.identity.owner == UInt64(geteuid()) else {
                throw S0FError.invalidIdentity
            }
            try recordOwned(parentFD: controlFD, name: S0FNames.selection, identity: link.identity)
        }
    }

    func restoreSelectionFilesystemCorruption(_ corruption: S0FSelectionFilesystemCorruption,
                                              originalBytes: Data) throws {
        switch corruption {
        case .replacedIdentity, .changedHash:
            break
        case .wrongMode:
            let expected = try expectedOwned(parentFD: controlFD, name: S0FNames.selection)
            let descriptor = s0fWithName(S0FNames.selection) {
                Darwin.openat(controlFD, $0, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
            }
            guard descriptor >= 0 else { throw s0fPOSIXError() }
            defer { Darwin.close(descriptor) }
            guard try s0fObservation(descriptor).identity.stable == expected.stable,
                  Darwin.fchmod(descriptor, 0o600) == 0 else { throw S0FError.invalidIdentity }
        case .hardLink:
            let expected = try expectedOwned(parentFD: controlFD, name: S0FNames.selectionAlias)
            let alias = try s0fRequiredObject(controlFD, S0FNames.selectionAlias)
            guard alias.identity.stable == expected.stable, alias.identity.kind == .regular,
                  alias.identity.linkCount == 2,
                  s0fWithName(S0FNames.selectionAlias, { Darwin.unlinkat(controlFD, $0, 0) }) == 0,
                  try s0fRequiredObject(controlFD, S0FNames.selection).identity.linkCount == 1 else {
                throw S0FError.invalidIdentity
            }
        case .symbolicLink:
            let expected = try expectedOwned(parentFD: controlFD, name: S0FNames.selection)
            let link = try s0fRequiredObject(controlFD, S0FNames.selection)
            guard link.identity.stable == expected.stable, link.identity.kind == .symlink,
                  s0fWithName(S0FNames.selection, { Darwin.unlinkat(controlFD, $0, 0) }) == 0 else {
                throw S0FError.invalidIdentity
            }
            _ = try createOwnedFile(parentFD: controlFD, name: S0FNames.selection,
                                    bytes: originalBytes, maximum: S0FLimits.recordBytes)
        }
    }

    func makeInheritedDescriptors() throws -> S0FInheritedDescriptors {
        let source = Darwin.fcntl(sourceFD, F_DUPFD, 200)
        guard (200...223).contains(Int(source)) else {
            if source >= 0 { Darwin.close(source) }; throw S0FError.descriptorMismatch
        }
        let recovery = Darwin.fcntl(recoveryFD, F_DUPFD, 224)
        guard (224...247).contains(Int(recovery)), recovery != source else {
            Darwin.close(source); if recovery >= 0 { Darwin.close(recovery) }; throw S0FError.descriptorMismatch
        }
        guard Darwin.fcntl(source, F_SETFD, 0) == 0, Darwin.fcntl(recovery, F_SETFD, 0) == 0 else {
            Darwin.close(source); Darwin.close(recovery); throw s0fPOSIXError()
        }
        return S0FInheritedDescriptors(sourceParentFD: source, recoveryRootFD: recovery)
    }

    func proveMaximumPlusOneReadsRejectBeforeDecode() throws {
        let directoryName = Data("child-cap-\(UUID().uuidString.lowercased())".utf8)
        let descriptor = try createOwnedDirectory(parentFD: controlFD, name: directoryName)
        childDirectories.insert(directoryName)
        defer { Darwin.close(descriptor) }
        let cases: [(Data, Int)] = [
            (S0FNames.baseline, S0FLimits.payloadBytes),
            (S0FNames.proposal, S0FLimits.payloadBytes),
            (S0FNames.stage, S0FLimits.payloadBytes),
            (S0FNames.metadata, S0FLimits.metadataBytes),
            (S0FNames.intent, S0FLimits.recordBytes),
            (S0FNames.stageReady, S0FLimits.recordBytes),
            (S0FNames.verified, S0FLimits.recordBytes),
            (S0FNames.locator, S0FLimits.recordBytes),
            (S0FNames.selection, S0FLimits.recordBytes),
            (S0FNames.launch, S0FLimits.launchBytes),
        ]
        for (name, cap) in cases {
            _ = try createOwnedFile(parentFD: descriptor, name: name,
                                    bytes: Data(repeating: 0x41, count: cap + 1), maximum: cap + 1)
            XCTAssertThrowsError(try s0fReadFile(parentFD: descriptor, name: name, maximum: cap))
            try removeOwnedFile(parentFD: descriptor, name: name)
        }
        let expectedDirectory = try expectedOwned(parentFD: controlFD, name: directoryName)
        guard try s0fDirectoryNames(descriptor, maximum: 1).isEmpty,
              s0fIdentityMatches(try s0fRequiredObject(controlFD, directoryName).identity,
                                 expectedDirectory),
              s0fWithName(directoryName, { Darwin.unlinkat(controlFD, $0, AT_REMOVEDIR) }) == 0 else {
            throw S0FError.invalidState
        }
    }

    func makeLocator() throws -> S0FLocatorV1 {
        S0FLocatorV1(schemaVersion: 1, recordKind: "replacementLocator",
                     transaction: tuple.transaction, slot: tuple.slot,
                     source: S0FLocatorSourceV1(parentIdentity: tuple.source.parentIdentity,
                                                 rawLeaf: tuple.source.rawLeaf),
                     replacement: S0FLocatorReplacementV1(
                        containerIdentity: tuple.replacement.containerIdentity,
                        containerPath: tuple.replacement.containerPath,
                        directoryIdentity: tuple.replacement.directoryIdentity,
                        directoryLeaf: tuple.replacement.directoryLeaf,
                        stageLeaf: tuple.replacement.stageLeaf))
    }

    func createLocator(step: S0FCreationStep = .parentSyncReturned, exitAtBoundary: Bool = false) throws {
        try withHeldTransactionLock {
            let value = try makeLocator()
            try createImmutable(value, parentFD: replacementDirectoryFD, name: S0FNames.locator,
                                step: step, exitAtBoundary: exitAtBoundary)
        }
    }

    func makeIntent() throws -> S0FIntentV1 {
        let baseNames = Set([S0FNames.baseline, S0FNames.proposal, S0FNames.metadata])
        guard try readSource() == Self.baselineBytes,
              try s0fDirectoryNames(activeFD, maximum: 4) == baseNames,
              try s0fDirectoryNames(replacementDirectoryFD, maximum: 2) == Set([S0FNames.locator]),
              try object(at: replacementDirectoryFD, name: S0FNames.stage) == nil else {
            throw S0FError.sourceChanged
        }
        let copies = try s0fValidatedActiveCopies(parentFD: activeFD)
        let locator = try s0fRequiredObject(replacementDirectoryFD, S0FNames.locator)
        let locatorBytes = try readReplacementFile(S0FNames.locator, maximum: S0FLimits.recordBytes)
        try validateLocator(try S0FWire.decode(S0FLocatorV1.self, from: locatorBytes,
                                               cap: S0FLimits.recordBytes))
        return S0FIntentV1(
            schemaVersion: 1, recordKind: "intent", transaction: tuple.transaction, slot: tuple.slot,
            mutationRisk: "mayFollowOrHaveOccurred",
            copies: copies,
            source: S0FIntentSourceV1(baseline: copies.baseline.payload,
                                      metadata: copies.metadata.payload,
                                      originalIdentity: tuple.source.originalIdentity,
                                      parentIdentity: tuple.source.parentIdentity, rawLeaf: tuple.source.rawLeaf),
            replacement: S0FRecordReplacementV1(
                containerIdentity: tuple.replacement.containerIdentity, containerPath: tuple.replacement.containerPath,
                directoryIdentity: tuple.replacement.directoryIdentity, directoryLeaf: tuple.replacement.directoryLeaf,
                locator: S0FLocatorLinkV1(identity: locator.identity, leaf: "locator.v1.json", sha256: s0fHash(locatorBytes)),
                stageLeaf: tuple.replacement.stageLeaf)
        )
    }

    func createIntent(step: S0FCreationStep = .parentSyncReturned, exitAtBoundary: Bool = false) throws {
        try withHeldTransactionLock {
            if try object(at: activeFD, name: S0FNames.intent) != nil {
                let existingBytes = try readActiveFile(S0FNames.intent,
                                                       maximum: S0FLimits.recordBytes)
                let existing = try S0FWire.decode(S0FIntentV1.self, from: existingBytes,
                                                  cap: S0FLimits.recordBytes)
                try validateIntent(existing)
                try createImmutable(existing, parentFD: activeFD, name: S0FNames.intent,
                                    step: step, exitAtBoundary: exitAtBoundary)
                return
            }
            try createImmutable(makeIntent(), parentFD: activeFD, name: S0FNames.intent,
                                step: step, exitAtBoundary: exitAtBoundary)
        }
    }

    func makeStageReady() throws -> S0FStageReadyV1 {
        guard try readSource() == Self.baselineBytes,
              try s0fDirectoryNames(replacementDirectoryFD, maximum: 3) ==
                Set([S0FNames.locator, S0FNames.stage]),
              try readReplacementFile(S0FNames.stage,
                                      maximum: S0FLimits.payloadBytes) == Self.proposalBytes else {
            throw S0FError.invalidState
        }
        let intent = try s0fRequiredObject(activeFD, S0FNames.intent)
        let intentBytes = try readActiveFile(S0FNames.intent, maximum: S0FLimits.recordBytes)
        let intentValue = try S0FWire.decode(S0FIntentV1.self, from: intentBytes,
                                             cap: S0FLimits.recordBytes)
        try validateIntent(intentValue, allowingStage: true)
        let stage = try s0fRequiredObject(replacementDirectoryFD, S0FNames.stage)
        return S0FStageReadyV1(
            schemaVersion: 1, recordKind: "stageReady", transaction: tuple.transaction, slot: tuple.slot,
            recordLinks: S0FStageReadyLinksV1(intent: S0FRecordLinkV1(identity: intent.identity,
                                                                      leaf: "intent.v1.json", sha256: s0fHash(intentBytes))),
            source: S0FStageReadySourceV1(originalIdentity: tuple.source.originalIdentity,
                                          parentIdentity: tuple.source.parentIdentity, rawLeaf: tuple.source.rawLeaf),
            replacement: intentValue.replacement,
            stage: S0FStageV1(identity: stage.identity, metadata: s0fDigest(Self.metadataBytes),
                              payload: s0fDigest(Self.proposalBytes)),
            syncEvidence: .allTrue)
    }

    func createStageReady(step: S0FCreationStep = .parentSyncReturned, exitAtBoundary: Bool = false) throws {
        try withHeldTransactionLock {
            try createImmutable(makeStageReady(), parentFD: activeFD, name: S0FNames.stageReady,
                                step: step, exitAtBoundary: exitAtBoundary)
        }
    }

    private func createStageFileIfNeeded() throws {
        if try object(at: replacementDirectoryFD, name: S0FNames.stage) != nil { return }
        _ = try createOwnedFile(parentFD: replacementDirectoryFD, name: S0FNames.stage,
                                bytes: Self.proposalBytes, maximum: S0FLimits.payloadBytes)
    }

    func makeVerified(syncEvidence: S0FVerifiedSyncEvidence) throws -> S0FVerifiedV1 {
        guard try readSource() == Self.proposalBytes,
              try s0fDirectoryNames(replacementDirectoryFD, maximum: 3) ==
                Set([S0FNames.locator, S0FNames.stage]),
              try readReplacementFile(S0FNames.stage,
                                      maximum: S0FLimits.payloadBytes) == Self.baselineBytes else {
            throw S0FError.sourceChanged
        }
        let intentValue = try S0FWire.decode(S0FIntentV1.self,
                                             from: readActiveFile(S0FNames.intent, maximum: S0FLimits.recordBytes),
                                             cap: S0FLimits.recordBytes)
        let intent = try s0fRequiredObject(activeFD, S0FNames.intent)
        let stageReady = try s0fRequiredObject(activeFD, S0FNames.stageReady)
        let stageReadyValue = try S0FWire.decode(S0FStageReadyV1.self,
                                                from: readActiveFile(S0FNames.stageReady,
                                                                     maximum: S0FLimits.recordBytes),
                                                cap: S0FLimits.recordBytes)
        let stage = try s0fRequiredObject(replacementDirectoryFD, S0FNames.stage)
        let source = try s0fRequiredObject(sourceFD, S0FNames.source)
        let intentBytes = try readActiveFile(S0FNames.intent, maximum: S0FLimits.recordBytes)
        let stageBytes = try readActiveFile(S0FNames.stageReady, maximum: S0FLimits.recordBytes)
        guard stageReadyValue.transaction == tuple.transaction, stageReadyValue.slot == tuple.slot,
              s0fIdentityMatches(intent.identity,
                                 stageReadyValue.recordLinks.intent.identity),
              stageReadyValue.recordLinks.intent.sha256 == s0fHash(intentBytes),
              s0fIdentityMatches(stageReadyValue.source.originalIdentity,
                                 tuple.source.originalIdentity),
              s0fIdentityMatches(stageReadyValue.source.parentIdentity,
                                 tuple.source.parentIdentity),
              stageReadyValue.source.rawLeaf == tuple.source.rawLeaf,
              s0fIdentityMatches(source.identity, stageReadyValue.stage.identity),
              stageReadyValue.stage.metadata == s0fDigest(Self.metadataBytes),
              stageReadyValue.stage.payload == s0fDigest(Self.proposalBytes),
              s0fIdentityMatches(stage.identity,
                                 tuple.source.originalIdentity) else {
            throw S0FError.invalidState
        }
        return S0FVerifiedV1(
            schemaVersion: 1, recordKind: "verified", cleanupPolicyVersion: 1,
            transaction: tuple.transaction, slot: tuple.slot, copies: intentValue.copies,
            recordLinks: S0FVerifiedLinksV1(
                intent: S0FRecordLinkV1(identity: intent.identity, leaf: "intent.v1.json", sha256: s0fHash(intentBytes)),
                stageReady: S0FRecordLinkV1(identity: stageReady.identity, leaf: "stage-ready.v1.json", sha256: s0fHash(stageBytes))
            ),
            source: S0FVerifiedSourceV1(
                committed: S0FEndpointV1(identity: source.identity, metadata: s0fDigest(Self.metadataBytes),
                                          payload: s0fDigest(Self.proposalBytes)),
                original: S0FEndpointV1(identity: stage.identity, metadata: s0fDigest(Self.metadataBytes),
                                         payload: s0fDigest(Self.baselineBytes)),
                parentIdentity: tuple.source.parentIdentity, rawLeaf: tuple.source.rawLeaf
            ),
            replacement: S0FVerifiedReplacementV1(
                containerIdentity: tuple.replacement.containerIdentity, containerPath: tuple.replacement.containerPath,
                directoryIdentity: tuple.replacement.directoryIdentity, directoryLeaf: tuple.replacement.directoryLeaf,
                locator: intentValue.replacement.locator,
                stage: S0FVerifiedStageV1(identity: stage.identity, leaf: tuple.replacement.stageLeaf,
                                           metadata: s0fDigest(Self.metadataBytes), payload: s0fDigest(Self.baselineBytes))
            ), syncEvidence: syncEvidence)
    }

    func createVerified(step: S0FCreationStep = .parentSyncReturned, exitAtBoundary: Bool = false) throws {
        try withHeldTransactionLock {
            try createImmutable(makeVerified(syncEvidence: .allTrue), parentFD: activeFD, name: S0FNames.verified,
                                step: step, exitAtBoundary: exitAtBoundary)
        }
    }

    private func createImmutable<T: Encodable>(_ value: T, parentFD: Int32, name: Data,
                                                step: S0FCreationStep, exitAtBoundary: Bool) throws {
        let bytes = try S0FWire.encode(value)
        let descriptor = try s0fCreateOpenFile(parentFD: parentFD, name: name)
        do {
            try s0fWriteAll(bytes, descriptor)
            _ = try s0fCheckedRegular(descriptor, maximum: S0FLimits.recordBytes)
            if exitAtBoundary, step == .writeReturned { Darwin._exit(S0FLimits.intentionalExit) }
            guard Darwin.fsync(descriptor) == 0 else { throw s0fPOSIXError() }
            if exitAtBoundary, step == .fileSyncReturned { Darwin._exit(S0FLimits.intentionalExit) }
            guard Darwin.fsync(parentFD) == 0 else { throw s0fPOSIXError() }
            if exitAtBoundary, step == .parentSyncReturned { Darwin._exit(S0FLimits.intentionalExit) }
            try recordOwned(parentFD: parentFD, name: name,
                            identity: try s0fCheckedRegular(descriptor,
                                                            maximum: S0FLimits.recordBytes).identity)
            Darwin.close(descriptor)
        } catch {
            Darwin.close(descriptor); throw error
        }
    }

    func prepareIntentState() throws { try createLocator(); try createIntent() }
    func prepareStageReadyState() throws {
        try prepareIntentState()
        try createStageFileIfNeeded()
        try createStageReady()
    }

    func preparePostExchangeUnverifiedState() throws {
        try prepareStageReadyState()
        try exchangeSourceAndStage()
    }

    func prepareVerifiedState() throws { try preparePostExchangeUnverifiedState(); try createVerified() }

    func prepareRecordWireTarget(_ target: S0FRecordWireTarget) throws {
        switch target {
        case .locator: try createLocator()
        case .intent: try prepareIntentState()
        case .stageReady: try prepareStageReadyState()
        case .verified: try prepareVerifiedState()
        }
    }

    func recordWireBytes(_ target: S0FRecordWireTarget) throws -> Data {
        switch target {
        case .locator:
            return try readReplacementFile(S0FNames.locator, maximum: S0FLimits.recordBytes)
        case .intent:
            return try readActiveFile(S0FNames.intent, maximum: S0FLimits.recordBytes)
        case .stageReady:
            return try readActiveFile(S0FNames.stageReady, maximum: S0FLimits.recordBytes)
        case .verified:
            return try readActiveFile(S0FNames.verified, maximum: S0FLimits.recordBytes)
        }
    }

    func replaceRecordWireTarget(_ target: S0FRecordWireTarget, bytes: Data) throws {
        switch target {
        case .locator:
            try replaceOwnedFile(parentFD: replacementDirectoryFD, name: S0FNames.locator, bytes: bytes)
        case .intent:
            try replaceOwnedFile(parentFD: activeFD, name: S0FNames.intent, bytes: bytes)
        case .stageReady:
            try replaceOwnedFile(parentFD: activeFD, name: S0FNames.stageReady, bytes: bytes)
        case .verified:
            try replaceOwnedFile(parentFD: activeFD, name: S0FNames.verified, bytes: bytes)
        }
    }

    func prepareRecordLinkMismatch(_ mismatch: S0FRecordLinkMismatch) throws {
        switch mismatch {
        case .stageReadyIntent:
            try prepareStageReadyState()
        case .verifiedIntent, .verifiedStageReady:
            try prepareVerifiedState()
        }
    }

    func installRecordLinkMismatch(_ mismatch: S0FRecordLinkMismatch) throws {
        let wrongHash = String(repeating: "0", count: 64)
        switch mismatch {
        case .stageReadyIntent:
            let original = try S0FWire.decode(
                S0FStageReadyV1.self,
                from: readActiveFile(S0FNames.stageReady, maximum: S0FLimits.recordBytes),
                cap: S0FLimits.recordBytes
            )
            let wrongIntent = S0FRecordLinkV1(
                identity: original.recordLinks.intent.identity,
                leaf: original.recordLinks.intent.leaf,
                sha256: wrongHash
            )
            let changed = S0FStageReadyV1(
                schemaVersion: original.schemaVersion,
                recordKind: original.recordKind,
                transaction: original.transaction,
                slot: original.slot,
                recordLinks: S0FStageReadyLinksV1(intent: wrongIntent),
                source: original.source,
                replacement: original.replacement,
                stage: original.stage,
                syncEvidence: original.syncEvidence
            )
            try replaceOwnedFile(parentFD: activeFD, name: S0FNames.stageReady,
                                 bytes: try S0FWire.encode(changed))
        case .verifiedIntent, .verifiedStageReady:
            let original = try S0FWire.decode(
                S0FVerifiedV1.self,
                from: readActiveFile(S0FNames.verified, maximum: S0FLimits.recordBytes),
                cap: S0FLimits.recordBytes
            )
            let intent = mismatch == .verifiedIntent
                ? S0FRecordLinkV1(identity: original.recordLinks.intent.identity,
                                  leaf: original.recordLinks.intent.leaf,
                                  sha256: wrongHash)
                : original.recordLinks.intent
            let stageReady = mismatch == .verifiedStageReady
                ? S0FRecordLinkV1(identity: original.recordLinks.stageReady.identity,
                                  leaf: original.recordLinks.stageReady.leaf,
                                  sha256: wrongHash)
                : original.recordLinks.stageReady
            let changed = S0FVerifiedV1(
                schemaVersion: original.schemaVersion,
                recordKind: original.recordKind,
                cleanupPolicyVersion: original.cleanupPolicyVersion,
                transaction: original.transaction,
                slot: original.slot,
                copies: original.copies,
                recordLinks: S0FVerifiedLinksV1(intent: intent, stageReady: stageReady),
                source: original.source,
                replacement: original.replacement,
                syncEvidence: original.syncEvidence
            )
            try replaceOwnedFile(parentFD: activeFD, name: S0FNames.verified,
                                 bytes: try S0FWire.encode(changed))
        }
    }

    func prepareForWorker(_ boundary: S0FCreationBoundary) throws {
        switch boundary.record {
        case .locator: break
        case .intent: try createLocator()
        case .stageReady:
            try prepareIntentState()
            try createStageFileIfNeeded()
        case .verified: try preparePostExchangeUnverifiedState()
        case nil:
            try prepareStageReadyState()
            try exchangeSourceAndStage()
        }
    }

    func adoptWorkerBoundary(_ boundary: S0FCreationBoundary) throws {
        if let record = boundary.record {
            let target: (Int32, Data) = record == .locator ? (replacementDirectoryFD, S0FNames.locator) :
                (activeFD, record == .intent ? S0FNames.intent : record == .stageReady ? S0FNames.stageReady : S0FNames.verified)
            let object = try s0fRequiredObject(target.0, target.1)
            guard object.identity.kind == .regular, object.identity.linkCount == 1,
                  object.identity.owner == UInt64(geteuid()), object.identity.permissions == 0o600 else { throw S0FError.invalidIdentity }
            _ = try s0fReadFile(parentFD: target.0, name: target.1, maximum: S0FLimits.recordBytes)
            try recordOwned(parentFD: target.0, name: target.1, identity: object.identity)
        }
    }

    private func exchangeSourceAndStage() throws {
        guard !swapped else { return }
        try withHeldTransactionLock { try exchangeSourceAndStageUnlocked() }
    }

    private func exchangeSourceAndStageUnlocked() throws {
        let returned = s0fWithTwoNames(S0FNames.source, S0FNames.stage) {
            Darwin.renameatx_np(sourceFD, $0, replacementDirectoryFD, $1,
                                UInt32(RENAME_SWAP | RENAME_NOFOLLOW_ANY | RENAME_RESOLVE_BENEATH))
        }
        guard returned == 0 else { throw s0fPOSIXError() }
        let sourceDescriptor = try s0fOpenRegular(parentFD: sourceFD, name: S0FNames.source, writable: false)
        defer { Darwin.close(sourceDescriptor) }
        guard Darwin.fsync(sourceDescriptor) == 0, Darwin.fsync(sourceFD) == 0,
              Darwin.fsync(replacementDirectoryFD) == 0 else { throw s0fPOSIXError() }
        guard try readSource() == Self.proposalBytes,
              try readReplacementFile(S0FNames.stage, maximum: S0FLimits.payloadBytes) == Self.baselineBytes else {
            throw S0FError.sourceChanged
        }
        try recordOwned(parentFD: sourceFD, name: S0FNames.source,
                        identity: try s0fRequiredObject(sourceFD, S0FNames.source).identity)
        try recordOwned(parentFD: replacementDirectoryFD, name: S0FNames.stage,
                        identity: try s0fRequiredObject(replacementDirectoryFD, S0FNames.stage).identity)
        swapped = true
    }

    private func withHeldTransactionLock<T>(_ body: () throws -> T) throws -> T {
        let descriptor = try s0fOpenRegular(parentFD: recoveryFD, name: S0FNames.lock, writable: true)
        guard flock(descriptor, LOCK_EX | LOCK_NB) == 0 else { Darwin.close(descriptor); throw S0FError.activeExists }
        defer { _ = flock(descriptor, LOCK_UN); Darwin.close(descriptor) }
        return try body()
    }

    func readSource() throws -> Data {
        try s0fReadFile(parentFD: sourceFD, name: S0FNames.source, maximum: S0FLimits.payloadBytes)
    }

    func readActiveFile(_ name: Data, maximum: Int) throws -> Data {
        try s0fReadFile(parentFD: activeFD, name: name, maximum: maximum)
    }

    func readReplacementFile(_ name: Data, maximum: Int) throws -> Data {
        try s0fReadFile(parentFD: replacementDirectoryFD, name: name, maximum: maximum)
    }

    func snapshot() throws -> S0FSnapshot {
        let source = try s0fRequiredObject(sourceFD, S0FNames.source)
        let activeNames = activeFD >= 0 ? try s0fDirectoryNames(activeFD, maximum: 8) : []
        let replacementNames = try s0fDirectoryNames(replacementDirectoryFD, maximum: 4)
        return S0FSnapshot(sourceIdentity: source.identity.stable, sourceBytes: try readSource(),
                           sentinelBytes: try s0fReadFile(parentFD: sourceFD, name: S0FNames.sentinel,
                                                          maximum: S0FLimits.payloadBytes),
                           activeNames: activeNames, replacementNames: replacementNames,
                           activeFiles: try fingerprints(parentFD: activeFD, names: activeNames),
                           replacementFiles: try fingerprints(parentFD: replacementDirectoryFD, names: replacementNames))
    }

    private func fingerprints(parentFD: Int32, names: Set<Data>) throws -> [Data: S0FFileFingerprint] {
        guard parentFD >= 0 else { return [:] }
        var result: [Data: S0FFileFingerprint] = [:]
        for name in names {
            let object = try s0fRequiredObject(parentFD, name)
            guard object.identity.kind == .regular else { throw S0FError.unexpectedKind }
            let bytes = try s0fReadFile(parentFD: parentFD, name: name, maximum: S0FLimits.payloadBytes + 1)
            result[name] = S0FFileFingerprint(identity: object.identity.stable,
                                              byteCount: object.byteCount, sha256: s0fHash(bytes))
        }
        return result
    }

    func classify() throws -> S0FClassification {
        let lockFD = try s0fOpenRegular(parentFD: recoveryFD, name: S0FNames.lock, writable: true)
        guard flock(lockFD, LOCK_EX | LOCK_NB) == 0 else { Darwin.close(lockFD); throw S0FError.activeExists }
        defer { _ = flock(lockFD, LOCK_UN); Darwin.close(lockFD) }
        guard let active = try object(at: recoveryFD, name: S0FNames.active) else { return .available }
        guard let tuple, s0fIdentityMatches(active.identity, tuple.slot.activeIdentity) else {
            return .mismatchedRetained
        }
        if activeFD < 0 { activeFD = try s0fOpenDirectory(parentFD: recoveryFD, name: S0FNames.active) }
        let activeNames = try s0fDirectoryNames(activeFD, maximum: 8)
        let replacementExists = try object(at: replacementContainerFD, name: S0FNames.replacementDirectory) != nil
        let replacementNames = replacementExists ? try s0fDirectoryNames(replacementDirectoryFD, maximum: 4) : []
        if activeNames.contains(S0FNames.unknown) || replacementNames.contains(S0FNames.unknown) { return .unknownRetained }
        if activeNames.isEmpty { return .partialSlotRetained }
        do {
            if activeNames.contains(S0FNames.verified) {
                let verified = try S0FWire.decode(S0FVerifiedV1.self,
                                                  from: readActiveFile(S0FNames.verified, maximum: S0FLimits.recordBytes),
                                                  cap: S0FLimits.recordBytes)
                try validateVerified(verified,
                                     observedIdentity: try s0fRequiredObject(activeFD, S0FNames.verified).identity.stable)
                let validated = try s0fValidateCleanupState(recoveryFD: recoveryFD, activeFD: activeFD,
                                                             sourceFD: sourceFD,
                                                             replacementContainerFD: replacementContainerFD,
                                                             tuple: tuple)
                return validated.prefix == 0 ? .verifiedNeedsDurableResync : .cleanupPrefix(validated.prefix)
            }
            if activeNames.contains(S0FNames.stageReady) {
                let stage = try S0FWire.decode(S0FStageReadyV1.self,
                                               from: readActiveFile(S0FNames.stageReady, maximum: S0FLimits.recordBytes),
                                               cap: S0FLimits.recordBytes)
                if try readSource() == Self.proposalBytes {
                    try validateStageReadyLinks(stage)
                    let sourceObject = try s0fRequiredObject(sourceFD, tuple.source.rawLeaf)
                    let stageObject = try s0fRequiredObject(replacementDirectoryFD,
                                                            S0FNames.stage)
                    guard s0fIdentityMatches(sourceObject.identity, stage.stage.identity),
                          s0fIdentityMatches(stageObject.identity,
                                             tuple.source.originalIdentity),
                          try readReplacementFile(S0FNames.stage,
                                                  maximum: S0FLimits.payloadBytes) == Self.baselineBytes else {
                        throw S0FError.invalidState
                    }
                    return .postExchangeUnverifiedUncertain
                }
                try validateStageReady(stage)
                return .stageReadyPreExchange
            }
            if activeNames.contains(S0FNames.intent) {
                let intent = try S0FWire.decode(S0FIntentV1.self,
                                                from: readActiveFile(S0FNames.intent, maximum: S0FLimits.recordBytes),
                                                cap: S0FLimits.recordBytes)
                try validateIntent(intent)
                return .intentArmed
            }
            if replacementNames == Set([S0FNames.locator]) {
                let locator = try S0FWire.decode(S0FLocatorV1.self,
                                                 from: readReplacementFile(S0FNames.locator, maximum: S0FLimits.recordBytes),
                                                 cap: S0FLimits.recordBytes)
                try validateLocator(locator)
                return .locatorVisible
            }
            let base = Set([S0FNames.baseline, S0FNames.proposal, S0FNames.metadata])
            if activeNames == base, replacementNames.isEmpty { return .emptySlot }
            return .mismatchedRetained
        } catch S0FError.unsupportedSchema { return .unsupportedRetained }
        catch { return .corruptRetained }
    }

    private func validateLocator(_ value: S0FLocatorV1) throws {
        guard value.transaction == tuple.transaction, value.slot == tuple.slot,
              s0fIdentityMatches(value.source.parentIdentity, tuple.source.parentIdentity),
              value.source.rawLeaf == tuple.source.rawLeaf,
              s0fIdentityMatches(value.replacement.containerIdentity,
                                 tuple.replacement.containerIdentity),
              s0fIdentityMatches(value.replacement.directoryIdentity,
                                 tuple.replacement.directoryIdentity),
              value.replacement.containerPath == tuple.replacement.containerPath,
              value.replacement.directoryLeaf == tuple.replacement.directoryLeaf,
              value.replacement.stageLeaf == tuple.replacement.stageLeaf else { throw S0FError.invalidState }
        guard let containerPath = String(data: tuple.replacement.containerPath,
                                         encoding: .utf8),
              Data(containerPath.utf8) == tuple.replacement.containerPath else {
            throw S0FError.invalidName
        }
        let descriptor = Darwin.open(
            containerPath,
            O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC
        )
        guard descriptor >= 0 else { throw s0fPOSIXError() }
        defer { Darwin.close(descriptor) }
        guard s0fIdentityMatches(try s0fCheckedDirectory(descriptor).identity,
                                 tuple.replacement.containerIdentity) else {
            throw S0FError.invalidIdentity
        }
    }

    private func validateIntent(_ value: S0FIntentV1, allowingStage: Bool = false) throws {
        let expectedReplacementNames = allowingStage
            ? Set([S0FNames.locator, S0FNames.stage]) : Set([S0FNames.locator])
        let copies = try s0fValidatedActiveCopies(parentFD: activeFD, expected: value.copies)
        guard value.transaction == tuple.transaction, value.slot == tuple.slot,
              s0fIdentityMatches(value.source.originalIdentity, tuple.source.originalIdentity),
              s0fIdentityMatches(value.source.parentIdentity, tuple.source.parentIdentity),
              value.source.rawLeaf == tuple.source.rawLeaf,
              value.source.baseline == copies.baseline.payload,
              value.source.metadata == copies.metadata.payload,
              s0fIdentityMatches(value.replacement.containerIdentity,
                                 tuple.replacement.containerIdentity),
              value.replacement.containerPath == tuple.replacement.containerPath,
              s0fIdentityMatches(value.replacement.directoryIdentity,
                                 tuple.replacement.directoryIdentity),
              value.replacement.directoryLeaf == tuple.replacement.directoryLeaf,
              value.replacement.stageLeaf == tuple.replacement.stageLeaf,
              try s0fDirectoryNames(replacementDirectoryFD, maximum: 3) == expectedReplacementNames else {
            throw S0FError.invalidState
        }
        let locatorBytes = try readReplacementFile(S0FNames.locator, maximum: S0FLimits.recordBytes)
        let locator = try s0fRequiredObject(replacementDirectoryFD, S0FNames.locator)
        guard s0fIdentityMatches(locator.identity,
                                 value.replacement.locator.identity),
              value.replacement.locator.sha256 == s0fHash(locatorBytes) else { throw S0FError.invalidState }
        try validateLocator(try S0FWire.decode(S0FLocatorV1.self, from: locatorBytes, cap: S0FLimits.recordBytes))
    }

    private func validateStageReady(_ value: S0FStageReadyV1) throws {
        try validateStageReadyLinks(value)
        guard try s0fDirectoryNames(replacementDirectoryFD, maximum: 3) ==
                Set([S0FNames.locator, S0FNames.stage]) else { throw S0FError.invalidState }
        let stageObject = try s0fRequiredObject(replacementDirectoryFD, S0FNames.stage)
        guard s0fIdentityMatches(stageObject.identity, value.stage.identity),
              try readReplacementFile(S0FNames.stage, maximum: S0FLimits.payloadBytes) == Self.proposalBytes else {
            throw S0FError.invalidState
        }
    }

    private func validateStageReadyLinks(_ value: S0FStageReadyV1) throws {
        guard value.transaction == tuple.transaction, value.slot == tuple.slot,
              s0fIdentityMatches(value.source.originalIdentity,
                                 tuple.source.originalIdentity),
              s0fIdentityMatches(value.source.parentIdentity,
                                 tuple.source.parentIdentity),
              value.source.rawLeaf == tuple.source.rawLeaf,
              s0fIdentityMatches(value.replacement.containerIdentity,
                                 tuple.replacement.containerIdentity),
              value.replacement.containerPath == tuple.replacement.containerPath,
              s0fIdentityMatches(value.replacement.directoryIdentity,
                                 tuple.replacement.directoryIdentity),
              value.replacement.directoryLeaf == tuple.replacement.directoryLeaf,
              value.replacement.stageLeaf == tuple.replacement.stageLeaf,
              value.stage.metadata == s0fDigest(Self.metadataBytes),
              value.stage.payload == s0fDigest(Self.proposalBytes) else {
            throw S0FError.invalidState
        }
        let intentBytes = try readActiveFile(S0FNames.intent, maximum: S0FLimits.recordBytes)
        let intentObject = try s0fRequiredObject(activeFD, S0FNames.intent)
        guard s0fIdentityMatches(intentObject.identity,
                                 value.recordLinks.intent.identity),
              value.recordLinks.intent.sha256 == s0fHash(intentBytes) else { throw S0FError.invalidState }
        try validateIntent(try S0FWire.decode(S0FIntentV1.self,
                                              from: intentBytes,
                                              cap: S0FLimits.recordBytes),
                           allowingStage: true)
    }

    func installCorruptCase(_ value: S0FCorruptRecordCase) throws {
        switch value {
        case .truncatedIntent:
            try replaceOwnedFile(parentFD: activeFD, name: S0FNames.intent,
                                 bytes: Data(try readActiveFile(S0FNames.intent, maximum: S0FLimits.recordBytes).dropLast()))
        case .unknownSchema:
            var bytes = String(decoding: try readActiveFile(S0FNames.intent, maximum: S0FLimits.recordBytes), as: UTF8.self)
            bytes = bytes.replacingOccurrences(of: "\"schemaVersion\":1", with: "\"schemaVersion\":2")
            try replaceOwnedFile(parentFD: activeFD, name: S0FNames.intent, bytes: Data(bytes.utf8))
        case .mixedGeneration:
            var value = try S0FWire.decode(S0FStageReadyV1.self,
                                           from: readActiveFile(S0FNames.stageReady, maximum: S0FLimits.recordBytes),
                                           cap: S0FLimits.recordBytes)
            let slot = S0FSlotV1(activeIdentity: value.slot.activeIdentity, lockIdentity: value.slot.lockIdentity,
                                 recoveryRootIdentity: value.slot.recoveryRootIdentity,
                                 slotGeneration: UUID().uuidString.lowercased())
            value = S0FStageReadyV1(schemaVersion: value.schemaVersion, recordKind: value.recordKind,
                                    transaction: value.transaction, slot: slot, recordLinks: value.recordLinks,
                                    source: value.source, replacement: value.replacement, stage: value.stage,
                                    syncEvidence: value.syncEvidence)
            try replaceOwnedFile(parentFD: activeFD, name: S0FNames.stageReady, bytes: try S0FWire.encode(value))
        case .outOfOrderStageReady:
            try removeOwnedFile(parentFD: activeFD, name: S0FNames.intent)
        case .unknownActiveEntry:
            _ = try createOwnedFile(parentFD: activeFD, name: S0FNames.unknown,
                                    bytes: Data("owned".utf8), maximum: 32)
        }
    }

    func installOutOfOrderRemoval(_ removal: S0FOutOfOrderRemoval) throws {
        switch removal {
        case .locator:
            try removeOwnedFile(parentFD: replacementDirectoryFD, name: S0FNames.locator)
        case .baseline:
            try removeOwnedFile(parentFD: activeFD, name: S0FNames.baseline)
        case .proposal:
            try removeOwnedFile(parentFD: activeFD, name: S0FNames.proposal)
        case .metadata:
            try removeOwnedFile(parentFD: activeFD, name: S0FNames.metadata)
        case .intent:
            try removeOwnedFile(parentFD: activeFD, name: S0FNames.intent)
        case .stageReady:
            try removeOwnedFile(parentFD: activeFD, name: S0FNames.stageReady)
        case .verified:
            try removeOwnedFile(parentFD: activeFD, name: S0FNames.verified)
        }
    }

    func installActiveNameMask(_ mask: UInt64, orderedNames: [Data]) throws {
        guard orderedNames.count == 6, mask < UInt64(1 << orderedNames.count),
              Set(orderedNames).count == orderedNames.count,
              try s0fDirectoryNames(activeFD, maximum: 7) == Set(orderedNames) else {
            throw S0FError.invalidState
        }
        for (index, name) in orderedNames.enumerated()
            where mask & (UInt64(1) << UInt64(index)) == 0 {
            try removeOwnedFile(parentFD: activeFD, name: name)
        }
        guard Darwin.fsync(activeFD) == 0 else { throw s0fPOSIXError() }
    }

    func installEmptyActiveState() throws {
        let names = try s0fDirectoryNames(activeFD, maximum: 4)
        guard names == Set([S0FNames.baseline, S0FNames.proposal, S0FNames.metadata]) else {
            throw S0FError.invalidState
        }
        try removeOwnedFile(parentFD: activeFD, name: S0FNames.baseline)
        try removeOwnedFile(parentFD: activeFD, name: S0FNames.proposal)
        try removeOwnedFile(parentFD: activeFD, name: S0FNames.metadata)
        guard Darwin.fsync(activeFD) == 0 else { throw s0fPOSIXError() }
    }

    func installLocatorMismatch(_ mismatch: S0FLocatorMismatch) throws {
        switch mismatch {
        case .markerHash:
            var value = try S0FWire.decode(S0FIntentV1.self,
                                           from: readActiveFile(S0FNames.intent, maximum: S0FLimits.recordBytes),
                                           cap: S0FLimits.recordBytes)
            let wrong = S0FLocatorLinkV1(identity: value.replacement.locator.identity,
                                         leaf: value.replacement.locator.leaf,
                                         sha256: String(repeating: "0", count: 64))
            let replacement = S0FRecordReplacementV1(containerIdentity: value.replacement.containerIdentity,
                                                      containerPath: value.replacement.containerPath,
                                                      directoryIdentity: value.replacement.directoryIdentity,
                                                      directoryLeaf: value.replacement.directoryLeaf,
                                                      locator: wrong, stageLeaf: value.replacement.stageLeaf)
            value = S0FIntentV1(schemaVersion: value.schemaVersion, recordKind: value.recordKind,
                                transaction: value.transaction, slot: value.slot, mutationRisk: value.mutationRisk,
                                copies: value.copies, source: value.source, replacement: replacement)
            try replaceOwnedFile(parentFD: activeFD, name: S0FNames.intent, bytes: try S0FWire.encode(value))
        case .wrongTransaction:
            var locator = try S0FWire.decode(S0FLocatorV1.self,
                                             from: readReplacementFile(S0FNames.locator,
                                                                       maximum: S0FLimits.recordBytes),
                                             cap: S0FLimits.recordBytes)
            let firstWrongID = "00000000-0000-0000-0000-000000000001"
            let transaction = S0FTransactionV1(
                attemptID: locator.transaction.attemptID == firstWrongID
                    ? "00000000-0000-0000-0000-000000000002" : firstWrongID,
                profileID: locator.transaction.profileID,
                transactionID: locator.transaction.transactionID
            )
            locator = S0FLocatorV1(schemaVersion: locator.schemaVersion,
                                   recordKind: locator.recordKind,
                                   transaction: transaction,
                                   slot: locator.slot,
                                   source: locator.source,
                                   replacement: locator.replacement)
            try replaceLocatorAndRefreshIntentLink(locator)
        case .replacedLocatorIdentity:
            let bytes = try readReplacementFile(S0FNames.locator,
                                                maximum: S0FLimits.recordBytes)
            try replaceOwnedFile(parentFD: replacementDirectoryFD,
                                 name: S0FNames.locator, bytes: bytes)
        case .changedLocatorBytes:
            try replaceOwnedFile(parentFD: replacementDirectoryFD,
                                 name: S0FNames.locator, bytes: Data("{}".utf8))
        case .containerIdentity:
            let other = try s0fCheckedDirectory(rootFD).identity
            var locator = try S0FWire.decode(S0FLocatorV1.self,
                                             from: readReplacementFile(S0FNames.locator, maximum: S0FLimits.recordBytes),
                                             cap: S0FLimits.recordBytes)
            locator = S0FLocatorV1(schemaVersion: locator.schemaVersion, recordKind: locator.recordKind,
                                   transaction: locator.transaction, slot: locator.slot, source: locator.source,
                                   replacement: S0FLocatorReplacementV1(containerIdentity: other,
                                                                         containerPath: locator.replacement.containerPath,
                                                                         directoryIdentity: locator.replacement.directoryIdentity,
                                                                         directoryLeaf: locator.replacement.directoryLeaf,
                                                                         stageLeaf: locator.replacement.stageLeaf))
            try replaceLocatorAndRefreshIntentLink(locator)
        case .containerPathSymlink:
            guard try object(at: rootFD, name: S0FNames.replacementContainerAlias) == nil else {
                throw S0FError.invalidState
            }
            let target = String(decoding: S0FNames.replacementContainer, as: UTF8.self)
            let result = target.withCString { targetPointer in
                s0fWithName(S0FNames.replacementContainerAlias) {
                    Darwin.symlinkat(targetPointer, rootFD, $0)
                }
            }
            guard result == 0 else { throw s0fPOSIXError() }
            let link = try s0fRequiredObject(rootFD,
                                             S0FNames.replacementContainerAlias)
            guard link.identity.kind == .symlink,
                  link.identity.owner == UInt64(geteuid()) else {
                throw S0FError.invalidIdentity
            }
            try recordOwned(parentFD: rootFD,
                            name: S0FNames.replacementContainerAlias,
                            identity: link.identity)
            let aliasPath = Data(rootURL.appendingPathComponent(
                String(decoding: S0FNames.replacementContainerAlias,
                       as: UTF8.self)
            ).path.utf8)
            var locator = try S0FWire.decode(
                S0FLocatorV1.self,
                from: readReplacementFile(S0FNames.locator,
                                          maximum: S0FLimits.recordBytes),
                cap: S0FLimits.recordBytes
            )
            locator = S0FLocatorV1(
                schemaVersion: locator.schemaVersion,
                recordKind: locator.recordKind,
                transaction: locator.transaction,
                slot: locator.slot,
                source: locator.source,
                replacement: S0FLocatorReplacementV1(
                    containerIdentity: locator.replacement.containerIdentity,
                    containerPath: aliasPath,
                    directoryIdentity: locator.replacement.directoryIdentity,
                    directoryLeaf: locator.replacement.directoryLeaf,
                    stageLeaf: locator.replacement.stageLeaf
                )
            )
            try replaceLocatorAndRefreshIntentLink(locator)
            let changedReplacement = S0FSelectionReplacementV1(
                containerIdentity: tuple.replacement.containerIdentity,
                containerPath: aliasPath,
                directoryIdentity: tuple.replacement.directoryIdentity,
                directoryLeaf: tuple.replacement.directoryLeaf,
                stageLeaf: tuple.replacement.stageLeaf
            )
            let changedTuple = S0FTransactionTuple(
                transaction: tuple.transaction,
                slot: tuple.slot,
                source: tuple.source,
                replacement: changedReplacement
            )
            try installAuthenticatedSelectionBytes(
                S0FWire.encode(changedTuple.selection)
            )
            tuple = changedTuple
        case .replacementDirectoryIdentity:
            try substituteReplacementDirectoryIdentity()
        case .unexpectedStage:
            try createStageFileIfNeeded()
        case .missingStage:
            try removeOwnedFile(parentFD: replacementDirectoryFD, name: S0FNames.stage)
        case .wrongStageBytes:
            try replaceOwnedFile(parentFD: replacementDirectoryFD, name: S0FNames.stage,
                                 bytes: Data("changed-stage".utf8))
        case .extraReplacementEntry:
            _ = try createOwnedFile(parentFD: replacementDirectoryFD, name: S0FNames.unknown,
                                    bytes: Data("owned".utf8), maximum: 32)
        }
    }

    private func replaceLocatorAndRefreshIntentLink(_ locator: S0FLocatorV1) throws {
        let bytes = try S0FWire.encode(locator)
        try replaceOwnedFile(parentFD: replacementDirectoryFD,
                             name: S0FNames.locator, bytes: bytes)
        let observed = try s0fRequiredObject(replacementDirectoryFD, S0FNames.locator)
        let original = try S0FWire.decode(
            S0FIntentV1.self,
            from: readActiveFile(S0FNames.intent, maximum: S0FLimits.recordBytes),
            cap: S0FLimits.recordBytes
        )
        let locatorLink = S0FLocatorLinkV1(identity: observed.identity,
                                           leaf: original.replacement.locator.leaf,
                                           sha256: s0fHash(bytes))
        let replacement = S0FRecordReplacementV1(
            containerIdentity: locator.replacement.containerIdentity,
            containerPath: locator.replacement.containerPath,
            directoryIdentity: locator.replacement.directoryIdentity,
            directoryLeaf: locator.replacement.directoryLeaf,
            locator: locatorLink,
            stageLeaf: locator.replacement.stageLeaf
        )
        let changed = S0FIntentV1(schemaVersion: original.schemaVersion,
                                  recordKind: original.recordKind,
                                  transaction: original.transaction,
                                  slot: original.slot,
                                  mutationRisk: original.mutationRisk,
                                  copies: original.copies,
                                  source: original.source,
                                  replacement: replacement)
        try replaceOwnedFile(parentFD: activeFD, name: S0FNames.intent,
                             bytes: try S0FWire.encode(changed))
    }

    private func substituteReplacementDirectoryIdentity() throws {
        guard displacedReplacementDirectoryFD < 0,
              replacementDirectoryFD >= 0,
              try object(at: replacementContainerFD,
                         name: S0FNames.replacementDirectoryOriginal) == nil else {
            throw S0FError.invalidState
        }
        let original = try expectedOwned(
            parentFD: replacementContainerFD,
            name: S0FNames.replacementDirectory
        )
        guard s0fIdentityMatches(
            try s0fRequiredObject(replacementContainerFD,
                                  S0FNames.replacementDirectory).identity,
            original
        ), s0fWithTwoNames(
            S0FNames.replacementDirectory,
            S0FNames.replacementDirectoryOriginal,
            { Darwin.renameat(replacementContainerFD, $0,
                              replacementContainerFD, $1) }
        ) == 0 else {
            throw S0FError.invalidIdentity
        }
        let originalKey = try ownedKey(parentFD: replacementContainerFD,
                                       name: S0FNames.replacementDirectory)
        let displacedKey = try ownedKey(parentFD: replacementContainerFD,
                                        name: S0FNames.replacementDirectoryOriginal)
        guard ownedObjects.removeValue(forKey: originalKey) == original,
              ownedObjects[displacedKey] == nil else {
            throw S0FError.invalidIdentity
        }
        ownedObjects[displacedKey] = original
        displacedReplacementDirectoryFD = replacementDirectoryFD
        replacementDirectoryFD = -1
        guard Darwin.fsync(replacementContainerFD) == 0 else {
            throw s0fPOSIXError()
        }
        replacementDirectoryFD = try createOwnedDirectory(
            parentFD: replacementContainerFD,
            name: S0FNames.replacementDirectory
        )
        let substituted = try s0fCheckedDirectory(replacementDirectoryFD).identity
        guard !s0fIdentityMatches(substituted, original),
              Darwin.fsync(replacementContainerFD) == 0 else {
            throw S0FError.invalidIdentity
        }
    }

    private func replaceOwnedFile(parentFD: Int32, name: Data, bytes: Data) throws {
        try removeOwnedFile(parentFD: parentFD, name: name)
        _ = try createOwnedFile(parentFD: parentFD, name: name, bytes: bytes,
                                maximum: max(S0FLimits.recordBytes, bytes.count))
    }

    func stopCleanup(at prefix: Int, subBoundary: S0FCleanupSubBoundary) throws {
        guard (0...10).contains(prefix), prefix != 0 || subBoundary == .beforeMutation else { throw S0FError.invalidState }
        let lockFD = try s0fOpenRegular(parentFD: recoveryFD, name: S0FNames.lock, writable: true)
        guard flock(lockFD, LOCK_EX | LOCK_NB) == 0 else { Darwin.close(lockFD); throw S0FError.activeExists }
        defer { _ = flock(lockFD, LOCK_UN); Darwin.close(lockFD) }
        if prefix == 0 { return }
        let validated = try durableResyncGate()
        for operation in 1...prefix {
            if operation == prefix, subBoundary == .beforeMutation { return }
            try cleanupMutation(operation, validated: validated)
            if operation == prefix, subBoundary == .mutationReturned { return }
            try cleanupParentSync(operation)
            if operation == prefix, subBoundary == .parentSyncReturned { return }
        }
    }

    @discardableResult
    func resumeVerifiedCleanup() throws -> S0FAuditSnapshot {
        let lockFD = try s0fOpenRegular(parentFD: recoveryFD, name: S0FNames.lock, writable: true)
        guard flock(lockFD, LOCK_EX | LOCK_NB) == 0 else { Darwin.close(lockFD); throw S0FError.activeExists }
        defer { _ = flock(lockFD, LOCK_UN); Darwin.close(lockFD) }
        let validated = try durableResyncGate()
        if validated.prefix > 0 { try cleanupParentSync(validated.prefix) }
        let next = validated.prefix + 1
        guard next <= 10 else { throw S0FError.invalidState }
        for operation in next...10 {
            try cleanupMutation(operation, validated: validated)
            try cleanupParentSync(operation)
        }
        return audit.snapshot()
    }

    private func durableResyncGate() throws -> S0FValidatedCleanupState {
        guard let observed = try object(at: activeFD, name: S0FNames.verified) else {
            throw S0FError.verifiedMissing
        }
        let validated = try s0fValidateCleanupState(recoveryFD: recoveryFD, activeFD: activeFD,
                                                    sourceFD: sourceFD,
                                                    replacementContainerFD: replacementContainerFD,
                                                    tuple: tuple)
        guard observed.identity.stable == validated.verifiedIdentity else { throw S0FError.invalidIdentity }
        let descriptor = try s0fOpenRegular(parentFD: activeFD, name: S0FNames.verified, writable: false)
        defer { Darwin.close(descriptor) }
        let before = try s0fReadBounded(descriptor, maximum: S0FLimits.recordBytes)
        let value = try S0FWire.decode(S0FVerifiedV1.self, from: before, cap: S0FLimits.recordBytes)
        guard value == validated.verified else { throw S0FError.invalidState }
        try S0FVerifiedDurableResyncOperation(audit: audit, activeFD: activeFD,
                                              verifiedFD: descriptor,
                                              expected: observed.identity)
            .perform()
        let after = try s0fReadFile(parentFD: activeFD, name: S0FNames.verified, maximum: S0FLimits.recordBytes)
        guard after == before else { throw S0FError.invalidState }
        let afterValidation = try s0fValidateCleanupState(recoveryFD: recoveryFD, activeFD: activeFD,
                                                           sourceFD: sourceFD,
                                                           replacementContainerFD: replacementContainerFD,
                                                           tuple: tuple)
        guard afterValidation.prefix == validated.prefix,
              afterValidation.verifiedIdentity == validated.verifiedIdentity,
              afterValidation.verified == value else { throw S0FError.invalidState }
        return afterValidation
    }

    private func validateVerified(_ value: S0FVerifiedV1, observedIdentity: S0FStableIdentity) throws {
        let validated = try s0fValidateCleanupState(recoveryFD: recoveryFD, activeFD: activeFD,
                                                     sourceFD: sourceFD,
                                                     replacementContainerFD: replacementContainerFD,
                                                     tuple: tuple)
        guard validated.verified == value, validated.verifiedIdentity == observedIdentity,
              try s0fReadFile(parentFD: sourceFD, name: S0FNames.sentinel,
                              maximum: S0FLimits.payloadBytes) == Self.sentinelBytes else {
            throw S0FError.invalidState
        }
    }

    private func cleanupMutation(_ operation: Int, validated: S0FValidatedCleanupState) throws {
        let filesystem = cleanupFilesystem()
        try filesystem.remove(s0fCleanupRemovalTarget(operation, validated: validated))
        try filesystem.assertNoForbiddenCapabilityWasUsed()
    }

    private func cleanupParentSync(_ operation: Int) throws {
        try cleanupFilesystem().syncParent(after: operation)
    }

    private func cleanupFilesystem() -> S0FCleanupFilesystem {
        S0FCleanupFilesystem(audit: audit, tuple: tuple, recoveryFD: recoveryFD,
                             activeFD: activeFD, replacementContainerFD: replacementContainerFD,
                             replacementDirectoryFD: replacementDirectoryFD)
    }

    func makeLaunch(role: S0FRole, checkpoint: S0FCheckpoint) throws -> S0FLaunchPackage {
        let childName = Data("child-\(UUID().uuidString.lowercased())".utf8)
        let childFD = try createOwnedDirectory(parentFD: controlFD, name: childName)
        childDirectories.insert(childName)
        do {
            let inherited = try makeInheritedDescriptorsForRole(role)
            do {
                let lockIdentity = try s0fRequiredObject(recoveryFD, S0FNames.lock).identity
                let recoveryIdentity = try s0fCheckedDirectory(recoveryFD).identity
                let transactionTuple = tuple
                if role != .contender,
                   (trustedSelectionIdentity == nil || trustedSelectionHash == nil) {
                    throw S0FError.invalidState
                }
                let launch = S0FChildLaunchV1(
                    runToken: UUID().uuidString.lowercased(), role: role,
                    controlDirectoryIdentity: try s0fCheckedDirectory(childFD).identity,
                    bootstrap: S0FLaunchBootstrapV1(
                        lockIdentity: lockIdentity,
                        profileID: role == .contender
                            ? bootstrapProfileID
                            : transactionTuple!.transaction.profileID,
                        recoveryRootIdentity: recoveryIdentity
                    ),
                    recoveryRoot: S0FLaunchDescriptorV1(fd: UInt64(inherited.recoveryRootFD),
                                                         identity: recoveryIdentity),
                    sourceParent: inherited.sourceParentFD.map {
                        S0FLaunchDescriptorV1(fd: UInt64($0), identity: transactionTuple!.source.parentIdentity)
                    },
                    selection: role == .contender ? nil : S0FLaunchSelectionV1(
                        identity: trustedSelectionIdentity!, sha256: trustedSelectionHash!),
                    checkpoint: S0FCheckpointV1(checkpoint)
                )
                let bytes = try S0FWire.encode(launch)
                guard bytes.count <= S0FLimits.launchBytes else { throw S0FError.oversized }
                let launchObject = try createOwnedFile(parentFD: childFD, name: S0FNames.launch,
                                                       bytes: bytes, maximum: S0FLimits.launchBytes)
                return S0FLaunchPackage(
                    launch: launch,
                    childDirectoryName: childName,
                    launchURL: rootURL.appendingPathComponent("control")
                        .appendingPathComponent(String(decoding: childName, as: UTF8.self))
                        .appendingPathComponent("child-launch.v1.json"),
                    launchIdentity: launchObject.identity, launchHash: s0fHash(bytes),
                    selectionControlIdentity: try s0fCheckedDirectory(controlFD).identity,
                    selectionURL: rootURL.appendingPathComponent("control")
                        .appendingPathComponent("trusted-selection.v1.json"),
                    inherited: inherited, childDirectoryFD: childFD
                )
            } catch {
                inherited.close()
                throw error
            }
        } catch {
            Darwin.close(childFD)
            throw error
        }
    }

    func installAuthenticatedLaunchBytes(_ bytes: Data,
                                         in package: S0FLaunchPackage) throws -> S0FLaunchAuthentication {
        try removeOwnedFile(parentFD: package.childDirectoryFD, name: S0FNames.launch)
        let object = try createOwnedFile(parentFD: package.childDirectoryFD, name: S0FNames.launch,
                                         bytes: bytes,
                                         maximum: max(S0FLimits.launchBytes + 1, bytes.count))
        guard Darwin.fsync(package.childDirectoryFD) == 0 else { throw s0fPOSIXError() }
        return S0FLaunchAuthentication(identity: object.identity, sha256: s0fHash(bytes))
    }

    func installLaunchFilesystemCorruption(_ corruption: S0FLaunchFilesystemCorruption,
                                           in package: S0FLaunchPackage) throws {
        let originalBytes = try s0fReadFile(parentFD: package.childDirectoryFD,
                                            name: S0FNames.launch,
                                            maximum: S0FLimits.launchBytes)
        switch corruption {
        case .replacedMarkerIdentity:
            try replaceOwnedFile(parentFD: package.childDirectoryFD,
                                 name: S0FNames.launch, bytes: originalBytes)
        case .changedMarkerHash:
            let descriptor = try s0fOpenRegular(parentFD: package.childDirectoryFD,
                                                 name: S0FNames.launch, writable: true)
            defer { Darwin.close(descriptor) }
            guard Darwin.ftruncate(descriptor, 0) == 0 else { throw s0fPOSIXError() }
            try s0fWriteAll(Data("{}".utf8), descriptor)
            guard Darwin.fsync(descriptor) == 0, Darwin.fsync(package.childDirectoryFD) == 0 else {
                throw s0fPOSIXError()
            }
        case .wrongMarkerMode:
            let expected = try expectedOwned(parentFD: package.childDirectoryFD,
                                              name: S0FNames.launch)
            let descriptor = s0fWithName(S0FNames.launch) {
                Darwin.openat(package.childDirectoryFD, $0, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
            }
            guard descriptor >= 0 else { throw s0fPOSIXError() }
            defer { Darwin.close(descriptor) }
            guard try s0fObservation(descriptor).identity.stable == expected.stable,
                  Darwin.fchmod(descriptor, 0o640) == 0 else { throw S0FError.invalidIdentity }
            try recordOwned(parentFD: package.childDirectoryFD, name: S0FNames.launch,
                            identity: try s0fObservation(descriptor).identity)
        case .hardLinkMarker:
            guard s0fWithTwoNames(S0FNames.launch, S0FNames.launchAlias, {
                Darwin.linkat(package.childDirectoryFD, $0,
                              package.childDirectoryFD, $1, 0)
            }) == 0 else { throw s0fPOSIXError() }
            let alias = try s0fRequiredObject(package.childDirectoryFD, S0FNames.launchAlias)
            guard alias.identity.kind == .regular, alias.identity.linkCount == 2,
                  alias.identity.stable == package.launchIdentity.stable else {
                throw S0FError.invalidIdentity
            }
            try recordOwned(parentFD: package.childDirectoryFD, name: S0FNames.launchAlias,
                            identity: alias.identity)
        case .symbolicLinkMarker:
            try removeOwnedFile(parentFD: package.childDirectoryFD, name: S0FNames.launch)
            let target = "../../source/source.txt"
            let result = target.withCString { targetPointer in
                s0fWithName(S0FNames.launch) {
                    Darwin.symlinkat(targetPointer, package.childDirectoryFD, $0)
                }
            }
            guard result == 0 else { throw s0fPOSIXError() }
            let link = try s0fRequiredObject(package.childDirectoryFD, S0FNames.launch)
            guard link.identity.kind == .symlink, link.identity.owner == UInt64(geteuid()) else {
                throw S0FError.invalidIdentity
            }
            try recordOwned(parentFD: package.childDirectoryFD, name: S0FNames.launch,
                            identity: link.identity)
        case .missingLock:
            try removeOwnedFile(parentFD: recoveryFD, name: S0FNames.lock)
        case .substitutedLock:
            try replaceOwnedFile(parentFD: recoveryFD, name: S0FNames.lock, bytes: Data())
        case .replacedControlDirectory:
            try removeOwnedFile(parentFD: package.childDirectoryFD, name: S0FNames.launch)
            let expected = try expectedOwned(parentFD: controlFD, name: package.childDirectoryName)
            guard try s0fDirectoryNames(package.childDirectoryFD, maximum: 1).isEmpty,
                  s0fIdentityMatches(try s0fRequiredObject(controlFD,
                                                           package.childDirectoryName).identity,
                                     expected),
                  s0fWithName(package.childDirectoryName, {
                      Darwin.unlinkat(controlFD, $0, AT_REMOVEDIR)
                  }) == 0 else { throw S0FError.invalidIdentity }
            let replacementFD = try createOwnedDirectory(parentFD: controlFD,
                                                           name: package.childDirectoryName)
            defer { Darwin.close(replacementFD) }
            _ = try createOwnedFile(parentFD: replacementFD, name: S0FNames.launch,
                                    bytes: originalBytes, maximum: S0FLimits.launchBytes)
        }
    }

    private func makeInheritedDescriptorsForRole(_ role: S0FRole) throws -> S0FOptionalInheritedDescriptors {
        let recovery = Darwin.fcntl(recoveryFD, F_DUPFD, 224)
        guard (224...247).contains(Int(recovery)), Darwin.fcntl(recovery, F_SETFD, 0) == 0 else {
            if recovery >= 0 { Darwin.close(recovery) }; throw S0FError.descriptorMismatch
        }
        if role == .contender { return S0FOptionalInheritedDescriptors(sourceParentFD: nil, recoveryRootFD: recovery) }
        let source = Darwin.fcntl(sourceFD, F_DUPFD, 200)
        guard (200...223).contains(Int(source)), source != recovery, Darwin.fcntl(source, F_SETFD, 0) == 0 else {
            Darwin.close(recovery); if source >= 0 { Darwin.close(source) }; throw S0FError.descriptorMismatch
        }
        return S0FOptionalInheritedDescriptors(sourceParentFD: source, recoveryRootFD: recovery)
    }

    func cleanupIfNeeded() throws {
        guard !cleaned else { return }
        cleaned = true
        var firstError: Error?
        func capture(_ body: () throws -> Void) { do { try body() } catch { if firstError == nil { firstError = error } } }

        if activeFD >= 0 {
            capture { try removeAllFiles(parentFD: activeFD, allowed: [S0FNames.baseline, S0FNames.proposal, S0FNames.metadata,
                                                                       S0FNames.intent, S0FNames.stageReady, S0FNames.verified,
                                                                       S0FNames.unknown]) }
        }
        if replacementDirectoryFD >= 0 {
            capture { try removeAllFiles(parentFD: replacementDirectoryFD,
                                         allowed: [S0FNames.locator, S0FNames.stage, S0FNames.unknown]) }
        }
        if displacedReplacementDirectoryFD >= 0 {
            capture {
                try removeAllFiles(
                    parentFD: displacedReplacementDirectoryFD,
                    allowed: [S0FNames.locator, S0FNames.stage,
                              S0FNames.unknown]
                )
            }
        }
        capture {
            if let object = try object(at: replacementContainerFD, name: S0FNames.replacementDirectory) {
                let expected = try expectedOwned(parentFD: replacementContainerFD,
                                                 name: S0FNames.replacementDirectory)
                guard s0fIdentityMatches(object.identity, expected), object.identity.kind == .directory,
                      s0fWithName(S0FNames.replacementDirectory, { Darwin.unlinkat(replacementContainerFD, $0, AT_REMOVEDIR) }) == 0 else {
                    throw S0FError.invalidIdentity
                }
            }
        }
        capture {
            if let object = try object(
                at: replacementContainerFD,
                name: S0FNames.replacementDirectoryOriginal
            ) {
                let expected = try expectedOwned(
                    parentFD: replacementContainerFD,
                    name: S0FNames.replacementDirectoryOriginal
                )
                guard s0fIdentityMatches(object.identity, expected),
                      object.identity.kind == .directory,
                      s0fWithName(S0FNames.replacementDirectoryOriginal, {
                          Darwin.unlinkat(replacementContainerFD, $0,
                                          AT_REMOVEDIR)
                      }) == 0 else {
                    throw S0FError.invalidIdentity
                }
            }
        }
        capture { try removeAllFiles(parentFD: sourceFD, allowed: [S0FNames.source, S0FNames.sentinel]) }
        capture {
            if let active = try object(at: recoveryFD, name: S0FNames.active) {
                let expected = try expectedOwned(parentFD: recoveryFD, name: S0FNames.active)
                guard s0fIdentityMatches(active.identity, expected), active.identity.kind == .directory,
                      s0fWithName(S0FNames.active, { Darwin.unlinkat(recoveryFD, $0, AT_REMOVEDIR) }) == 0 else {
                    throw S0FError.invalidIdentity
                }
            }
        }
        capture { try removeAllFiles(parentFD: recoveryFD, allowed: [S0FNames.lock, S0FNames.unknown]) }
        capture { try cleanupControlDirectory() }

        for descriptor in [activeFD, replacementDirectoryFD,
                           displacedReplacementDirectoryFD, sourceFD, recoveryFD,
                           replacementContainerFD, controlFD] where descriptor >= 0 {
            Darwin.close(descriptor)
        }
        activeFD = -1; replacementDirectoryFD = -1
        displacedReplacementDirectoryFD = -1
        sourceFD = -1; recoveryFD = -1
        replacementContainerFD = -1; controlFD = -1

        if rootFD >= 0 {
            capture {
                if let alias = try object(
                    at: rootFD,
                    name: S0FNames.replacementContainerAlias
                ) {
                    let expected = try expectedOwned(
                        parentFD: rootFD,
                        name: S0FNames.replacementContainerAlias
                    )
                    guard s0fIdentityMatches(alias.identity, expected),
                          alias.identity.kind == .symlink,
                          s0fWithName(S0FNames.replacementContainerAlias, {
                              Darwin.unlinkat(rootFD, $0, 0)
                          }) == 0 else {
                        throw S0FError.invalidIdentity
                    }
                }
            }
            capture {
                let names = try s0fDirectoryNames(rootFD, maximum: 5)
                let allowed = Set([S0FNames.sourceDirectory, S0FNames.recoveryDirectory,
                                   S0FNames.replacementContainer, S0FNames.controlDirectory])
                guard names.isSubset(of: allowed) else { throw S0FError.unknownEntry }
                for name in names {
                    let object = try s0fRequiredObject(rootFD, name)
                    let expected = try expectedOwned(parentFD: rootFD, name: name)
                    guard s0fIdentityMatches(object.identity, expected), object.identity.kind == .directory,
                          s0fWithName(name, { Darwin.unlinkat(rootFD, $0, AT_REMOVEDIR) }) == 0 else { throw S0FError.invalidIdentity }
                }
            }
            Darwin.close(rootFD); rootFD = -1
        }
        capture {
            var status = Darwin.stat()
            guard Darwin.lstat(rootURL.path, &status) == 0,
                  s0fIdentity(status).stable == rootIdentity,
                  Darwin.rmdir(rootURL.path) == 0 else { throw S0FError.invalidIdentity }
        }
        if let firstError { throw firstError }
    }

    private func removeAllFiles(parentFD: Int32, allowed: Set<Data>) throws {
        let names = try s0fDirectoryNames(parentFD, maximum: allowed.count + 1)
        guard names.isSubset(of: allowed) else { throw S0FError.unknownEntry }
        for name in names {
            let object = try s0fRequiredObject(parentFD, name)
            let expected = try expectedOwned(parentFD: parentFD, name: name)
            guard s0fIdentityMatches(object.identity, expected), object.identity.kind == .regular,
                  object.identity.linkCount == 1 else { throw S0FError.invalidIdentity }
            try s0fRemoveExact(parentFD: parentFD, name: name, identity: expected.stable)
        }
    }

    private func cleanupControlDirectory() throws {
        var names = try s0fDirectoryNames(controlFD, maximum: childDirectories.count + 2)
        if names.remove(S0FNames.selectionAlias) != nil {
            let expectedAlias = try expectedOwned(parentFD: controlFD, name: S0FNames.selectionAlias)
            let alias = try s0fRequiredObject(controlFD, S0FNames.selectionAlias)
            guard alias.identity.stable == expectedAlias.stable,
                  alias.identity.kind == .regular, alias.identity.linkCount == 2,
                  s0fWithName(S0FNames.selectionAlias, { Darwin.unlinkat(controlFD, $0, 0) }) == 0 else {
                throw S0FError.invalidIdentity
            }
        }
        if names.remove(S0FNames.selection) != nil {
            let selection = try s0fRequiredObject(controlFD, S0FNames.selection)
            let expected = try expectedOwned(parentFD: controlFD, name: S0FNames.selection)
            guard selection.identity.stable == expected.stable else { throw S0FError.invalidIdentity }
            if selection.identity.kind == .symlink {
                guard s0fWithName(S0FNames.selection, { Darwin.unlinkat(controlFD, $0, 0) }) == 0 else {
                    throw s0fPOSIXError()
                }
            } else {
                guard s0fIdentityMatches(selection.identity, expected) else { throw S0FError.invalidIdentity }
                try s0fRemoveExact(parentFD: controlFD, name: S0FNames.selection,
                                   identity: expected.stable)
            }
        }
        guard names.isSubset(of: childDirectories) else { throw S0FError.unknownEntry }
        for child in names {
            let descriptor = try s0fOpenDirectory(parentFD: controlFD, name: child)
            defer { Darwin.close(descriptor) }
            var launchNames = try s0fDirectoryNames(descriptor, maximum: 3)
            if launchNames.remove(S0FNames.launchAlias) != nil {
                let expectedAlias = try expectedOwned(parentFD: descriptor, name: S0FNames.launchAlias)
                let alias = try s0fRequiredObject(descriptor, S0FNames.launchAlias)
                guard alias.identity.stable == expectedAlias.stable,
                      alias.identity.kind == .regular, alias.identity.linkCount == 2,
                      s0fWithName(S0FNames.launchAlias, { Darwin.unlinkat(descriptor, $0, 0) }) == 0 else {
                    throw S0FError.invalidIdentity
                }
            }
            if launchNames == Set([S0FNames.launch]),
               let launch = try s0fObject(descriptor, S0FNames.launch),
               launch.identity.kind == .symlink {
                let expectedLaunch = try expectedOwned(parentFD: descriptor, name: S0FNames.launch)
                guard launch.identity.stable == expectedLaunch.stable,
                      s0fWithName(S0FNames.launch, { Darwin.unlinkat(descriptor, $0, 0) }) == 0 else {
                    throw S0FError.invalidIdentity
                }
                launchNames.remove(S0FNames.launch)
            }
            guard launchNames.isSubset(of: Set([S0FNames.launch])) else {
                throw S0FError.unknownEntry
            }
            try removeAllFiles(parentFD: descriptor, allowed: [S0FNames.launch])
            let expected = try expectedOwned(parentFD: controlFD, name: child)
            guard s0fIdentityMatches(try s0fRequiredObject(controlFD, child).identity, expected),
                  s0fWithName(child, { Darwin.unlinkat(controlFD, $0, AT_REMOVEDIR) }) == 0 else {
                throw S0FError.invalidIdentity
            }
        }
    }
}

private struct S0FOptionalInheritedDescriptors {
    let sourceParentFD: Int32?
    let recoveryRootFD: Int32
    func close() { if let sourceParentFD { Darwin.close(sourceParentFD) }; Darwin.close(recoveryRootFD) }
}

private struct S0FLaunchAuthentication {
    let identity: S0FIdentityV1
    let sha256: String
}

private enum S0FInheritedCloseOnExecTarget { case source, recovery }

private final class S0FLaunchPackage {
    let launch: S0FChildLaunchV1
    let childDirectoryName: Data
    let launchURL: URL
    let launchIdentity: S0FIdentityV1
    let launchHash: String
    let selectionControlIdentity: S0FIdentityV1
    let selectionURL: URL
    let inherited: S0FOptionalInheritedDescriptors
    let childDirectoryFD: Int32
    private var closed = false

    init(launch: S0FChildLaunchV1, childDirectoryName: Data,
         launchURL: URL, launchIdentity: S0FIdentityV1, launchHash: String,
         selectionControlIdentity: S0FIdentityV1,
         selectionURL: URL, inherited: S0FOptionalInheritedDescriptors, childDirectoryFD: Int32) {
        self.launch = launch; self.childDirectoryName = childDirectoryName
        self.launchURL = launchURL; self.launchIdentity = launchIdentity
        self.launchHash = launchHash; self.selectionControlIdentity = selectionControlIdentity
        self.selectionURL = selectionURL; self.inherited = inherited
        self.childDirectoryFD = childDirectoryFD
    }

    func closeAfterJoin() {
        guard !closed else { return }; closed = true
        inherited.close(); Darwin.close(childDirectoryFD)
    }

    func markInheritedClosedOnExec(_ target: S0FInheritedCloseOnExecTarget) throws {
        let descriptor: Int32
        let expected: S0FIdentityV1
        let permittedRange: ClosedRange<Int>
        switch target {
        case .source:
            guard let inheritedSource = inherited.sourceParentFD,
                  let launchSource = launch.sourceParent,
                  Int32(launchSource.fd) == inheritedSource else {
                throw S0FError.descriptorMismatch
            }
            descriptor = inheritedSource
            expected = launchSource.identity
            permittedRange = 200...223
        case .recovery:
            guard Int32(launch.recoveryRoot.fd) == inherited.recoveryRootFD else {
                throw S0FError.descriptorMismatch
            }
            descriptor = inherited.recoveryRootFD
            expected = launch.recoveryRoot.identity
            permittedRange = 224...247
        }
        let flags = Darwin.fcntl(descriptor, F_GETFD)
        guard permittedRange.contains(Int(descriptor)), flags >= 0,
              s0fIdentityMatches(try s0fObservation(descriptor).identity, expected),
              Darwin.fcntl(descriptor, F_SETFD, flags | FD_CLOEXEC) == 0,
              Darwin.fcntl(descriptor, F_GETFD) & FD_CLOEXEC != 0 else {
            throw S0FError.descriptorMismatch
        }
    }
}

private struct S0FChildResult {
    let terminationReason: Process.TerminationReason
    let terminationStatus: Int32
    let output: Data
    let overflow: Bool

    init(waitStatus: Int32, output: Data, overflow: Bool) throws {
        let signal = waitStatus & 0x7f
        if signal == 0 {
            terminationReason = .exit
            terminationStatus = (waitStatus >> 8) & 0xff
        } else if signal != 0x7f {
            terminationReason = .uncaughtSignal
            terminationStatus = signal
        } else {
            throw S0FError.childFailed
        }
        self.output = output
        self.overflow = overflow
    }

    var constantLines: [String] {
        String(decoding: output, as: UTF8.self).split(whereSeparator: { $0 == "\n" || $0 == "\r" })
            .map(String.init).filter { $0.hasPrefix("S0F_") }
    }
}

private final class S0FBoundedOutput {
    private let pipe = Pipe()
    private let lock = NSLock()
    private let eof = DispatchSemaphore(value: 0)
    private let changed = NSCondition()
    private let maximum: Int
    private var data = Data()
    private var overflow = false
    private var didSignal = false
    private var parentWriterNeedsClose = true
    private var readerNeedsClose = true
    private var stopping = false

    init(maximum: Int) { self.maximum = maximum }

    var readFD: Int32 { pipe.fileHandleForReading.fileDescriptor }
    var writeFD: Int32 { pipe.fileHandleForWriting.fileDescriptor }

    func start() {
        pipe.fileHandleForReading.readabilityHandler = { [weak self] handle in
            guard let self else { return }
            lock.lock()
            guard !stopping else { lock.unlock(); return }
            let chunk = handle.availableData
            if chunk.isEmpty {
                let signal = !didSignal; didSignal = true; lock.unlock()
                changed.lock(); changed.broadcast(); changed.unlock()
                if signal { eof.signal() }
                return
            }
            let available = max(0, maximum - data.count)
            if chunk.count > available { overflow = true }
            if available > 0 { data.append(contentsOf: chunk.prefix(available)) }
            lock.unlock()
            changed.lock(); changed.broadcast(); changed.unlock()
        }
    }

    func closeParentWriter() throws {
        guard parentWriterNeedsClose else { return }
        parentWriterNeedsClose = false
        try pipe.fileHandleForWriting.close()
    }

    func cancelBeforeLaunch() {
        beginStopping()
        if parentWriterNeedsClose {
            parentWriterNeedsClose = false
            try? pipe.fileHandleForWriting.close()
        }
        if readerNeedsClose {
            readerNeedsClose = false
            try? pipe.fileHandleForReading.close()
        }
    }

    func finish() throws -> (Data, Bool) {
        var firstError: Error?
        if parentWriterNeedsClose {
            parentWriterNeedsClose = false
            do { try pipe.fileHandleForWriting.close() }
            catch { firstError = error }
        }
        if eof.wait(timeout: .now() + S0FLimits.terminationGrace) != .success,
           firstError == nil {
            firstError = S0FError.childOutput
        }
        beginStopping()
        if readerNeedsClose {
            readerNeedsClose = false
            do { try pipe.fileHandleForReading.close() }
            catch { if firstError == nil { firstError = error } }
        }
        lock.lock()
        let captured = (data, overflow)
        lock.unlock()
        if let firstError { throw firstError }
        return captured
    }

    func waitForLine(_ line: String, timeout: TimeInterval) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        changed.lock(); defer { changed.unlock() }
        while true {
            lock.lock()
            let snapshot = String(decoding: data, as: UTF8.self)
            let ended = didSignal || stopping
            lock.unlock()
            if snapshot.split(whereSeparator: { $0 == "\n" || $0 == "\r" }).contains(where: { String($0) == line }) { return true }
            if ended { return false }
            if !changed.wait(until: deadline) { return false }
        }
    }

    private func beginStopping() {
        lock.lock()
        stopping = true
        lock.unlock()
        pipe.fileHandleForReading.readabilityHandler = nil
        changed.lock(); changed.broadcast(); changed.unlock()
    }
}

private func s0fSpawnCheck(_ result: Int32) throws {
    guard result == 0 else {
        throw POSIXError(POSIXErrorCode(rawValue: result) ?? .EIO)
    }
}

private func s0fWithCStringArray<T>(
    _ strings: [String],
    _ body: (UnsafeMutablePointer<UnsafeMutablePointer<CChar>?>) throws -> T
) throws -> T {
    var pointers = [UnsafeMutablePointer<CChar>?]()
    pointers.reserveCapacity(strings.count + 1)
    defer {
        for pointer in pointers {
            if let pointer { Darwin.free(pointer) }
        }
    }
    for string in strings {
        guard !string.utf8.contains(0),
              let pointer = string.withCString({ Darwin.strdup($0) }) else {
            throw POSIXError(.ENOMEM)
        }
        pointers.append(pointer)
    }
    pointers.append(nil)
    return try pointers.withUnsafeMutableBufferPointer { buffer in
        guard let baseAddress = buffer.baseAddress else { throw S0FError.childFailed }
        return try body(baseAddress)
    }
}

private enum S0FPosixSpawnLauncher {
    static func launch(package: S0FLaunchPackage, selectedTest: String,
                       environment: [String: String], input: Pipe?) throws -> S0FRunningChild {
        let output = S0FBoundedOutput(maximum: S0FLimits.childOutputBytes)
        output.start()
        var launched = false
        defer { if !launched { output.cancelBeforeLaunch() } }

        var attributes: posix_spawnattr_t?
        try s0fSpawnCheck(Darwin.posix_spawnattr_init(&attributes))
        defer { _ = Darwin.posix_spawnattr_destroy(&attributes) }
        try s0fSpawnCheck(Darwin.posix_spawnattr_setflags(
            &attributes, Int16(POSIX_SPAWN_CLOEXEC_DEFAULT)))

        var actions: posix_spawn_file_actions_t?
        try s0fSpawnCheck(Darwin.posix_spawn_file_actions_init(&actions))
        defer { _ = Darwin.posix_spawn_file_actions_destroy(&actions) }

        for descriptor in try inheritedDescriptors(package) {
            try s0fSpawnCheck(Darwin.posix_spawn_file_actions_addinherit_np(
                &actions, descriptor))
        }

        var stagedDescriptors = [Int32]()
        func stagedDescriptor(_ descriptor: Int32) throws -> Int32 {
            let staged = Darwin.fcntl(descriptor, F_DUPFD_CLOEXEC, 248)
            guard staged >= 248 else { throw s0fPOSIXError() }
            stagedDescriptors.append(staged)
            return staged
        }
        func closeStagedDescriptors() -> Error? {
            var firstError: Error?
            for descriptor in stagedDescriptors {
                if Darwin.close(descriptor) != 0, firstError == nil {
                    firstError = s0fPOSIXError()
                }
            }
            stagedDescriptors.removeAll()
            return firstError
        }
        defer { _ = closeStagedDescriptors() }

        var nullDescriptor: Int32 = -1
        defer { if nullDescriptor >= 0 { _ = Darwin.close(nullDescriptor) } }
        let inputDescriptor: Int32
        if let input {
            inputDescriptor = input.fileHandleForReading.fileDescriptor
        } else {
            nullDescriptor = Darwin.open("/dev/null", O_RDONLY | O_CLOEXEC)
            guard nullDescriptor >= 0 else { throw s0fPOSIXError() }
            inputDescriptor = nullDescriptor
        }
        let stagedInput = try stagedDescriptor(inputDescriptor)
        let stagedOutput = try stagedDescriptor(output.writeFD)
        if nullDescriptor >= 0 {
            let descriptor = nullDescriptor
            nullDescriptor = -1
            guard Darwin.close(descriptor) == 0 else { throw s0fPOSIXError() }
        }

        try s0fSpawnCheck(Darwin.posix_spawn_file_actions_adddup2(
            &actions, stagedInput, STDIN_FILENO))
        try s0fSpawnCheck(Darwin.posix_spawn_file_actions_adddup2(
            &actions, stagedOutput, STDOUT_FILENO))
        try s0fSpawnCheck(Darwin.posix_spawn_file_actions_adddup2(
            &actions, stagedOutput, STDERR_FILENO))
        try s0fSpawnCheck(Darwin.posix_spawn_file_actions_addclose(
            &actions, stagedInput))
        try s0fSpawnCheck(Darwin.posix_spawn_file_actions_addclose(
            &actions, stagedOutput))

        let executable = "/usr/bin/xcrun"
        let arguments = [
            executable,
            "xctest",
            "-XCTest",
            "FusionMacTests.SourceSaveImmutableRecoveryTests/\(selectedTest)",
            Bundle(for: SourceSaveImmutableRecoveryTests.self).bundleURL.path,
        ]
        let environmentStrings = try environment.keys.sorted().map { key -> String in
            guard !key.contains("="), !key.utf8.contains(0),
                  let value = environment[key], !value.utf8.contains(0) else {
                throw S0FError.invalidWire
            }
            return "\(key)=\(value)"
        }
        var pid: pid_t = 0
        let spawnResult = try s0fWithCStringArray(arguments) { argv in
            try s0fWithCStringArray(environmentStrings) { envp in
                executable.withCString {
                    Darwin.posix_spawn(&pid, $0, &actions, &attributes, argv, envp)
                }
            }
        }
        try s0fSpawnCheck(spawnResult)
        launched = true
        guard pid > 0 else {
            package.closeAfterJoin()
            output.cancelBeforeLaunch()
            throw S0FError.childFailed
        }
        let child = S0FRunningChild(pid: pid, package: package, output: output)
        if let error = closeStagedDescriptors() {
            throw child.terminateAfterLaunch(firstError: error)
        }
        do { try output.closeParentWriter() }
        catch { throw child.terminateAfterLaunch(firstError: error) }
        return child
    }

    private static func inheritedDescriptors(_ package: S0FLaunchPackage) throws -> [Int32] {
        let recovery = package.inherited.recoveryRootFD
        let recoveryFlags = Darwin.fcntl(recovery, F_GETFD)
        guard (224...247).contains(Int(recovery)), recoveryFlags >= 0,
              UInt64(recovery) == package.launch.recoveryRoot.fd else {
            throw S0FError.descriptorMismatch
        }
        let observedRecovery = try s0fObservation(recovery).identity
        guard s0fIdentityMatches(observedRecovery, package.launch.recoveryRoot.identity),
              s0fIdentityMatches(observedRecovery,
                                 package.launch.bootstrap.recoveryRootIdentity) else {
            throw S0FError.descriptorMismatch
        }

        var descriptors = [Int32]()
        switch (package.inherited.sourceParentFD, package.launch.sourceParent) {
        case (nil, nil):
            guard package.launch.role == .contender else { throw S0FError.descriptorMismatch }
        case let (source?, launchSource?):
            let sourceFlags = Darwin.fcntl(source, F_GETFD)
            guard package.launch.role != .contender,
                  (200...223).contains(Int(source)), source != recovery, sourceFlags >= 0,
                  UInt64(source) == launchSource.fd,
                  s0fIdentityMatches(try s0fObservation(source).identity,
                                     launchSource.identity) else {
                throw S0FError.descriptorMismatch
            }
            if sourceFlags & FD_CLOEXEC == 0 { descriptors.append(source) }
        default:
            throw S0FError.descriptorMismatch
        }
        if recoveryFlags & FD_CLOEXEC == 0 { descriptors.append(recovery) }
        return descriptors
    }
}

private final class S0FChildRunner {
    private unowned let testCase: XCTestCase
    private let fixture: S0FFixture

    init(testCase: XCTestCase, fixture: S0FFixture) { self.testCase = testCase; self.fixture = fixture }

    func run(role: S0FRole, checkpoint: S0FCheckpoint, input: Pipe? = nil,
             launchMutationIndex: Int? = nil,
             expectedMutationLabel: String? = nil,
             filesystemCorruption: S0FLaunchFilesystemCorruption? = nil,
             environmentCorruption: S0FLaunchEnvironmentCorruption? = nil) throws -> S0FChildResult {
        let package = try fixture.makeLaunch(role: role, checkpoint: checkpoint)
        var transferred = false
        defer { if !transferred { package.closeAfterJoin() } }
        guard launchMutationIndex == nil || filesystemCorruption == nil else {
            throw S0FError.invalidState
        }
        var launchAuthentication = S0FLaunchAuthentication(identity: package.launchIdentity,
                                                            sha256: package.launchHash)
        if let launchMutationIndex {
            let mutations = try s0fLaunchMutations(package.launch)
            guard mutations.indices.contains(launchMutationIndex),
                  expectedMutationLabel == mutations[launchMutationIndex].0 else {
                throw S0FError.invalidState
            }
            launchAuthentication = try fixture.installAuthenticatedLaunchBytes(
                mutations[launchMutationIndex].1, in: package)
        }
        if let filesystemCorruption {
            try fixture.installLaunchFilesystemCorruption(filesystemCorruption, in: package)
        }
        var environment = try authenticatedEnvironment(package: package, role: role,
                                                        authentication: launchAuthentication)
        if let environmentCorruption {
            switch environmentCorruption {
            case .launchIdentity:
                environment[S0FEnvironment.launchIdentity] = try S0FWire.encode(
                    launchAuthentication.identity.changingInode()).base64EncodedString()
            case .launchHash:
                environment[S0FEnvironment.launchHash] = String(repeating: "0", count: 64)
            case .launchControlIdentity:
                environment[S0FEnvironment.controlIdentity] = try S0FWire.encode(
                    package.launch.controlDirectoryIdentity.changingInode()).base64EncodedString()
            case .selectionControlIdentity:
                environment[S0FEnvironment.selectionControlIdentity] = try S0FWire.encode(
                    package.selectionControlIdentity.changingInode()).base64EncodedString()
            case .runToken:
                environment[S0FEnvironment.runToken] = "00000000-0000-0000-0000-000000000000"
            case .role:
                environment[S0FEnvironment.role] = S0FRole.worker.rawValue
            case .launchPathLeaf:
                environment[S0FEnvironment.launchPath] = package.launchURL.deletingLastPathComponent()
                    .appendingPathComponent("wrong-launch.json").path
            case .selectionPathLeaf:
                environment[S0FEnvironment.selectionPath] = package.selectionURL.deletingLastPathComponent()
                    .appendingPathComponent("wrong-selection.json").path
            case .sourceClosedOnExec:
                try package.markInheritedClosedOnExec(.source)
            case .recoveryClosedOnExec:
                try package.markInheritedClosedOnExec(.recovery)
            }
        }
        let child = try S0FPosixSpawnLauncher.launch(
            package: package, selectedTest: selectedTest(role), environment: environment, input: input)
        transferred = true
        return try child.join()
    }

    func launchHeldContender(checkpoint: S0FCheckpoint, input: Pipe) throws -> S0FRunningChild {
        let package = try fixture.makeLaunch(role: .contender, checkpoint: checkpoint)
        var transferred = false
        defer { if !transferred { package.closeAfterJoin() } }
        let authentication = S0FLaunchAuthentication(identity: package.launchIdentity,
                                                       sha256: package.launchHash)
        let environment = try authenticatedEnvironment(package: package, role: .contender,
                                                        authentication: authentication)
        let child = try S0FPosixSpawnLauncher.launch(
            package: package, selectedTest: selectedTest(.contender),
            environment: environment, input: input)
        transferred = true
        return child
    }

    private func authenticatedEnvironment(package: S0FLaunchPackage, role: S0FRole,
                                          authentication: S0FLaunchAuthentication) throws -> [String: String] {
        var environment = ProcessInfo.processInfo.environment.filter {
            !$0.key.hasPrefix("FUSION_S0F_")
        }
        environment[S0FEnvironment.selected] = "1"
        environment[S0FEnvironment.launchPath] = package.launchURL.path
        environment[S0FEnvironment.selectionPath] = package.selectionURL.path
        environment[S0FEnvironment.launchHash] = authentication.sha256
        environment[S0FEnvironment.launchIdentity] = try S0FWire.encode(
            authentication.identity).base64EncodedString()
        environment[S0FEnvironment.controlIdentity] = try S0FWire.encode(
            package.launch.controlDirectoryIdentity).base64EncodedString()
        environment[S0FEnvironment.selectionControlIdentity] = try S0FWire.encode(
            package.selectionControlIdentity).base64EncodedString()
        environment[S0FEnvironment.runToken] = package.launch.runToken
        environment[S0FEnvironment.role] = role.rawValue
        return environment
    }

    private func selectedTest(_ role: S0FRole) -> String {
        switch role {
        case .worker: return "testImmutableRecoverySelectedWorker"
        case .reader: return "testImmutableRecoverySelectedReader"
        case .cleanupResumer: return "testImmutableRecoverySelectedCleanupResumer"
        case .contender: return "testImmutableRecoverySelectedContender"
        }
    }
}

private final class S0FRunningChild {
    let pid: pid_t
    private let package: S0FLaunchPackage
    private let output: S0FBoundedOutput
    private var joined = false

    init(pid: pid_t, package: S0FLaunchPackage, output: S0FBoundedOutput) {
        self.pid = pid; self.package = package; self.output = output
    }

    func waitForLine(_ line: String) -> Bool { output.waitForLine(line, timeout: S0FLimits.childTimeout) }

    func join() throws -> S0FChildResult {
        guard !joined else { throw S0FError.invalidState }
        joined = true
        return try complete(firstError: nil, waitNormally: true)
    }

    func terminateAfterLaunch(firstError: Error) -> Error {
        guard !joined else { return firstError }
        joined = true
        do {
            _ = try complete(firstError: firstError, waitNormally: false)
            return firstError
        } catch {
            return error
        }
    }

    private func complete(firstError initialError: Error?,
                          waitNormally: Bool) throws -> S0FChildResult {
        var firstError = initialError
        var waitStatus: Int32?
        var captured: (Data, Bool)?

        func recordFirst(_ error: Error) {
            if firstError == nil { firstError = error }
        }
        func poll(_ timeout: TimeInterval) {
            guard waitStatus == nil else { return }
            do { waitStatus = try waitForExit(timeout: timeout) }
            catch { recordFirst(error) }
        }

        if waitNormally { poll(S0FLimits.childTimeout) }
        if waitStatus == nil {
            if let error = signal(SIGTERM) { recordFirst(error) }
            poll(S0FLimits.terminationGrace)
        }

        if waitStatus == nil {
            let killError = signal(SIGKILL)
            if let killError { recordFirst(killError) }
            poll(S0FLimits.terminationGrace)
        }
        let joinedStatus: Int32
        if let waitStatus {
            joinedStatus = waitStatus
        } else {
            recordFirst(S0FError.childFailed)
            // Exact-PID reap is intentionally unbounded: authority is not released before actual join.
            joinedStatus = waitForExitBlocking()
        }

        package.closeAfterJoin()
        do { captured = try output.finish() }
        catch { recordFirst(error) }

        if captured == nil { recordFirst(S0FError.childOutput) }
        if let firstError { throw firstError }
        guard let captured else { throw S0FError.childFailed }
        return try S0FChildResult(waitStatus: joinedStatus,
                                  output: captured.0, overflow: captured.1)
    }

    private func waitForExit(timeout: TimeInterval) throws -> Int32? {
        let nanoseconds = UInt64(max(0, timeout) * 1_000_000_000)
        let deadline = DispatchTime.now().uptimeNanoseconds &+ nanoseconds
        while true {
            var status: Int32 = 0
            let result = Darwin.waitpid(pid, &status, WNOHANG)
            if result == pid {
                if status & 0x7f != 0x7f { return status }
                continue
            }
            if result == -1, errno == EINTR { continue }
            guard result == 0 else { throw s0fPOSIXError() }
            if DispatchTime.now().uptimeNanoseconds >= deadline { return nil }
            Darwin.usleep(10_000)
        }
    }

    private func waitForExitBlocking() -> Int32 {
        while true {
            var status: Int32 = 0
            let result = Darwin.waitpid(pid, &status, 0)
            if result == pid {
                if status & 0x7f != 0x7f { return status }
                continue
            }
            if result == -1, errno == EINTR { continue }
            fatalError("S0f invariant: exact-pid waitpid failed before authority release")
        }
    }

    private func signal(_ value: Int32) -> Error? {
        if Darwin.kill(pid, value) == 0 || errno == ESRCH { return nil }
        return s0fPOSIXError()
    }
}

private struct S0FContentionResult {
    let winner: String
    let simultaneousLoser: String
    let laterHolder: String
}

private final class S0FContentionHarness {
    private let fixture: S0FFixture
    private unowned let testCase: XCTestCase
    init(fixture: S0FFixture, testCase: XCTestCase) { self.fixture = fixture; self.testCase = testCase }

    func run() throws -> S0FContentionResult {
        let runner = S0FChildRunner(testCase: testCase, fixture: fixture)
        let firstGate = Pipe()
        let secondGate = Pipe()
        var second: S0FRunningChild?
        var firstJoined = false
        var secondJoined = false
        let first = try runner.launchHeldContender(checkpoint: .contention(.acquireRace), input: firstGate)
        defer {
            try? firstGate.fileHandleForWriting.close()
            try? secondGate.fileHandleForWriting.close()
            if !firstJoined { _ = try? first.join() }
            if let second, !secondJoined { _ = try? second.join() }
        }
        second = try runner.launchHeldContender(checkpoint: .contention(.acquireRace), input: secondGate)
        guard let second else { throw S0FError.invalidState }
        guard first.waitForLine(S0FOutcome.ready), second.waitForLine(S0FOutcome.ready) else {
            throw S0FError.childFailed
        }
        try firstGate.fileHandleForWriting.write(contentsOf: Data([1]))
        try secondGate.fileHandleForWriting.write(contentsOf: Data([1]))

        let firstWon = first.waitForLine(S0FOutcome.slotCreatedLockHeld)
        let winner: S0FRunningChild
        let winnerGate: Pipe
        let loser: S0FRunningChild
        if firstWon {
            winner = first; winnerGate = firstGate; loser = second
        } else {
            guard second.waitForLine(S0FOutcome.slotCreatedLockHeld) else { throw S0FError.childFailed }
            winner = second; winnerGate = secondGate; loser = first
        }
        if firstWon { secondJoined = true } else { firstJoined = true }
        let loserResult = try loser.join()
        guard loserResult.terminationStatus == 0,
              loserResult.constantLines.contains(S0FOutcome.ready),
              loserResult.constantLines.contains(S0FOutcome.lockBusy) else { throw S0FError.childFailed }

        try winnerGate.fileHandleForWriting.write(contentsOf: Data([1]))
        try winnerGate.fileHandleForWriting.close()
        if firstWon { firstJoined = true } else { secondJoined = true }
        let winnerResult = try winner.join()
        guard winnerResult.terminationStatus == 0,
              winnerResult.constantLines.contains(S0FOutcome.ready),
              winnerResult.constantLines.filter({ $0 == S0FOutcome.slotCreatedLockHeld }).count == 1 else {
            throw S0FError.childFailed
        }
        try fixture.adoptCurrentOwnedDirectory(parentFD: fixture.recoveryFD, name: S0FNames.active)
        let later = try runner.run(role: .contender, checkpoint: .contention(.laterBlocked))
        guard later.terminationStatus == 0, later.constantLines == [S0FOutcome.slotBlocked] else { throw S0FError.childFailed }
        return S0FContentionResult(winner: S0FOutcome.slotCreatedLockHeld,
                                   simultaneousLoser: S0FOutcome.lockBusy,
                                   laterHolder: S0FOutcome.slotBlocked)
    }
}

private enum S0FEnvironment {
    static let selected = "FUSION_S0F_SELECTED"
    static let launchPath = "FUSION_S0F_LAUNCH_PATH"
    static let selectionPath = "FUSION_S0F_SELECTION_PATH"
    static let launchHash = "FUSION_S0F_LAUNCH_HASH"
    static let launchIdentity = "FUSION_S0F_LAUNCH_IDENTITY"
    static let controlIdentity = "FUSION_S0F_CONTROL_IDENTITY"
    static let selectionControlIdentity = "FUSION_S0F_SELECTION_CONTROL_IDENTITY"
    static let runToken = "FUSION_S0F_RUN_TOKEN"
    static let role = "FUSION_S0F_ROLE"
}

private struct S0FSelectedLaunch {
    let launch: S0FChildLaunchV1
    let tuple: S0FTransactionTuple?

    func closeInheritedDescriptors() {
        if let source = launch.sourceParent { Darwin.close(Int32(source.fd)) }
        Darwin.close(Int32(launch.recoveryRoot.fd))
    }

    static func load(expectedRole: S0FRole) throws -> Self? {
        let env = ProcessInfo.processInfo.environment
        guard let selected = env[S0FEnvironment.selected] else { return nil }
        guard selected == "1", let path = env[S0FEnvironment.launchPath], path.utf8.count < Int(PATH_MAX),
              let expectedHash = env[S0FEnvironment.launchHash],
              let identityBytes = env[S0FEnvironment.launchIdentity].flatMap { Data(base64Encoded: $0) },
              let controlBytes = env[S0FEnvironment.controlIdentity].flatMap { Data(base64Encoded: $0) },
              let selectionControlBytes = env[S0FEnvironment.selectionControlIdentity].flatMap { Data(base64Encoded: $0) },
              let token = env[S0FEnvironment.runToken], let role = env[S0FEnvironment.role], role == expectedRole.rawValue else {
            throw S0FError.invalidWire
        }
        let expectedIdentity = try S0FWire.decode(S0FIdentityV1.self, from: identityBytes, cap: 512)
        let expectedControl = try S0FWire.decode(S0FIdentityV1.self, from: controlBytes, cap: 512)
        let expectedSelectionControl = try S0FWire.decode(S0FIdentityV1.self, from: selectionControlBytes, cap: 512)
        let launchURL = URL(fileURLWithPath: path)
        guard launchURL.lastPathComponent == "child-launch.v1.json" else { throw S0FError.invalidName }
        let controlFD = Darwin.open(launchURL.deletingLastPathComponent().path,
                                    O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard controlFD >= 0 else { throw s0fPOSIXError() }
        defer { Darwin.close(controlFD) }
        guard s0fIdentityMatches(try s0fCheckedDirectory(controlFD).identity, expectedControl) else { throw S0FError.descriptorMismatch }
        let observed = try s0fRequiredObject(controlFD, S0FNames.launch)
        guard s0fIdentityMatches(observed.identity, expectedIdentity),
              observed.identity.kind == .regular, observed.identity.linkCount == 1,
              observed.identity.owner == UInt64(geteuid()), observed.identity.permissions == 0o600,
              observed.identity.flags == 0, observed.byteCount >= 0,
              observed.byteCount <= Int64(S0FLimits.launchBytes) else { throw S0FError.descriptorMismatch }
        let bytes = try s0fReadFile(parentFD: controlFD, name: S0FNames.launch, maximum: S0FLimits.launchBytes)
        guard s0fHash(bytes) == expectedHash else { throw S0FError.invalidWire }
        let launch = try S0FWire.decode(S0FChildLaunchV1.self, from: bytes, cap: S0FLimits.launchBytes)
        guard Darwin.fcntl(Int32(launch.recoveryRoot.fd), F_GETFD) >= 0 else {
            throw S0FError.descriptorMismatch
        }
        let inheritedRecovery = try s0fObservation(Int32(launch.recoveryRoot.fd)).identity
        guard launch.role == expectedRole, launch.runToken == token,
              s0fIdentityMatches(launch.controlDirectoryIdentity, expectedControl),
              s0fIdentityMatches(inheritedRecovery, launch.recoveryRoot.identity),
              s0fIdentityMatches(inheritedRecovery, launch.bootstrap.recoveryRootIdentity),
              s0fIdentityMatches(launch.recoveryRoot.identity, launch.bootstrap.recoveryRootIdentity) else {
            throw S0FError.descriptorMismatch
        }

        if expectedRole == .contender { return Self(launch: launch, tuple: nil) }
        guard let source = launch.sourceParent, let selection = launch.selection,
              Darwin.fcntl(Int32(source.fd), F_GETFD) >= 0,
              s0fIdentityMatches(try s0fObservation(Int32(source.fd)).identity, source.identity),
              let selectionPath = env[S0FEnvironment.selectionPath], selectionPath.utf8.count < Int(PATH_MAX) else {
            throw S0FError.descriptorMismatch
        }
        let selectionURL = URL(fileURLWithPath: selectionPath)
        guard selectionURL.lastPathComponent == "trusted-selection.v1.json" else { throw S0FError.invalidName }
        let selectionParent = Darwin.open(selectionURL.deletingLastPathComponent().path,
                                          O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard selectionParent >= 0 else { throw s0fPOSIXError() }
        defer { Darwin.close(selectionParent) }
        guard s0fIdentityMatches(try s0fCheckedDirectory(selectionParent).identity,
                                 expectedSelectionControl) else { throw S0FError.descriptorMismatch }
        let selectionObject = try s0fRequiredObject(selectionParent, S0FNames.selection)
        guard selectionObject.identity.kind == .regular, selectionObject.identity.linkCount == 1,
              selectionObject.identity.owner == UInt64(geteuid()),
              selectionObject.identity.permissions == 0o600, selectionObject.identity.flags == 0,
              selectionObject.byteCount >= 0,
              selectionObject.byteCount <= Int64(S0FLimits.recordBytes) else {
            throw S0FError.invalidIdentity
        }
        let selectionBytes = try s0fReadFile(parentFD: selectionParent, name: S0FNames.selection,
                                             maximum: S0FLimits.recordBytes)
        guard s0fIdentityMatches(selectionObject.identity, selection.identity),
              s0fHash(selectionBytes) == selection.sha256 else { throw S0FError.invalidWire }
        let decoded = try S0FWire.decode(S0FTrustedSelectionV1.self, from: selectionBytes, cap: S0FLimits.recordBytes)
        let tuple = S0FTransactionTuple(transaction: decoded.transaction, slot: decoded.slot,
                                        source: decoded.source, replacement: decoded.replacement)
        guard launch.bootstrap.profileID == tuple.transaction.profileID,
              s0fIdentityMatches(source.identity, tuple.source.parentIdentity),
              s0fIdentityMatches(launch.recoveryRoot.identity, tuple.slot.recoveryRootIdentity),
              s0fIdentityMatches(launch.bootstrap.lockIdentity, tuple.slot.lockIdentity) else {
            throw S0FError.descriptorMismatch
        }
        return Self(launch: launch, tuple: tuple)
    }
}

private final class S0FChild {
    private let selected: S0FSelectedLaunch
    private var recoveryFD: Int32 { Int32(selected.launch.recoveryRoot.fd) }
    private var sourceFD: Int32? { selected.launch.sourceParent.map { Int32($0.fd) } }

    init(launch: S0FSelectedLaunch) { selected = launch }

    func runWorkerAndExit() throws {
        guard case .creation(let boundary)? = selected.launch.checkpoint.value,
              let tuple = selected.tuple, let sourceFD else { throw S0FError.invalidState }
        let lockFD = try validatedLock()
        guard flock(lockFD, LOCK_EX | LOCK_NB) == 0 else { Darwin.close(lockFD); throw s0fPOSIXError() }
        defer { _ = flock(lockFD, LOCK_UN); Darwin.close(lockFD) }
        let state = try S0FDescriptorState(recoveryFD: recoveryFD,
                                           sourceFD: sourceFD,
                                           tuple: tuple)
        defer { state.close() }
        switch boundary.record {
        case .locator: try state.createLocator(step: boundary.step, exits: true)
        case .intent: try state.createIntent(step: boundary.step, exits: true)
        case .stageReady: try state.createStageReady(step: boundary.step, exits: true)
        case .verified: try state.createVerified(step: boundary.step, exits: true)
        case nil:
            try state.verifyPostExchangeUnverified()
            Darwin._exit(S0FLimits.intentionalExit)
        }
        throw S0FError.childFailed
    }

    func runReader() throws -> String {
        guard let checkpoint = selected.launch.checkpoint.value, let tuple = selected.tuple, let sourceFD else {
            throw S0FError.invalidState
        }
        let lockFD = try validatedLock()
        guard flock(lockFD, LOCK_EX | LOCK_NB) == 0 else { Darwin.close(lockFD); throw s0fPOSIXError() }
        defer { _ = flock(lockFD, LOCK_UN); Darwin.close(lockFD) }
        if case .cleanup(let prefix, let subBoundary) = checkpoint,
           prefix >= 9, !(prefix == 9 && subBoundary == .beforeMutation) {
            let sourceBytes = try s0fReadFile(parentFD: sourceFD, name: tuple.source.rawLeaf,
                                               maximum: S0FLimits.payloadBytes)
            guard s0fIdentityMatches(try s0fCheckedDirectory(sourceFD).identity,
                                     tuple.source.parentIdentity),
                  s0fIdentityMatches(try s0fCheckedDirectory(recoveryFD).identity,
                                     tuple.slot.recoveryRootIdentity),
                  sourceBytes == S0FFixture.proposalBytes || sourceBytes == S0FFixture.baselineBytes else {
                throw S0FError.sourceChanged
            }
            let active = try s0fObject(recoveryFD, S0FNames.active)
            if prefix == 10, subBoundary != .beforeMutation {
                guard sourceBytes == S0FFixture.proposalBytes, active == nil,
                      try s0fDirectoryNames(recoveryFD, maximum: 2) == Set([S0FNames.lock]) else {
                    throw S0FError.invalidState
                }
                return "S0F_AVAILABLE"
            }
            guard let active else { throw S0FError.invalidState }
            let descriptor = try s0fOpenDirectory(parentFD: recoveryFD, name: S0FNames.active)
            defer { Darwin.close(descriptor) }
            guard try s0fDirectoryNames(recoveryFD, maximum: 3) == Set([S0FNames.lock, S0FNames.active]),
                  s0fIdentityMatches(active.identity, tuple.slot.activeIdentity),
                  try s0fDirectoryNames(descriptor, maximum: 1).isEmpty else { throw S0FError.invalidState }
            return "S0F_PARTIAL_SLOT_RETAINED"
        }
        let state = try S0FDescriptorState(recoveryFD: recoveryFD,
                                           sourceFD: sourceFD,
                                           tuple: tuple)
        defer { state.close() }
        switch checkpoint {
        case .creation(let boundary):
            return try state.readBoundary(boundary)
        case .cleanup(let prefix, let sub):
            return try state.readCleanup(prefix: Int(prefix), subBoundary: sub)
        case .contention:
            throw S0FError.invalidState
        }
    }

    func runCleanupResumer() throws -> String {
        guard let checkpoint = selected.launch.checkpoint.value,
              case .cleanup(let prefix, let subBoundary) = checkpoint,
              let tuple = selected.tuple, let sourceFD else { throw S0FError.invalidState }
        let lockFD = try validatedLock()
        guard flock(lockFD, LOCK_EX | LOCK_NB) == 0 else { Darwin.close(lockFD); throw s0fPOSIXError() }
        defer { _ = flock(lockFD, LOCK_UN); Darwin.close(lockFD) }
        let state = try S0FCleanupState(recoveryFD: recoveryFD, sourceFD: sourceFD, tuple: tuple)
        defer { state.close() }
        let expectedPrefix = subBoundary == .beforeMutation ? max(0, Int(prefix) - 1) : Int(prefix)
        try state.resumeCleanup(expectedPrefix: expectedPrefix)
        return S0FOutcome.cleanupComplete
    }

    func runContender() throws -> String {
        guard case .contention(let boundary)? = selected.launch.checkpoint.value else { throw S0FError.invalidState }
        let lockFD = try validatedLock()
        defer { Darwin.close(lockFD) }
        switch boundary {
        case .acquireRace:
            FileHandle.standardOutput.write(Data((S0FOutcome.ready + "\n").utf8))
            guard FileHandle.standardInput.readData(ofLength: 1).count == 1 else { throw S0FError.childFailed }
            if flock(lockFD, LOCK_EX | LOCK_NB) == -1 {
                guard errno == EWOULDBLOCK else { throw s0fPOSIXError() }
                return S0FOutcome.lockBusy
            }
            defer { _ = flock(lockFD, LOCK_UN) }
            try childAcquireEmptySlot()
            FileHandle.standardOutput.write(Data((S0FOutcome.slotCreatedLockHeld + "\n").utf8))
            guard FileHandle.standardInput.readData(ofLength: 1).count == 1 else { throw S0FError.childFailed }
            return ""
        case .winnerHolding:
            guard flock(lockFD, LOCK_EX | LOCK_NB) == 0 else { throw s0fPOSIXError() }
            defer { _ = flock(lockFD, LOCK_UN) }
            try childAcquireEmptySlot()
            FileHandle.standardOutput.write(Data((S0FOutcome.slotCreatedLockHeld + "\n").utf8))
            let byte = FileHandle.standardInput.readData(ofLength: 1)
            guard byte.count == 1 else { throw S0FError.childFailed }
            return ""
        case .laterBlocked:
            guard flock(lockFD, LOCK_EX | LOCK_NB) == 0 else { throw s0fPOSIXError() }
            defer { _ = flock(lockFD, LOCK_UN) }
            guard try s0fDirectoryNames(recoveryFD, maximum: 3) == Set([S0FNames.lock, S0FNames.active]),
                  let active = try s0fObject(recoveryFD, S0FNames.active),
                  active.identity.kind == .directory, active.identity.owner == UInt64(geteuid()),
                  active.identity.permissions == 0o700, active.identity.flags == 0 else {
                throw S0FError.invalidState
            }
            let activeFD = try s0fOpenDirectory(parentFD: recoveryFD, name: S0FNames.active)
            defer { Darwin.close(activeFD) }
            guard try s0fDirectoryNames(activeFD, maximum: 1).isEmpty else { throw S0FError.invalidState }
            return S0FOutcome.slotBlocked
        }
    }

    private func validatedLock() throws -> Int32 {
        let descriptor = try s0fOpenRegular(parentFD: recoveryFD, name: S0FNames.lock, writable: true)
        let observed = try s0fObservation(descriptor).identity
        guard s0fIdentityMatches(observed, selected.launch.bootstrap.lockIdentity),
              observed.kind == .regular, observed.linkCount == 1,
              observed.permissions == 0o600, observed.owner == UInt64(geteuid()) else {
            Darwin.close(descriptor); throw S0FError.descriptorMismatch
        }
        return descriptor
    }

    private func childAcquireEmptySlot() throws {
        try childRequireAvailableRoot()
        guard Darwin.fsync(recoveryFD) == 0 else { throw s0fPOSIXError() }
        try childRequireAvailableRoot()
        guard s0fWithName(S0FNames.active, { Darwin.mkdirat(recoveryFD, $0, 0o700) }) == 0,
              Darwin.fsync(recoveryFD) == 0 else { throw s0fPOSIXError() }
        let descriptor = try s0fOpenDirectory(parentFD: recoveryFD, name: S0FNames.active)
        defer { Darwin.close(descriptor) }
        _ = try s0fCheckedDirectory(descriptor)
    }

    private func childRequireAvailableRoot() throws {
        guard try s0fDirectoryNames(recoveryFD, maximum: 2) == Set([S0FNames.lock]),
              try s0fObject(recoveryFD, S0FNames.active) == nil else { throw S0FError.unknownEntry }
    }
}

private final class S0FDescriptorState {
    private let recoveryFD: Int32
    private let sourceFD: Int32
    private let tuple: S0FTransactionTuple
    private(set) var activeFD: Int32 = -1
    private(set) var replacementContainerFD: Int32 = -1
    private(set) var replacementDirectoryFD: Int32 = -1

    init(recoveryFD: Int32, sourceFD: Int32, tuple: S0FTransactionTuple) throws {
        self.recoveryFD = recoveryFD; self.sourceFD = sourceFD; self.tuple = tuple
        activeFD = try s0fOpenDirectory(parentFD: recoveryFD, name: S0FNames.active)
        guard s0fIdentityMatches(try s0fCheckedDirectory(activeFD).identity,
                                 tuple.slot.activeIdentity) else {
            throw S0FError.descriptorMismatch
        }
        guard let containerPath = String(data: tuple.replacement.containerPath, encoding: .utf8),
              Data(containerPath.utf8) == tuple.replacement.containerPath else { throw S0FError.invalidName }
        replacementContainerFD = Darwin.open(containerPath, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard replacementContainerFD >= 0,
              s0fIdentityMatches(try s0fCheckedDirectory(replacementContainerFD).identity,
                                 tuple.replacement.containerIdentity) else {
            throw S0FError.descriptorMismatch
        }
        if let object = try s0fObject(replacementContainerFD, tuple.replacement.directoryLeaf) {
            guard s0fIdentityMatches(object.identity,
                                     tuple.replacement.directoryIdentity) else { throw S0FError.descriptorMismatch }
            replacementDirectoryFD = try s0fOpenDirectory(parentFD: replacementContainerFD, name: tuple.replacement.directoryLeaf)
        }
    }

    func close() {
        if activeFD >= 0 { Darwin.close(activeFD); activeFD = -1 }
        if replacementDirectoryFD >= 0 { Darwin.close(replacementDirectoryFD); replacementDirectoryFD = -1 }
        if replacementContainerFD >= 0 { Darwin.close(replacementContainerFD); replacementContainerFD = -1 }
    }

    private func validatedLocator() throws ->
        (value: S0FLocatorV1, object: S0FObservation, bytes: Data) {
        guard replacementDirectoryFD >= 0 else { throw S0FError.missingEntry }
        let object = try s0fRequiredObject(replacementDirectoryFD, S0FNames.locator)
        let bytes = try s0fReadFile(parentFD: replacementDirectoryFD, name: S0FNames.locator,
                                    maximum: S0FLimits.recordBytes)
        let value = try S0FWire.decode(S0FLocatorV1.self, from: bytes, cap: S0FLimits.recordBytes)
        guard value.transaction == tuple.transaction, value.slot == tuple.slot,
              s0fIdentityMatches(value.source.parentIdentity, tuple.source.parentIdentity),
              value.source.rawLeaf == tuple.source.rawLeaf,
              s0fIdentityMatches(value.replacement.containerIdentity, tuple.replacement.containerIdentity),
              value.replacement.containerPath == tuple.replacement.containerPath,
              s0fIdentityMatches(value.replacement.directoryIdentity, tuple.replacement.directoryIdentity),
              value.replacement.directoryLeaf == tuple.replacement.directoryLeaf,
              value.replacement.stageLeaf == tuple.replacement.stageLeaf else {
            throw S0FError.invalidState
        }
        return (value, object, bytes)
    }

    private func validatedIntent() throws ->
        (value: S0FIntentV1, object: S0FObservation, bytes: Data) {
        let object = try s0fRequiredObject(activeFD, S0FNames.intent)
        let bytes = try s0fReadFile(parentFD: activeFD, name: S0FNames.intent,
                                    maximum: S0FLimits.recordBytes)
        let value = try S0FWire.decode(S0FIntentV1.self, from: bytes, cap: S0FLimits.recordBytes)
        let copies = try s0fValidatedActiveCopies(parentFD: activeFD, expected: value.copies)
        let locator = try validatedLocator()
        guard value.transaction == tuple.transaction, value.slot == tuple.slot,
              s0fIdentityMatches(value.source.originalIdentity, tuple.source.originalIdentity),
              s0fIdentityMatches(value.source.parentIdentity, tuple.source.parentIdentity),
              value.source.rawLeaf == tuple.source.rawLeaf,
              value.source.baseline == copies.baseline.payload,
              value.source.metadata == copies.metadata.payload,
              s0fIdentityMatches(value.replacement.containerIdentity, tuple.replacement.containerIdentity),
              value.replacement.containerPath == tuple.replacement.containerPath,
              s0fIdentityMatches(value.replacement.directoryIdentity, tuple.replacement.directoryIdentity),
              value.replacement.directoryLeaf == tuple.replacement.directoryLeaf,
              value.replacement.stageLeaf == tuple.replacement.stageLeaf,
              s0fIdentityMatches(value.replacement.locator.identity, locator.object.identity),
              value.replacement.locator.sha256 == s0fHash(locator.bytes) else {
            throw S0FError.invalidState
        }
        return (value, object, bytes)
    }

    private func validatedStageReady() throws ->
        (value: S0FStageReadyV1, object: S0FObservation, bytes: Data) {
        let object = try s0fRequiredObject(activeFD, S0FNames.stageReady)
        let bytes = try s0fReadFile(parentFD: activeFD, name: S0FNames.stageReady,
                                    maximum: S0FLimits.recordBytes)
        let value = try S0FWire.decode(S0FStageReadyV1.self, from: bytes, cap: S0FLimits.recordBytes)
        let intent = try validatedIntent()
        guard value.transaction == tuple.transaction, value.slot == tuple.slot,
              s0fIdentityMatches(value.source.originalIdentity, tuple.source.originalIdentity),
              s0fIdentityMatches(value.source.parentIdentity, tuple.source.parentIdentity),
              value.source.rawLeaf == tuple.source.rawLeaf,
              value.replacement == intent.value.replacement,
              s0fIdentityMatches(value.recordLinks.intent.identity, intent.object.identity),
              value.recordLinks.intent.sha256 == s0fHash(intent.bytes) else {
            throw S0FError.invalidState
        }
        return (value, object, bytes)
    }

    func createLocator(step: S0FCreationStep, exits: Bool) throws {
        guard replacementDirectoryFD >= 0 else { throw S0FError.missingEntry }
        let baseNames = Set([S0FNames.baseline, S0FNames.proposal, S0FNames.metadata])
        guard try s0fDirectoryNames(activeFD, maximum: 4) == baseNames,
              try s0fDirectoryNames(replacementDirectoryFD, maximum: 1).isEmpty,
              try s0fReadFile(parentFD: sourceFD, name: tuple.source.rawLeaf,
                              maximum: S0FLimits.payloadBytes) == S0FFixture.baselineBytes else {
            throw S0FError.invalidState
        }
        let value = S0FLocatorV1(schemaVersion: 1, recordKind: "replacementLocator",
                                 transaction: tuple.transaction, slot: tuple.slot,
                                 source: S0FLocatorSourceV1(parentIdentity: tuple.source.parentIdentity,
                                                             rawLeaf: tuple.source.rawLeaf),
                                 replacement: S0FLocatorReplacementV1(
                                    containerIdentity: tuple.replacement.containerIdentity,
                                    containerPath: tuple.replacement.containerPath,
                                    directoryIdentity: tuple.replacement.directoryIdentity,
                                    directoryLeaf: tuple.replacement.directoryLeaf,
                                    stageLeaf: tuple.replacement.stageLeaf))
        try create(value, parentFD: replacementDirectoryFD, name: S0FNames.locator, step: step, exits: exits)
    }

    func createIntent(step: S0FCreationStep, exits: Bool) throws {
        guard replacementDirectoryFD >= 0 else { throw S0FError.missingEntry }
        let baseNames = Set([S0FNames.baseline, S0FNames.proposal, S0FNames.metadata])
        guard try s0fReadFile(parentFD: sourceFD, name: tuple.source.rawLeaf,
                              maximum: S0FLimits.payloadBytes) == S0FFixture.baselineBytes,
              try s0fDirectoryNames(activeFD, maximum: 4) == baseNames,
              try s0fDirectoryNames(replacementDirectoryFD, maximum: 2) == Set([S0FNames.locator]),
              try s0fObject(replacementDirectoryFD, S0FNames.stage) == nil else {
            throw S0FError.sourceChanged
        }
        let copies = try s0fValidatedActiveCopies(parentFD: activeFD)
        let locator = try s0fRequiredObject(replacementDirectoryFD, S0FNames.locator)
        let locatorBytes = try s0fReadFile(parentFD: replacementDirectoryFD, name: S0FNames.locator,
                                           maximum: S0FLimits.recordBytes)
        let validatedLocator = try validatedLocator()
        guard s0fIdentityMatches(locator.identity, validatedLocator.object.identity),
              locatorBytes == validatedLocator.bytes else { throw S0FError.invalidState }
        let replacement = S0FRecordReplacementV1(containerIdentity: tuple.replacement.containerIdentity,
                                                  containerPath: tuple.replacement.containerPath,
                                                  directoryIdentity: tuple.replacement.directoryIdentity,
                                                  directoryLeaf: tuple.replacement.directoryLeaf,
                                                  locator: S0FLocatorLinkV1(identity: locator.identity, leaf: "locator.v1.json",
                                                                            sha256: s0fHash(locatorBytes)),
                                                  stageLeaf: tuple.replacement.stageLeaf)
        let value = S0FIntentV1(schemaVersion: 1, recordKind: "intent", transaction: tuple.transaction,
                                slot: tuple.slot, mutationRisk: "mayFollowOrHaveOccurred", copies: copies,
                                source: S0FIntentSourceV1(baseline: copies.baseline.payload,
                                                          metadata: copies.metadata.payload,
                                                          originalIdentity: tuple.source.originalIdentity,
                                                          parentIdentity: tuple.source.parentIdentity,
                                                          rawLeaf: tuple.source.rawLeaf),
                                replacement: replacement)
        try create(value, parentFD: activeFD, name: S0FNames.intent, step: step, exits: exits)
    }

    func createStageReady(step: S0FCreationStep, exits: Bool) throws {
        guard replacementDirectoryFD >= 0 else { throw S0FError.missingEntry }
        let baseNames = Set([S0FNames.baseline, S0FNames.proposal, S0FNames.metadata])
        guard try s0fReadFile(parentFD: sourceFD, name: tuple.source.rawLeaf,
                              maximum: S0FLimits.payloadBytes) == S0FFixture.baselineBytes,
              try s0fDirectoryNames(activeFD, maximum: 5) == baseNames.union([S0FNames.intent]),
              try s0fDirectoryNames(replacementDirectoryFD, maximum: 3) ==
                Set([S0FNames.locator, S0FNames.stage]) else {
            throw S0FError.sourceChanged
        }
        let validatedIntent = try validatedIntent()
        let intentBytes = validatedIntent.bytes
        let intentObject = validatedIntent.object
        let intent = validatedIntent.value
        let stage = try s0fRequiredObject(replacementDirectoryFD, S0FNames.stage)
        guard try s0fReadFile(parentFD: replacementDirectoryFD, name: S0FNames.stage,
                              maximum: S0FLimits.payloadBytes) == S0FFixture.proposalBytes else {
            throw S0FError.invalidState
        }
        let value = S0FStageReadyV1(schemaVersion: 1, recordKind: "stageReady", transaction: tuple.transaction,
                                    slot: tuple.slot,
                                    recordLinks: S0FStageReadyLinksV1(intent: S0FRecordLinkV1(
                                        identity: intentObject.identity, leaf: "intent.v1.json", sha256: s0fHash(intentBytes))),
                                    source: S0FStageReadySourceV1(originalIdentity: tuple.source.originalIdentity,
                                                                  parentIdentity: tuple.source.parentIdentity,
                                                                  rawLeaf: tuple.source.rawLeaf),
                                    replacement: intent.replacement,
                                    stage: S0FStageV1(identity: stage.identity,
                                                      metadata: s0fDigest(S0FFixture.metadataBytes),
                                                      payload: s0fDigest(S0FFixture.proposalBytes)),
                                    syncEvidence: .allTrue)
        try create(value, parentFD: activeFD, name: S0FNames.stageReady, step: step, exits: exits)
    }

    func createVerified(step: S0FCreationStep, exits: Bool) throws {
        guard replacementDirectoryFD >= 0 else { throw S0FError.missingEntry }
        let baseNames = Set([S0FNames.baseline, S0FNames.proposal, S0FNames.metadata])
        guard try s0fReadFile(parentFD: sourceFD, name: tuple.source.rawLeaf,
                              maximum: S0FLimits.payloadBytes) == S0FFixture.proposalBytes,
              try s0fDirectoryNames(activeFD, maximum: 6) ==
                baseNames.union([S0FNames.intent, S0FNames.stageReady]),
              try s0fDirectoryNames(replacementDirectoryFD, maximum: 3) ==
                Set([S0FNames.locator, S0FNames.stage]),
              try s0fReadFile(parentFD: replacementDirectoryFD, name: S0FNames.stage,
                              maximum: S0FLimits.payloadBytes) == S0FFixture.baselineBytes else {
            throw S0FError.sourceChanged
        }
        let validatedStageReady = try validatedStageReady()
        let validatedIntent = try validatedIntent()
        let intentBytes = validatedIntent.bytes
        let stageReadyBytes = validatedStageReady.bytes
        let intent = validatedIntent.value
        let source = try s0fRequiredObject(sourceFD, S0FNames.source)
        let stage = try s0fRequiredObject(replacementDirectoryFD, S0FNames.stage)
        guard s0fIdentityMatches(source.identity, validatedStageReady.value.stage.identity),
              s0fIdentityMatches(stage.identity, tuple.source.originalIdentity) else {
            throw S0FError.invalidState
        }
        let value = S0FVerifiedV1(
            schemaVersion: 1, recordKind: "verified", cleanupPolicyVersion: 1,
            transaction: tuple.transaction, slot: tuple.slot, copies: intent.copies,
            recordLinks: S0FVerifiedLinksV1(
                intent: S0FRecordLinkV1(identity: try s0fRequiredObject(activeFD, S0FNames.intent).identity,
                                        leaf: "intent.v1.json", sha256: s0fHash(intentBytes)),
                stageReady: S0FRecordLinkV1(identity: try s0fRequiredObject(activeFD, S0FNames.stageReady).identity,
                                            leaf: "stage-ready.v1.json", sha256: s0fHash(stageReadyBytes))),
            source: S0FVerifiedSourceV1(
                committed: S0FEndpointV1(identity: source.identity, metadata: s0fDigest(S0FFixture.metadataBytes),
                                          payload: s0fDigest(S0FFixture.proposalBytes)),
                original: S0FEndpointV1(identity: stage.identity, metadata: s0fDigest(S0FFixture.metadataBytes),
                                         payload: s0fDigest(S0FFixture.baselineBytes)),
                parentIdentity: tuple.source.parentIdentity, rawLeaf: tuple.source.rawLeaf),
            replacement: S0FVerifiedReplacementV1(
                containerIdentity: tuple.replacement.containerIdentity, containerPath: tuple.replacement.containerPath,
                directoryIdentity: tuple.replacement.directoryIdentity, directoryLeaf: tuple.replacement.directoryLeaf,
                locator: intent.replacement.locator,
                stage: S0FVerifiedStageV1(identity: stage.identity, leaf: tuple.replacement.stageLeaf,
                                           metadata: s0fDigest(S0FFixture.metadataBytes),
                                           payload: s0fDigest(S0FFixture.baselineBytes))), syncEvidence: .allTrue)
        try create(value, parentFD: activeFD, name: S0FNames.verified, step: step, exits: exits)
    }

    private func create<T: Encodable>(_ value: T, parentFD: Int32, name: Data,
                                       step: S0FCreationStep, exits: Bool) throws {
        let bytes = try S0FWire.encode(value); let descriptor = try s0fCreateOpenFile(parentFD: parentFD, name: name)
        do {
            try s0fWriteAll(bytes, descriptor); _ = try s0fCheckedRegular(descriptor, maximum: S0FLimits.recordBytes)
            if exits, step == .writeReturned { Darwin._exit(S0FLimits.intentionalExit) }
            guard Darwin.fsync(descriptor) == 0 else { throw s0fPOSIXError() }
            if exits, step == .fileSyncReturned { Darwin._exit(S0FLimits.intentionalExit) }
            guard Darwin.fsync(parentFD) == 0 else { throw s0fPOSIXError() }
            if exits, step == .parentSyncReturned { Darwin._exit(S0FLimits.intentionalExit) }
            Darwin.close(descriptor)
        } catch { Darwin.close(descriptor); throw error }
    }

    func verifyPostExchangeUnverified() throws {
        guard replacementDirectoryFD >= 0 else { throw S0FError.missingEntry }
        let stageReady = try validatedStageReady().value
        let sourceObject = try s0fRequiredObject(sourceFD, tuple.source.rawLeaf)
        let stageObject = try s0fRequiredObject(replacementDirectoryFD,
                                                tuple.replacement.stageLeaf)
        guard s0fIdentityMatches(sourceObject.identity, stageReady.stage.identity),
              s0fIdentityMatches(stageObject.identity, tuple.source.originalIdentity),
              try s0fReadFile(parentFD: sourceFD, name: tuple.source.rawLeaf,
                              maximum: S0FLimits.payloadBytes) == S0FFixture.proposalBytes,
              try s0fReadFile(parentFD: replacementDirectoryFD,
                              name: tuple.replacement.stageLeaf,
                              maximum: S0FLimits.payloadBytes) == S0FFixture.baselineBytes,
              try s0fObject(activeFD, S0FNames.verified) == nil else { throw S0FError.invalidState }
    }

    func readBoundary(_ boundary: S0FCreationBoundary) throws -> String {
        let baseNames = Set([S0FNames.baseline, S0FNames.proposal, S0FNames.metadata])
        func baseCopiesMatch(_ copies: S0FCopiesV1?) throws -> Bool {
            let fields: [(Data, Data, Int, S0FCopyV1?)] = [
                (S0FNames.baseline, S0FFixture.baselineBytes, S0FLimits.payloadBytes, copies?.baseline),
                (S0FNames.proposal, S0FFixture.proposalBytes, S0FLimits.payloadBytes, copies?.proposal),
                (S0FNames.metadata, S0FFixture.metadataBytes, S0FLimits.metadataBytes, copies?.metadata),
            ]
            for (name, expectedBytes, maximum, copy) in fields {
                let object = try s0fRequiredObject(activeFD, name)
                let bytes = try s0fReadFile(parentFD: activeFD, name: name, maximum: maximum)
                guard bytes == expectedBytes else { return false }
                if let copy, (!s0fIdentityMatches(object.identity, copy.identity) ||
                              copy.payload != s0fDigest(bytes)) { return false }
            }
            return true
        }
        func sourceIsOriginal() throws -> Bool {
            let object = try s0fRequiredObject(sourceFD, tuple.source.rawLeaf)
            guard s0fIdentityMatches(object.identity, tuple.source.originalIdentity) else { return false }
            return try s0fReadFile(parentFD: sourceFD, name: tuple.source.rawLeaf,
                                   maximum: S0FLimits.payloadBytes) == S0FFixture.baselineBytes
        }
        switch boundary.record {
        case .locator:
            guard replacementDirectoryFD >= 0 else { throw S0FError.missingEntry }
            let value = try S0FWire.decode(S0FLocatorV1.self,
                                           from: s0fReadFile(parentFD: replacementDirectoryFD, name: S0FNames.locator,
                                                             maximum: S0FLimits.recordBytes), cap: S0FLimits.recordBytes)
            guard value.transaction == tuple.transaction, value.slot == tuple.slot,
                  s0fIdentityMatches(value.source.parentIdentity, tuple.source.parentIdentity),
                  value.source.rawLeaf == tuple.source.rawLeaf,
                  s0fIdentityMatches(value.replacement.containerIdentity,
                                     tuple.replacement.containerIdentity),
                  s0fIdentityMatches(value.replacement.directoryIdentity,
                                     tuple.replacement.directoryIdentity),
                  value.replacement.containerPath == tuple.replacement.containerPath,
                  value.replacement.directoryLeaf == tuple.replacement.directoryLeaf,
                  value.replacement.stageLeaf == tuple.replacement.stageLeaf,
                  try s0fDirectoryNames(activeFD, maximum: 4) == baseNames,
                  try baseCopiesMatch(nil),
                  try s0fDirectoryNames(replacementDirectoryFD, maximum: 2) == Set([S0FNames.locator]),
                  try s0fObject(replacementDirectoryFD, S0FNames.stage) == nil,
                  try sourceIsOriginal() else {
                throw S0FError.invalidState
            }
            return S0FOutcome.visible
        case .intent:
            let value = try validatedIntent().value
            guard value.transaction == tuple.transaction, value.slot == tuple.slot,
                  s0fIdentityMatches(value.source.originalIdentity, tuple.source.originalIdentity),
                  s0fIdentityMatches(value.source.parentIdentity, tuple.source.parentIdentity),
                  value.source.rawLeaf == tuple.source.rawLeaf,
                  value.source.baseline == s0fDigest(S0FFixture.baselineBytes),
                  value.source.metadata == s0fDigest(S0FFixture.metadataBytes),
                  try s0fDirectoryNames(activeFD, maximum: 5) == baseNames.union([S0FNames.intent]),
                  try baseCopiesMatch(value.copies),
                  try s0fDirectoryNames(replacementDirectoryFD, maximum: 2) == Set([S0FNames.locator]),
                  try s0fObject(replacementDirectoryFD, S0FNames.stage) == nil,
                  try sourceIsOriginal() else {
                throw S0FError.invalidState
            }
            let locatorObject = try s0fRequiredObject(replacementDirectoryFD, S0FNames.locator)
            let locatorBytes = try s0fReadFile(parentFD: replacementDirectoryFD, name: S0FNames.locator,
                                                maximum: S0FLimits.recordBytes)
            guard s0fIdentityMatches(locatorObject.identity, value.replacement.locator.identity),
                  s0fHash(locatorBytes) == value.replacement.locator.sha256 else {
                throw S0FError.invalidState
            }
            let locator = try S0FWire.decode(S0FLocatorV1.self, from: locatorBytes,
                                              cap: S0FLimits.recordBytes)
            guard locator.transaction == tuple.transaction, locator.slot == tuple.slot,
                  locator.source.rawLeaf == tuple.source.rawLeaf,
                  locator.replacement.containerPath == tuple.replacement.containerPath,
                  locator.replacement.directoryLeaf == tuple.replacement.directoryLeaf,
                  locator.replacement.stageLeaf == tuple.replacement.stageLeaf else {
                throw S0FError.invalidState
            }
            return S0FOutcome.visible
        case .stageReady:
            let value = try S0FWire.decode(S0FStageReadyV1.self,
                                           from: s0fReadFile(parentFD: activeFD, name: S0FNames.stageReady,
                                                             maximum: S0FLimits.recordBytes), cap: S0FLimits.recordBytes)
            guard value.transaction == tuple.transaction, value.slot == tuple.slot,
                  s0fIdentityMatches(value.source.originalIdentity, tuple.source.originalIdentity),
                  s0fIdentityMatches(value.source.parentIdentity, tuple.source.parentIdentity),
                  value.source.rawLeaf == tuple.source.rawLeaf,
                  value.stage.payload == s0fDigest(S0FFixture.proposalBytes),
                  value.stage.metadata == s0fDigest(S0FFixture.metadataBytes),
                  try s0fDirectoryNames(activeFD, maximum: 6) ==
                    baseNames.union([S0FNames.intent, S0FNames.stageReady]),
                  try s0fDirectoryNames(replacementDirectoryFD, maximum: 3) == Set([S0FNames.locator, S0FNames.stage]),
                  try s0fReadFile(parentFD: replacementDirectoryFD, name: S0FNames.stage,
                                  maximum: S0FLimits.payloadBytes) == S0FFixture.proposalBytes,
                  try sourceIsOriginal() else {
                throw S0FError.invalidState
            }
            let intentObject = try s0fRequiredObject(activeFD, S0FNames.intent)
            let intentBytes = try s0fReadFile(parentFD: activeFD, name: S0FNames.intent,
                                               maximum: S0FLimits.recordBytes)
            guard s0fIdentityMatches(intentObject.identity, value.recordLinks.intent.identity),
                  s0fHash(intentBytes) == value.recordLinks.intent.sha256 else {
                throw S0FError.invalidState
            }
            let intent = try S0FWire.decode(S0FIntentV1.self, from: intentBytes,
                                             cap: S0FLimits.recordBytes)
            let locatorObject = try s0fRequiredObject(replacementDirectoryFD, S0FNames.locator)
            let locatorBytes = try s0fReadFile(parentFD: replacementDirectoryFD, name: S0FNames.locator,
                                                maximum: S0FLimits.recordBytes)
            guard intent.transaction == tuple.transaction, intent.slot == tuple.slot,
                  try baseCopiesMatch(intent.copies),
                  s0fIdentityMatches(locatorObject.identity, intent.replacement.locator.identity),
                  s0fHash(locatorBytes) == intent.replacement.locator.sha256,
                  s0fIdentityMatches(try s0fRequiredObject(replacementDirectoryFD,
                                                           S0FNames.stage).identity,
                                     value.stage.identity) else { throw S0FError.invalidState }
            let locator = try S0FWire.decode(S0FLocatorV1.self, from: locatorBytes,
                                              cap: S0FLimits.recordBytes)
            guard locator.transaction == tuple.transaction, locator.slot == tuple.slot,
                  locator.source.rawLeaf == tuple.source.rawLeaf,
                  locator.replacement.containerPath == tuple.replacement.containerPath,
                  locator.replacement.directoryLeaf == tuple.replacement.directoryLeaf,
                  locator.replacement.stageLeaf == tuple.replacement.stageLeaf else {
                throw S0FError.invalidState
            }
            return S0FOutcome.visible
        case .verified:
            let value = try S0FWire.decode(S0FVerifiedV1.self,
                                           from: s0fReadFile(parentFD: activeFD, name: S0FNames.verified,
                                                             maximum: S0FLimits.recordBytes), cap: S0FLimits.recordBytes)
            let validated = try s0fValidateCleanupState(recoveryFD: recoveryFD, activeFD: activeFD,
                                                         sourceFD: sourceFD,
                                                         replacementContainerFD: replacementContainerFD,
                                                         tuple: tuple)
            guard value == validated.verified, validated.prefix == 0 else { throw S0FError.invalidState }
            return S0FOutcome.durableResync
        case nil:
            try verifyPostExchangeUnverified(); return S0FOutcome.postExchangeUnverified
        }
    }

    func readCleanup(prefix: Int, subBoundary: S0FCleanupSubBoundary) throws -> String {
        let expectedPrefix = subBoundary == .beforeMutation ? max(0, prefix - 1) : prefix
        let validated = try s0fValidateCleanupState(recoveryFD: recoveryFD, activeFD: activeFD,
                                                     sourceFD: sourceFD,
                                                     replacementContainerFD: replacementContainerFD,
                                                     tuple: tuple)
        guard validated.prefix == expectedPrefix else { throw S0FError.invalidState }
        return "S0F_CLEANUP_PREFIX_RETAINED"
    }

}

private final class S0FCleanupState {
    private let recoveryFD: Int32
    private let sourceFD: Int32
    private let tuple: S0FTransactionTuple
    private var activeFD: Int32 = -1
    private var replacementContainerFD: Int32 = -1
    private var replacementDirectoryFD: Int32 = -1
    private let audit = S0FAudit()

    init(recoveryFD: Int32, sourceFD: Int32,
         tuple: S0FTransactionTuple) throws {
        self.recoveryFD = recoveryFD
        self.sourceFD = sourceFD
        self.tuple = tuple
        do {
            activeFD = try s0fOpenDirectory(parentFD: recoveryFD,
                                             name: S0FNames.active)
            guard s0fIdentityMatches(try s0fCheckedDirectory(activeFD).identity,
                                     tuple.slot.activeIdentity),
                  let containerPath = String(data: tuple.replacement.containerPath,
                                             encoding: .utf8),
                  Data(containerPath.utf8) == tuple.replacement.containerPath else {
                throw S0FError.descriptorMismatch
            }
            replacementContainerFD = Darwin.open(
                containerPath,
                O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC
            )
            guard replacementContainerFD >= 0,
                  s0fIdentityMatches(try s0fCheckedDirectory(
                    replacementContainerFD).identity,
                    tuple.replacement.containerIdentity) else {
                throw S0FError.descriptorMismatch
            }
            if let object = try s0fObject(replacementContainerFD,
                                          tuple.replacement.directoryLeaf) {
                guard s0fIdentityMatches(object.identity,
                                         tuple.replacement.directoryIdentity) else {
                    throw S0FError.descriptorMismatch
                }
                replacementDirectoryFD = try s0fOpenDirectory(
                    parentFD: replacementContainerFD,
                    name: tuple.replacement.directoryLeaf
                )
            }
        } catch {
            close()
            throw error
        }
    }

    func close() {
        if activeFD >= 0 { Darwin.close(activeFD); activeFD = -1 }
        if replacementDirectoryFD >= 0 {
            Darwin.close(replacementDirectoryFD)
            replacementDirectoryFD = -1
        }
        if replacementContainerFD >= 0 {
            Darwin.close(replacementContainerFD)
            replacementContainerFD = -1
        }
    }

    func resumeCleanup(expectedPrefix: Int) throws {
        guard let verifiedObject = try s0fObject(activeFD, S0FNames.verified) else {
            throw S0FError.verifiedMissing
        }
        let initial = try s0fValidateCleanupState(
            recoveryFD: recoveryFD,
            activeFD: activeFD,
            sourceFD: sourceFD,
            replacementContainerFD: replacementContainerFD,
            tuple: tuple
        )
        guard initial.prefix == expectedPrefix else {
            throw S0FError.invalidState
        }
        guard verifiedObject.identity.stable == initial.verifiedIdentity else {
            throw S0FError.verifiedMissing
        }
        let verifiedFD = try s0fOpenRegular(parentFD: activeFD,
                                             name: S0FNames.verified,
                                             writable: false)
        defer { Darwin.close(verifiedFD) }
        let bytes = try s0fReadBounded(verifiedFD,
                                       maximum: S0FLimits.recordBytes)
        let verified = try S0FWire.decode(S0FVerifiedV1.self,
                                          from: bytes,
                                          cap: S0FLimits.recordBytes)
        guard verified == initial.verified else { throw S0FError.invalidState }
        try S0FVerifiedDurableResyncOperation(
            audit: audit,
            activeFD: activeFD,
            verifiedFD: verifiedFD,
            expected: verifiedObject.identity
        ).perform()
        let after = try s0fValidateCleanupState(
            recoveryFD: recoveryFD,
            activeFD: activeFD,
            sourceFD: sourceFD,
            replacementContainerFD: replacementContainerFD,
            tuple: tuple
        )
        guard after.prefix == initial.prefix,
              after.verified == initial.verified,
              after.verifiedIdentity == initial.verifiedIdentity,
              after.prefix < 10 else {
            throw S0FError.invalidState
        }
        if after.prefix > 0 { try cleanupParentSync(after.prefix) }
        for operation in (after.prefix + 1)...10 {
            try cleanupMutation(operation, validated: after)
            try cleanupParentSync(operation)
        }
        try cleanupFilesystem().assertNoForbiddenCapabilityWasUsed()
        guard audit.verifiedFileSyncCount == 1 else {
            throw S0FError.invalidState
        }
    }

    private func cleanupMutation(_ operation: Int,
                                 validated: S0FValidatedCleanupState) throws {
        let filesystem = cleanupFilesystem()
        try filesystem.remove(s0fCleanupRemovalTarget(operation,
                                                      validated: validated))
    }

    private func cleanupParentSync(_ operation: Int) throws {
        try cleanupFilesystem().syncParent(after: operation)
    }

    private func cleanupFilesystem() -> S0FCleanupFilesystem {
        S0FCleanupFilesystem(audit: audit,
                             tuple: tuple,
                             recoveryFD: recoveryFD,
                             activeFD: activeFD,
                             replacementContainerFD: replacementContainerFD,
                             replacementDirectoryFD: replacementDirectoryFD)
    }
}

private struct S0FFileSystemObservation {
    let isAPFS: Bool
    let isLocal: Bool
    let filesystemID: Data
}

private func s0fFileSystemObservation(_ descriptor: Int32) throws -> S0FFileSystemObservation {
    var value = statfs()
    guard Darwin.fstatfs(descriptor, &value) == 0 else { throw s0fPOSIXError() }
    return S0FFileSystemObservation(
        isAPFS: withUnsafeBytes(of: value.f_fstypename) { Data($0.prefix { $0 != 0 }) } == Data("apfs".utf8),
        isLocal: value.f_flags & UInt32(MNT_LOCAL) != 0,
        filesystemID: withUnsafeBytes(of: value.f_fsid) { Data($0) }
    )
}

private func s0fFileSystemObservation(_ path: String) throws -> S0FFileSystemObservation {
    var value = statfs()
    let result = path.withCString { statfs($0, &value) }
    guard result == 0 else { throw s0fPOSIXError() }
    return S0FFileSystemObservation(
        isAPFS: withUnsafeBytes(of: value.f_fstypename) { Data($0.prefix { $0 != 0 }) } == Data("apfs".utf8),
        isLocal: value.f_flags & UInt32(MNT_LOCAL) != 0,
        filesystemID: withUnsafeBytes(of: value.f_fsid) { Data($0) }
    )
}

private func s0fHash(_ data: Data) -> String { SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined() }

private func s0fDigest(_ data: Data) -> S0FPayloadDigestV1 {
    S0FPayloadDigestV1(byteCount: UInt64(data.count), sha256: s0fHash(data))
}

private func s0fPOSIXError() -> POSIXError {
    POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
}

private func s0fValidateName(_ name: Data) throws {
    guard !name.isEmpty, name.count <= Int(NAME_MAX), !name.contains(0), !name.contains(UInt8(ascii: "/")),
          name != Data(".".utf8), name != Data("..".utf8) else { throw S0FError.invalidName }
}

private func s0fWithName<T>(_ name: Data, _ body: (UnsafePointer<CChar>) throws -> T) rethrows -> T {
    var bytes = name.map { CChar(bitPattern: $0) }; bytes.append(0)
    return try bytes.withUnsafeBufferPointer { try body($0.baseAddress!) }
}

private func s0fWithTwoNames<T>(_ first: Data, _ second: Data,
                                _ body: (UnsafePointer<CChar>, UnsafePointer<CChar>) throws -> T) rethrows -> T {
    try s0fWithName(first) { firstName in try s0fWithName(second) { secondName in try body(firstName, secondName) } }
}

private func s0fIdentity(_ status: Darwin.stat) -> S0FIdentityV1 {
    let type = status.st_mode & S_IFMT
    let kind: S0FKind = type == S_IFREG ? .regular : type == S_IFDIR ? .directory : type == S_IFLNK ? .symlink : .other
    return S0FIdentityV1(device: UInt64(status.st_dev), inode: UInt64(status.st_ino),
                         generation: UInt64(status.st_gen), kind: kind,
                         linkCount: UInt64(status.st_nlink), owner: UInt64(status.st_uid),
                         group: UInt64(status.st_gid), permissions: UInt64(status.st_mode & 0o7777),
                         flags: UInt64(status.st_flags))
}

private func s0fIdentityMatches(_ actual: S0FIdentityV1, _ expected: S0FIdentityV1) -> Bool {
    actual.stable == expected.stable && actual.owner == expected.owner && actual.group == expected.group &&
        actual.permissions == expected.permissions && actual.flags == expected.flags &&
        (actual.kind != .regular || actual.linkCount == expected.linkCount)
}

private func s0fObservation(_ descriptor: Int32) throws -> S0FObservation {
    var status = Darwin.stat()
    guard Darwin.fstat(descriptor, &status) == 0 else { throw s0fPOSIXError() }
    return S0FObservation(identity: s0fIdentity(status), byteCount: Int64(status.st_size))
}

private func s0fObject(_ parentFD: Int32, _ name: Data) throws -> S0FObservation? {
    try s0fValidateName(name)
    var status = Darwin.stat()
    let result = s0fWithName(name) { Darwin.fstatat(parentFD, $0, &status, AT_SYMLINK_NOFOLLOW) }
    if result == -1, errno == ENOENT { return nil }
    guard result == 0 else { throw s0fPOSIXError() }
    return S0FObservation(identity: s0fIdentity(status), byteCount: Int64(status.st_size))
}

private func s0fRequiredObject(_ parentFD: Int32, _ name: Data) throws -> S0FObservation {
    guard let value = try s0fObject(parentFD, name) else { throw S0FError.missingEntry }
    return value
}

private func s0fCheckedDirectory(_ descriptor: Int32) throws -> S0FObservation {
    let value = try s0fObservation(descriptor)
    guard value.identity.kind == .directory, value.identity.owner == UInt64(geteuid()),
          value.identity.permissions == 0o700, value.identity.flags == 0 else { throw S0FError.unexpectedKind }
    return value
}

private func s0fCheckedRegular(_ descriptor: Int32, maximum: Int) throws -> S0FObservation {
    let value = try s0fObservation(descriptor)
    guard value.identity.kind == .regular, value.identity.linkCount == 1,
          value.identity.owner == UInt64(geteuid()), value.identity.permissions == 0o600,
          value.identity.flags == 0,
          value.byteCount >= 0, value.byteCount <= Int64(maximum) else { throw S0FError.unexpectedKind }
    return value
}

private func s0fCreateDirectory(parentFD: Int32, name: Data) throws -> Int32 {
    try s0fValidateName(name)
    guard s0fWithName(name, { Darwin.mkdirat(parentFD, $0, 0o700) }) == 0 else { throw s0fPOSIXError() }
    let descriptor = try s0fOpenDirectory(parentFD: parentFD, name: name)
    do {
        guard Darwin.fchmod(descriptor, 0o700) == 0 else { throw s0fPOSIXError() }
        _ = try s0fCheckedDirectory(descriptor)
        return descriptor
    } catch { Darwin.close(descriptor); throw error }
}

private func s0fOpenDirectory(parentFD: Int32, name: Data) throws -> Int32 {
    try s0fValidateName(name)
    let descriptor = s0fWithName(name) { Darwin.openat(parentFD, $0, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC) }
    guard descriptor >= 0 else { throw s0fPOSIXError() }
    return descriptor
}

private func s0fOpenRegular(parentFD: Int32, name: Data, writable: Bool) throws -> Int32 {
    try s0fValidateName(name)
    let flags = (writable ? O_RDWR : O_RDONLY) | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC
    let descriptor = s0fWithName(name) { Darwin.openat(parentFD, $0, flags) }
    guard descriptor >= 0 else { throw s0fPOSIXError() }
    do { _ = try s0fCheckedRegular(descriptor, maximum: max(S0FLimits.payloadBytes, S0FLimits.recordBytes)); return descriptor }
    catch { Darwin.close(descriptor); throw error }
}

private func s0fCreateOpenFile(parentFD: Int32, name: Data) throws -> Int32 {
    try s0fValidateName(name)
    let descriptor = s0fWithName(name) {
        Darwin.openat(parentFD, $0, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
    }
    guard descriptor >= 0 else { throw s0fPOSIXError() }
    do {
        guard Darwin.fchmod(descriptor, 0o600) == 0 else { throw s0fPOSIXError() }
        _ = try s0fCheckedRegular(descriptor, maximum: S0FLimits.payloadBytes)
        return descriptor
    } catch { Darwin.close(descriptor); throw error }
}

private func s0fCreateSyncedFile(parentFD: Int32, name: Data, bytes: Data, maximum: Int) throws -> S0FObservation {
    guard bytes.count <= maximum else { throw S0FError.oversized }
    let descriptor = try s0fCreateOpenFile(parentFD: parentFD, name: name)
    do {
        try s0fWriteAll(bytes, descriptor)
        guard Darwin.fsync(descriptor) == 0 else { throw s0fPOSIXError() }
        let value = try s0fCheckedRegular(descriptor, maximum: maximum)
        guard value.byteCount == Int64(bytes.count),
              s0fIdentityMatches(try s0fRequiredObject(parentFD, name).identity,
                                 value.identity),
              Darwin.fsync(parentFD) == 0 else { throw S0FError.invalidIdentity }
        Darwin.close(descriptor); return value
    } catch { Darwin.close(descriptor); throw error }
}

private func s0fWriteAll(_ data: Data, _ descriptor: Int32) throws {
    try data.withUnsafeBytes { raw in
        var offset = 0
        while offset < raw.count {
            let count = Darwin.write(descriptor, raw.baseAddress!.advanced(by: offset), raw.count - offset)
            if count == -1, errno == EINTR { continue }
            guard count > 0 else { throw s0fPOSIXError() }
            offset += count
        }
    }
}

private func s0fReadBounded(_ descriptor: Int32, maximum: Int) throws -> Data {
    guard maximum >= 0, Darwin.lseek(descriptor, 0, SEEK_SET) == 0 else { throw s0fPOSIXError() }
    var result = Data(); var buffer = [UInt8](repeating: 0, count: 16_384)
    while true {
        let count = buffer.withUnsafeMutableBytes { Darwin.read(descriptor, $0.baseAddress, $0.count) }
        if count == -1, errno == EINTR { continue }
        guard count >= 0 else { throw s0fPOSIXError() }
        if count == 0 { return result }
        guard count <= maximum - result.count else { throw S0FError.oversized }
        result.append(contentsOf: buffer.prefix(count))
    }
}

private func s0fReadFile(parentFD: Int32, name: Data, maximum: Int) throws -> Data {
    let descriptor = try s0fOpenRegular(parentFD: parentFD, name: name, writable: false)
    defer { Darwin.close(descriptor) }
    let before = try s0fObservation(descriptor).identity
    let data = try s0fReadBounded(descriptor, maximum: maximum)
    guard s0fIdentityMatches(try s0fObservation(descriptor).identity, before),
          s0fIdentityMatches(try s0fRequiredObject(parentFD, name).identity,
                             before) else { throw S0FError.invalidIdentity }
    return data
}

private func s0fRemoveExact(parentFD: Int32, name: Data, identity: S0FStableIdentity) throws {
    let current = try s0fRequiredObject(parentFD, name)
    guard current.identity.stable == identity, current.identity.kind == .regular,
          current.identity.linkCount == 1, current.identity.owner == UInt64(geteuid()) else { throw S0FError.invalidIdentity }
    guard s0fWithName(name, { Darwin.unlinkat(parentFD, $0, 0) }) == 0 else { throw s0fPOSIXError() }
}

private func s0fRemoveObservedExact(parentFD: Int32, name: Data,
                                    identity: S0FIdentityV1) throws {
    let current = try s0fRequiredObject(parentFD, name)
    guard s0fIdentityMatches(current.identity, identity),
          current.identity.kind == .regular,
          current.identity.linkCount == 1,
          current.identity.owner == UInt64(geteuid()),
          current.identity.permissions == 0o600,
          current.identity.flags == 0 else {
        throw S0FError.invalidIdentity
    }
    guard s0fWithName(name, { Darwin.unlinkat(parentFD, $0, 0) }) == 0 else {
        throw s0fPOSIXError()
    }
}

private func s0fDirectoryNames(_ descriptor: Int32, maximum: Int) throws -> Set<Data> {
    let duplicate = Darwin.dup(descriptor)
    guard duplicate >= 0, Darwin.fcntl(duplicate, F_SETFD, FD_CLOEXEC) == 0,
          let directory = Darwin.fdopendir(duplicate) else {
        if duplicate >= 0 { Darwin.close(duplicate) }; throw s0fPOSIXError()
    }
    defer { Darwin.closedir(directory) }
    Darwin.rewinddir(directory)
    var names = Set<Data>()
    while true {
        errno = 0
        guard let entry = Darwin.readdir(directory) else {
            guard errno == 0 else { throw s0fPOSIXError() }
            break
        }
        let name = withUnsafePointer(to: &entry.pointee.d_name) { pointer in
            pointer.withMemoryRebound(to: UInt8.self, capacity: Int(entry.pointee.d_namlen) + 1) {
                Data(bytes: $0, count: Int(entry.pointee.d_namlen))
            }
        }
        if s0fShouldIgnoreDirectoryName(name) { continue }
        guard names.count < maximum, names.insert(name).inserted else {
            throw names.contains(name) ? S0FError.duplicateEntry : S0FError.unknownEntry
        }
    }
    return names
}

private func s0fShouldIgnoreDirectoryName(_ name: Data) -> Bool {
    name == Data(".".utf8) || name == Data("..".utf8)
}
