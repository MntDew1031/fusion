import Darwin
import Foundation
import FusionCore
import XCTest
@testable import FusionMac

/// S1b admission/lifetime tests only. Production code opens the selected source
/// O_RDWR but exposes no mutation primitive; byte changes are adversarial setup.
@MainActor
final class ProjectFileWriteAccessTests: XCTestCase {
    func testRememberedReadWriteRootSealsSaveWithoutAnotherFolderSelection() async throws {
        let h = try await WriteAccessHarness(restoredMode: .readWrite)
        defer { try? h.fixture.remove() }
        let authorization = try h.authorization()
        let request = try await h.service.beginFileWriteSelection(authorization: authorization)
        let selected = try await h.service.selectApprovedProjectFolder(
            for: request, context: authorization.context)
        let callback = try XCTUnwrap(selected)
        XCTAssertEqual(h.writeScopes.snapshot().starts, 0,
                       "Sealing the approved root must not start write access early")
        await XCTAssertThrowsErrorAsync(
            try await h.service.selectApprovedProjectFolder(for: request, context: authorization.context),
            ProjectAccessError.staleSelection)

        let lease = try await h.service.fileWriteLease(selection: callback)
        let operation = try await lease.claimOperation(expecting: lease.key)
        XCTAssertTrue(operation.begin(expecting: operation.key))
        let coordinator = WriteAccessRecordingCoordinator(expectedURL: h.sourceURL)
        _ = try await operation.coordinate(expecting: operation.key, using: coordinator) { _ in }
        XCTAssertEqual(coordinator.callCount, 1)
        XCTAssertTrue(coordinator.receivedExpectedURL)
        XCTAssertEqual(h.writeScopes.snapshot().startedURLs, [h.rootURL])
        XCTAssertEqual(try Data(contentsOf: h.sourceURL), h.original)
        XCTAssertEqual(h.bookmarks.snapshot().creates, 1,
                       "Save must reuse the remembered bookmark rather than create another")
        try await h.service.closeWindow(h.windowID)
        assertBalanced(h)
    }

    func testRememberedReadOnlyRootRequiresProjectUpgradeBeforeSaveScope() async throws {
        let h = try await WriteAccessHarness(restoredMode: .readOnly)
        defer { try? h.fixture.remove() }
        let authorization = try h.authorization()
        let request = try await h.service.beginFileWriteSelection(authorization: authorization)
        await XCTAssertThrowsErrorAsync(
            try await h.service.selectApprovedProjectFolder(for: request, context: authorization.context),
            ProjectAccessError.writeUpgradeRequired)
        XCTAssertEqual(h.writeScopes.snapshot().starts, 0)
        XCTAssertEqual(try Data(contentsOf: h.sourceURL), h.original)
        let records = try await h.service.rememberedGrants()
        XCTAssertEqual(records.map(\.mode), [.readOnly])
        let canceled = await request.cancelUnclaimed()
        XCTAssertTrue(canceled)
        assertOnlyRoot(h)
        try await h.service.closeWindow(h.windowID)
        assertBalanced(h)
    }

    func testApprovedFolderRejectsMismatchedContextWithoutConsumingExactRequest() async throws {
        let h = try await WriteAccessHarness()
        defer { try? h.fixture.remove() }
        let authorization = try h.authorization()
        let request = try await h.service.beginFileWriteSelection(authorization: authorization)
        let context = authorization.context
        let wrong = ProjectFileWriteConsentContext(selection: context.selection,
            paneID: UUID(), bufferID: context.bufferID, documentID: context.documentID,
            sourceGeneration: context.sourceGeneration,
            attemptOwnerGeneration: context.attemptOwnerGeneration,
            preconditionID: context.preconditionID, revision: context.revision, source: context.source)
        await XCTAssertThrowsErrorAsync(
            try await h.service.selectApprovedProjectFolder(for: request, context: wrong),
            ProjectAccessError.staleSelection)
        XCTAssertEqual(h.writeScopes.snapshot().starts, 0)
        let selected = try await h.service.selectApprovedProjectFolder(for: request, context: context)
        let callback = try XCTUnwrap(selected)
        let canceled = await callback.cancelUnclaimed()
        XCTAssertTrue(canceled)
        assertOnlyRoot(h)
        try await h.service.closeWindow(h.windowID)
        assertBalanced(h)
    }

    func testApprovedFolderRejectsRequestAfterItsWindowCloses() async throws {
        let h = try await WriteAccessHarness()
        defer { try? h.fixture.remove() }
        let authorization = try h.authorization()
        let request = try await h.service.beginFileWriteSelection(authorization: authorization)
        try await h.service.closeWindow(h.windowID)
        await XCTAssertThrowsErrorAsync(
            try await h.service.selectApprovedProjectFolder(for: request, context: authorization.context),
            ProjectAccessError.staleSelection)
        XCTAssertEqual(h.writeScopes.snapshot().starts, 0)
        let canceled = await request.cancelUnclaimed()
        XCTAssertTrue(canceled)
        assertBalanced(h)
    }

    func testProjectFolderSelectionDerivesAndCoordinatesOnlyTheFrozenSource() async throws {
        let fileSystem = WriteAccessObservedFileSystem()
        let h = try await WriteAccessHarness(fileSystem: fileSystem)
        defer { try? h.fixture.remove() }
        let request = try await h.service.beginFileWriteSelection(
            authorization: h.authorization())
        let callback = try request.selectedProjectFolder(h.rootURL)
        let lease = try await h.service.fileWriteLease(selection: callback)
        let operation = try await lease.claimOperation(expecting: lease.key)
        XCTAssertTrue(operation.begin(expecting: operation.key))
        let coordinator = WriteAccessRecordingCoordinator(expectedURL: h.sourceURL)
        _ = try await operation.coordinate(
            expecting: operation.key, using: coordinator) { _ in }

        XCTAssertEqual(coordinator.callCount, 1)
        XCTAssertTrue(coordinator.receivedExpectedURL)
        XCTAssertEqual(fileSystem.projectDirectoryOpenCount, 2,
                       "Admission and post-coordinator validation each fresh-open the root")
        XCTAssertEqual(try Data(contentsOf: h.sourceURL), h.original)
        XCTAssertEqual(h.bookmarks.snapshot().creates, 0)
        XCTAssertEqual(h.writeScopes.snapshot().startedURLs, [h.rootURL])
        XCTAssertEqual(h.writeScopes.snapshot().stoppedURLs, [h.rootURL])
        try await h.service.closeWindow(h.windowID)
        assertBalanced(h)
    }

    func testOnlyTheExactOpenProjectRootCanBeSelected() async throws {
        for wrongKind in ["source", "parent", "child", "sibling"] {
            let h = try await WriteAccessHarness(nested: true)
            defer { try? h.fixture.remove() }
            let sibling = try h.fixture.makeDirectory("sibling-\(wrongKind)")
            let wrong: URL
            switch wrongKind {
            case "source": wrong = h.sourceURL
            case "parent": wrong = h.sourceURL.deletingLastPathComponent()
            case "child": wrong = h.rootURL.appendingPathComponent("ancestor")
            default: wrong = sibling
            }
            let callback = try await h.callback(
                authorization: h.authorization(), url: wrong)
            await XCTAssertThrowsErrorAsync(
                try await h.service.fileWriteLease(selection: callback),
                ProjectFileWriteAccessError.invalidSelection)
            XCTAssertEqual(h.writeScopes.snapshot().starts, 0)
            assertOnlyRoot(h)
            try await h.service.closeWindow(h.windowID)
            assertBalanced(h)
        }
    }

    func testFreshRootIdentityMismatchFailsClosedBeforeSourceOpen() async throws {
        let fileSystem = WriteAccessObservedFileSystem()
        let h = try await WriteAccessHarness(fileSystem: fileSystem)
        defer { try? h.fixture.remove() }
        let callback = try await h.callback(authorization: h.authorization())
        let moved = h.fixture.root.appendingPathComponent("moved-selected")
        try FileManager.default.moveItem(at: h.rootURL, to: moved)
        try FileManager.default.createDirectory(at: h.rootURL, withIntermediateDirectories: false)

        do {
            _ = try await h.service.fileWriteLease(selection: callback)
            XCTFail("Replacement root admitted")
        } catch {}
        XCTAssertEqual(fileSystem.fileOpenCount, 0)
        XCTAssertEqual(fileSystem.liveCount, 0)
        XCTAssertEqual(h.writeScopes.snapshot().starts, h.writeScopes.snapshot().stops)
        try await h.service.closeWindow(h.windowID)
        assertBalanced(h)
    }

    func testRootAncestorParentAndSourceReplacementDuringCoordinatorWaitFailBeforeBody() async throws {
        for mutation in ["root", "ancestor", "parent", "source"] {
            let fileSystem = WriteAccessObservedFileSystem()
            let h = try await WriteAccessHarness(nested: true, fileSystem: fileSystem)
            defer { try? h.fixture.remove() }
            let lease = try await h.lease(authorization: h.authorization())
            let operation = try await lease.claimOperation(expecting: lease.key)
            XCTAssertTrue(operation.begin(expecting: operation.key))
            let coordinator = WriteAccessMutatingCoordinator(expectedURL: h.sourceURL) {
                switch mutation {
                case "root":
                    let moved = h.fixture.root.appendingPathComponent("moved-selected")
                    try FileManager.default.moveItem(at: h.rootURL, to: moved)
                    try FileManager.default.createDirectory(
                        at: h.rootURL, withIntermediateDirectories: false)
                case "ancestor":
                    let ancestor = h.rootURL.appendingPathComponent("ancestor")
                    let moved = h.rootURL.appendingPathComponent("moved-ancestor")
                    try FileManager.default.moveItem(at: ancestor, to: moved)
                    try FileManager.default.createDirectory(
                        at: ancestor, withIntermediateDirectories: false)
                case "parent":
                    let parent = h.sourceURL.deletingLastPathComponent()
                    let moved = h.rootURL.appendingPathComponent("moved-parent")
                    try FileManager.default.moveItem(at: parent, to: moved)
                    try FileManager.default.createDirectory(
                        at: parent, withIntermediateDirectories: false)
                default:
                    try FileManager.default.removeItem(at: h.sourceURL)
                    try Data("replacement".utf8).write(
                        to: h.sourceURL, options: .withoutOverwriting)
                }
            }
            let bodyCalls = WriteAccessSynchronousCounter()
            await XCTAssertThrowsErrorAsync(
                try await operation.coordinate(
                    expecting: operation.key, using: coordinator) { _ in bodyCalls.increment() },
                ProjectFileWriteOperationError.coordinationFailed)
            XCTAssertEqual(coordinator.callCount, 1, mutation)
            XCTAssertEqual(bodyCalls.value, 0, mutation)
            XCTAssertEqual(fileSystem.fileOpenCount, 1,
                           "No second source descriptor may open after wait: \(mutation)")
            try await h.service.closeWindow(h.windowID)
            assertBalanced(h)
        }
    }

    func testPublishedLeaseAndOperationExposeNoURLOrDescriptorSurface() async throws {
        let h = try await WriteAccessHarness(); defer { try? h.fixture.remove() }
        let lease = try await h.lease(authorization: h.authorization())
        let leaseChildren = Array(Mirror(reflecting: lease).children)
        XCTAssertFalse(leaseChildren.contains { $0.value is URL || $0.value is Int32 })
        let operation = try await lease.claimOperation(expecting: lease.key)
        let operationChildren = Array(Mirror(reflecting: operation).children)
        XCTAssertFalse(operationChildren.contains { $0.value is URL || $0.value is Int32 })
        XCTAssertTrue(operation.begin(expecting: operation.key))
        XCTAssertTrue(operation.requestCancellation(expecting: operation.key))
        _ = await operation.terminalObservation()
        try await h.service.closeWindow(h.windowID)
        assertBalanced(h)
    }

    func testRawPathDerivationPreservesNonUTF8AndMaximumFrozenPathBytes() throws {
        let fileSystem = ProjectFileWriteAccessPOSIXFileSystem()
        let root = URL(fileURLWithPath: "/tmp/fusion-project-root", isDirectory: true)
        let nonUTF8 = try ProjectRelativePath(components: [
            ProjectRawName(bytes: Data([0x66, 0x80]))
        ])
        let nonUTF8URL = try fileSystem.sourceURL(under: root, relativePath: nonUTF8)
        let nonUTF8Bytes = try fileSystemRepresentation(nonUTF8URL)
        XCTAssertTrue(nonUTF8Bytes.suffix(3) == Data([0x2f, 0x66, 0x80]))

        let maximum = try ProjectRelativePath(components: try (0..<64).map { index in
            var bytes = Data(repeating: UInt8(97 + index % 26), count: 256)
            bytes[0] = UInt8(65 + index % 26)
            return try ProjectRawName(bytes: bytes)
        })
        XCTAssertEqual(maximum.rawByteCount, ProjectLimits.maximumRelativePathBytes)
        let maximumURL = try fileSystem.sourceURL(under: root, relativePath: maximum)
        let maximumBytes = try fileSystemRepresentation(maximumURL)
        XCTAssertTrue(maximumBytes.starts(with: Data("/tmp/fusion-project-root/".utf8)))
        XCTAssertEqual(maximumBytes.filter { $0 == 47 }.count, 66)
    }

    func testNonUTF8NestedFrozenSourceCoordinatesExactlyUnderSelectedRoot() async throws {
        let rawLeaf = Data([0x73, 0x6f, 0x75, 0x72, 0x63, 0x65, 0x80])
        let h: WriteAccessHarness
        do {
            h = try await WriteAccessHarness(
                rawNames: [Data("ancestor".utf8), rawLeaf])
        } catch WriteAccessFixtureError.nonUTF8NameUnsupported(_) {
            throw XCTSkip("The host APFS volume rejects construction of non-UTF8 names")
        }
        defer { try? h.fixture.remove() }
        let lease = try await h.lease(authorization: h.authorization())
        let operation = try await lease.claimOperation(expecting: lease.key)
        XCTAssertTrue(operation.begin(expecting: operation.key))
        let coordinator = WriteAccessRecordingCoordinator(expectedURL: h.sourceURL)
        _ = try await operation.coordinate(
            expecting: operation.key, using: coordinator) { _ in }
        XCTAssertTrue(coordinator.receivedExpectedURL)
        XCTAssertEqual(try fileSystemRepresentation(h.sourceURL).suffix(rawLeaf.count), rawLeaf)
        try await h.service.closeWindow(h.windowID)
        assertBalanced(h)
    }

    func testRememberedReadOnlyGrantIsNotRewrittenOrUpgradedByFolderSelection() async throws {
        let h = try await WriteAccessHarness(persistence: .remembered)
        defer { try? h.fixture.remove() }
        let before = try await h.service.rememberedGrants()
        let bookmarkCreates = h.bookmarks.snapshot().creates
        let lease = try await h.lease(authorization: h.authorization())
        let operation = try await lease.claimOperation(expecting: lease.key)
        XCTAssertTrue(operation.begin(expecting: operation.key))
        _ = try await operation.coordinate(
            expecting: operation.key,
            using: WriteAccessRecordingCoordinator(expectedURL: h.sourceURL)) { _ in }

        let after = try await h.service.rememberedGrants()
        XCTAssertEqual(after, before)
        XCTAssertEqual(h.bookmarks.snapshot().creates, bookmarkCreates)
        try await h.service.closeWindow(h.windowID)
        assertBalanced(h)
    }

    func testFolderSelectionTransfersOnlyIntoOneSealedOperation() async throws {
        let h = try await WriteAccessHarness(); defer { try? h.fixture.remove() }
        let authorization = try h.authorization()
        let lease = try await h.lease(authorization: authorization)
        XCTAssertEqual(lease.key.authorizationID, authorization.id)
        XCTAssertEqual(lease.key.context.source.relativePath, h.source.relativePath)
        XCTAssertEqual(String(describing: lease.key), "ProjectFileWriteAccessKey([redacted])")
        assertAdmitted(h)

        let operation = try await lease.claimOperation(expecting: lease.key)
        await XCTAssertThrowsErrorAsync(
            try await lease.claimOperation(expecting: lease.key),
            ProjectFileWriteAccessError.alreadyClaimed)
        XCTAssertTrue(operation.begin(expecting: operation.key))
        _ = try await operation.coordinate(
            expecting: operation.key,
            using: WriteAccessRecordingCoordinator(expectedURL: h.sourceURL)) { _ in }
        XCTAssertEqual(try Data(contentsOf: h.sourceURL), h.original)
        try await h.service.closeWindow(h.windowID)
        assertBalanced(h)
    }

    func testSelectionRequestAndCallbackAreOneUseCancelableAndRedacted() async throws {
        let h = try await WriteAccessHarness(); defer { try? h.fixture.remove() }
        var request: ProjectFileWriteSelectionRequest? = try await h.service
            .beginFileWriteSelection(authorization: h.authorization())
        XCTAssertEqual(String(describing: request!), "ProjectFileWriteSelectionRequest([redacted])")
        let firstCancelled = await request!.cancelUnclaimed()
        let firstCancelledAgain = await request!.cancelUnclaimed()
        XCTAssertTrue(firstCancelled)
        XCTAssertFalse(firstCancelledAgain)
        XCTAssertThrowsError(try request!.selectedProjectFolder(h.rootURL))
        request = nil
        assertOnlyRoot(h)

        let second = try await h.service.beginFileWriteSelection(authorization: h.authorization())
        let callback = try second.selectedProjectFolder(h.rootURL)
        XCTAssertEqual(String(describing: callback), "ProjectFileWriteSelectionCallback([redacted])")
        let requestCancelledAfterCallback = await second.cancelUnclaimed()
        XCTAssertFalse(requestCancelledAfterCallback)
        XCTAssertThrowsError(try second.selectedProjectFolder(h.rootURL))
        let callbackCancelled = await callback.cancelUnclaimed()
        let callbackCancelledAgain = await callback.cancelUnclaimed()
        XCTAssertTrue(callbackCancelled)
        XCTAssertFalse(callbackCancelledAgain)
        await XCTAssertThrowsErrorAsync(try await h.service.fileWriteLease(selection: callback),
                                        ProjectAccessError.staleSelection)
        XCTAssertEqual(h.writeScopes.snapshot().starts, 0)
        assertOnlyRoot(h)

        var droppedRequest: ProjectFileWriteSelectionRequest? = try await h.service
            .beginFileWriteSelection(authorization: h.authorization())
        _ = droppedRequest?.key
        droppedRequest = nil
        await waitForOnlyRoot(h)
        var droppedCallback: ProjectFileWriteSelectionCallback? = try await h.callback(
            authorization: h.authorization())
        _ = droppedCallback?.key
        droppedCallback = nil
        await waitForOnlyRoot(h)
        try await h.service.closeWindow(h.windowID)
        assertBalanced(h)
    }

    func testRecoveryCancelsAndJoinsBlockedPreAdmissionRequestAndCallbackCleanup() async throws {
        for callbackWasCreated in [false, true] {
            let gate = WriteAccessAsyncGate()
            let h = try await WriteAccessHarness(
                fileWriteSelectionCleanupCheckpoint: { _ in await gate.pause() })
            defer { try? h.fixture.remove() }
            var request: ProjectFileWriteSelectionRequest? = try await h.service
                .beginFileWriteSelection(authorization: h.authorization())
            var callback: ProjectFileWriteSelectionCallback?
            if callbackWasCreated {
                callback = try request!.selectedProjectFolder(h.rootURL)
            }
            XCTAssertEqual(h.budget.snapshot().count(.activeSourceSave), 1)
            XCTAssertEqual(h.budget.snapshot().count(.retainedSourceSaveByte), 3_571_712)

            let recovery = UUID()
            try await h.service.beginProfileRecovery(recoveryID: recovery)
            await gate.waitUntilPaused()
            let completion = WriteAccessCompletionFlag()
            let drain = Task {
                _ = try await h.service.drainProfileRecovery(recoveryID: recovery)
                await completion.finish()
            }
            for _ in 0..<20 { await Task.yield() }
            let finishedWhileCancellationBlocked = await completion.isFinished()
            XCTAssertFalse(finishedWhileCancellationBlocked)
            XCTAssertEqual(h.budget.snapshot().count(.activeSourceSave), 1)
            XCTAssertEqual(h.budget.snapshot().count(.retainedSourceSaveByte), 3_571_712)

            if let callback {
                await XCTAssertThrowsErrorAsync(
                    try await h.service.fileWriteLease(selection: callback),
                    ProjectAccessError.staleSelection)
            } else {
                XCTAssertThrowsError(try request!.selectedProjectFolder(h.rootURL))
            }

            await gate.release()
            try await drain.value
            XCTAssertEqual(h.budget.snapshot().count(.activeSourceSave), 0)
            XCTAssertEqual(h.budget.snapshot().count(.retainedSourceSaveByte), 0)
            if let callback {
                let cancelled = await callback.cancelUnclaimed()
                XCTAssertFalse(cancelled)
            } else {
                let cancelled = await request!.cancelUnclaimed()
                XCTAssertFalse(cancelled)
            }
            // Holding the stale request/callback cannot retain quota after the
            // exact recovery cancellation has drained.
            _ = request?.key; _ = callback?.key
            request = nil; callback = nil
            assertBalanced(h)
        }
    }

    func testForeignAndDuplicateCallbacksFailBeforeScopeAndCannotDisturbWinner() async throws {
        let h = try await WriteAccessHarness(); defer { try? h.fixture.remove() }
        let callback = try await h.callback(authorization: h.authorization())
        let foreignScopes = WriteAccessScopes()
        let foreignBudget = ProjectResourceBudget()
        let foreignStorage = ProjectGrantStorage(
            rootURL: h.fixture.root.appendingPathComponent("foreign-metadata"), budget: foreignBudget)
        let foreign = ProjectAccessService(storage: foreignStorage, budget: foreignBudget,
            writeSecurityScoping: foreignScopes, profileID: LocalProfileID())
        await XCTAssertThrowsErrorAsync(try await foreign.fileWriteLease(selection: callback),
                                        ProjectAccessError.staleSelection)
        XCTAssertEqual(foreignScopes.snapshot().starts, 0)

        let lease = try await h.service.fileWriteLease(selection: callback)
        XCTAssertEqual(h.writeScopes.snapshot().starts, 1)
        await XCTAssertThrowsErrorAsync(try await h.service.fileWriteLease(selection: callback),
                                        ProjectAccessError.staleSelection)
        XCTAssertEqual(h.writeScopes.snapshot().starts, 1)
        let didCancel = await lease.cancelUnclaimed()
        XCTAssertTrue(didCancel)
        try await h.service.closeWindow(h.windowID)
        assertBalanced(h)
    }

    func testSimultaneousOperationTransferAndCancelHasExactlyOneWinnerAndBalances() async throws {
        let h = try await WriteAccessHarness(); defer { try? h.fixture.remove() }
        let lease = try await h.lease(authorization: h.authorization())
        async let claimed: ProjectFileWriteOperation? = try? lease.claimOperation(expecting: lease.key)
        async let cancelled: Bool = lease.cancelUnclaimed()
        let (claim, didCancel) = await (claimed, cancelled)
        XCTAssertNotEqual(claim != nil, didCancel)
        if let operation = claim {
            XCTAssertTrue(operation.begin(expecting: operation.key))
            XCTAssertTrue(operation.requestCancellation(expecting: operation.key))
            _ = await operation.terminalObservation()
        }
        try await h.service.closeWindow(h.windowID)
        assertBalanced(h)
    }

    func testLaterEditRemainsValidWhileFrozenAttemptAndDirtyStateDoNotChange() async throws {
        let h = try await WriteAccessHarness(); defer { try? h.fixture.remove() }
        let authorization = try h.authorization()
        let frozen = authorization.attemptKey
        let request = try await h.service.beginFileWriteSelection(authorization: authorization)
        try h.store.session.replaceText("a still newer edit\n")
        XCTAssertTrue(h.store.isModified)
        XCTAssertGreaterThan(h.store.document.revision, frozen.revision)

        let lease = try await h.service.fileWriteLease(
            selection: try request.selectedProjectFolder(h.rootURL))
        XCTAssertEqual(lease.key.attemptKey, frozen)
        XCTAssertEqual(lease.key.context.revision, frozen.revision)
        let operation = try await lease.claimOperation(expecting: lease.key)
        XCTAssertTrue(operation.begin(expecting: operation.key))
        _ = try await operation.coordinate(
            expecting: operation.key,
            using: WriteAccessRecordingCoordinator(expectedURL: h.sourceURL)) { _ in }
        XCTAssertTrue(h.store.isModified)
        XCTAssertEqual(try Data(contentsOf: h.sourceURL), h.original)
        try await h.service.closeWindow(h.windowID)
        assertBalanced(h)
    }

    func testDetachAndSessionClosureAfterMintFailBeforeScopeAndReleaseReservation() async throws {
        for mutation in ["detach", "dispose"] {
            let h = try await WriteAccessHarness(); defer { try? h.fixture.remove() }
            let request = try await h.service.beginFileWriteSelection(authorization: h.authorization())
            if mutation == "detach" { h.store.detachSource() } else { h.store.session.dispose() }
            let callback = try request.selectedProjectFolder(h.rootURL)
            await XCTAssertThrowsErrorAsync(try await h.service.fileWriteLease(selection: callback),
                                            ProjectFileWriteConsentError.staleOwner)
            XCTAssertEqual(h.writeScopes.snapshot().starts, 0)
            assertOnlyRoot(h)
            try await h.service.closeWindow(h.windowID)
            assertBalanced(h)
        }
    }

    func testWrongPathReplacementAndOpenFaultFailClosedAndBalance() async throws {
        for mutation in ["wrong-path", "replacement", "open-fault"] {
            let fileSystem = WriteAccessObservedFileSystem()
            let h = try await WriteAccessHarness(fileSystem: fileSystem)
            defer { try? h.fixture.remove() }
            let selected: URL
            if mutation == "wrong-path" {
                selected = h.rootURL.appendingPathComponent("other.swift")
                try Data("other".utf8).write(to: selected, options: .withoutOverwriting)
            } else if mutation == "replacement" {
                try FileManager.default.removeItem(at: h.sourceURL)
                try Data("replacement".utf8).write(to: h.sourceURL, options: .withoutOverwriting)
                selected = h.rootURL
            } else {
                fileSystem.failFileOpen = true; selected = h.rootURL
            }
            let callback = try await h.callback(authorization: h.authorization(), url: selected)
            do { _ = try await h.service.fileWriteLease(selection: callback); XCTFail("Admitted") }
            catch {}
            XCTAssertEqual(fileSystem.liveCount, 0)
            assertOnlyRoot(h)
            XCTAssertEqual(h.writeScopes.snapshot().starts, h.writeScopes.snapshot().stops)
            try await h.service.closeWindow(h.windowID)
            assertBalanced(h)
        }
    }

    func testEveryNestedAncestorNamespaceMutationInvalidatesFullRewalk() async throws {
        for mutation in ["rename", "replacement", "symlink", "aba"] {
            let h = try await WriteAccessHarness(nested: true); defer { try? h.fixture.remove() }
            let lease = try await h.lease(authorization: h.authorization())
            let operation = try await lease.claimOperation(expecting: lease.key)
            XCTAssertTrue(operation.begin(expecting: operation.key))
            let ancestor = h.rootURL.appendingPathComponent("ancestor")
            let moved = h.rootURL.appendingPathComponent("moved-").appendingPathExtension(mutation)
            try FileManager.default.moveItem(at: ancestor, to: moved)
            switch mutation {
            case "replacement":
                try FileManager.default.createDirectory(at: ancestor, withIntermediateDirectories: true)
            case "symlink":
                try FileManager.default.createSymbolicLink(at: ancestor, withDestinationURL: moved)
            case "aba":
                try FileManager.default.createDirectory(at: ancestor, withIntermediateDirectories: true)
                try FileManager.default.removeItem(at: ancestor)
                try FileManager.default.moveItem(at: moved, to: ancestor)
            default: break
            }
            await XCTAssertThrowsErrorAsync(
                try await operation.coordinate(
                    expecting: operation.key,
                    using: WriteAccessRecordingCoordinator(expectedURL: h.sourceURL)) { _ in },
                ProjectFileWriteOperationError.coordinationFailed)
            try await h.service.closeWindow(h.windowID)
            assertBalanced(h)
        }
    }

    func testWindowInvalidationRejectsOperationWithoutEarlyRelease() async throws {
        let h = try await WriteAccessHarness(); defer { try? h.fixture.remove() }
        let lease = try await h.lease(authorization: h.authorization())
        let operation = try await lease.claimOperation(expecting: lease.key)
        XCTAssertTrue(operation.begin(expecting: operation.key))
        try await h.service.closeWindow(h.windowID)
        await XCTAssertThrowsErrorAsync(
            try await operation.coordinate(
                expecting: operation.key,
                using: WriteAccessRecordingCoordinator(expectedURL: h.sourceURL)) { _ in },
            ProjectFileWriteOperationError.coordinationFailed)
        assertBalanced(h)
    }

    func testDroppedOperationRequestsCloseAndRecoveryJoinsCleanup() async throws {
        let h = try await WriteAccessHarness(); defer { try? h.fixture.remove() }
        let lease = try await h.lease(authorization: h.authorization())
        var operation: ProjectFileWriteOperation? = try await lease.claimOperation(expecting: lease.key)
        XCTAssertTrue(operation!.begin(expecting: operation!.key))
        let recovery = UUID()
        try await h.service.beginProfileRecovery(recoveryID: recovery)
        let completion = WriteAccessCompletionFlag()
        let drain = Task {
            _ = try await h.service.drainProfileRecovery(recoveryID: recovery)
            await completion.finish()
        }
        operation = nil
        try await drain.value
        assertBalanced(h)
    }

    func testOperationCancellationJoinsProjectFolderScopeCleanup() async throws {
        let scopes = WriteAccessScopes(blockStop: true)
        let h = try await WriteAccessHarness(writeScopes: scopes); defer { try? h.fixture.remove() }
        let lease = try await h.lease(authorization: h.authorization())
        let operation = try await lease.claimOperation(expecting: lease.key)
        XCTAssertTrue(operation.begin(expecting: operation.key))
        let completion = WriteAccessCompletionFlag()
        XCTAssertTrue(operation.requestCancellation(expecting: operation.key))
        let closing = Task.detached {
            _ = await operation.terminalObservation()
            await completion.finish()
        }
        XCTAssertTrue(scopes.waitForBlockedStop())
        let finishedWhileScopeBlocked = await completion.isFinished()
        XCTAssertFalse(finishedWhileScopeBlocked, "Explicit close must join scope stop")
        XCTAssertEqual(h.budget.snapshot().count(.activeSourceSave), 1)
        XCTAssertEqual(h.budget.snapshot().count(.rootScope), 2,
                       "Project-folder scope reservation stays charged until stop returns")
        XCTAssertEqual(h.budget.snapshot().count(.fileDescriptor), 1,
                       "Source, parent and fresh root close before folder scope stop")
        scopes.releaseStop()
        await closing.value
        try await h.service.closeWindow(h.windowID)
        assertBalanced(h)
    }

    func testSimultaneousCloseCallersJoinExactServiceRetentionRelease() async throws {
        let h = try await WriteAccessHarness(); defer { try? h.fixture.remove() }
        let releaseGate = WriteAccessAsyncGate()
        let callback = try await h.callback(authorization: h.authorization())
        let lease = try await h.service.fileWriteLease(
            selection: callback,
            retentionReleaseCheckpoint: { await releaseGate.pause() })
        let operation = try await lease.claimOperation(expecting: lease.key)
        XCTAssertTrue(operation.begin(expecting: operation.key))
        XCTAssertTrue(operation.requestCancellation(expecting: operation.key))
        let firstFinished = WriteAccessCompletionFlag()
        let secondFinished = WriteAccessCompletionFlag()
        let first = Task.detached {
            _ = await operation.terminalObservation()
            await firstFinished.finish()
        }
        let second = Task.detached {
            _ = await operation.terminalObservation()
            await secondFinished.finish()
        }
        await releaseGate.waitUntilPaused()
        let firstFinishedEarly = await firstFinished.isFinished()
        let secondFinishedEarly = await secondFinished.isFinished()
        XCTAssertFalse(firstFinishedEarly)
        XCTAssertFalse(secondFinishedEarly)

        let recovery = UUID()
        try await h.service.beginProfileRecovery(recoveryID: recovery)
        let recoveryFinished = WriteAccessCompletionFlag()
        let drain = Task {
            _ = try await h.service.drainProfileRecovery(recoveryID: recovery)
            await recoveryFinished.finish()
        }
        for _ in 0..<20 { await Task.yield() }
        let recoveryFinishedEarly = await recoveryFinished.isFinished()
        XCTAssertFalse(recoveryFinishedEarly)

        await releaseGate.release()
        await first.value
        await second.value
        try await drain.value
        let firstFinishedAfterRelease = await firstFinished.isFinished()
        let secondFinishedAfterRelease = await secondFinished.isFinished()
        let recoveryFinishedAfterRelease = await recoveryFinished.isFinished()
        XCTAssertTrue(firstFinishedAfterRelease)
        XCTAssertTrue(secondFinishedAfterRelease)
        XCTAssertTrue(recoveryFinishedAfterRelease)
        assertBalanced(h)
    }

    func testCloseWindowJoinsActualRootDescriptorAndScopeRelease() async throws {
        let bookmarks = WriteAccessBookmarks(blockStop: true)
        let h = try await WriteAccessHarness(bookmarks: bookmarks); defer { try? h.fixture.remove() }
        let lease = try await h.lease(authorization: h.authorization())
        let didCancel = await lease.cancelUnclaimed()
        XCTAssertTrue(didCancel)
        let completion = WriteAccessCompletionFlag()
        let service = h.service, windowID = h.windowID
        let closing = Task.detached { try await service.closeWindow(windowID); await completion.finish() }
        XCTAssertTrue(bookmarks.waitForBlockedStop())
        let finishedWhileRootBlocked = await completion.isFinished()
        XCTAssertFalse(finishedWhileRootBlocked)
        XCTAssertEqual(h.budget.snapshot().count(.rootScope), 1)
        XCTAssertEqual(h.budget.snapshot().count(.fileDescriptor), 0,
                       "Descriptor closes before the deliberately blocked scope stop")
        bookmarks.releaseStop()
        try await closing.value
        assertBalanced(h)
    }

    private func assertAdmitted(_ h: WriteAccessHarness,
                                file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(h.budget.snapshot().count(.activeSourceSave), 1, file: file, line: line)
        XCTAssertEqual(h.budget.snapshot().count(.retainedSourceSaveByte), 3_571_712,
                       file: file, line: line)
        XCTAssertEqual(h.budget.snapshot().count(.fileDescriptor), 4, file: file, line: line)
        XCTAssertEqual(h.budget.snapshot().count(.rootScope), 2, file: file, line: line)
        XCTAssertEqual(h.bookmarks.snapshot().starts, 1, file: file, line: line)
        XCTAssertEqual(h.writeScopes.snapshot().starts, 1, file: file, line: line)
    }

    private func assertOnlyRoot(_ h: WriteAccessHarness,
                                file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(h.budget.snapshot().count(.activeSourceSave), 0, file: file, line: line)
        XCTAssertEqual(h.budget.snapshot().count(.retainedSourceSaveByte), 0, file: file, line: line)
        XCTAssertEqual(h.budget.snapshot().count(.fileDescriptor), 1, file: file, line: line)
        XCTAssertEqual(h.budget.snapshot().count(.rootScope), 1, file: file, line: line)
    }

    private func waitForOnlyRoot(_ h: WriteAccessHarness,
                                 file: StaticString = #filePath, line: UInt = #line) async {
        for _ in 0..<100 {
            let snapshot = h.budget.snapshot()
            if snapshot.count(.activeSourceSave) == 0,
               snapshot.count(.retainedSourceSaveByte) == 0 {
                assertOnlyRoot(h, file: file, line: line)
                return
            }
            await Task.yield()
        }
        assertOnlyRoot(h, file: file, line: line)
    }

    private func assertBalanced(_ h: WriteAccessHarness,
                                file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(h.budget.snapshot().reservations, 0, file: file, line: line)
        XCTAssertEqual(h.bookmarks.snapshot().starts, h.bookmarks.snapshot().stops,
                       file: file, line: line)
        XCTAssertEqual(h.writeScopes.snapshot().starts, h.writeScopes.snapshot().stops,
                       file: file, line: line)
    }

    private func fileSystemRepresentation(_ url: URL) throws -> Data {
        try url.withUnsafeFileSystemRepresentation { pointer in
            guard let pointer else { throw ProjectFileWriteAccessError.invalidSelection }
            return Data(bytes: pointer, count: strlen(pointer))
        }
    }
}

private final class WriteAccessRecordingCoordinator: ProjectFileWriteCoordinating,
    @unchecked Sendable {
    private let expectedURL: URL
    private(set) var callCount = 0
    private(set) var receivedExpectedURL = false

    init(expectedURL: URL) { self.expectedURL = expectedURL }

    func coordinate(writingItemAt url: URL,
                    accessor: (URL) throws -> Void) throws {
        callCount += 1
        receivedExpectedURL = url == expectedURL
        try accessor(url)
    }
}

private final class WriteAccessMutatingCoordinator: ProjectFileWriteCoordinating,
    @unchecked Sendable {
    private let expectedURL: URL
    private let mutation: () throws -> Void
    private(set) var callCount = 0

    init(expectedURL: URL, mutation: @escaping () throws -> Void) {
        self.expectedURL = expectedURL
        self.mutation = mutation
    }

    func coordinate(writingItemAt url: URL,
                    accessor: (URL) throws -> Void) throws {
        callCount += 1
        guard url == expectedURL else { throw ProjectFileWriteOperationError.staleOperation }
        try mutation()
        try accessor(url)
    }
}

@MainActor
final class WriteAccessHarness {
    let fixture: ProjectDirectoryFixture
    let rootURL: URL
    let sourceURL: URL
    let original = Data("old source\n".utf8)
    let budget: ProjectResourceBudget
    let bookmarks: WriteAccessBookmarks
    let writeScopes: WriteAccessScopes
    let service: ProjectAccessService
    let windowID = UUID(), paneID = UUID()
    let selection: ProjectSelectionContext
    let source: EditorSourceBinding
    let store: EditorBufferStore
    let broker: ProjectFileWriteConsentBroker

    init(nested: Bool = false,
         rawNames: [Data]? = nil,
         persistence: ProjectGrantPersistence = .sessionOnly,
         restoredMode: ProjectAccessMode? = nil,
         sourceLiveness: ProjectFileWriteLivenessLeaf? = nil,
         fileSystem: any ProjectFileWriteAccessFileSystem = ProjectFileWriteAccessPOSIXFileSystem(),
         bookmarks: WriteAccessBookmarks = WriteAccessBookmarks(),
         writeScopes: WriteAccessScopes = WriteAccessScopes(),
         fileWriteSelectionCleanupCheckpoint: @escaping @Sendable (UUID) async -> Void = { _ in },
         fileWriteLivenessFactory: @escaping @Sendable () -> ProjectFileWriteLivenessLeaf = {
             ProjectFileWriteLivenessLeaf()
         },
         checkpoint: @escaping @Sendable (ProjectAccessCheckpoint) -> Void = { _ in }) async throws {
        fixture = try ProjectDirectoryFixture()
        rootURL = try fixture.makeDirectory("selected")
        self.bookmarks = bookmarks; self.writeScopes = writeScopes
        let names = try (rawNames ?? (nested
            ? [Data("ancestor".utf8), Data("inner".utf8), Data("source.swift".utf8)]
            : [Data("source.swift".utf8)])).map { try ProjectRawName(bytes: $0) }
        let path = try ProjectRelativePath(components: names)
        let accessFileSystem = ProjectFileWriteAccessPOSIXFileSystem()
        sourceURL = try accessFileSystem.sourceURL(under: rootURL, relativePath: path)
        try writeAccessCreateNestedFile(rootURL: rootURL, path: path, bytes: original)
        budget = ProjectResourceBudget()
        let storage = ProjectGrantStorage(rootURL: fixture.root.appendingPathComponent("metadata"),
                                          budget: budget)
        let profileID = LocalProfileID()
        service = ProjectAccessService(storage: storage, bookmarks: bookmarks,
            opener: WriteAccessRootOpener(), budget: budget,
            writeAccessFileSystem: fileSystem, writeSecurityScoping: writeScopes,
            fileWriteSelectionCleanupCheckpoint: fileWriteSelectionCleanupCheckpoint,
            fileWriteLivenessFactory: fileWriteLivenessFactory,
            profileID: profileID, checkpoint: checkpoint)
        let prepared: ProjectSelectionContext
        if let restoredMode {
            let date = Date(timeIntervalSince1970: 1)
            let bookmark = try (restoredMode == .readWrite
                ? bookmarks.createReadWrite(rootURL) : bookmarks.createReadOnly(rootURL))
            let record = try ProjectGrantRecord(ownerID: profileID, revision: 1,
                mode: restoredMode, bookmark: bookmark, displayName: "selected",
                createdAt: date, updatedAt: date)
            let stored = try await storage.replace(record, expecting: nil)
            XCTAssertTrue(stored)
            bookmarks.setResolution(rootURL)
            let project = try XCTUnwrap(NativeChatProjectReference.forFolder(rootURL, displayName: "selected"))
            prepared = try await service.prepareRememberedSelection(
                project: project, windowID: windowID, requestID: UUID())
        } else {
            prepared = try await service.prepareSelection(
                pickerURL: rootURL, windowID: windowID, requestID: UUID(),
                persistence: persistence)
        }
        selection = try await service.publishSelection(prepared)
        try await service.acknowledgeSelection(selection)

        var metadata = Darwin.stat()
        let status = sourceURL.withUnsafeFileSystemRepresentation { pointer in
            guard let pointer else { return Int32(-1) }
            return Darwin.lstat(pointer, &metadata)
        }
        guard status == 0 else {
            throw ProjectFileWriteAccessError.changed
        }
        source = try EditorSourceBinding(profileID: selection.profileID,
            windowID: windowID, paneID: paneID, grantID: selection.grantID,
            grantRevision: selection.grantRevision, authorityEpoch: UUID(),
            rootIdentity: selection.rootIdentity, relativePath: path,
            fileIdentity: ProjectDescriptorIdentity(metadata: metadata).fileIdentity)
        var document = EditorDocument(source: source, baseline: try EditorTextCodec.decode(original))
        try document.replaceText("new source\n")
        store = EditorBufferStore(
            document: document, displayName: names.last?.displayName ?? "source",
            fileWriteSourceLiveness: sourceLiveness)
        broker = ProjectFileWriteConsentBroker(budget: budget)
    }

    func authorization() throws -> ProjectFileWriteAuthorization {
        let ticket = try XCTUnwrap(store.makeFileWriteConsentOwnerTicket(
            selection: selection, paneID: paneID, bufferID: store.id,
            documentID: store.document.id, sourceGeneration: store.sourceGeneration))
        let consent = try broker.request(ticket: ticket)
        return try broker.confirmConsent(id: consent.id)
    }

    func callback(authorization: ProjectFileWriteAuthorization, url: URL? = nil) async throws
        -> ProjectFileWriteSelectionCallback {
        let request = try await service.beginFileWriteSelection(authorization: authorization)
        return try request.selectedProjectFolder(url ?? rootURL)
    }

    func lease(authorization: ProjectFileWriteAuthorization) async throws
        -> ProjectFileWriteAccessLease {
        try await service.fileWriteLease(selection: callback(authorization: authorization))
    }
}

private actor WriteAccessCompletionFlag {
    private var finished = false
    func finish() { finished = true }
    func isFinished() -> Bool { finished }
}

private final class WriteAccessSynchronousCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    func increment() { lock.lock(); count += 1; lock.unlock() }
    var value: Int { lock.lock(); defer { lock.unlock() }; return count }
}

private actor WriteAccessAsyncGate {
    private var paused = false
    private var released = false
    private var pauseWaiters: [CheckedContinuation<Void, Never>] = []
    private var releaseWaiter: CheckedContinuation<Void, Never>?

    func pause() async {
        paused = true
        let waiters = pauseWaiters; pauseWaiters.removeAll()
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

final class WriteAccessScopes: ProjectFileWriteSecurityScoping, @unchecked Sendable {
    struct Counts {
        var starts = 0
        var stops = 0
        var startedURLs: [URL] = []
        var stoppedURLs: [URL] = []
    }
    private let lock = NSLock(), stopEntered = DispatchSemaphore(value: 0)
    private let stopRelease = DispatchSemaphore(value: 0)
    private let blockStop: Bool
    private var counts = Counts()
    init(blockStop: Bool = false) { self.blockStop = blockStop }
    func snapshot() -> Counts { lock.lock(); defer { lock.unlock() }; return counts }
    func startProjectFolderAccess(_ url: URL,
                                  permit: ProjectFileWriteAccessAdmissionPermit) -> Bool {
        _ = permit
        lock.lock()
        counts.starts += 1
        counts.startedURLs.append(url)
        lock.unlock()
        return true
    }
    func stopProjectFolderAccess(_ url: URL) {
        if blockStop { stopEntered.signal(); stopRelease.wait() }
        lock.lock()
        counts.stops += 1
        counts.stoppedURLs.append(url)
        lock.unlock()
    }
    func waitForBlockedStop() -> Bool { stopEntered.wait(timeout: .now() + 3) == .success }
    func releaseStop() { stopRelease.signal() }
}

final class WriteAccessBookmarks: SecurityScopedBookmarking, @unchecked Sendable {
    struct Counts { var starts = 0; var stops = 0; var creates = 0; var resolves = 0 }
    private let lock = NSLock(), stopEntered = DispatchSemaphore(value: 0)
    private let stopRelease = DispatchSemaphore(value: 0)
    private let blockStop: Bool
    private var counts = Counts()
    private var resolvedURL: URL?
    init(blockStop: Bool = false) { self.blockStop = blockStop }
    func snapshot() -> Counts { lock.lock(); defer { lock.unlock() }; return counts }
    func start(_ url: URL) -> Bool { lock.lock(); counts.starts += 1; lock.unlock(); return true }
    func stop(_ url: URL) {
        if blockStop { stopEntered.signal(); stopRelease.wait() }
        lock.lock(); counts.stops += 1; lock.unlock()
    }
    func createReadWrite(_ url: URL) throws -> Data { try createReadOnly(url) }
    func createReadOnly(_ url: URL) throws -> Data {
        lock.lock(); counts.creates += 1; lock.unlock(); return Data([1])
    }
    func setResolution(_ url: URL) {
        lock.lock(); resolvedURL = url; lock.unlock()
    }
    func resolve(_ data: Data) throws -> ProjectBookmarkResolution {
        lock.lock(); defer { lock.unlock() }; counts.resolves += 1
        guard let resolvedURL else { throw ProjectError.rootContinuityUnproven }
        return ProjectBookmarkResolution(url: resolvedURL, isStale: false)
    }
    func waitForBlockedStop() -> Bool { stopEntered.wait(timeout: .now() + 3) == .success }
    func releaseStop() { stopRelease.signal() }
}

private struct WriteAccessRootOpener: ProjectSelectedRootOpening {
    func open(_ pickerURL: URL, budget: ProjectResourceBudget) throws -> ProjectOpenedRoot {
        let reservation = try budget.reserve([.init(.fileDescriptor)])
        let descriptor = Darwin.open(pickerURL.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard descriptor >= 0 else { reservation.release(); throw ProjectError.permissionLost }
        do { return try ProjectOpenedRoot(descriptor: descriptor, reservation: reservation) }
        catch { Darwin.close(descriptor); reservation.release(); throw error }
    }
}

private final class WriteAccessObservedFileSystem: ProjectFileWriteAccessFileSystem, @unchecked Sendable {
    private let base = ProjectFileWriteAccessPOSIXFileSystem(), lock = NSLock()
    private var live = Set<Int32>()
    var failFileOpen = false
    private var openedFiles = 0
    private var openedProjectDirectories = 0
    var liveCount: Int { lock.lock(); defer { lock.unlock() }; return live.count }
    var fileOpenCount: Int { lock.lock(); defer { lock.unlock() }; return openedFiles }
    var projectDirectoryOpenCount: Int {
        lock.lock(); defer { lock.unlock() }; return openedProjectDirectories
    }
    func rawPathComponents(of url: URL) throws -> [Data] { try base.rawPathComponents(of: url) }
    func sourceURL(under projectRootURL: URL,
                   relativePath: ProjectRelativePath) throws -> URL {
        try base.sourceURL(under: projectRootURL, relativePath: relativePath)
    }
    func metadata(of descriptor: Int32) throws -> ProjectFileWriteAccessMetadata { try base.metadata(of: descriptor) }
    func metadata(at name: Data, in parent: Int32) throws -> ProjectFileWriteAccessMetadata {
        try base.metadata(at: name, in: parent)
    }
    func isLocalAPFS(_ descriptor: Int32) throws -> Bool { try base.isLocalAPFS(descriptor) }
    func duplicateDirectory(_ descriptor: Int32) throws -> Int32 { try record(base.duplicateDirectory(descriptor)) }
    func openProjectDirectory(_ url: URL,
                              permit: ProjectFileWriteAccessAdmissionPermit) throws -> Int32 {
        lock.lock(); openedProjectDirectories += 1; lock.unlock()
        return try record(base.openProjectDirectory(url, permit: permit))
    }
    func openDirectory(at name: Data, in parent: Int32) throws -> Int32 {
        try record(base.openDirectory(at: name, in: parent))
    }
    func openFile(at name: Data, in parent: Int32,
                  permit: ProjectFileWriteAccessAdmissionPermit) throws -> Int32 {
        if failFileOpen { throw ProjectFileWriteAccessError.changed }
        lock.lock(); openedFiles += 1; lock.unlock()
        return try record(base.openFile(at: name, in: parent, permit: permit))
    }
    func close(_ descriptor: Int32) { base.close(descriptor); lock.lock(); live.remove(descriptor); lock.unlock() }
    private func record(_ descriptor: Int32) throws -> Int32 {
        lock.lock(); live.insert(descriptor); lock.unlock(); return descriptor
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
}

private enum WriteAccessFixtureError: Error { case nonUTF8NameUnsupported(Int32) }

private func writeAccessCreateNestedFile(rootURL: URL, path: ProjectRelativePath,
                                         bytes: Data) throws {
    var parent = try rootURL.withUnsafeFileSystemRepresentation { pointer -> Int32 in
        guard let pointer else { throw ProjectFileWriteAccessError.changed }
        let result = Darwin.open(pointer, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard result >= 0 else { throw ProjectFileWriteAccessError.changed }
        return result
    }
    defer { Darwin.close(parent) }
    for component in path.components.dropLast() {
        let name = component.bytes.map { CChar(bitPattern: $0) } + [0]
        let next = try name.withUnsafeBufferPointer { pointer -> Int32 in
            if Darwin.mkdirat(parent, pointer.baseAddress!, 0o700) != 0, errno != EEXIST {
                throw ProjectFileWriteAccessError.changed
            }
            let result = Darwin.openat(
                parent, pointer.baseAddress!, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            guard result >= 0 else { throw ProjectFileWriteAccessError.changed }
            return result
        }
        Darwin.close(parent)
        parent = next
    }
    let leaf = try XCTUnwrap(path.components.last)
    let terminated = leaf.bytes.map { CChar(bitPattern: $0) } + [0]
    let descriptor = try terminated.withUnsafeBufferPointer { pointer -> Int32 in
        let result = Darwin.openat(
            parent, pointer.baseAddress!, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o600)
        if result < 0, String(data: leaf.bytes, encoding: .utf8) == nil {
            throw WriteAccessFixtureError.nonUTF8NameUnsupported(errno)
        }
        guard result >= 0 else { throw ProjectFileWriteAccessError.changed }
        return result
    }
    defer { Darwin.close(descriptor) }
    try bytes.withUnsafeBytes { raw in
        var written = 0
        while written < raw.count {
            let result = Darwin.write(descriptor, raw.baseAddress!.advanced(by: written),
                                      raw.count - written)
            if result < 0, errno == EINTR { continue }
            guard result > 0 else { throw ProjectFileWriteAccessError.changed }
            written += result
        }
    }
}
