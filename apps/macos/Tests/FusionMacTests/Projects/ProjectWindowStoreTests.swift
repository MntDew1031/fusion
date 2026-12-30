import AppKit
import Foundation
import FusionCore
import FusionLanguageServiceProtocol
import Observation
import XCTest
@testable import FusionMac

@MainActor
final class ProjectWindowStoreTests: XCTestCase {
    private func indexIntent(_ path: Data = Data("saved.txt".utf8),
                             action: NativeGitIndexMutationIntent.Action = .stage) throws -> NativeGitIndexMutationIntent {
        try NativeGitIndexMutationIntent(action: action, rawPath: path,
            statusOperationID: UUID(), statusGeneration: UUID(), sessionID: UUID())
    }

    func testIndexActionRequiresAcknowledgedProjectAndKnownPane() async throws {
        let f = WindowHarness(), pane = UUID(), intent = try indexIntent()
        await f.store.syncPanes([pane])
        XCTAssertNil(ProjectRepositoryIndexActionScope.request(in: f.store, paneID: pane, intent: intent) { true })
        let gate = await f.access.gates.holdNext(.acknowledge)
        try consent(f.store); f.store.confirmConsent()
        await f.access.gates.wait(for: .acknowledge, count: 1)
        XCTAssertNil(ProjectRepositoryIndexActionScope.request(in: f.store, paneID: pane, intent: intent) { true })
        await f.access.gates.resume(gate); await f.store.waitForOpening()
        XCTAssertNil(ProjectRepositoryIndexActionScope.request(in: f.store, paneID: UUID(), intent: intent) { true })
        let scope = try XCTUnwrap(ProjectRepositoryIndexActionScope.request(in: f.store, paneID: pane, intent: intent) { true })
        XCTAssertTrue(scope.isCurrent)
        XCTAssertEqual(scope.selection, f.store.selection)
        XCTAssertEqual(scope.intent, intent)
        await f.store.close()
    }

    func testIndexActionIssuesOnlyOneAuthorizationAndCopiesShareMint() async throws {
        let f = WindowHarness(), pane = UUID(), intent = try indexIntent(action: .unstage)
        await f.store.syncPanes([pane]); try await open(f.store)
        let scope = try XCTUnwrap(ProjectRepositoryIndexActionScope.request(in: f.store, paneID: pane, intent: intent) { true })
        let authorization = try scope.authorizeOperation(), copy = authorization
        XCTAssertThrowsError(try scope.authorizeOperation())
        XCTAssertEqual(authorization.intent, intent)
        XCTAssertEqual(authorization.paneID, pane)
        try authorization.claimMint()
        XCTAssertThrowsError(try copy.claimMint())
        try await authorization.validateOwner()
        XCTAssertFalse(String(describing: authorization).contains("saved.txt"))
        await f.store.close()
    }

    func testIndexActionReentrantPredicateCannotIssueSecondAuthorization() async throws {
        let f = WindowHarness(), pane = UUID(), intent = try indexIntent()
        await f.store.syncPanes([pane]); try await open(f.store)
        var scope: ProjectRepositoryIndexActionScope?
        var reenter = false
        var nested: ProjectRepositoryIndexAuthorization?
        scope = ProjectRepositoryIndexActionScope.request(in: f.store, paneID: pane, intent: intent) {
            if reenter {
                reenter = false
                do { nested = try scope?.authorizeOperation() }
                catch { XCTFail("The first reentrant authorization should own the one issuance") }
            }
            return true
        }
        reenter = true
        XCTAssertThrowsError(try XCTUnwrap(scope).authorizeOperation())
        try XCTUnwrap(nested).claimMint()
        XCTAssertThrowsError(try XCTUnwrap(scope).authorizeOperation())
        await f.store.close(); scope = nil
    }

    func testIndexActionCannotRegisterWithForeignWindow() async throws {
        let first = WindowHarness(), other = WindowHarness(), pane = UUID(), intent = try indexIntent()
        await first.store.syncPanes([pane]); await other.store.syncPanes([pane])
        try await open(first.store); try await open(other.store)
        let scope = try XCTUnwrap(ProjectRepositoryIndexActionScope.request(in: first.store, paneID: pane, intent: intent) { true })
        XCTAssertFalse(other.store.registerRepositoryIndexActionScope(scope))
        XCTAssertFalse(other.store.isRepositoryIndexActionScopeCurrent(scope))
        XCTAssertTrue(scope.isCurrent)
        await other.store.close(); XCTAssertTrue(scope.isCurrent)
        await first.store.close()
    }

    func testIndexActionConcurrentMintHasExactlyOneWinner() async throws {
        let f = WindowHarness(), pane = UUID(), intent = try indexIntent()
        await f.store.syncPanes([pane]); try await open(f.store)
        let scope = try XCTUnwrap(ProjectRepositoryIndexActionScope.request(in: f.store, paneID: pane, intent: intent) { true })
        let authorization = try scope.authorizeOperation()
        let wins = await withTaskGroup(of: Int.self, returning: Int.self) { group in
            for _ in 0..<100 { group.addTask { do { try authorization.claimMint(); return 1 } catch { return 0 } } }
            var count = 0
            for await result in group { count += result }
            return count
        }
        XCTAssertEqual(wins, 1)
        await f.store.close()
    }

    func testIndexActionDoesNotReplacePendingActionOrRevokeReadScope() async throws {
        let f = WindowHarness(), a = UUID(), b = UUID(), intent = try indexIntent()
        await f.store.syncPanes([a, b]); try await open(f.store)
        let read = try XCTUnwrap(ProjectRepositoryReadScope.request(in: f.store, paneID: a))
        let first = try XCTUnwrap(ProjectRepositoryIndexActionScope.request(in: f.store, paneID: a, intent: intent) { true })
        let sibling = try XCTUnwrap(ProjectRepositoryIndexActionScope.request(in: f.store, paneID: b, intent: intent) { true })
        XCTAssertNil(ProjectRepositoryIndexActionScope.request(in: f.store, paneID: a, intent: intent) { true })
        XCTAssertTrue(read.isCurrent); XCTAssertTrue(first.isCurrent); XCTAssertTrue(sibling.isCurrent)
        let replacementRead = try XCTUnwrap(ProjectRepositoryReadScope.request(in: f.store, paneID: a))
        XCTAssertFalse(read.isCurrent); XCTAssertTrue(replacementRead.isCurrent)
        XCTAssertTrue(first.isCurrent, "A read scope replacement alone cannot revoke a separately authorized action")
        await f.store.close()
    }

    func testIndexActionRemovedPaneNeverRevivesAndSiblingSurvives() async throws {
        let f = WindowHarness(), a = UUID(), b = UUID(), intent = try indexIntent()
        await f.store.syncPanes([a, b]); try await open(f.store)
        let first = try XCTUnwrap(ProjectRepositoryIndexActionScope.request(in: f.store, paneID: a, intent: intent) { true })
        let sibling = try XCTUnwrap(ProjectRepositoryIndexActionScope.request(in: f.store, paneID: b, intent: intent) { true })
        var cancelled = 0
        XCTAssertTrue(first.onRevocation { cancelled += 1 })
        XCTAssertFalse(first.onRevocation { cancelled += 100 })
        await f.store.syncPanes([b]); await f.store.syncPanes([a, b])
        XCTAssertFalse(first.isCurrent); XCTAssertTrue(sibling.isCurrent); XCTAssertEqual(cancelled, 1)
        XCTAssertThrowsError(try first.authorizeOperation())
        await f.store.close()
    }

    func testIndexActionRevokesAcrossPickerQuitCloseRecoveryAndTemporaryHolds() async throws {
        for boundary in 0..<6 {
            let f = WindowHarness(), pane = UUID(), intent = try indexIntent()
            await f.store.syncPanes([pane]); try await open(f.store)
            let scope = try XCTUnwrap(ProjectRepositoryIndexActionScope.request(in: f.store, paneID: pane, intent: intent) { true })
            let authorization = try scope.authorizeOperation()
            var cancelled = 0; scope.onRevocation { cancelled += 1 }
            switch boundary {
            case 0:
                let request = try XCTUnwrap(f.store.chooseFolder()); f.store.pickerCancelled(request: request)
            case 1: f.store.prepareForWindowClose()
            case 2: XCTAssertTrue(f.store.beginQuitHold(UUID()))
            case 3: f.store.beginProfileRecovery(recoveryID: UUID())
            case 4:
                let id = UUID(); XCTAssertTrue(f.store.holdProfileRecoveryConfirmation(id))
                f.store.releaseProfileRecoveryConfirmation(id)
            default: f.store.agentMutationHold = true; f.store.agentMutationHold = false
            }
            XCTAssertFalse(scope.isCurrent); XCTAssertEqual(cancelled, 1)
            // A late/pre-cancelled claimant still adopts its unique mint solely
            // to close resources; validation cannot authorize work afterward.
            try authorization.claimMint()
            do { try await authorization.validateOwner(); XCTFail("Revoked index authority revived") } catch {}
            await f.store.close()
        }
    }

    func testIndexActionRejectsReentrantRequestDuringInvalidation() async throws {
        let f = WindowHarness(), pane = UUID(), intent = try indexIntent()
        await f.store.syncPanes([pane]); try await open(f.store)
        let scope = try XCTUnwrap(ProjectRepositoryIndexActionScope.request(in: f.store, paneID: pane, intent: intent) { true })
        var replacement: ProjectRepositoryIndexActionScope?
        scope.onRevocation {
            // Simulates synchronous native callbacks trying to reopen admission.
            f.store.agentMutationHold = false
            replacement = ProjectRepositoryIndexActionScope.request(in: f.store, paneID: pane, intent: intent) { true }
        }
        f.store.agentMutationHold = true
        XCTAssertNil(replacement); XCTAssertFalse(scope.isCurrent)
        await f.store.close()
    }

    func testIndexActionRechecksOwnerAfterReentrantAnchorPredicate() async throws {
        let f = WindowHarness(), pane = UUID(), intent = try indexIntent()
        await f.store.syncPanes([pane]); try await open(f.store)
        let original = f.store.selection
        let scope = ProjectRepositoryIndexActionScope.request(in: f.store, paneID: pane, intent: intent) {
            if let request = f.store.chooseFolder() { f.store.pickerCancelled(request: request) }
            return true
        }
        XCTAssertNil(scope); XCTAssertEqual(f.store.selection, original)
        await f.store.close()
    }

    func testIndexActionStaleAnchorCannotReviveAndLateHandlerRunsOnce() async throws {
        let f = WindowHarness(), pane = UUID(), intent = try indexIntent()
        await f.store.syncPanes([pane]); try await open(f.store)
        var current = true
        let scope = try XCTUnwrap(ProjectRepositoryIndexActionScope.request(in: f.store, paneID: pane, intent: intent) { current })
        current = false; XCTAssertFalse(scope.isCurrent)
        current = true; XCTAssertFalse(scope.isCurrent)
        var cancelled = 0
        XCTAssertTrue(scope.onRevocation { cancelled += 1 })
        XCTAssertFalse(scope.onRevocation { cancelled += 100 })
        scope.revoke(); XCTAssertEqual(cancelled, 1)
        XCTAssertThrowsError(try scope.authorizeOperation())
        await f.store.close()
    }

    func testIndexActionReleasedOwnerCannotBeRecreatedFromAuthorization() async throws {
        let f = WindowHarness(), pane = UUID(), intent = try indexIntent()
        await f.store.syncPanes([pane]); try await open(f.store)
        var scope = ProjectRepositoryIndexActionScope.request(in: f.store, paneID: pane, intent: intent) { true }
        let authorization = try XCTUnwrap(scope).authorizeOperation()
        weak var released = scope; scope = nil
        XCTAssertNil(released)
        do { try await authorization.validateOwner(); XCTFail("Metadata recreated the action owner") } catch {}
        await f.store.close()
    }

    func testIndexActionPathsAreExactBoundedAndRejectGitMetadata() throws {
        for path in ["", "/file", "a/", "a//b", ".", "..", "a/../b", ".git/index", "a/.GiT/x", "a\0b"] {
            XCTAssertThrowsError(try indexIntent(Data(path.utf8)))
        }
        XCTAssertThrowsError(try indexIntent(Data([0xff])))
        XCTAssertThrowsError(try indexIntent(Data(repeating: 97, count: 4097)))
        XCTAssertThrowsError(try indexIntent(Data(Array(repeating: "a", count: 65).joined(separator: "/").utf8)))
        for path in ["-file, one\t\n", "café/file", "cafe\u{301}/file", "\u{feff}file"] {
            XCTAssertEqual(try indexIntent(Data(path.utf8)).rawPath, Data(path.utf8))
        }
        XCTAssertNotEqual(try indexIntent(Data("café".utf8)).rawPath, try indexIntent(Data("cafe\u{301}".utf8)).rawPath)
    }

    func testGitMutationReservesBeforeFactoryAndRejectsDuplicateOrForeignRows() async throws {
        let f = WindowHarness(), pane = UUID()
        await f.store.syncPanes([pane]); try await open(f.store)
        let scope = try XCTUnwrap(ProjectRepositoryReadScope.request(in: f.store, paneID: pane))
        let row = NativeGitChangesPresentation.Row.ID(group: .untracked, path: Data("one.txt".utf8))
        var session: NativeGitSession!, owned: GitSessionMutationTestOperation?, factories = 0
        session = try XCTUnwrap(NativeGitSession(scope: scope, makeMutationOperation: { anchor, intent, id, generation, current in
            factories += 1
            XCTAssertTrue(current())
            XCTAssertTrue(session.isMutating)
            XCTAssertFalse(session.canMutate(selection: session.mutationSelection(rowID: row)))
            XCTAssertFalse(session.mutate(selection: session.mutationSelection(rowID: row)))
            XCTAssertEqual(anchor.statusOperationID, intent.statusOperationID)
            let operation = GitSessionMutationTestOperation(id: id, generation: generation, selection: scope.selection, intent: intent)
            owned = operation; return operation
        }) { _, id, generation, _ in
            let op = GitSessionTestOperation(id: id, generation: generation, selection: scope.selection)
            try await op.finishReady(status: Self.previewStatus()); return op
        })
        XCTAssertFalse(session.canMutate(selection: session.mutationSelection(rowID: row)))
        session.refresh(); await session.waitForRead()
        XCTAssertFalse(session.mutate(selection: session.mutationSelection(rowID: .init(group: .untracked, path: Data("foreign".utf8)))))
        let oldSelection = try XCTUnwrap(session.mutationSelection(rowID: row))
        session.refresh(); await session.waitForRead()
        XCTAssertFalse(session.canMutate(selection: oldSelection))
        XCTAssertFalse(session.mutate(selection: oldSelection), "An open menu from the previous read cannot acquire newer authority")
        XCTAssertEqual(factories, 0)
        XCTAssertTrue(session.mutate(selection: session.mutationSelection(rowID: row)))
        let operation = try XCTUnwrap(owned)
        await operation.gate.waitUntilEntered()
        XCTAssertEqual(factories, 1)
        await operation.finish(index: .notCommitted, failure: .cancelled, settled: true)
        await session.waitForMutation(); await session.waitForRead()
        XCTAssertFalse(session.isMutating)
        XCTAssertEqual(session.mutationOutcome?.index, .notCommitted)
        XCTAssertEqual(session.mutationOutcome?.failure, .cancelled)
        await f.store.close()
    }

    func testGitMutationFreezePreservesDrainRevisionAndPhysicalOutcome() async throws {
        let f = WindowHarness(), pane = UUID()
        await f.store.syncPanes([pane]); try await open(f.store)
        let scope = try XCTUnwrap(ProjectRepositoryReadScope.request(in: f.store, paneID: pane))
        var owned: GitSessionMutationTestOperation?, reads = 0
        let session = try XCTUnwrap(NativeGitSession(scope: scope, makeMutationOperation: { _, intent, id, generation, _ in
            let operation = GitSessionMutationTestOperation(id: id, generation: generation, selection: scope.selection, intent: intent)
            owned = operation; return operation
        }) { _, id, generation, _ in
            reads += 1
            let op = GitSessionTestOperation(id: id, generation: generation, selection: scope.selection)
            try await op.finishReady(status: Self.previewStatus()); return op
        })
        session.refresh(); await session.waitForRead()
        XCTAssertTrue(session.mutate(selection: session.mutationSelection(rowID: .init(group: .untracked, path: Data("one.txt".utf8)))))
        let operation = try XCTUnwrap(owned)
        await operation.gate.waitUntilEntered()
        let revision = session.readRevision
        session.holdRefresh(true)
        XCTAssertEqual(session.readRevision, revision)
        XCTAssertGreaterThan(operation.cancelCount, 0)
        await operation.finish(index: .publicationUnknown, failure: .unavailable, settled: true)
        await session.waitForMutation()
        XCTAssertEqual(session.mutationOutcome?.index, .publicationUnknown)
        XCTAssertEqual(session.readRevision, revision)
        XCTAssertTrue(session.isSettled)
        XCTAssertNil(session.receipt)
        XCTAssertEqual(reads, 1, "Closing must not start a new read")
        let drained = await session.drain()
        XCTAssertTrue(drained)
        await f.store.close()
    }

    func testGitMutationInvalidationRejectsHeldPeerReadWithoutChangingFrozenRevision() async throws {
        let f = WindowHarness(), peer = WindowHarness(), pane = UUID(), peerPane = UUID()
        await f.store.syncPanes([pane]); try await open(f.store)
        await peer.store.syncPanes([peerPane]); try await open(peer.store)
        let scope = try XCTUnwrap(ProjectRepositoryReadScope.request(in: f.store, paneID: pane))
        let peerScope = try XCTUnwrap(ProjectRepositoryReadScope.request(in: peer.store, paneID: peerPane))
        var mutation: GitSessionMutationTestOperation?, peerRead: GitSessionTestOperation?
        let session = try XCTUnwrap(NativeGitSession(scope: scope, makeMutationOperation: { _, intent, id, generation, _ in
            let operation = GitSessionMutationTestOperation(id: id, generation: generation, selection: scope.selection, intent: intent)
            mutation = operation; return operation
        }) { _, id, generation, _ in
            let op = GitSessionTestOperation(id: id, generation: generation, selection: scope.selection)
            try await op.finishReady(status: Self.previewStatus()); return op
        })
        let entered = GitSessionTestGate<Void>()
        let observer = try XCTUnwrap(NativeGitSession(scope: peerScope) { _, id, generation, _ in
            let op = GitSessionTestOperation(id: id, generation: generation, selection: peerScope.selection)
            peerRead = op; await entered.recordEntry(); return op
        })
        session.refresh(); await session.waitForRead()
        observer.refresh(); await entered.waitUntilEntered()
        let read = try XCTUnwrap(peerRead)
        await read.gate.waitUntilEntered()
        let revision = observer.readRevision
        observer.holdRefresh(true)
        let row = NativeGitChangesPresentation.Row.ID(group: .untracked, path: Data("one.txt".utf8))
        XCTAssertTrue(session.mutate(selection: session.mutationSelection(rowID: row)))
        let operation = try XCTUnwrap(mutation)
        await operation.finish(index: .publicationUnknown, failure: .unavailable, settled: true)
        await session.waitForMutation(); await session.waitForRead()
        XCTAssertEqual(observer.readRevision, revision)
        XCTAssertGreaterThan(read.cancelCount, 0)
        try await read.finishReady(status: Self.previewStatus())
        await observer.waitForRead()
        XCTAssertNil(observer.receipt, "The held pre-mutation observation cannot publish after invalidation")
        XCTAssertTrue(observer.isSettled)
        await f.store.close(); await peer.store.close()
    }

    func testGitMutationLateCleanupRetainsOwnerAndUpdatesSettlementWithoutReplaying() async throws {
        let f = WindowHarness(), pane = UUID()
        await f.store.syncPanes([pane]); try await open(f.store)
        let scope = try XCTUnwrap(ProjectRepositoryReadScope.request(in: f.store, paneID: pane))
        var owned: GitSessionMutationTestOperation?, factories = 0
        let session = try XCTUnwrap(NativeGitSession(scope: scope, makeMutationOperation: { _, intent, id, generation, _ in
            factories += 1
            let operation = GitSessionMutationTestOperation(id: id, generation: generation, selection: scope.selection, intent: intent)
            owned = operation; return operation
        }) { _, id, generation, _ in
            let op = GitSessionTestOperation(id: id, generation: generation, selection: scope.selection)
            try await op.finishReady(status: Self.previewStatus()); return op
        })
        session.refresh(); await session.waitForRead()
        let row = NativeGitChangesPresentation.Row.ID(group: .untracked, path: Data("one.txt".utf8))
        XCTAssertTrue(session.mutate(selection: session.mutationSelection(rowID: row)))
        let operation = try XCTUnwrap(owned)
        await operation.finish(index: .publicationUnknown, failure: .cleanupIncomplete, settled: false)
        await session.waitForMutation()
        XCTAssertTrue(session.isMutating)
        XCTAssertFalse(session.isSettled)
        XCTAssertEqual(session.phase, .cleanupIncomplete)
        XCTAssertEqual(session.mutationOutcome?.index, .publicationUnknown)
        XCTAssertFalse(session.mutate(selection: session.mutationSelection(rowID: row)))
        session.holdRefresh(true)
        operation.markSettled()
        let drained = await session.drain()
        XCTAssertTrue(drained)
        XCTAssertTrue(session.isSettled)
        XCTAssertEqual(session.mutationOutcome?.isSettled, true)
        XCTAssertEqual(session.mutationOutcome?.index, .publicationUnknown)
        XCTAssertEqual(factories, 1)
        await f.store.close()
    }

    func testGitPreviewKeepsStatusAnchorAndCoalescesNewestSelection() async throws {
        let f = WindowHarness(), pane = UUID(), starts = GitSessionTestGate<Void>()
        await f.store.syncPanes([pane]); try await open(f.store)
        let scope = try XCTUnwrap(ProjectRepositoryReadScope.request(in: f.store, paneID: pane))
        var previews: [(GitSessionTestOperation, NativeGitPreviewSelection)] = []
        let session = try XCTUnwrap(NativeGitSession(scope: scope, makePreviewOperation: { _, id, generation, _, anchor in
            let op = GitSessionTestOperation(id: id, generation: generation, selection: scope.selection)
            previews.append((op, anchor)); await starts.recordEntry(); return op
        }) { _, id, generation, _ in
            let op = GitSessionTestOperation(id: id, generation: generation, selection: scope.selection)
            try await op.finishReady(status: Self.previewStatus()); return op
        })
        session.refresh(); await session.waitForRead()
        let status = try XCTUnwrap(session.receipt)
        XCTAssertFalse(session.selectPreview(rowID: .init(group: .untracked, path: Data("foreign".utf8))))
        XCTAssertTrue(session.selectPreview(rowID: .init(group: .untracked, path: Data("one.txt".utf8))))
        await starts.waitUntilEntered(); await previews[0].0.gate.waitUntilEntered()
        for name in ["two.txt", "one.txt", "two.txt"] {
            XCTAssertTrue(session.selectPreview(rowID: .init(group: .untracked, path: Data(name.utf8))))
        }
        XCTAssertEqual(previews.count, 1)
        XCTAssertEqual(session.receipt?.operationID, status.operationID)
        XCTAssertNil(session.preview)
        await previews[0].0.finishPreview(anchor: previews[0].1)
        await starts.waitUntilEntered(count: 2)
        XCTAssertEqual(previews.count, 2)
        XCTAssertEqual(previews[1].1.entry.path.bytes, Data("two.txt".utf8))
        XCTAssertEqual(previews[1].1.statusGeneration, status.generation)
        XCTAssertEqual(previews[1].1.sessionID, session.id)
        XCTAssertEqual(previews[1].1.paneID, pane)
        XCTAssertGreaterThan(previews[0].0.cancelCount, 0)
        XCTAssertNil(session.preview)
        await previews[1].0.finishPreview(anchor: previews[1].1)
        await session.waitForRead()
        XCTAssertEqual(session.preview?.operationID, previews[1].0.operationID)
        XCTAssertEqual(session.previewPhase, .ready)
        XCTAssertEqual(session.receipt?.operationID, status.operationID)
        XCTAssertTrue(session.isSettled)
        await f.store.close()
    }

    func testGitPreviewRefreshSupersedesPendingSelectionAndRejectsOldRows() async throws {
        let f = WindowHarness(), pane = UUID(), started = GitSessionTestGate<Void>()
        await f.store.syncPanes([pane]); try await open(f.store)
        let scope = try XCTUnwrap(ProjectRepositoryReadScope.request(in: f.store, paneID: pane))
        var reads = 0, previews: [(GitSessionTestOperation, NativeGitPreviewSelection)] = []
        let session = try XCTUnwrap(NativeGitSession(scope: scope, makePreviewOperation: { _, id, generation, _, anchor in
            let op = GitSessionTestOperation(id: id, generation: generation, selection: scope.selection)
            previews.append((op, anchor)); await started.recordEntry(); return op
        }) { _, id, generation, _ in
            reads += 1
            let op = GitSessionTestOperation(id: id, generation: generation, selection: scope.selection)
            try await op.finishReady(status: reads == 1 ? Self.previewStatus() : nil); return op
        })
        session.refresh(); await session.waitForRead()
        let first = NativeGitChangesPresentation.Row.ID(group: .untracked, path: Data("one.txt".utf8))
        XCTAssertTrue(session.selectPreview(rowID: first)); await started.waitUntilEntered()
        XCTAssertTrue(session.selectPreview(rowID: .init(group: .untracked, path: Data("two.txt".utf8))))
        session.refresh()
        XCTAssertNil(session.receipt); XCTAssertNil(session.previewSelection)
        XCTAssertFalse(session.selectPreview(rowID: first))
        await previews[0].0.finishPreview(anchor: previews[0].1)
        await session.waitForRead(); await session.waitForRead()
        XCTAssertEqual(reads, 2); XCTAssertEqual(previews.count, 1)
        XCTAssertEqual(session.phase, .ready); XCTAssertNil(session.preview)
        XCTAssertEqual(session.changes?.changedFileCount, 0)
        XCTAssertFalse(session.selectPreview(rowID: first))
        await f.store.close()
    }

    func testGitPreviewLossFreezeAdoptsLateMintAndKeepsCleanupReceiptValid() async throws {
        let f = WindowHarness(), pane = UUID(), mint = GitSessionTestGate<Void>()
        await f.store.syncPanes([pane]); try await open(f.store)
        let scope = try XCTUnwrap(ProjectRepositoryReadScope.request(in: f.store, paneID: pane))
        var owned: (GitSessionTestOperation, NativeGitPreviewSelection)?
        let session = try XCTUnwrap(NativeGitSession(scope: scope, makePreviewOperation: { _, id, generation, _, anchor in
            let op = GitSessionTestOperation(id: id, generation: generation, selection: scope.selection)
            owned = (op, anchor); await mint.wait(); return op
        }) { _, id, generation, _ in
            let op = GitSessionTestOperation(id: id, generation: generation, selection: scope.selection)
            try await op.finishReady(status: Self.previewStatus()); return op
        })
        let store = WorkspaceGitStore()
        XCTAssertTrue(store.read(paneID: pane) { session }); await session.waitForRead()
        let row = NativeGitChangesPresentation.Row.ID(group: .untracked, path: Data("one.txt".utf8))
        XCTAssertTrue(store.selectPreview(paneID: pane, rowID: row)); await mint.waitUntilEntered()
        let captured = store.capture(), hold = UUID()
        XCTAssertTrue(captured.requiresDrain)
        XCTAssertTrue(store.freeze(captured, attemptID: hold))
        XCTAssertTrue(store.matches(captured))
        XCTAssertFalse(store.canSelectPreview(paneID: pane))
        XCTAssertFalse(store.selectPreview(paneID: pane, rowID: row))
        XCTAssertFalse(session.isSettled)
        await mint.complete(())
        let (op, anchor) = try XCTUnwrap(owned)
        await op.gate.waitUntilEntered(); XCTAssertGreaterThan(op.cancelCount, 0)
        await op.finishPreview(anchor: anchor); await session.waitForRead()
        XCTAssertNil(session.preview); XCTAssertEqual(session.previewPhase, .cancelled)
        XCTAssertTrue(store.matches(captured)); XCTAssertTrue(session.isSettled)
        await f.store.close()
    }

    func testGitPreviewRejectsForeignReceiptAndRetainsUnsettledCleanup() async throws {
        let f = WindowHarness(), pane = UUID(), starts = GitSessionTestGate<Void>()
        await f.store.syncPanes([pane]); try await open(f.store)
        let scope = try XCTUnwrap(ProjectRepositoryReadScope.request(in: f.store, paneID: pane))
        var previews: [(GitSessionTestOperation, NativeGitPreviewSelection)] = []
        let session = try XCTUnwrap(NativeGitSession(scope: scope, makePreviewOperation: { _, id, generation, _, anchor in
            let op = GitSessionTestOperation(id: id, generation: generation, selection: scope.selection)
            previews.append((op, anchor)); await starts.recordEntry(); return op
        }) { _, id, generation, _ in
            let op = GitSessionTestOperation(id: id, generation: generation, selection: scope.selection)
            try await op.finishReady(status: Self.previewStatus()); return op
        })
        session.refresh(); await session.waitForRead()
        let row = NativeGitChangesPresentation.Row.ID(group: .untracked, path: Data("one.txt".utf8))
        XCTAssertTrue(session.selectPreview(rowID: row)); await starts.waitUntilEntered()
        await previews[0].0.finishPreview(anchor: previews[0].1, receiptID: UUID()); await session.waitForRead()
        XCTAssertNil(session.preview); XCTAssertEqual(session.previewFailure, .accessRevoked)
        XCTAssertEqual(session.previewPhase, .failed); XCTAssertNotNil(session.receipt)
        XCTAssertTrue(session.selectPreview(rowID: row)); await starts.waitUntilEntered(count: 2)
        await previews[1].0.gate.complete(.cleanupIncomplete(.ownershipUnknown)); await session.waitForRead()
        XCTAssertEqual(session.phase, .cleanupIncomplete); XCTAssertFalse(session.isSettled)
        XCTAssertFalse(session.selectPreview(rowID: row))
        XCTAssertNil(session.preview)
        previews[1].0.markSettled()
        let settled = await session.drain()
        XCTAssertTrue(settled); XCTAssertNil(session.preview)
        XCTAssertNotEqual(session.previewPhase, .ready)
        await f.store.close()
    }

    private static func previewStatus() throws -> GitStatusSnapshot {
        try GitStatusParser.parse(Data("# branch.oid (initial)\0# branch.head main\0? one.txt\0? two.txt\0".utf8))
    }

    func testGitSessionObservationRefreshCannotOverwriteFirstRunOwner() async throws {
        let f = WindowHarness(), pane = UUID(), starts = GitSessionTestGate<Void>()
        await f.store.syncPanes([pane]); try await open(f.store)
        let scope = try XCTUnwrap(ProjectRepositoryReadScope.request(in: f.store, paneID: pane))
        var operations: [GitSessionTestOperation] = []
        let session = try XCTUnwrap(NativeGitSession(scope: scope) { _, id, generation, _ in
            let operation = GitSessionTestOperation(id: id, generation: generation, selection: scope.selection)
            operations.append(operation); await starts.recordEntry()
            return operation
        })
        withObservationTracking { _ = session.isBusy } onChange: {
            MainActor.assumeIsolated { session.refresh() }
        }
        session.refresh(); await starts.waitUntilEntered()
        XCTAssertEqual(operations.count, 1)
        XCTAssertFalse(session.isSettled)
        let first = try XCTUnwrap(operations.first)
        await first.gate.waitUntilEntered()
        XCTAssertGreaterThan(first.cancelCount, 0)
        try await first.finishReady()
        await starts.waitUntilEntered(count: 2)
        XCTAssertEqual(operations.count, 2)
        let second = operations[1]
        await second.gate.waitUntilEntered(); try await second.finishReady()
        await session.waitForRead()
        XCTAssertEqual(session.receipt?.operationID, second.operationID)
        XCTAssertTrue(session.isSettled)
        await f.store.close()
    }

    func testClosingLastGitPaneRetainsOnlyTheRecordedSummaryForItsProject() async throws {
        let f = WindowHarness(), pane = UUID(), starts = GitSessionTestGate<Void>()
        await f.store.syncPanes([pane]); try await open(f.store)
        let scope = try XCTUnwrap(ProjectRepositoryReadScope.request(in: f.store, paneID: pane))
        let store = WorkspaceGitStore()
        var operation: GitSessionTestOperation?
        let session = try XCTUnwrap(NativeGitSession(scope: scope) { _, id, generation, _ in
            let next = GitSessionTestOperation(id: id, generation: generation, selection: scope.selection)
            operation = next
            await starts.recordEntry()
            return next
        })
        XCTAssertTrue(store.read(paneID: pane) { session })
        await starts.waitUntilEntered()
        let started = try XCTUnwrap(operation)
        await started.gate.waitUntilEntered()
        try await started.finishReady()
        await session.waitForRead()
        let recorded = try XCTUnwrap(store.changeSummary(for: scope.selection))

        store.retire(paneIDs: [pane])
        XCTAssertTrue(store.sessions.isEmpty)
        XCTAssertNil(session.receipt)
        XCTAssertEqual(store.changeSummary(for: scope.selection), recorded)
        XCTAssertNil(store.changeSummary(for: nil))
        await f.store.close()
    }

    func testGitStoreRejectsReentrantFreezeAndReadDuringFirstSessionPublication() async throws {
        let f = WindowHarness(), pane = UUID(), starts = GitSessionTestGate<Void>()
        await f.store.syncPanes([pane]); try await open(f.store)
        let scope = try XCTUnwrap(ProjectRepositoryReadScope.request(in: f.store, paneID: pane))
        let store = WorkspaceGitStore()
        var owned: GitSessionTestOperation?
        let session = try XCTUnwrap(NativeGitSession(scope: scope) { _, id, generation, _ in
            let operation = GitSessionTestOperation(id: id, generation: generation, selection: scope.selection)
            owned = operation; await starts.recordEntry()
            return operation
        })
        withObservationTracking { _ = store.sessions } onChange: {
            MainActor.assumeIsolated {
                XCTAssertFalse(store.freeze(store.capture(), attemptID: UUID()))
                XCTAssertFalse(store.read(paneID: pane) { XCTFail("Reentrant factory entered"); return nil })
            }
        }
        XCTAssertTrue(store.read(paneID: pane) { session })
        await starts.waitUntilEntered()
        let operation = try XCTUnwrap(owned)
        await operation.gate.waitUntilEntered(); try await operation.finishReady()
        await session.waitForRead()
        XCTAssertEqual(store.sessions[pane]?.receipt?.operationID, operation.operationID)
        let closed = await store.finishClosedWindow()
        XCTAssertTrue(closed)
        await f.store.close()
    }

    func testGitFirstSessionPublicationCannotOutliveWorkspaceProjectReplacement() async throws {
        let first = WindowHarness(), second = WindowHarness(), pane = UUID()
        await first.store.syncPanes([pane]); try await open(first.store)
        let workspace = WorkspaceStore(); workspace.projects = first.store
        let scope = try XCTUnwrap(ProjectRepositoryReadScope.request(in: first.store, paneID: pane))
        let session = try XCTUnwrap(NativeGitSession(scope: scope) { _, _, _, _ in
            XCTFail("Old project read started after workspace replacement")
            throw ProjectAccessError.staleSelection
        })
        withObservationTracking { _ = workspace.git.sessions } onChange: {
            MainActor.assumeIsolated { workspace.projects = second.store }
        }
        XCTAssertFalse(workspace.git.read(paneID: pane) { session })
        XCTAssertFalse(session.isCurrent)
        XCTAssertTrue(session.isSettled)
        XCTAssertTrue(workspace.projects === second.store)
        await first.store.close(); await second.store.close()
    }

    func testGitSessionDrainKeepsOriginalDeadlineAcrossLateMintAndHeldDrain() async throws {
        let f = WindowHarness(), pane = UUID(), factoryGate = GitSessionTestGate<Void>()
        let heldDrain = GitSessionTestGate<Bool>()
        await f.store.syncPanes([pane]); try await open(f.store)
        let scope = try XCTUnwrap(ProjectRepositoryReadScope.request(in: f.store, paneID: pane))
        var owned: GitSessionTestOperation?
        let session = try XCTUnwrap(NativeGitSession(scope: scope) { _, id, generation, _ in
            let operation = GitSessionTestOperation(id: id, generation: generation, selection: scope.selection,
                                                    heldDrain: heldDrain)
            owned = operation; await factoryGate.wait()
            return operation
        })
        session.refresh(); await factoryGate.waitUntilEntered()
        let started = expectation(description: "Cancellation before late mint")
        withObservationTracking { _ = session.phase } onChange: { started.fulfill() }
        let returned = expectation(description: "Original session cleanup deadline")
        let began = ContinuousClock.now
        let drain = Task { let result = await session.drain(); returned.fulfill(); return result }
        await fulfillment(of: [started], timeout: 5)
        await factoryGate.complete(())
        let operation = try XCTUnwrap(owned)
        await heldDrain.waitUntilEntered()
        await fulfillment(of: [returned], timeout: 6)
        XCTAssertLessThan(began.duration(to: .now), .seconds(6))
        XCTAssertFalse(session.isSettled)
        XCTAssertNil(session.receipt)
        // Always release fixture gates, even if the bounded-return assertion
        // fails, so a regression cannot strand the rest of the test process.
        await operation.gate.waitUntilEntered(); try await operation.finishReady()
        await heldDrain.complete(true)
        let drained = await drain.value
        XCTAssertFalse(drained)
        await session.waitForRead()
        let settled = await session.drain()
        XCTAssertTrue(settled)
        XCTAssertNil(session.receipt)
        await f.store.close()
    }

    func testChangesCanvasRespectsCompositionAndNativeQuitFreeze() throws {
        let workspace = WorkspaceStore()
        workspace.add(.code)
        let pane = try XCTUnwrap(workspace.layout.panes.first { $0.kind == .code }).id
        workspace.nativeCloseIsProtected = { true }
        workspace.nativeCompositionIsClear = { true }
        XCTAssertTrue(workspace.canChangeCodeCanvas(paneID: pane))
        workspace.nativeCompositionIsClear = { false }
        XCTAssertFalse(workspace.canChangeCodeCanvas(paneID: pane))
        workspace.nativeCompositionIsClear = { true }
        let quit = try XCTUnwrap(workspace.prepareForNativeQuit())
        XCTAssertTrue(quit.freeze())
        XCTAssertFalse(workspace.canChangeCodeCanvas(paneID: pane))
        quit.cancel()
        XCTAssertTrue(workspace.canChangeCodeCanvas(paneID: pane))
    }

    func testGitSessionAdoptsLateFactoryAfterScopeRevocationAndRejectsItsReadyReceipt() async throws {
        let f = WindowHarness(), pane = UUID(), factoryGate = GitSessionTestGate<Void>()
        await f.store.syncPanes([pane]); try await open(f.store)
        let scope = try XCTUnwrap(ProjectRepositoryReadScope.request(in: f.store, paneID: pane))
        var owned: GitSessionTestOperation?
        let session = try XCTUnwrap(NativeGitSession(scope: scope) { _, id, generation, _ in
            let operation = GitSessionTestOperation(id: id, generation: generation, selection: scope.selection)
            owned = operation
            await factoryGate.wait()
            return operation
        })
        session.refresh()
        await factoryGate.waitUntilEntered()
        scope.revoke()
        XCTAssertFalse(session.isSettled, "A mint in progress remains an owner")
        await factoryGate.complete(())
        let operation = try XCTUnwrap(owned)
        await operation.gate.waitUntilEntered()
        XCTAssertGreaterThan(operation.cancelCount, 0)
        try await operation.finishReady()
        await session.waitForRead()
        XCTAssertEqual(session.phase, .stale)
        XCTAssertNil(session.receipt)
        XCTAssertTrue(session.isSettled)
        await f.store.close()
    }

    func testGitSessionCoalescesRefreshesAndPublishesOnlyNewestExactReceipt() async throws {
        let f = WindowHarness(), pane = UUID(), starts = GitSessionTestGate<Void>()
        await f.store.syncPanes([pane]); try await open(f.store)
        let scope = try XCTUnwrap(ProjectRepositoryReadScope.request(in: f.store, paneID: pane))
        var operations: [GitSessionTestOperation] = []
        let session = try XCTUnwrap(NativeGitSession(scope: scope) { _, id, generation, _ in
            let operation = GitSessionTestOperation(id: id, generation: generation, selection: scope.selection)
            operations.append(operation)
            await starts.recordEntry()
            return operation
        })
        session.refresh(); await starts.waitUntilEntered()
        let first = try XCTUnwrap(operations.first)
        await first.gate.waitUntilEntered()
        for _ in 0..<10 { session.refresh() }
        XCTAssertEqual(operations.count, 1)
        try await first.finishReady()
        await starts.waitUntilEntered(count: 2)
        XCTAssertEqual(operations.count, 2)
        let second = operations[1]
        await second.gate.waitUntilEntered()
        XCTAssertNil(session.receipt)
        try await second.finishReady()
        await session.waitForRead()
        XCTAssertEqual(session.phase, .ready)
        XCTAssertEqual(session.receipt?.operationID, second.operationID)
        XCTAssertEqual(session.receipt?.generation, session.generation)
        XCTAssertGreaterThan(first.cancelCount, 0)
        scope.revoke(); await f.store.close()
    }

    func testGitSessionRetainsIncompleteCleanupAndNeverUpgradesItToReady() async throws {
        let f = WindowHarness(), pane = UUID(), started = GitSessionTestGate<Void>()
        await f.store.syncPanes([pane]); try await open(f.store)
        let scope = try XCTUnwrap(ProjectRepositoryReadScope.request(in: f.store, paneID: pane))
        var owned: GitSessionTestOperation?
        let session = try XCTUnwrap(NativeGitSession(scope: scope) { _, id, generation, _ in
            let operation = GitSessionTestOperation(id: id, generation: generation, selection: scope.selection)
            owned = operation; await started.recordEntry()
            return operation
        })
        session.refresh()
        await started.waitUntilEntered()
        let operation = try XCTUnwrap(owned)
        await operation.gate.waitUntilEntered()
        await operation.gate.complete(.cleanupIncomplete(.ownershipUnknown))
        await session.waitForRead()
        XCTAssertEqual(session.phase, .cleanupIncomplete)
        XCTAssertFalse(session.isSettled)
        session.refresh()
        XCTAssertNil(session.receipt)
        let failedDrain = await session.drain()
        XCTAssertFalse(failedDrain)
        operation.markSettled()
        let finalDrain = await session.drain()
        XCTAssertTrue(finalDrain)
        XCTAssertTrue(session.isSettled)
        XCTAssertNotEqual(session.phase, .ready)
        XCTAssertNil(session.receipt)
        await f.store.close()
    }

    func testGitSessionDrainBlocksNewRefreshDuringPendingFactory() async throws {
        let f = WindowHarness(), pane = UUID(), factoryGate = GitSessionTestGate<Void>()
        await f.store.syncPanes([pane]); try await open(f.store)
        let scope = try XCTUnwrap(ProjectRepositoryReadScope.request(in: f.store, paneID: pane))
        var owned: GitSessionTestOperation?, starts = 0
        let session = try XCTUnwrap(NativeGitSession(scope: scope) { _, id, generation, _ in
            starts += 1
            let operation = GitSessionTestOperation(id: id, generation: generation, selection: scope.selection)
            owned = operation
            await factoryGate.wait()
            return operation
        })
        session.refresh(); await factoryGate.waitUntilEntered()
        let drainStarted = expectation(description: "Drain closed admission")
        withObservationTracking { _ = session.phase } onChange: { drainStarted.fulfill() }
        let drain = Task { await session.drain() }
        await fulfillment(of: [drainStarted], timeout: 5)
        session.refresh()
        XCTAssertFalse(session.isSettled)
        await factoryGate.complete(())
        let operation = try XCTUnwrap(owned)
        await operation.gate.waitUntilEntered()
        try await operation.finishReady()
        let drained = await drain.value
        XCTAssertTrue(drained)
        XCTAssertEqual(starts, 1)
        XCTAssertNil(session.receipt)
        XCTAssertEqual(session.phase, .cancelled)
        await f.store.close()
    }

    func testGitSessionRejectsWrongReceiptIdentityAndDoesNotDisplayClean() async throws {
        let f = WindowHarness(), pane = UUID(), started = GitSessionTestGate<Void>()
        await f.store.syncPanes([pane]); try await open(f.store)
        let scope = try XCTUnwrap(ProjectRepositoryReadScope.request(in: f.store, paneID: pane))
        var owned: GitSessionTestOperation?
        let session = try XCTUnwrap(NativeGitSession(scope: scope) { _, id, generation, _ in
            let operation = GitSessionTestOperation(id: id, generation: generation, selection: scope.selection)
            owned = operation; await started.recordEntry()
            return operation
        })
        session.refresh(); await started.waitUntilEntered()
        let operation = try XCTUnwrap(owned)
        await operation.gate.waitUntilEntered()
        try await operation.finishReady(receiptID: UUID())
        await session.waitForRead()
        XCTAssertEqual(session.phase, .failed)
        XCTAssertEqual(session.failure, .accessRevoked)
        XCTAssertNil(session.receipt)
        await f.store.close()
    }

    func testRepositoryScopeRequiresAcknowledgedProjectAndExistingPaneWithoutAgentGrant() async throws {
        let f = WindowHarness(), pane = UUID()
        await f.store.syncPanes([pane])
        XCTAssertNil(ProjectRepositoryReadScope.request(in: f.store, paneID: pane))
        var agentGrants = 0
        f.store.agentReadAccessRequested = { _, _, _ in agentGrants += 1 }
        let gate = await f.access.gates.holdNext(.acknowledge)
        try consent(f.store); f.store.confirmConsent()
        await f.access.gates.wait(for: .acknowledge, count: 1)
        XCTAssertNil(ProjectRepositoryReadScope.request(in: f.store, paneID: pane))
        await f.access.gates.resume(gate); await f.store.waitForOpening()
        XCTAssertNil(ProjectRepositoryReadScope.request(in: f.store, paneID: UUID()))
        let scope = try XCTUnwrap(ProjectRepositoryReadScope.request(in: f.store, paneID: pane))
        XCTAssertTrue(scope.isCurrent); XCTAssertEqual(agentGrants, 1)
        let first = try scope.authorizeOperation(), second = try scope.authorizeOperation()
        try first.claimMint(); try second.claimMint()
        XCTAssertThrowsError(try first.claimMint())
        try await second.validateOwner()
        await f.store.close()
        XCTAssertFalse(scope.isCurrent)
    }

    func testRepositoryScopesFollowExactPaneAndNeverReviveAfterRemoval() async throws {
        let f = WindowHarness(), a = UUID(), b = UUID()
        await f.store.syncPanes([a, b]); try await open(f.store)
        let first = try XCTUnwrap(ProjectRepositoryReadScope.request(in: f.store, paneID: a))
        let second = try XCTUnwrap(ProjectRepositoryReadScope.request(in: f.store, paneID: b))
        var cancelled = 0
        XCTAssertTrue(first.onRevocation { cancelled += 1 })
        XCTAssertFalse(first.onRevocation { cancelled += 100 }, "A second owner must not replace cancellation")
        await f.store.syncPanes([b, a])
        XCTAssertTrue(first.isCurrent); XCTAssertTrue(second.isCurrent)
        await f.store.syncPanes([b])
        XCTAssertFalse(first.isCurrent); XCTAssertTrue(second.isCurrent); XCTAssertEqual(cancelled, 1)
        await f.store.syncPanes([a, b])
        XCTAssertFalse(first.isCurrent)
        XCTAssertNotNil(ProjectRepositoryReadScope.request(in: f.store, paneID: a))
        first.revoke(); XCTAssertEqual(cancelled, 1)
        await f.store.close()
    }

    func testLocalWorkerReadScopeNeedsNoExplorerAndRevokesWhenWorkerPaneCloses() async throws {
        let f = WindowHarness(), codePane = UUID(), workerPane = UUID()
        await f.store.syncPanes([codePane])
        f.store.syncLocalWorkerPanes([workerPane])
        try await open(f.store)

        let code = try XCTUnwrap(ProjectRepositoryReadScope.request(in: f.store, paneID: codePane))
        let worker = try XCTUnwrap(ProjectRepositoryReadScope.request(in: f.store, paneID: workerPane))
        XCTAssertTrue(code.isCurrent)
        XCTAssertTrue(worker.isCurrent)
        XCTAssertNil(f.store.trees[workerPane], "Local Worker must not create a hidden Explorer tree")

        var workerRevocations = 0
        XCTAssertTrue(worker.onRevocation { workerRevocations += 1 })
        f.store.syncLocalWorkerPanes([])
        XCTAssertFalse(worker.isCurrent)
        XCTAssertEqual(workerRevocations, 1)
        XCTAssertTrue(code.isCurrent, "Closing a worker pane cannot revoke a visible code-pane scope")

        f.store.syncLocalWorkerPanes([workerPane])
        XCTAssertFalse(worker.isCurrent, "A closed worker scope never revives")
        XCTAssertNotNil(ProjectRepositoryReadScope.request(in: f.store, paneID: workerPane))
        await f.store.close()
    }

    func testLocalWorkerRuntimeSourceIsFreshActionAuthorityAndRevokesWithPaneAndProject() async throws {
        let f = WindowHarness(), codePane = UUID(), workerPane = UUID()
        await f.store.syncPanes([codePane])
        f.store.syncLocalWorkerPanes([workerPane])
        try await open(f.store)

        do {
            _ = try await f.store.makeLocalWorkerRuntimeSource(paneID: codePane)
            XCTFail("A visible code pane cannot substitute for a Local Worker action pane")
        } catch {}

        let first = try await f.store.makeLocalWorkerRuntimeSource(paneID: workerPane)
        XCTAssertNil(f.store.trees[workerPane], "Runtime authority must not create a hidden Explorer tree")
        let firstLease = try XCTUnwrap(first.lease as? WindowRepositoryReadLease)
        var firstRevocations = 0
        XCTAssertTrue(first.scope.onRevocation { firstRevocations += 1 })

        let second = try await f.store.makeLocalWorkerRuntimeSource(paneID: workerPane)
        let secondLease = try XCTUnwrap(second.lease as? WindowRepositoryReadLease)
        XCTAssertFalse(first === second)
        XCTAssertNotEqual(first.scope.id, second.scope.id)
        XCTAssertNotEqual(firstLease.id, secondLease.id)
        XCTAssertFalse(first.scope.isCurrent, "Every Start/Resume action supersedes prior pane authority")
        XCTAssertEqual(firstRevocations, 1)
        XCTAssertTrue(second.scope.isCurrent)

        var secondRevocations = 0
        XCTAssertTrue(second.scope.onRevocation { secondRevocations += 1 })
        f.store.syncLocalWorkerPanes([])
        XCTAssertFalse(second.scope.isCurrent)
        XCTAssertEqual(secondRevocations, 1)
        XCTAssertEqual(firstRevocations, 1)

        do {
            _ = try await f.store.makeLocalWorkerRuntimeSource(paneID: workerPane)
            XCTFail("A closed Local Worker pane cannot mint runtime authority")
        } catch {}

        f.store.syncLocalWorkerPanes([workerPane])
        let projectBound = try await f.store.makeLocalWorkerRuntimeSource(paneID: workerPane)
        var projectRevocations = 0
        XCTAssertTrue(projectBound.scope.onRevocation { projectRevocations += 1 })
        let request = try XCTUnwrap(f.store.chooseFolder())
        XCTAssertFalse(projectBound.scope.isCurrent)
        XCTAssertEqual(projectRevocations, 1)
        f.store.pickerCancelled(request: request)
        XCTAssertFalse(projectBound.scope.isCurrent, "Project-bound runtime authority never revives")
        await f.store.close()
    }

    func testOwnerFolderChooserAndCancelPreserveCurrentProjectAndLiveGitScope() async throws {
        let fixture = WindowHarness(), workspace = WorkspaceStore()
        let store = fixture.store
        workspace.projects = store
        workspace.nativeCloseIsProtected = { true }
        workspace.nativeCompositionIsClear = { true }
        workspace.requestPreset(.chatCode)
        let chat = try XCTUnwrap(workspace.layout.panes.first { $0.kind == .chat })
        let code = try XCTUnwrap(workspace.layout.panes.first { $0.kind == .code })
        await store.syncPanes([code.id])
        try await open(store, remember: true)
        workspace.focus(chat.id)
        let original = try XCTUnwrap(store.selection)
        let originalProject = try XCTUnwrap(workspace.selectedChatProject)
        let layout = workspace.layout
        let destination = workspace.destination
        let scope = try XCTUnwrap(ProjectRepositoryReadScope.request(in: store, paneID: code.id))
        let authorization = try scope.authorizeOperation()
        var revoked = 0
        scope.onRevocation { revoked += 1 }

        workspace.openProject()
        let request = try XCTUnwrap(store.requestID)
        XCTAssertTrue(store.isChoosingFolder)
        XCTAssertEqual(store.selection, original)
        XCTAssertEqual(store.phase, .idle, "The existing project must remain available behind the chooser")
        XCTAssertEqual(workspace.selectedChatProject, originalProject)
        XCTAssertEqual(workspace.layout, layout)
        XCTAssertEqual(workspace.destination, destination)
        XCTAssertTrue(scope.isCurrent)
        XCTAssertEqual(revoked, 0)

        // AppKit clears the presentation binding before the cancel callback.
        store.isChoosingFolder = false
        store.pickerCancelled(request: request)
        XCTAssertNil(store.requestID)
        XCTAssertEqual(store.selection, original)
        XCTAssertEqual(workspace.selectedChatProject, originalProject)
        XCTAssertEqual(workspace.layout, layout)
        XCTAssertEqual(workspace.destination, destination)
        XCTAssertEqual(revoked, 0)
        XCTAssertTrue(scope.isCurrent, "Cancel must keep the same Git scope, not mint a replacement")
        do { try await authorization.validateOwner() }
        catch { XCTFail("The already-admitted Git read could not continue: \(error)") }
        let preparations = await fixture.access.prepareCalls()
        XCTAssertEqual(preparations.count, 1)
        await store.close()
    }

    func testSyntheticResultFromOwnerChooserStillNeedsConsentWithoutReplacingTheProject() async throws {
        let fixture = WindowHarness(), workspace = WorkspaceStore()
        let store = fixture.store
        workspace.projects = store
        workspace.nativeCloseIsProtected = { true }
        workspace.nativeCompositionIsClear = { true }
        workspace.requestPreset(.chatCode)
        let pane = try XCTUnwrap(workspace.layout.panes.first { $0.kind == .code })
        await store.syncPanes([pane.id])
        try await open(store, remember: true)
        let original = try XCTUnwrap(store.selection)
        let scope = try XCTUnwrap(ProjectRepositoryReadScope.request(in: store, paneID: pane.id))
        workspace.openProject()
        let request = try XCTUnwrap(store.requestID)
        store.isChoosingFolder = false
        store.pickerCompleted(.success([pickerURL]), request: request)
        XCTAssertTrue(store.isShowingConsent)
        XCTAssertEqual(store.selection, original)
        XCTAssertTrue(scope.isCurrent)
        store.pickerCancelled(request: request)
        XCTAssertTrue(store.isShowingConsent, "A late importer Cancel does not dismiss a separate confirmation")
        store.cancelConsent()
        store.pickerCompleted(.success([pickerURL]), request: request)
        XCTAssertFalse(store.isShowingConsent)
        XCTAssertEqual(store.selection, original)
        XCTAssertTrue(scope.isCurrent)
        let preparations = await fixture.access.prepareCalls()
        XCTAssertEqual(preparations.count, 1)
        await store.close()
    }

    func testOwnerChoiceChangesTheProjectOnceAndReturnsToTheInitiatingCodePane() async throws {
        let fixture = WindowHarness(), workspace = WorkspaceStore()
        let store = fixture.store
        workspace.projects = store
        workspace.nativeCloseIsProtected = { true }
        workspace.nativeCompositionIsClear = { true }
        workspace.requestPreset(.chatCode)
        workspace.add(.code)
        let code = workspace.layout.panes.filter { $0.kind == .code }
        XCTAssertEqual(code.count, 2)
        let originalPane = try XCTUnwrap(code.first)
        let initiatingPane = try XCTUnwrap(code.last)
        await store.syncPanes(code.map(\.id))
        try await open(store, remember: true)
        let original = try XCTUnwrap(store.selection)
        let scope = try XCTUnwrap(ProjectRepositoryReadScope.request(in: store, paneID: originalPane.id))
        var revoked = 0
        scope.onRevocation { revoked += 1 }

        workspace.focus(initiatingPane.id)
        workspace.openProject()
        let request = try XCTUnwrap(store.requestID)
        XCTAssertEqual(revoked, 0)
        workspace.focus(originalPane.id)
        let newFolder = URL(fileURLWithPath: "/synthetic/replacement-folder", isDirectory: true)
        store.userPickerCompleted(.success([newFolder]), request: request)
        store.userPickerCompleted(.success([newFolder]), request: request)
        await store.waitForOpening()

        XCTAssertEqual(store.selection?.requestID, request)
        XCTAssertNotEqual(store.selection, original)
        XCTAssertEqual(workspace.layout.focusedPaneID, initiatingPane.id)
        XCTAssertEqual(revoked, 1)
        XCTAssertFalse(scope.isCurrent)
        let preparations = await fixture.access.prepareCalls()
        XCTAssertEqual(preparations.count, 2)
        await store.close()
    }

    func testRavenStaysOnCancelAndRevealsTheExactCodePaneAfterChoosing() async throws {
        let fixture = WindowHarness(), workspace = WorkspaceStore()
        let store = fixture.store
        workspace.projects = store
        workspace.nativeCloseIsProtected = { true }
        workspace.nativeCompositionIsClear = { true }
        workspace.requestPreset(.chatCode)
        workspace.add(.code)
        let panes = workspace.layout.panes.filter { $0.kind == .code }
        XCTAssertEqual(panes.count, 2)
        let second = try XCTUnwrap(panes.last)
        await store.syncPanes(panes.map(\.id))
        try await open(store, remember: true)
        let original = try XCTUnwrap(store.selection)
        workspace.focus(second.id)
        workspace.selectRaven()
        XCTAssertTrue(workspace.isRavenSelected)

        workspace.openProject()
        var request = try XCTUnwrap(store.requestID)
        XCTAssertTrue(workspace.isRavenSelected, "Opening the picker leaves Raven alone")
        store.pickerCancelled(request: request)
        XCTAssertTrue(workspace.isRavenSelected, "Cancel keeps the destination the owner started from")
        XCTAssertEqual(store.selection, original)

        workspace.openProject()
        request = try XCTUnwrap(store.requestID)
        store.userPickerCompleted(.success([URL(fileURLWithPath: "/synthetic/project-2", isDirectory: true)]),
            request: request)
        await store.waitForOpening()
        XCTAssertEqual(store.selection?.requestID, request)
        XCTAssertNotEqual(store.selection, original)
        XCTAssertFalse(workspace.isRavenSelected, "The completed Open Project reveals the workspace")
        XCTAssertEqual(workspace.destination, .code)
        XCTAssertEqual(workspace.layout.focusedPaneID, second.id)
        await store.close()
    }

    func testStaleFolderRemovalConfirmationCancelsOnlyItsOriginalWorkspace() async throws {
        let first = WindowHarness(), second = WindowHarness()
        let workspaceA = WorkspaceStore(), workspaceB = WorkspaceStore()
        workspaceA.projects = first.store
        workspaceB.projects = second.store
        try await open(first.store, remember: true)
        try await open(second.store, remember: true)
        let savedA = first.store.remembered
        let savedB = second.store.remembered
        workspaceA.requestProjectForget(try XCTUnwrap(savedA.first))
        workspaceB.requestProjectForget(try XCTUnwrap(savedB.first))
        let oldIntent = try XCTUnwrap(workspaceA.pendingProjectForget)
        let otherIntent = try XCTUnwrap(workspaceB.pendingProjectForget)
        let router = NativeSettingsWorkspaceRouter()

        XCTAssertNil(router.folderAccessWorkspace, "The originating workspace is no longer eligible")
        XCTAssertFalse(router.confirmFolderRemovalFromSettings(oldIntent.id, for: workspaceA))
        XCTAssertNil(workspaceA.pendingProjectForget, "A stale Settings callback must cancel the old confirmation")
        XCTAssertFalse(workspaceA.isConfirmingProjectForget)
        XCTAssertEqual(workspaceB.pendingProjectForget?.id, otherIntent.id)
        XCTAssertTrue(workspaceB.isConfirmingProjectForget)
        XCTAssertEqual(first.store.remembered, savedA, "No folder permission was removed")
        XCTAssertEqual(second.store.remembered, savedB)
        await first.store.close()
        await second.store.close()
    }

    func testSettingsCancelsItsFolderRemovalWhenAnotherWorkspaceBecomesKey() async throws {
        if try await runHostedAppKitEvidenceChildIfNeeded(self, method: #function) { return }
        XCTAssertTrue(sidebarCleanupActivateHostedApp())
        let first = WindowHarness(), second = WindowHarness()
        let workspaceA = WorkspaceStore(), workspaceB = WorkspaceStore()
        workspaceA.projects = first.store
        workspaceB.projects = second.store
        try await open(first.store, remember: true)
        try await open(second.store, remember: true)
        let grantsA = first.store.remembered
        let grantsB = second.store.remembered
        let router = NativeSettingsWorkspaceRouter()
        let bounds = NSRect(x: 0, y: 0, width: 240, height: 160)
        let firstWindow = NSWindow(contentRect: bounds, styleMask: [.titled], backing: .buffered, defer: false)
        let secondWindow = NSWindow(contentRect: bounds, styleMask: [.titled], backing: .buffered, defer: false)
        let settingsWindow = NSWindow(contentRect: bounds, styleMask: [.titled], backing: .buffered, defer: false)
        let windows = [firstWindow, secondWindow, settingsWindow]
        for window in windows { window.isReleasedWhenClosed = false }
        defer {
            router.unregister(workspace: workspaceA)
            router.unregister(workspace: workspaceB)
            for window in windows { window.close() }
        }
        router.register(window: firstWindow, workspace: workspaceA)
        router.register(window: secondWindow, workspace: workspaceB)
        firstWindow.makeKeyAndOrderFront(nil)
        NotificationCenter.default.post(name: NSWindow.didBecomeKeyNotification, object: firstWindow)
        settingsWindow.makeKeyAndOrderFront(nil)
        XCTAssertTrue(router.folderAccessWorkspace === workspaceA)
        XCTAssertTrue(router.removeFolderFromSettings(try XCTUnwrap(grantsA.first), for: workspaceA))
        let oldIntent = try XCTUnwrap(workspaceA.pendingProjectForget)

        secondWindow.makeKeyAndOrderFront(nil)
        NotificationCenter.default.post(name: NSWindow.didBecomeKeyNotification, object: secondWindow)
        settingsWindow.makeKeyAndOrderFront(nil)
        XCTAssertTrue(router.folderAccessWorkspace === workspaceB)
        XCTAssertNil(workspaceA.pendingProjectForget)
        XCTAssertFalse(workspaceA.isConfirmingProjectForget)
        XCTAssertTrue(router.folderRemovalWasCancelled)
        XCTAssertFalse(router.confirmFolderRemovalFromSettings(oldIntent.id, for: workspaceA))
        XCTAssertEqual(first.store.remembered, grantsA)
        XCTAssertEqual(second.store.remembered, grantsB)
        await first.store.close()
        await second.store.close()
    }

    func testRepositoryScopeCannotReviveAfterCancelledProjectPicker() async throws {
        let f = WindowHarness(), pane = UUID()
        await f.store.syncPanes([pane]); try await open(f.store)
        let scope = try XCTUnwrap(ProjectRepositoryReadScope.request(in: f.store, paneID: pane))
        let authorization = try scope.authorizeOperation()
        var cancelled = 0; scope.onRevocation { cancelled += 1 }
        let request = try XCTUnwrap(f.store.chooseFolder())
        XCTAssertEqual(cancelled, 1); XCTAssertFalse(scope.isCurrent)
        f.store.pickerCancelled(request: request)
        XCTAssertEqual(f.store.phase, .idle); XCTAssertFalse(scope.isCurrent)
        do { try await authorization.validateOwner(); XCTFail("Cancelled scope revived") } catch {}
        XCTAssertNotNil(ProjectRepositoryReadScope.request(in: f.store, paneID: pane))
        await f.store.close()
    }

    func testRepositoryScopeReplacementRejectsReentrantMintAndPreservesSibling() async throws {
        let f = WindowHarness(), a = UUID(), b = UUID()
        await f.store.syncPanes([a, b]); try await open(f.store)
        let first = try XCTUnwrap(ProjectRepositoryReadScope.request(in: f.store, paneID: a))
        let sibling = try XCTUnwrap(ProjectRepositoryReadScope.request(in: f.store, paneID: b))
        var reentrant: ProjectRepositoryReadScope?
        first.onRevocation { reentrant = ProjectRepositoryReadScope.request(in: f.store, paneID: a) }
        let replacement = try XCTUnwrap(ProjectRepositoryReadScope.request(in: f.store, paneID: a))
        XCTAssertNil(reentrant); XCTAssertFalse(first.isCurrent)
        XCTAssertTrue(replacement.isCurrent); XCTAssertTrue(sibling.isCurrent)
        await f.store.close()
    }

    func testRepositoryScopeRegistrationCannotCrossReentrantPickerCancellation() async throws {
        let f = WindowHarness(), pane = UUID()
        await f.store.syncPanes([pane]); try await open(f.store)
        let originalSelection = f.store.selection
        let first = try XCTUnwrap(ProjectRepositoryReadScope.request(in: f.store, paneID: pane))
        first.onRevocation {
            guard let request = f.store.chooseFolder() else { return XCTFail("Fixture picker did not start") }
            f.store.pickerCancelled(request: request)
        }
        XCTAssertNil(ProjectRepositoryReadScope.request(in: f.store, paneID: pane))
        XCTAssertEqual(f.store.phase, .idle); XCTAssertEqual(f.store.selection, originalSelection)
        XCTAssertFalse(first.isCurrent)
        XCTAssertNotNil(ProjectRepositoryReadScope.request(in: f.store, paneID: pane), "A later explicit action can authorize anew")
        await f.store.close()
    }

    func testRepositoryScopeRegistrationRechecksNewRecoveryConfirmation() async throws {
        let f = WindowHarness(), pane = UUID(), confirmation = UUID()
        await f.store.syncPanes([pane]); try await open(f.store)
        let first = try XCTUnwrap(ProjectRepositoryReadScope.request(in: f.store, paneID: pane))
        first.onRevocation { XCTAssertTrue(f.store.holdProfileRecoveryConfirmation(confirmation)) }
        XCTAssertNil(ProjectRepositoryReadScope.request(in: f.store, paneID: pane))
        XCTAssertTrue(f.store.isConfirmingProfileRecovery); XCTAssertFalse(first.isCurrent)
        f.store.releaseProfileRecoveryConfirmation(confirmation)
        XCTAssertNotNil(ProjectRepositoryReadScope.request(in: f.store, paneID: pane))
        await f.store.close()
    }

    func testRepositoryScopeRevokesAtSynchronousCloseQuitAndProfileBoundaries() async throws {
        for boundary in 0..<3 {
            let f = WindowHarness(), pane = UUID()
            await f.store.syncPanes([pane]); try await open(f.store)
            let scope = try XCTUnwrap(ProjectRepositoryReadScope.request(in: f.store, paneID: pane))
            var cancelled = 0; scope.onRevocation { cancelled += 1 }
            switch boundary {
            case 0: f.store.prepareForWindowClose()
            case 1: XCTAssertTrue(f.store.beginQuitHold(UUID()))
            default: f.store.beginProfileRecovery(recoveryID: UUID())
            }
            XCTAssertEqual(cancelled, 1); XCTAssertFalse(scope.isCurrent)
            XCTAssertNil(ProjectRepositoryReadScope.request(in: f.store, paneID: pane))
            await f.store.close()
        }
    }

    func testReleasedRepositoryScopeCannotAuthorizeRetainedOperation() async throws {
        let f = WindowHarness(), pane = UUID()
        await f.store.syncPanes([pane]); try await open(f.store)
        var scope = try XCTUnwrap(ProjectRepositoryReadScope.request(in: f.store, paneID: pane)) as ProjectRepositoryReadScope?
        let authorization = try XCTUnwrap(scope).authorizeOperation()
        weak var released = scope
        scope = nil
        XCTAssertNil(released)
        do { try await authorization.validateOwner(); XCTFail("Metadata recreated released authority") } catch {}
        await f.store.close()
    }

    func testRetainedRepositoryAuthorizationKeepsScopeAliveButRevocationStillWins() async throws {
        let f = WindowHarness(), pane = UUID()
        await f.store.syncPanes([pane]); try await open(f.store)
        var scope = try XCTUnwrap(ProjectRepositoryReadScope.request(in: f.store, paneID: pane)) as ProjectRepositoryReadScope?
        var authorization: ProjectRepositoryReadAuthorization? = try XCTUnwrap(scope).authorizeRetainedOperation()
        weak var retainedScope = scope
        scope = nil

        XCTAssertNotNil(retainedScope)
        try await XCTUnwrap(authorization).validateOwner()

        await f.store.syncPanes([])
        XCTAssertFalse(try XCTUnwrap(retainedScope).isCurrent)
        do {
            try await XCTUnwrap(authorization).validateOwner()
            XCTFail("Expected pane removal to revoke the retained authorization")
        } catch {}

        authorization = nil
        XCTAssertNil(retainedScope)
        await f.store.close()
    }

    func testLanguageServiceScopeRequiresAcknowledgedIdleProjectAndSurvivesPaneChanges() async throws {
        let f = WindowHarness(), firstPane = UUID(), secondPane = UUID()
        await f.store.syncPanes([firstPane])
        XCTAssertNil(ProjectLanguageServiceReadScope.request(in: f.store))
        let gate = await f.access.gates.holdNext(.acknowledge)
        try consent(f.store); f.store.confirmConsent()
        await f.access.gates.wait(for: .acknowledge, count: 1)
        XCTAssertNil(ProjectLanguageServiceReadScope.request(in: f.store))
        await f.access.gates.resume(gate); await f.store.waitForOpening()
        let scope = try XCTUnwrap(ProjectLanguageServiceReadScope.request(in: f.store))
        XCTAssertTrue(scope.isCurrent); XCTAssertEqual(scope.selection, f.store.selection)
        await f.store.syncPanes([secondPane])
        XCTAssertTrue(scope.isCurrent, "Pane changes must not revoke window-wide language-service authority")
        let first = try scope.authorizeSession(), second = try scope.authorizeSession()
        try first.claimMint(); try second.claimMint()
        XCTAssertThrowsError(try first.claimMint())
        try await second.validateOwner()
        await f.store.close()
    }

    func testLanguageServiceScopeCannotReviveAfterCancelledProjectPicker() async throws {
        let f = WindowHarness()
        try await open(f.store)
        let scope = try XCTUnwrap(ProjectLanguageServiceReadScope.request(in: f.store))
        let authorization = try scope.authorizeSession()
        var revoked = 0; XCTAssertTrue(scope.onRevocation { revoked += 1 })
        let request = try XCTUnwrap(f.store.chooseFolder())
        XCTAssertEqual(revoked, 1); XCTAssertFalse(scope.isCurrent)
        f.store.pickerCancelled(request: request)
        XCTAssertEqual(f.store.phase, .idle); XCTAssertFalse(scope.isCurrent)
        do { try await authorization.validateOwner(); XCTFail("Cancelled scope revived") } catch {}
        XCTAssertNotNil(ProjectLanguageServiceReadScope.request(in: f.store))
        await f.store.close()
    }

    func testLanguageServiceScopeReplacementRejectsReentrantCreation() async throws {
        let f = WindowHarness()
        try await open(f.store)
        let first = try XCTUnwrap(ProjectLanguageServiceReadScope.request(in: f.store))
        var reentrant: ProjectLanguageServiceReadScope?
        XCTAssertTrue(first.onRevocation { reentrant = ProjectLanguageServiceReadScope.request(in: f.store) })
        let replacement = try XCTUnwrap(ProjectLanguageServiceReadScope.request(in: f.store))
        XCTAssertNil(reentrant)
        XCTAssertFalse(first.isCurrent); XCTAssertTrue(replacement.isCurrent)
        await f.store.close()
    }

    func testLanguageServiceScopeRegistrationCannotCrossReentrantPickerCancellation() async throws {
        let f = WindowHarness()
        try await open(f.store)
        let originalSelection = f.store.selection
        let first = try XCTUnwrap(ProjectLanguageServiceReadScope.request(in: f.store))
        XCTAssertTrue(first.onRevocation {
            guard let request = f.store.chooseFolder() else { return XCTFail("Fixture picker did not start") }
            f.store.pickerCancelled(request: request)
        })
        XCTAssertNil(ProjectLanguageServiceReadScope.request(in: f.store))
        XCTAssertEqual(f.store.phase, .idle); XCTAssertEqual(f.store.selection, originalSelection)
        XCTAssertFalse(first.isCurrent)
        XCTAssertNotNil(ProjectLanguageServiceReadScope.request(in: f.store), "A later explicit action can authorize anew")
        await f.store.close()
    }

    func testLanguageServiceScopeRevokesAtSynchronousCloseQuitAndProfileBoundaries() async throws {
        for boundary in 0..<3 {
            let f = WindowHarness()
            try await open(f.store)
            let scope = try XCTUnwrap(ProjectLanguageServiceReadScope.request(in: f.store))
            var revoked = 0; XCTAssertTrue(scope.onRevocation { revoked += 1 })
            switch boundary {
            case 0: f.store.prepareForWindowClose()
            case 1: XCTAssertTrue(f.store.beginQuitHold(UUID()))
            default: f.store.beginProfileRecovery(recoveryID: UUID())
            }
            XCTAssertEqual(revoked, 1); XCTAssertFalse(scope.isCurrent)
            XCTAssertNil(ProjectLanguageServiceReadScope.request(in: f.store))
            scope.revoke(); XCTAssertEqual(revoked, 1)
            await f.store.close()
        }
    }

    func testLanguageServiceScopeWindowCloseCallsRevocationHandlerOnce() async throws {
        let f = WindowHarness()
        try await open(f.store)
        let scope = try XCTUnwrap(ProjectLanguageServiceReadScope.request(in: f.store))
        var revoked = 0
        XCTAssertTrue(scope.onRevocation { revoked += 1 })
        XCTAssertFalse(scope.onRevocation { revoked += 100 })
        f.store.prepareForWindowClose()
        f.store.prepareForWindowClose()
        scope.revoke()
        XCTAssertEqual(revoked, 1)
        XCTAssertFalse(scope.isCurrent)
        await f.store.close()
    }

    func testTerminalStartRequiresAcknowledgedFolderAndQuitRegistrationAndRechecksQueuedAction() async throws {
        let f = WindowHarness()
        var attempts = 0
        let terminals = WorkspaceTerminalStore(resolveHelper: {
            attempts += 1
            throw BundledTerminalHelperLocator.Failure.invalidSignature
        })
        let workspace = WorkspaceStore(terminals: terminals)
        workspace.projects = f.store
        workspace.nativeCloseIsProtected = { true }
        workspace.add(.terminal)
        let pane = try XCTUnwrap(workspace.layout.panes.first { $0.kind == .terminal }).id
        XCTAssertFalse(workspace.canStartTerminal(paneID: pane))
        try consent(f.store); f.store.confirmConsent()
        await f.store.waitForOpening()
        XCTAssertEqual(workspace.terminalStartDirectory, pickerURL)
        XCTAssertFalse(workspace.canStartTerminal(paneID: pane), "Folder alone cannot bypass native quit registration")
        workspace.setTerminalQuitRegistration(UUID(), windowID: UUID())
        XCTAssertFalse(workspace.canStartTerminal(paneID: pane))
        workspace.setTerminalQuitRegistration(UUID(), windowID: f.store.windowID)
        XCTAssertTrue(workspace.canStartTerminal(paneID: pane))
        workspace.startTerminal(paneID: pane)
        workspace.startTerminal(paneID: pane)
        await workspace.waitForTerminalAction(paneID: pane)
        XCTAssertEqual(attempts, 1)
        XCTAssertTrue(workspace.canStartTerminal(paneID: pane), "Failure before creating an owner remains retryable")
        workspace.startTerminal(paneID: pane)
        workspace.clearSelectedChatProject()
        await workspace.waitForTerminalAction(paneID: pane)
        XCTAssertEqual(attempts, 1, "A queued start must recheck project admission")
        XCTAssertFalse(workspace.canStartTerminal(paneID: pane))
        await f.store.close()
    }

    func testExplicitlyOpeningTerminalStartsOnceUnderTheExistingGrant() async throws {
        let f = WindowHarness()
        var attempts = 0
        let workspace = WorkspaceStore(terminals: WorkspaceTerminalStore(resolveHelper: {
            attempts += 1
            throw BundledTerminalHelperLocator.Failure.invalidSignature
        }))
        workspace.projects = f.store
        workspace.nativeCloseIsProtected = { true }
        try consent(f.store); f.store.confirmConsent()
        await f.store.waitForOpening()
        workspace.setTerminalQuitRegistration(UUID(), windowID: f.store.windowID)
        workspace.add(.terminal)
        let pane = try XCTUnwrap(workspace.layout.panes.first { $0.kind == .terminal }).id
        await workspace.waitForTerminalAction(paneID: pane)
        XCTAssertEqual(attempts, 1)
        workspace.focus(pane)
        await workspace.waitForTerminalAction(paneID: pane)
        XCTAssertEqual(attempts, 1, "Focusing a saved or stopped terminal does not start it")
        await f.store.close()
    }

    func testQueuedTerminalStartCannotOutlivePaneOrWindowRegistration() async throws {
        let f = WindowHarness()
        var attempts = 0
        let workspace = WorkspaceStore(terminals: WorkspaceTerminalStore(resolveHelper: {
            attempts += 1
            throw BundledTerminalHelperLocator.Failure.invalidSignature
        }))
        workspace.projects = f.store; workspace.nativeCloseIsProtected = { true }
        try consent(f.store); f.store.confirmConsent()
        await f.store.waitForOpening()
        workspace.setTerminalQuitRegistration(UUID(), windowID: f.store.windowID)
        workspace.add(.terminal)
        let pane = try XCTUnwrap(workspace.layout.panes.first { $0.kind == .terminal }).id
        workspace.startTerminal(paneID: pane)
        workspace.requestClose(pane)
        await workspace.waitForTerminalAction(paneID: pane)
        XCTAssertEqual(attempts, 0)
        workspace.add(.terminal)
        let next = try XCTUnwrap(workspace.layout.panes.first { $0.kind == .terminal }).id
        workspace.startTerminal(paneID: next)
        workspace.setTerminalQuitRegistration(nil, windowID: f.store.windowID)
        await workspace.waitForTerminalAction(paneID: next)
        XCTAssertEqual(attempts, 0)
        await f.store.close()
    }

    func testOpenProjectRequestsWorkingAccessOnlyAfterAcknowledgedSelection() async throws {
        let f = WindowHarness(), store = f.store
        var opened = 0, grants = 0
        store.projectOpened = { url, selected in
            XCTAssertEqual(url, self.pickerURL); XCTAssertEqual(store.selection, selected)
            XCTAssertEqual(store.phase, .idle); opened += 1
        }
        var retainedCurrent: (@MainActor () -> Bool)?
        store.agentReadAccessRequested = { url, selected, current in
            XCTAssertEqual(url, self.pickerURL); XCTAssertEqual(store.selection, selected)
            XCTAssertTrue(current()); grants += 1; retainedCurrent = current
        }
        let gate = await f.access.gates.holdNext(.acknowledge)
        try consent(store); store.confirmConsent()
        await f.access.gates.wait(for: .acknowledge, count: 1)
        XCTAssertEqual(grants, 0); XCTAssertEqual(opened, 0)
        await f.access.gates.resume(gate); await store.waitForOpening()
        XCTAssertEqual(grants, 1); XCTAssertEqual(opened, 1)
        XCTAssertTrue(try XCTUnwrap(retainedCurrent)())
        try consent(store)
        XCTAssertFalse(try XCTUnwrap(retainedCurrent)())
        store.confirmConsent(); await store.waitForOpening()
        XCTAssertEqual(grants, 2); XCTAssertEqual(opened, 2)
        await store.close()
        XCTAssertFalse(try XCTUnwrap(retainedCurrent)())
    }

    func testCloseDrainsRememberedAgentReadPromotionAndBlocksFolderSwitching() async throws {
        let f = WindowHarness(), store = f.store
        try consent(store)
        store.confirmConsent()
        await store.waitForOpening()
        let selected = try XCTUnwrap(store.selection)
        let hold = await f.access.gates.holdNext(.rememberAgentReading)
        let promoting = Task { @MainActor in
            await store.rememberAgentReading(pickerURL: self.pickerURL, for: selected)
        }
        await f.access.gates.wait(for: .rememberAgentReading, count: 1)
        XCTAssertFalse(store.canChooseFolder)

        let closeReturnedEarly = expectation(description: "Close waits for consent promotion cleanup")
        closeReturnedEarly.isInverted = true
        let closing = Task { @MainActor in
            let outcome = await store.close()
            closeReturnedEarly.fulfill()
            return outcome
        }
        await f.access.gates.wait(for: .close, count: 1)
        await fulfillment(of: [closeReturnedEarly], timeout: 0.1)
        await f.access.gates.resume(hold)
        let promoted = await promoting.value
        XCTAssertFalse(promoted)
        _ = await closing.value
        XCTAssertEqual(store.phase, .closed)
    }

    func testQuitHoldCancelsRememberedAgentReadPromotionBeforeAccessCloses() async throws {
        let f = WindowHarness(), store = f.store
        try consent(store)
        store.confirmConsent()
        await store.waitForOpening()
        let selected = try XCTUnwrap(store.selection)
        let hold = await f.access.gates.holdNext(.rememberAgentReading)
        let promoting = Task { @MainActor in
            await store.rememberAgentReading(pickerURL: self.pickerURL, for: selected)
        }
        await f.access.gates.wait(for: .rememberAgentReading, count: 1)

        let quit = UUID()
        XCTAssertTrue(store.beginQuitHold(quit))
        XCTAssertNil(store.selection)
        let closesBeforeDrain = await f.access.gates.count(.close)
        XCTAssertEqual(closesBeforeDrain, 0)
        await f.access.gates.resume(hold)
        let promoted = await promoting.value
        XCTAssertFalse(promoted)
        let drained = await store.drainQuitHold(quit)
        XCTAssertTrue(drained)
        let closesAfterDrain = await f.access.gates.count(.close)
        XCTAssertEqual(closesAfterDrain, 1)
        await store.close()
    }

    func testClosedWindowStillReportsAgentReadRollbackUncertainty() async throws {
        var cleanupIssues = 0
        let f = WindowHarness(cleanupIssue: { _ in cleanupIssues += 1 }), store = f.store
        try consent(store)
        store.confirmConsent()
        await store.waitForOpening()
        let selected = try XCTUnwrap(store.selection)
        await f.access.setAgentReadFailure(.cleanupFailed)
        let hold = await f.access.gates.holdNext(.rememberAgentReading)
        let promoting = Task { @MainActor in
            await store.rememberAgentReading(pickerURL: self.pickerURL, for: selected)
        }
        await f.access.gates.wait(for: .rememberAgentReading, count: 1)
        let closing = Task { @MainActor in await store.close() }
        await f.access.gates.wait(for: .close, count: 1)
        await f.access.gates.resume(hold)
        let promoted = await promoting.value
        XCTAssertFalse(promoted)
        let outcome = await closing.value
        XCTAssertTrue(outcome.cleanupWarning)
        XCTAssertEqual(cleanupIssues, 1)
    }

    func testRememberedProjectRestorationPublishesExactRootAndRequestsAgentReadAccess() async throws {
        let f = WindowHarness(), store = f.store
        let url = URL(fileURLWithPath: "/synthetic/remembered-project", isDirectory: true)
        let reference = try XCTUnwrap(NativeChatProjectReference.forFolder(url, displayName: "Remembered"))
        await f.access.setRememberedProject(reference, url: url)
        var opened: (URL, ProjectSelectionContext)?
        var agentRequests = 0
        var retainedCurrent: (@MainActor () -> Bool)?
        store.projectOpened = { opened = ($0, $1) }
        store.agentReadAccessRequested = { restoredURL, restoredSelection, current in
            XCTAssertEqual(restoredURL, url)
            XCTAssertEqual(restoredSelection, store.selection)
            XCTAssertEqual(store.phase, .idle)
            XCTAssertTrue(current())
            retainedCurrent = current
            agentRequests += 1
        }

        let restored = await store.restoreProject(reference)
        XCTAssertTrue(restored)
        XCTAssertEqual(store.phase, .idle)
        XCTAssertEqual(opened?.0, url)
        XCTAssertEqual(opened?.1, store.selection)
        XCTAssertEqual(store.selection?.persistence, .remembered)
        XCTAssertEqual(agentRequests, 1)
        XCTAssertTrue(try XCTUnwrap(retainedCurrent)())
        let replacementRequest = try XCTUnwrap(store.chooseFolder())
        XCTAssertFalse(try XCTUnwrap(retainedCurrent)())
        store.pickerCancelled(request: replacementRequest)
        await store.close()
    }

    func testFailedRememberedProjectRestorationNeverRequestsAgentReadAccess() async throws {
        let f = WindowHarness(), store = f.store
        let url = URL(fileURLWithPath: "/synthetic/remembered-project", isDirectory: true)
        let reference = try XCTUnwrap(NativeChatProjectReference.forFolder(url, displayName: "Remembered"))
        await f.access.setRememberedProject(reference, url: url)
        await f.access.gates.failNext(.acknowledge)
        var agentRequests = 0
        store.agentReadAccessRequested = { _, _, _ in agentRequests += 1 }

        let restored = await store.restoreProject(reference)
        XCTAssertFalse(restored)
        XCTAssertEqual(agentRequests, 0)
        await store.close()
    }

    func testRememberedWritableProjectWithoutOldAgentFlagRequestsWorkingAccess() async throws {
        let f = WindowHarness(), store = f.store
        let url = URL(fileURLWithPath: "/synthetic/remembered-writable", isDirectory: true)
        let reference = try XCTUnwrap(NativeChatProjectReference.forFolder(url, displayName: "Remembered writable"))
        await f.access.setRememberedProject(reference, url: url, allowsAgentReading: false)
        var agentRequests = 0
        store.agentReadAccessRequested = { _, _, _ in agentRequests += 1 }

        let restored = await store.restoreProject(reference)

        XCTAssertTrue(restored)
        XCTAssertEqual(store.selection?.persistence, .remembered)
        XCTAssertEqual(store.selection?.allowsAgentReading, false)
        XCTAssertEqual(agentRequests, 1)
        await store.close()
    }

    func testProjectRestorationFailureDescribesOnlyAnActuallyRetainedProject() async throws {
        let referenceURL = URL(fileURLWithPath: "/synthetic/original", isDirectory: true)
        let reference = try XCTUnwrap(
            NativeChatProjectReference.forFolder(referenceURL, displayName: "Original")
        )

        for hasPriorProject in [false, true] {
            let f = WindowHarness(), store = f.store
            if hasPriorProject { try await open(store) }
            await f.access.setRememberedProject(reference, url: referenceURL)
            await f.access.gates.failNext(.prepare)

            let restored = await store.restoreProject(reference)
            XCTAssertFalse(restored)
            XCTAssertEqual(
                store.errorMessage,
                hasPriorProject
                    ? "Original could not be restored. Reconnect its folder to continue; your previous project is still selected."
                    : "Original could not be restored. Reconnect its folder to continue."
            )
            XCTAssertEqual(store.selection != nil, hasPriorProject)
            await store.close()
        }
    }

    func testUnavailableProjectRestorationWithoutSelectionUsesDirectReconnectCopy() async throws {
        let f = WindowHarness(), store = f.store
        let reference = try XCTUnwrap(NativeChatProjectReference.forFolder(
            URL(fileURLWithPath: "/synthetic/unavailable", isDirectory: true),
            displayName: "Unavailable"
        ))

        let restored = await store.restoreProject(reference)
        XCTAssertFalse(restored)
        XCTAssertEqual(store.errorMessage, "Reconnect Unavailable to open this chat's project.")
        XCTAssertNil(store.selection)
        await store.close()
    }

    func testFailedAndCancelledProjectOpenNeverRequestsAgentAuthority() async throws {
        for fail in [false, true] {
            let f = WindowHarness(), store = f.store
            var grants = 0, opened = 0
            store.agentReadAccessRequested = { _, _, _ in grants += 1 }
            store.projectOpened = { _, _ in opened += 1 }
            try consent(store)
            if fail {
                await f.access.gates.failNext(.prepare)
                store.confirmConsent(); await store.waitForOpening()
            } else { store.cancelConsent() }
            XCTAssertEqual(grants, 0); XCTAssertEqual(opened, 0)
            await store.close()
        }
    }

    func testNewChatCannotCaptureMissingOrPriorProjectWhileOpenIsPending() async throws {
        for hasPriorProject in [false, true] {
            let f = WindowHarness(), store = f.store
            let (workspace, library) = try await chatWorkspace(for: f)
            let unassigned = try await library.createThread()
            workspace.selectChat(threadID: unassigned.id)
            if hasPriorProject {
                try consent(store); store.confirmConsent()
                await store.waitForOpening()
            }
            let previous = workspace.selectedChatProject
            let nextURL = URL(fileURLWithPath: "/synthetic/replacement-folder", isDirectory: true)
            let publishCount = await f.access.gates.count(.publish)
            let ackCount = await f.access.gates.count(.acknowledge)
            let publishGate = await f.access.gates.holdNext(.publish)
            let ackGate = await f.access.gates.holdNext(.acknowledge)
            let request = try XCTUnwrap(store.chooseFolder())
            XCTAssertFalse(workspace.canCreateChat)
            workspace.createChat()
            store.pickerCompleted(.success([nextURL]), request: request)
            XCTAssertFalse(workspace.canCreateChat)
            workspace.createChat()
            store.confirmConsent()
            await f.access.gates.wait(for: .publish, count: publishCount + 1)
            XCTAssertEqual(workspace.selectedChatProject, previous)
            XCTAssertFalse(workspace.canCreateChat)
            workspace.createChat()
            await f.access.gates.resume(publishGate)
            await f.access.gates.wait(for: .acknowledge, count: ackCount + 1)
            XCTAssertNil(workspace.selectedChatProject)
            XCTAssertFalse(workspace.canCreateChat)
            workspace.createChat()
            await f.access.gates.resume(ackGate)
            await store.waitForOpening()

            XCTAssertTrue(workspace.canCreateChat)
            let expected = try XCTUnwrap(NativeChatProjectReference.forFolder(nextURL, displayName: "fixture"))
            XCTAssertEqual(workspace.selectedChatProject, expected)
            XCTAssertEqual(library.thread(id: unassigned.id), unassigned,
                           "Opening a folder must not reassociate existing chat history")
            XCTAssertEqual(workspace.focusedChatThreadID, unassigned.id)
            workspace.createChat()
            try await waitForChat { workspace.focusedChatThreadID != unassigned.id }
            XCTAssertEqual(library.threads.count, 2, "Blocked requests must not queue a later chat creation")
            let created = try XCTUnwrap(library.thread(id: XCTUnwrap(workspace.focusedChatThreadID)))
            XCTAssertNil(created.project)
            XCTAssertEqual(store.selection?.persistence, .remembered)
            _ = await workspace.finishNativeClose()?.value
        }
    }

    func testFailedAcknowledgementRestoresChatProjectOnlyAfterRollbackWithoutRestoringAuthority() async throws {
        let f = WindowHarness(), store = f.store
        let (workspace, library) = try await chatWorkspace(for: f)
        let unassigned = try await library.createThread()
        workspace.selectChat(threadID: unassigned.id)
        var readRequests = 0
        store.agentReadAccessRequested = { _, _, _ in readRequests += 1 }
        try consent(store); store.confirmConsent(); await store.waitForOpening()
        let previous = try XCTUnwrap(store.selection)
        let previousProject = try XCTUnwrap(workspace.selectedChatProject)
        XCTAssertEqual(readRequests, 1)
        let grantID = UUID().uuidString.lowercased()
        let fence = try NativeWorkspacePublicationFence(grantID: grantID)
        let invalidate = store.agentAccessInvalidated
        store.agentAccessInvalidated = { invalidate(); fence.revoke() }
        let ackGate = await f.access.gates.holdNext(.acknowledge)
        let rollbackGate = await f.access.gates.holdNext(.cancel)
        await f.access.gates.failNext(.acknowledge)
        let request = try XCTUnwrap(store.chooseFolder())
        XCTAssertFalse(fence.authorize(grantID: grantID))
        store.pickerCompleted(.success([URL(fileURLWithPath: "/synthetic/replacement-folder")]), request: request)
        store.confirmConsent()
        await f.access.gates.wait(for: .acknowledge, count: 2)
        XCTAssertNil(workspace.selectedChatProject)
        XCTAssertFalse(workspace.canCreateChat); workspace.createChat()
        await f.access.gates.resume(ackGate)
        await f.access.gates.wait(for: .cancel, count: 1)
        XCTAssertEqual(store.selection, previous, "Selection is rolled back before broker cleanup finishes")
        XCTAssertNil(workspace.selectedChatProject)
        XCTAssertFalse(workspace.canCreateChat); workspace.createChat()
        await f.access.gates.resume(rollbackGate)
        await store.waitForOpening()
        XCTAssertEqual(store.phase, .idle)
        XCTAssertEqual(workspace.selectedChatProject, previousProject)
        XCTAssertTrue(workspace.canCreateChat)
        XCTAssertEqual(readRequests, 1, "Rollback is not a fresh project-open authorization")
        XCTAssertFalse(fence.authorize(grantID: grantID))
        XCTAssertFalse(workspace.agentAccess.isEnabled(for: store.selection))
        XCTAssertEqual(library.thread(id: unassigned.id), unassigned)
        workspace.createChat()
        try await waitForChat {
            guard let focusedID = workspace.focusedChatThreadID else { return false }
            return library.threads.count == 2 && focusedID != unassigned.id
        }
        let globalID = try XCTUnwrap(workspace.focusedChatThreadID)
        let globalChat = try XCTUnwrap(library.thread(id: globalID))
        XCTAssertNil(globalChat.project)
        _ = await workspace.finishNativeClose()?.value
    }

    func testUnsettledOrReplacedProjectOwnerCannotRestoreChatAssociation() async throws {
        let f = WindowHarness(), store = f.store
        let (workspace, library) = try await chatWorkspace(for: f)
        try consent(store); store.confirmConsent()
        await store.waitForOpening()
        let previous = try XCTUnwrap(store.selection)
        let staleRollback = store.projectSelectionRolledBack
        await f.access.gates.failNext(.acknowledge)
        await f.access.gates.failNext(.cancel)
        try consent(store); store.confirmConsent()
        await store.waitForOpening()
        XCTAssertEqual(store.selection, previous)
        XCTAssertNil(workspace.selectedChatProject, "Failed cleanup cannot publish settled metadata")
        XCTAssertFalse(workspace.canCreateChat)
        workspace.createChat()
        XCTAssertTrue(library.threads.isEmpty)

        let replacement = WindowHarness()
        workspace.projects = replacement.store
        staleRollback(previous)
        XCTAssertNil(workspace.selectedChatProject, "A retained callback from the old owner is inert")
        XCTAssertTrue(workspace.canCreateChat)
        let request = try XCTUnwrap(replacement.store.chooseFolder())
        XCTAssertFalse(workspace.canCreateChat)
        replacement.store.pickerCancelled(request: request)
        XCTAssertTrue(workspace.canCreateChat, "Cancelling a picker restores unassigned chat creation")
        await store.close()
        _ = await workspace.finishNativeClose()?.value
    }

    private func chatWorkspace(for fixture: WindowHarness) async throws -> (WorkspaceStore, NativeChatLibraryService) {
        let profile = ProjectChatProfile(owner: fixture.access.profileID)
        let library = NativeChatLibraryService(ownerID: fixture.access.profileID, profile: profile,
                                               storage: NativeChatThreadMemoryStorage())
        await library.load()
        let workspace = WorkspaceStore(makeChatRuntime: { ProjectChatUnusedRuntime() })
        workspace.projects = fixture.store
        workspace.bindChatLibrary(library)
        return (workspace, library)
    }

    private func waitForChat(_ condition: @escaping @MainActor () -> Bool) async throws {
        for _ in 0..<300 {
            if condition() { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        throw NativeRuntimeError.timedOut
    }

    private let pickerURL = URL(fileURLWithPath: "/synthetic/selected-folder", isDirectory: true)

    func testBeginningProjectSelectionSynchronouslyRevokesAgentPublication() async throws {
        let fixture = WindowHarness(), store = fixture.store
        let grantID = UUID().uuidString.lowercased()
        let fence = try NativeWorkspacePublicationFence(grantID: grantID)
        store.agentAccessInvalidated = { fence.revoke() }
        XCTAssertTrue(fence.authorize(grantID: grantID))
        let request = try XCTUnwrap(store.chooseFolder())
        // No await or SwiftUI redraw is needed to close publication authority.
        XCTAssertFalse(fence.authorize(grantID: grantID))
        store.pickerCancelled(request: request)
        await store.close()
    }

    func testSelectionCommitSynchronouslyNotifiesAgentAuthorityOwner() async throws {
        let fixture = WindowHarness(), store = fixture.store
        var observedCommittedSelection = false
        store.agentAccessInvalidated = { [weak store] in
            if store?.selection != nil { observedCommittedSelection = true }
        }
        try await open(store)
        XCTAssertNotNil(store.selection)
        XCTAssertTrue(observedCommittedSelection)
        await store.close()
    }

    func testSourceEditorAdmissionRechecksActualTreeGenerationAfterPreview() async throws {
        let f = WindowHarness(withFilePreview: true), paneID = UUID()
        await f.reader.enableSourceEntry()
        await f.store.syncPanes([paneID])
        let pane = try f.store.editors.ensurePane(paneID: paneID)
        try await open(f.store)
        let tree = try XCTUnwrap(f.store.trees[paneID]), preview = try XCTUnwrap(f.store.filePreview)
        tree.openRoot(); await tree.waitForPendingRequests()
        let entry = try XCTUnwrap(tree.directories[.root]?.entries.first)
        XCTAssertTrue(f.store.requestFilePreview(entry, paneID: paneID))
        XCTAssertTrue(preview.confirmConsent(id: try XCTUnwrap(preview.consent?.id)))
        await preview.drain()
        let consentID = try XCTUnwrap(preview.consent?.id), documentID = try XCTUnwrap(preview.document?.id)
        let generation = tree.generation
        await f.store.setShowHidden(true)
        XCTAssertNotEqual(tree.generation, generation)
        XCTAssertThrowsError(try f.store.openPreviewInEditor(previewID: consentID, documentID: documentID, paneID: paneID, isCurrent: { true }))
        XCTAssertTrue(pane.buffers.isEmpty)
        await f.store.close()
    }

    func testSourceEditorAdmissionRequiresCurrentSelectionAndPaneAfterTransfer() async throws {
        let f = WindowHarness(withFilePreview: true), paneID = UUID()
        await f.reader.enableSourceEntry()
        await f.store.syncPanes([paneID])
        let pane = try f.store.editors.ensurePane(paneID: paneID)
        try await open(f.store)
        let tree = try XCTUnwrap(f.store.trees[paneID]), preview = try XCTUnwrap(f.store.filePreview)
        tree.openRoot(); await tree.waitForPendingRequests()
        let entry = try XCTUnwrap(tree.directories[.root]?.entries.first)
        XCTAssertTrue(f.store.requestFilePreview(entry, paneID: paneID))
        XCTAssertTrue(preview.confirmConsent(id: try XCTUnwrap(preview.consent?.id)))
        await preview.drain()
        let opened = try f.store.openPreviewInEditor(previewID: XCTUnwrap(preview.consent?.id),
            documentID: XCTUnwrap(preview.document?.id), paneID: paneID, isCurrent: { true })
        XCTAssertTrue(f.store.isSourceSaveEligible(bufferID: opened.id, paneID: paneID))
        XCTAssertFalse(f.store.isSourceSaveEligible(bufferID: opened.id, paneID: UUID()))
        let generation = opened.sourceGeneration
        try await open(f.store)
        XCTAssertNotEqual(opened.sourceGeneration, generation)
        XCTAssertFalse(f.store.isSourceSaveEligible(bufferID: opened.id, paneID: paneID))
        XCTAssertEqual(opened.sourceStatus, .detachedSnapshot)
        pane.retireAfterWindowPreflight()
        await f.store.close()
    }

    func testPickerAndConsentPresentationDismissalDoNotErasePendingCompletionOrRememberedDefault() async throws {
        let fixture = WindowHarness(), store = fixture.store
        let request = try XCTUnwrap(store.chooseFolder())
        store.isChoosingFolder = false
        XCTAssertEqual(store.phase, .picking); XCTAssertEqual(store.requestID, request)
        store.pickerCompleted(.success([pickerURL]), request: request)
        XCTAssertEqual(store.phase, .awaitingConsent); XCTAssertTrue(store.rememberAccess)
        store.isShowingConsent = false
        XCTAssertEqual(store.consentURL, pickerURL)
        store.confirmConsent(); await store.waitForOpening()
        let calls = await fixture.access.prepareCalls()
        XCTAssertEqual(calls.map(\.persistence), [.rememberedWithAgentReading])
        XCTAssertEqual(store.selection?.requestID, request); XCTAssertEqual(store.phase, .idle)
        await store.close()
    }

    func testOwnerOpenProjectSystemPickerOpensOnceWithRememberedAgentReading() async throws {
        let fixture = WindowHarness(), store = fixture.store
        let request = try XCTUnwrap(store.chooseFolder(ownerOpenProject: true))
        store.userPickerCompleted(.success([pickerURL]), request: request)
        XCTAssertFalse(store.isShowingConsent)
        XCTAssertEqual(store.phase, .opening)
        await store.waitForOpening()
        let calls = await fixture.access.prepareCalls()
        XCTAssertEqual(calls.map(\.persistence), [.rememberedWithAgentReading])
        XCTAssertEqual(store.selection?.requestID, request)
        await store.close()
    }

    func testOwnerOpenProjectCannotSkipConsentWithProgrammaticPickerCompletion() async throws {
        let fixture = WindowHarness(), store = fixture.store
        let request = try XCTUnwrap(store.chooseFolder(ownerOpenProject: true))
        store.pickerCompleted(.success([pickerURL]), request: request)
        XCTAssertTrue(store.isShowingConsent)
        XCTAssertEqual(store.phase, .awaitingConsent)
        let calls = await fixture.access.prepareCalls()
        XCTAssertTrue(calls.isEmpty)
        store.cancelConsent()
        await store.close()
    }

    func testAgentAndRegrantSystemPickerStillRequireConsent() async throws {
        for required in [false, true] {
            let fixture = WindowHarness(), store = fixture.store
            let reference = required ? NativeChatProjectReference.forFolder(pickerURL, displayName: "fixture") : nil
            let request = try XCTUnwrap(store.chooseFolder(forAgentChat: true, requiringProject: reference))
            store.userPickerCompleted(.success([pickerURL]), request: request)
            XCTAssertTrue(store.isShowingConsent)
            XCTAssertEqual(store.phase, .awaitingConsent)
            let calls = await fixture.access.prepareCalls()
            XCTAssertTrue(calls.isEmpty)
            store.cancelConsent()
            await store.close()
        }
    }

    func testStaleOwnerSystemPickerResultCannotOpenAnotherRequest() async throws {
        let fixture = WindowHarness(), store = fixture.store
        let old = try XCTUnwrap(store.chooseFolder(ownerOpenProject: true))
        store.pickerCancelled(request: old)
        let current = try XCTUnwrap(store.chooseFolder(ownerOpenProject: true))
        store.userPickerCompleted(.success([pickerURL]), request: old)
        XCTAssertEqual(store.requestID, current)
        XCTAssertEqual(store.phase, .picking)
        let calls = await fixture.access.prepareCalls()
        XCTAssertTrue(calls.isEmpty)
        store.pickerCancelled(request: current)
        await store.close()
    }

    func testStaleAndDuplicatePickerCallbacksCannotConsumeNewRequest() throws {
        let fixture = WindowHarness(), store = fixture.store
        let old = try XCTUnwrap(store.chooseFolder())
        store.pickerCancelled(request: old)
        let current = try XCTUnwrap(store.chooseFolder())
        store.pickerCompleted(.success([pickerURL]), request: old)
        store.pickerCancelled(request: old)
        XCTAssertEqual(store.phase, .picking); XCTAssertEqual(store.requestID, current)
        store.pickerCompleted(.success([pickerURL]), request: current)
        store.pickerCompleted(.failure(WindowTestError.injected), request: current)
        store.pickerCancelled(request: current)
        XCTAssertEqual(store.phase, .awaitingConsent); XCTAssertEqual(store.consentURL, pickerURL)
        store.cancelConsent(); XCTAssertNil(store.requestID); XCTAssertEqual(store.phase, .idle)
    }

    func testRememberIsDefaultAndCanBeExplicitlyDisabledForOneSession() async throws {
        let fixture = WindowHarness(), store = fixture.store
        try consent(store)
        store.confirmConsent(); await store.waitForOpening()
        XCTAssertEqual(store.selection?.persistence, .remembered)
        try consent(store)
        XCTAssertTrue(store.rememberAccess)
        store.rememberAccess = false
        store.confirmConsent(); await store.waitForOpening()
        let calls = await fixture.access.prepareCalls()
        XCTAssertEqual(calls.map(\.persistence), [.rememberedWithAgentReading, .sessionOnly])
        XCTAssertEqual(store.remembered.count, 1)
        await store.close()
    }

    func testInvalidPickerResultsNeverStartAccess() async throws {
        for result: Result<[URL], Error> in [.success([]), .success([pickerURL, pickerURL]),
                                           .success([URL(string: "https://example.invalid")!]), .failure(WindowTestError.injected)] {
            let fixture = WindowHarness(), store = fixture.store
            let request = try XCTUnwrap(store.chooseFolder())
            store.pickerCompleted(result, request: request)
            XCTAssertEqual(store.phase, .idle); XCTAssertNil(store.consentURL); XCTAssertNotNil(store.errorMessage)
            let calls = await fixture.access.prepareCalls()
            XCTAssertTrue(calls.isEmpty)
        }
    }

    func testPreparePublishAndAcknowledgeFailuresPreserveOldSelectionAndTreeIdentity() async throws {
        for stage in [WindowHook.prepare, .publish, .acknowledge] {
            let fixture = WindowHarness(), store = fixture.store, pane = UUID()
            await store.syncPanes([pane])
            try await open(store)
            let previous = try XCTUnwrap(store.selection), tree = try XCTUnwrap(store.trees[pane]), context = tree.context
            await fixture.access.gates.failNext(stage)
            try await open(store, remember: true)
            XCTAssertEqual(store.selection, previous)
            XCTAssertTrue(store.trees[pane] === tree); XCTAssertEqual(tree.context, context)
            XCTAssertEqual(store.phase, .idle); XCTAssertNotNil(store.errorMessage)
            let cancelled = await fixture.access.cancelledRequests(), records = await fixture.access.savedRecords()
            XCTAssertEqual(cancelled.last?.windowID, store.windowID)
            XCTAssertTrue(records.isEmpty, "Failed remembered replacement must roll back its own record")
            await store.close()
        }
    }

    func testCancellationWhilePrepareIsHeldRejectsLateCandidateAndKeepsOldSelection() async throws {
        let fixture = WindowHarness(), store = fixture.store
        try await open(store)
        let old = store.selection
        let gate = await fixture.access.gates.holdNext(.prepare)
        let priorPrepareCount = await fixture.access.gates.count(.prepare)
        try consent(store); store.rememberAccess = true; store.confirmConsent()
        await fixture.access.gates.wait(for: .prepare, count: priorPrepareCount + 1)
        let cancelling = Task { await store.cancelOpening() }
        await fixture.access.gates.wait(for: .cancel, count: 1)
        XCTAssertEqual(store.phase, .closing); XCTAssertNil(store.chooseFolder())
        await fixture.access.gates.resume(gate)
        await cancelling.value
        XCTAssertEqual(store.selection, old); XCTAssertEqual(store.phase, .idle)
        let publishes = await fixture.access.gates.count(.publish), records = await fixture.access.savedRecords()
        XCTAssertEqual(publishes, 1); XCTAssertTrue(records.isEmpty)
        await store.close()
    }

    func testCancellationWhilePublishIsHeldRollsBackExactRequestBeforeUIAcceptance() async throws {
        let fixture = WindowHarness(), store = fixture.store
        try await open(store)
        let previous = store.selection, gate = await fixture.access.gates.holdNext(.publish)
        try consent(store); let request = try XCTUnwrap(store.requestID)
        store.rememberAccess = true; store.confirmConsent()
        await fixture.access.gates.wait(for: .publish, count: 2)
        let cancelling = Task { await store.cancelOpening() }
        await fixture.access.gates.wait(for: .cancel, count: 1)
        await fixture.access.gates.resume(gate); await cancelling.value
        XCTAssertEqual(store.selection, previous); XCTAssertEqual(store.phase, .idle)
        let cancelled = await fixture.access.cancelledRequests(), records = await fixture.access.savedRecords()
        XCTAssertTrue(cancelled.allSatisfy { $0.requestID == request && $0.windowID == store.windowID })
        XCTAssertTrue(records.isEmpty)
        await store.close()
    }

    func testCloseWhilePrepareIsHeldRejectsLateResultAndCleansCandidate() async throws {
        let fixture = WindowHarness(), store = fixture.store
        let gate = await fixture.access.gates.holdNext(.prepare)
        try consent(store); store.rememberAccess = true; store.confirmConsent()
        await fixture.access.gates.wait(for: .prepare, count: 1)
        var finished = false
        let closing = Task { let outcome = await store.close(); finished = true; return outcome }
        await fixture.access.gates.wait(for: .close, count: 1)
        XCTAssertEqual(store.phase, .closed); XCTAssertNil(store.requestID); XCTAssertNil(store.selection)
        XCTAssertFalse(finished, "Close must join the still-owned prepare operation")
        await fixture.access.gates.resume(gate)
        let outcome = await closing.value
        XCTAssertFalse(outcome.cleanupWarning)
        let records = await fixture.access.savedRecords(), closes = await fixture.access.closedWindows()
        XCTAssertTrue(records.isEmpty); XCTAssertEqual(closes, [store.windowID])
        XCTAssertTrue(store.trees.isEmpty); XCTAssertNil(store.chooseFolder())
    }

    func testCloseWhileAcknowledgementIsHeldNeverRestoresOrConfiguresClosedWindow() async throws {
        let fixture = WindowHarness(), store = fixture.store, pane = UUID()
        await store.syncPanes([pane])
        try await open(store)
        let gate = await fixture.access.gates.holdNext(.acknowledge)
        try consent(store); store.rememberAccess = true; store.confirmConsent()
        await fixture.access.gates.wait(for: .acknowledge, count: 2)
        XCTAssertEqual(store.phase, .acknowledging)
        var finished = false
        let closing = Task { let outcome = await store.close(); finished = true; return outcome }
        await fixture.access.gates.wait(for: .close, count: 1)
        XCTAssertFalse(finished, "Close must join acknowledgement and its stale-result cleanup")
        await fixture.access.gates.resume(gate)
        let outcome = await closing.value
        XCTAssertFalse(outcome.cleanupWarning)
        XCTAssertEqual(store.phase, .closed); XCTAssertNil(store.selection); XCTAssertTrue(store.trees.isEmpty)
        let records = await fixture.access.savedRecords()
        XCTAssertTrue(records.isEmpty)
    }

    func testCleanupFailureExplainsRemainingRememberedAccessWithoutClaimingFileDeletion() async throws {
        var issues: [String] = []
        let fixture = WindowHarness(cleanupIssue: { issues.append($0) }), store = fixture.store
        await fixture.access.gates.failNext(.publish)
        await fixture.access.gates.failNext(.cancel)
        try await open(store, remember: true)
        XCTAssertEqual(store.phase, .idle)
        XCTAssertTrue(store.errorMessage?.contains("may still be remembered") == true)
        XCTAssertTrue(store.errorMessage?.contains("Forget Access") == true)
        XCTAssertTrue(store.errorMessage?.contains("no project files were deleted") == true)
        XCTAssertEqual(issues.count, 1)
        let records = await fixture.access.savedRecords()
        XCTAssertEqual(records.count, 1)
        await store.close()
    }

    func testDuplicateCodePanesKeepIndependentIdentityAcrossReorderAndRemoval() async throws {
        let fixture = WindowHarness(), store = fixture.store, firstID = UUID(), secondID = UUID()
        await store.syncPanes([firstID, secondID])
        try await open(store)
        let first = try XCTUnwrap(store.trees[firstID]), second = try XCTUnwrap(store.trees[secondID])
        XCTAssertFalse(first === second); XCTAssertEqual(first.context, second.context)
        first.openRoot(); await first.waitForPendingRequests()
        XCTAssertTrue(first.expanded.contains(.root)); XCTAssertTrue(second.expanded.isEmpty)
        await store.syncPanes([secondID, firstID])
        XCTAssertTrue(store.trees[firstID] === first); XCTAssertTrue(store.trees[secondID] === second)
        await store.syncPanes([firstID])
        XCTAssertTrue(store.trees[firstID] === first); XCTAssertNil(store.trees[secondID]); XCTAssertNil(second.context)
        await store.close()
    }

    func testWindowsNeverSharePickerSelectionOrHiddenPreferences() async throws {
        let access = WindowAccessStub(), reader = WindowEmptyReader(), budget = ProjectResourceBudget()
        let first = ProjectWindowStore(access: access, reader: reader, budget: budget)
        let second = ProjectWindowStore(access: access, reader: reader, budget: budget)
        await first.syncPanes([UUID()]); await second.syncPanes([UUID()])
        try await open(first)
        XCTAssertNil(second.selection); XCTAssertEqual(second.phase, .idle)
        try consent(second)
        await first.setShowHidden(true)
        XCTAssertFalse(second.showHidden); XCTAssertEqual(second.phase, .awaitingConsent)
        second.cancelConsent(); await first.close()
        XCTAssertEqual(second.phase, .idle); XCTAssertTrue(second.canChooseFolder)
        await second.close()
    }

    func testLatestRecentsLoadWinsWhenOlderResponseArrivesLast() async throws {
        let fixture = WindowHarness(), store = fixture.store
        let old = try fixture.accessRecord(), newer = try fixture.accessRecord()
        await fixture.access.setSavedRecords([old])
        let gate = await fixture.access.gates.holdNext(.recents)
        let olderLoad = Task { await store.loadRecents() }
        await fixture.access.gates.wait(for: .recents, count: 1)
        await fixture.access.setSavedRecords([newer])
        await store.loadRecents()
        await fixture.access.gates.resume(gate); await olderLoad.value
        XCTAssertEqual(store.remembered, [newer])
        await store.close()
    }

    func testHiddenToggleDuringSuspendedResetLeavesEveryPaneAtNewestPreference() async throws {
        let fixture = WindowHarness(), store = fixture.store
        await store.syncPanes([UUID(), UUID()])
        let before = await fixture.reader.gates.count(.readerCancel), gate = await fixture.reader.gates.holdNext(.readerCancel)
        let olderToggle = Task { await store.setShowHidden(true) }
        await fixture.reader.gates.wait(for: .readerCancel, count: before + 1)
        await store.setShowHidden(false)
        await fixture.reader.gates.resume(gate); await olderToggle.value
        XCTAssertFalse(store.showHidden); XCTAssertTrue(store.trees.values.allSatisfy { !$0.showHidden })
        await store.close()
    }

    func testForgettingDisablesPickerUntilOperationCompletes() async throws {
        let fixture = WindowHarness(), store = fixture.store
        try await open(store, remember: true)
        let record = try XCTUnwrap(store.remembered.first), gate = await fixture.access.gates.holdNext(.forget)
        let forgetting = Task { await store.forget(record) }
        await fixture.access.gates.wait(for: .forget, count: 1)
        XCTAssertEqual(store.phase, .forgetting); XCTAssertNil(store.chooseFolder())
        await fixture.access.gates.resume(gate); await forgetting.value
        XCTAssertEqual(store.phase, .idle); XCTAssertNil(store.selection); XCTAssertTrue(store.remembered.isEmpty)
        await store.close()
    }

    func testForgettingPromotedSiblingDetachesSelectedRememberedProjectAndTrees() async throws {
        let fixture = WindowHarness(), store = fixture.store, pane = UUID()
        await store.syncPanes([pane])
        try await open(store, remember: true)
        let browseRecord = try XCTUnwrap(store.remembered.first)
        let promotedRecord = try ProjectGrantRecord(
            ownerID: browseRecord.ownerID,
            revision: 1,
            mode: browseRecord.mode,
            bookmark: browseRecord.bookmark,
            displayName: browseRecord.displayName,
            allowsAgentReading: true,
            createdAt: browseRecord.createdAt,
            updatedAt: browseRecord.updatedAt
        )
        await fixture.access.setSavedRecords([browseRecord, promotedRecord])
        await store.loadRecents()
        XCTAssertNotNil(store.selection)
        XCTAssertNotNil(store.trees[pane]?.context)

        await store.forget(promotedRecord)

        XCTAssertNil(store.selection,
                     "Forgetting either promotion sibling must detach the selected remembered grant")
        XCTAssertTrue(store.trees.values.allSatisfy { $0.context == nil })
        await store.close()
    }

    func testCloseJoinsAlreadyOwnedRecentsOperationAndSharesCompletion() async throws {
        let fixture = WindowHarness(), store = fixture.store
        let hold = await fixture.access.gates.holdNext(.recents)
        let loading = Task { await store.loadRecents() }
        await fixture.access.gates.wait(for: .recents, count: 1)
        var firstFinished = false, secondFinished = false
        let first = Task { let result = await store.close(); firstFinished = true; return result }
        await fixture.access.gates.wait(for: .close, count: 1)
        let second = Task { let result = await store.close(); secondFinished = true; return result }
        await Task.yield()
        XCTAssertFalse(firstFinished); XCTAssertFalse(secondFinished)
        await fixture.access.gates.resume(hold)
        await loading.value
        let a = await first.value, b = await second.value
        XCTAssertFalse(a.cleanupWarning); XCTAssertFalse(b.cleanupWarning)
        let closes = await fixture.access.closedWindows()
        XCTAssertEqual(closes, [store.windowID])
        XCTAssertTrue(store.remembered.isEmpty)
    }

    func testCloseReturnsCleanupWarningInsteadOfFalseSuccessfulDrain() async {
        let fixture = WindowHarness()
        await fixture.access.gates.failNext(.close)
        let first = await fixture.store.close(), second = await fixture.store.close()
        XCTAssertTrue(first.cleanupWarning); XCTAssertTrue(second.cleanupWarning)
        XCTAssertNotNil(fixture.store.errorMessage)
    }

    func testFailedRecoveryCanQuitButCancellationPreservesExactRecoveryGate() async throws {
        let fixture = WindowHarness(), store = fixture.store
        let recoveryID = UUID()
        store.beginProfileRecovery(recoveryID: recoveryID)
        _ = await store.drainProfileRecovery(recoveryID: recoveryID)
        store.failProfileRecovery(recoveryID)
        let generation = store.profileRecoveryGeneration, holdID = UUID()
        XCTAssertTrue(store.canPrepareForQuit); XCTAssertFalse(store.canChooseFolder)
        XCTAssertTrue(store.beginQuitHold(holdID))
        XCTAssertEqual(store.phase, .preparingQuit)
        XCTAssertFalse(store.canPrepareForQuit); XCTAssertNil(store.chooseFolder())
        let drained = await store.drainQuitHold(holdID)
        XCTAssertTrue(drained)
        store.cancelQuitHold(UUID())
        XCTAssertEqual(store.phase, .preparingQuit, "Wrong quit token cannot thaw recovery")
        store.cancelQuitHold(holdID)
        XCTAssertEqual(store.phase, .profileRecoveryFailed)
        XCTAssertEqual(store.profileRecoveryGeneration, generation)
        XCTAssertTrue(store.canPrepareForQuit); XCTAssertNil(store.chooseFolder())
        store.retryProfileRecovery(UUID())
        XCTAssertEqual(store.phase, .profileRecoveryFailed)
        store.retryProfileRecovery(recoveryID)
        XCTAssertEqual(store.phase, .recoveringProfile, "Only the original recovery token remains valid")
        XCTAssertFalse(store.canPrepareForQuit)
        await store.close()
    }

    func testFailedRecoveryQuitCleanupFailureKeepsFailurePhaseOnCancel() async {
        let fixture = WindowHarness(), store = fixture.store, recoveryID = UUID(), holdID = UUID()
        store.beginProfileRecovery(recoveryID: recoveryID)
        _ = await store.drainProfileRecovery(recoveryID: recoveryID)
        store.failProfileRecovery(recoveryID)
        await fixture.access.gates.failNext(.close)
        XCTAssertTrue(store.beginQuitHold(holdID))
        let drained = await store.drainQuitHold(holdID)
        XCTAssertFalse(drained)
        store.cancelQuitHold(holdID)
        XCTAssertEqual(store.phase, .profileRecoveryFailed)
        XCTAssertFalse(store.canChooseFolder); XCTAssertNotNil(store.errorMessage)
        await store.close()
    }

    func testWorkspaceLanguageControlsAreInertUntilExplicitActionAndStopRetainsOwner() async throws {
        let gate = LanguageServiceRegistryPrepareGate()
        let f = WindowHarness(languageServicePrepare: { _ in await gate.waitForRelease() })
        let workspace = WorkspaceStore(); workspace.projects = f.store
        workspace.nativeCloseIsProtected = { true }
        workspace.setTerminalQuitRegistration(UUID(), windowID: f.store.windowID)
        XCTAssertNil(workspace.languageServiceAction())
        try await open(f.store)
        let owner = try XCTUnwrap(f.store.languageServices)
        let action = try XCTUnwrap(workspace.languageServiceAction())
        for _ in 0..<5 { XCTAssertTrue(workspace.canEnableLanguageService(action)) }
        let before = await gate.entries()
        XCTAssertEqual(before, 0, "Reading controls must not start preparation")
        XCTAssertFalse(workspace.canStopLanguageService(action))
        XCTAssertTrue(workspace.enableLanguageService(action))
        XCTAssertFalse(workspace.enableLanguageService(action), "Old receipt cannot start another owner")
        let entered = await gate.waitUntilEntered(); XCTAssertTrue(entered)
        let stopping = try XCTUnwrap(workspace.languageServiceAction())
        XCTAssertTrue(workspace.stopLanguageService(stopping))
        XCTAssertFalse(owner.isSettled)
        XCTAssertFalse(workspace.canEnableLanguageService(workspace.languageServiceAction()))
        let late = LanguageServiceRegistryFakeSession(selection: try XCTUnwrap(f.store.selection))
        await gate.release(late)
        await waitForLanguageCoordinator(owner) { _ in late.cancelCount > 0 }
        XCTAssertFalse(late.started)
        XCTAssertFalse(owner.isSettled)
        late.settle()
        await waitForLanguageCoordinator(owner) { $0.isSettled }
        XCTAssertTrue(workspace.canEnableLanguageService(workspace.languageServiceAction()))
        let count = await gate.entries(); XCTAssertEqual(count, 1)
        _ = await workspace.finishNativeClose()?.value
    }

    func testWorkspaceLanguageControlsRejectOldProjectAndUnprotectedOrHeldWindow() async throws {
        let f = WindowHarness(languageServicePrepare: { _ in throw WindowTestError.injected })
        let workspace = WorkspaceStore(); workspace.projects = f.store
        workspace.nativeCloseIsProtected = { false }
        try await open(f.store)
        XCTAssertNil(workspace.languageServiceAction(), "A launch needs the native close barrier")
        workspace.nativeCloseIsProtected = { true }
        workspace.setTerminalQuitRegistration(UUID(), windowID: f.store.windowID)
        let action = try XCTUnwrap(workspace.languageServiceAction())
        let hold = UUID()
        XCTAssertTrue(f.store.beginQuitHold(hold))
        XCTAssertFalse(workspace.enableLanguageService(action))
        f.store.cancelQuitHold(hold)
        XCTAssertFalse(workspace.enableLanguageService(action), "Thaw does not revive an old receipt")
        try await open(f.store)
        let beforeRegistrationChange = try XCTUnwrap(workspace.languageServiceAction())
        workspace.setTerminalQuitRegistration(UUID(), windowID: f.store.windowID)
        XCTAssertFalse(workspace.enableLanguageService(beforeRegistrationChange))
        let afterHold = try XCTUnwrap(workspace.languageServiceAction())
        let other = WindowHarness(languageServicePrepare: { _ in throw WindowTestError.injected })
        try await open(other.store)
        workspace.projects = other.store
        XCTAssertNil(workspace.languageServiceAction(), "Replacement requires its own app quit registration")
        workspace.setTerminalQuitRegistration(UUID(), windowID: other.store.windowID)
        XCTAssertFalse(workspace.enableLanguageService(afterHold))
        XCTAssertTrue(workspace.canEnableLanguageService(workspace.languageServiceAction()))
        _ = await workspace.finishNativeClose()?.value
        await f.store.close()
    }

    func testWorkspaceLanguagePaneActionsRejectDraftsAndStaleSelectedBuffers() async throws {
        let f = WindowHarness(withFilePreview: true, languageServicePrepare: { _ in throw WindowTestError.injected })
        let workspace = WorkspaceStore(); workspace.projects = f.store
        workspace.nativeCloseIsProtected = { true }
        workspace.setTerminalQuitRegistration(UUID(), windowID: f.store.windowID)
        workspace.requestPreset(.chatCode)
        let paneID = try XCTUnwrap(workspace.layout.panes.first(where: { $0.kind == .code })?.id)
        await f.reader.enableSourceEntry(name: "Source.swift")
        await f.store.syncPanes([paneID])
        let pane = try f.store.editors.ensurePane(paneID: paneID)
        try await open(f.store)
        XCTAssertNil(workspace.languageServiceAction(pane: pane))
        let tree = try XCTUnwrap(f.store.trees[paneID]), preview = try XCTUnwrap(f.store.filePreview)
        tree.openRoot(); await tree.waitForPendingRequests()
        let entry = try XCTUnwrap(tree.directories[.root]?.entries.first)
        XCTAssertTrue(f.store.requestFilePreview(entry, paneID: paneID))
        XCTAssertTrue(preview.confirmConsent(id: try XCTUnwrap(preview.consent?.id)))
        await preview.drain()
        let source = try f.store.openPreviewInEditor(previewID: XCTUnwrap(preview.consent?.id),
            documentID: XCTUnwrap(preview.document?.id), paneID: paneID, isCurrent: { true })
        let action = try XCTUnwrap(workspace.languageServiceAction(pane: pane))
        let text = source.document.text
        _ = try pane.createUntitledDraft()
        XCTAssertNil(workspace.languageServiceAction(pane: pane))
        XCTAssertFalse(workspace.enableLanguageService(action))
        try pane.select(source.id)
        let current = try XCTUnwrap(workspace.languageServiceAction(pane: pane))
        XCTAssertTrue(workspace.canEnableLanguageService(current))
        f.store.editors.detachSources()
        XCTAssertFalse(workspace.enableLanguageService(current))
        XCTAssertEqual(source.document.text, text)
        XCTAssertFalse(source.session.isClosed)
        _ = await workspace.finishNativeClose()?.value
    }

    func testWorkspaceLanguageRetryRequiresFreshReceiptAfterFailure() async throws {
        let f = WindowHarness(languageServicePrepare: { _ in throw WindowTestError.injected })
        let workspace = WorkspaceStore(); workspace.projects = f.store
        workspace.nativeCloseIsProtected = { true }
        workspace.setTerminalQuitRegistration(UUID(), windowID: f.store.windowID)
        try await open(f.store)
        let first = try XCTUnwrap(workspace.languageServiceAction())
        XCTAssertTrue(workspace.enableLanguageService(first))
        await waitForLanguageCoordinator(first.owner) { $0.isSettled }
        XCTAssertEqual(first.owner.phase, .unavailable)
        XCTAssertFalse(workspace.enableLanguageService(first))
        XCTAssertTrue(workspace.enableLanguageService(workspace.languageServiceAction()))
        await waitForLanguageCoordinator(first.owner) { $0.isSettled }
        _ = await workspace.finishNativeClose()?.value
    }

    func testLanguageCoordinatorIsAbsentForMetadataOnlyWindow() {
        XCTAssertNil(WindowHarness().store.languageServices)
    }

    func testLanguageCoordinatorPreparationFailureIsUnavailableAndDoesNotAutomaticallyRetry() async throws {
        let f = WindowHarness(languageServicePrepare: { _ in throw WindowTestError.injected })
        try await open(f.store)
        let owner = try XCTUnwrap(f.store.languageServices)
        XCTAssertTrue(owner.enable())
        await waitForLanguageCoordinator(owner) { $0.isSettled }
        XCTAssertEqual(owner.phase, .unavailable)
        XCTAssertTrue(owner.canEnable, "A later deliberate native retry may request fresh authority")
        XCTAssertEqual(owner.boundDocumentCount, 0)
        await f.store.close()
    }

    func testLanguageCoordinatorBindsOnlySelectedAdmittedSwiftAndDetachesBeforeTabReturns() async throws {
        let gate = LanguageServiceRegistryPrepareGate()
        let f = WindowHarness(withFilePreview: true, languageServicePrepare: { _ in await gate.waitForRelease() })
        let paneID = UUID()
        await f.reader.enableSourceEntry(name: "Source.swift")
        await f.store.syncPanes([paneID])
        let pane = try f.store.editors.ensurePane(paneID: paneID)
        try await open(f.store)
        let owner = try XCTUnwrap(f.store.languageServices)
        let session = LanguageServiceRegistryFakeSession(selection: try XCTUnwrap(f.store.selection),
                                                        becomesReadyOnStart: true, supportsDocuments: true,
                                                        diagnosticMessage: "Check this declaration")
        await gate.release(session)
        XCTAssertTrue(owner.enable())
        await waitForLanguageCoordinator(owner) { $0.phase == .ready }
        let tree = try XCTUnwrap(f.store.trees[paneID]), preview = try XCTUnwrap(f.store.filePreview)
        tree.openRoot(); await tree.waitForPendingRequests()
        let entry = try XCTUnwrap(tree.directories[.root]?.entries.first)
        XCTAssertTrue(f.store.requestFilePreview(entry, paneID: paneID))
        XCTAssertTrue(preview.confirmConsent(id: try XCTUnwrap(preview.consent?.id)))
        await preview.drain()
        XCTAssertEqual(owner.boundDocumentCount, 0, "Read-only preview is not an admitted source editor")
        let opened = try f.store.openPreviewInEditor(previewID: XCTUnwrap(preview.consent?.id),
            documentID: XCTUnwrap(preview.document?.id), paneID: paneID, isCurrent: { true })
        await waitForLanguageCoordinator(owner) { $0.boundDocumentCount == 1 }
        await waitForLanguageCoordinator(owner) { $0.problems(for: opened).state == .ready }
        let report = owner.problems(for: opened)
        XCTAssertEqual(report.rows.map(\.message), ["Check this declaration"])
        let reportID = try XCTUnwrap(report.reportID)
        XCTAssertTrue(owner.selectDiagnostic(bufferID: opened.id, reportID: reportID, itemIndex: 0))
        try opened.session.replaceText("let updated = 1")
        XCTAssertEqual(owner.problems(for: opened).state, .checking)
        XCTAssertTrue(owner.problems(for: opened).rows.isEmpty, "Old rows disappear synchronously on edit")
        XCTAssertFalse(owner.selectDiagnostic(bufferID: opened.id, reportID: reportID, itemIndex: 0))
        await waitForLanguageCoordinator(owner) { $0.problems(for: opened).state == .ready }
        XCTAssertNotEqual(owner.problems(for: opened).reportID, reportID)
        let boundReceipt = owner.receipt
        let draft = try pane.createUntitledDraft()
        XCTAssertNotEqual(owner.problems(for: draft).state, .detached, "A new draft never had a source to detach")
        XCTAssertEqual(owner.boundDocumentCount, 0, "Tab switch must invalidate before returning")
        XCTAssertEqual(owner.problems(for: opened).state, .detached)
        XCTAssertNotEqual(owner.receipt, boundReceipt)
        try pane.select(opened.id)
        await waitForLanguageCoordinator(owner) { $0.boundDocumentCount == 1 }
        f.store.editors.detachSources()
        XCTAssertEqual(owner.boundDocumentCount, 0)
        XCTAssertFalse(opened.session.isClosed, "Detachment preserves editor text and undo")
        owner.close(); session.settle()
        let drained = await owner.drain(); XCTAssertTrue(drained)
        pane.retireAfterWindowPreflight()
        await f.store.close()
    }

    func testLanguageCoordinatorReportsRejectedPathAsUnavailable() async throws {
        try await verifyLanguageAttachFailure(name: "Invalid\\Name.swift", duplicate: false)
    }

    func testLanguageCoordinatorReportsDuplicateAsUnavailableThenRecoversWhenOtherPaneDetaches() async throws {
        try await verifyLanguageAttachFailure(name: "Source.swift", duplicate: true)
    }

    private func verifyLanguageAttachFailure(name: String, duplicate: Bool) async throws {
        let gate = LanguageServiceRegistryPrepareGate()
        let f = WindowHarness(withFilePreview: true, languageServicePrepare: { _ in await gate.waitForRelease() })
        let paneIDs = [UUID(), UUID()]
        await f.reader.enableSourceEntry(name: name)
        await f.store.syncPanes(paneIDs)
        let panes = try paneIDs.map { try f.store.editors.ensurePane(paneID: $0) }
        try await open(f.store)
        let owner = try XCTUnwrap(f.store.languageServices)
        let session = LanguageServiceRegistryFakeSession(selection: try XCTUnwrap(f.store.selection),
                                                        becomesReadyOnStart: true, supportsDocuments: true)
        await gate.release(session)
        XCTAssertTrue(owner.enable())
        await waitForLanguageCoordinator(owner) { $0.phase == .ready }
        var buffers: [EditorBufferStore] = []
        for paneID in paneIDs.prefix(duplicate ? 2 : 1) {
            let tree = try XCTUnwrap(f.store.trees[paneID]), preview = try XCTUnwrap(f.store.filePreview)
            tree.openRoot(); await tree.waitForPendingRequests()
            let entry = try XCTUnwrap(tree.directories[.root]?.entries.first)
            XCTAssertTrue(f.store.requestFilePreview(entry, paneID: paneID))
            XCTAssertTrue(preview.confirmConsent(id: try XCTUnwrap(preview.consent?.id)))
            await preview.drain()
            let buffer = try f.store.openPreviewInEditor(previewID: XCTUnwrap(preview.consent?.id),
                documentID: XCTUnwrap(preview.document?.id), paneID: paneID, isCurrent: { true })
            buffers.append(buffer)
            if duplicate && buffers.count == 1 {
                await waitForLanguageCoordinator(owner) { $0.problems(for: buffer).state == .ready }
            }
        }
        let rejected = try XCTUnwrap(buffers.last)
        // Admission is reconciled synchronously when opening the selected editor.
        XCTAssertEqual(owner.problems(for: rejected).state, .unavailable)
        XCTAssertTrue(owner.problems(for: rejected).rows.isEmpty)
        if duplicate {
            _ = try panes[0].createUntitledDraft()
            await waitForLanguageCoordinator(owner) { $0.problems(for: rejected).state == .ready }
            XCTAssertNotNil(owner.problems(for: rejected).reportID, "Recoverable occupancy must still retry")
        }
        owner.close(); session.settle()
        let drained = await owner.drain(); XCTAssertTrue(drained)
        for pane in panes { pane.retireAfterWindowPreflight() }
        await f.store.close()
    }

    func testLanguageCoordinatorFreezeReceiptSurvivesPhysicalDrainWithoutRevivingAccess() async throws {
        let gate = LanguageServiceRegistryPrepareGate()
        let f = WindowHarness(languageServicePrepare: { _ in await gate.waitForRelease() })
        let owner = try XCTUnwrap(f.store.languageServices)
        XCTAssertFalse(owner.enable())
        try await open(f.store)
        let session = LanguageServiceRegistryFakeSession(selection: try XCTUnwrap(f.store.selection), becomesReadyOnStart: true)
        await gate.release(session)
        XCTAssertTrue(owner.enable())
        await waitForLanguageCoordinator(owner) { $0.phase == .ready }
        let prior = owner.receipt
        owner.freeze()
        let frozen = owner.receipt
        XCTAssertNotEqual(prior, frozen)
        XCTAssertFalse(owner.canEnable)
        XCTAssertGreaterThan(session.cancelCount, 0)
        session.settle()
        let drained = await owner.drain()
        XCTAssertTrue(drained)
        XCTAssertEqual(owner.receipt, frozen, "Normal cleanup progress must not stale a frozen quit receipt")
        owner.thaw()
        XCTAssertNotEqual(owner.receipt, frozen)
        XCTAssertTrue(owner.canEnable)
        XCTAssertEqual(owner.boundDocumentCount, 0)
        let factoryEntries = await gate.entries()
        XCTAssertEqual(factoryEntries, 1)
        owner.close(); await f.store.close()
    }

    func testLanguageCoordinatorPickerRevokesSynchronouslyAndBlocksReplacementUntilDrain() async throws {
        let gate = LanguageServiceRegistryPrepareGate()
        let f = WindowHarness(languageServicePrepare: { _ in await gate.waitForRelease() })
        try await open(f.store)
        let owner = try XCTUnwrap(f.store.languageServices)
        let session = LanguageServiceRegistryFakeSession(selection: try XCTUnwrap(f.store.selection), becomesReadyOnStart: true)
        await gate.release(session)
        XCTAssertTrue(owner.enable())
        await waitForLanguageCoordinator(owner) { $0.phase == .ready }
        let receipt = owner.receipt
        XCTAssertNotNil(f.store.chooseFolder())
        XCTAssertNotEqual(owner.receipt, receipt)
        XCTAssertGreaterThan(session.cancelCount, 0)
        XCTAssertFalse(owner.enable())
        XCTAssertFalse(owner.isSettled)
        session.settle()
        await waitForLanguageCoordinator(owner) { $0.isSettled }
        owner.close(); await f.store.close()
    }

    func testLanguageCoordinatorCloseRetainsLatePreparationAndNeverStartsItsResult() async throws {
        let gate = LanguageServiceRegistryPrepareGate()
        let f = WindowHarness(languageServicePrepare: { _ in await gate.waitForRelease() })
        try await open(f.store)
        let owner = try XCTUnwrap(f.store.languageServices)
        let session = LanguageServiceRegistryFakeSession(selection: try XCTUnwrap(f.store.selection))
        XCTAssertTrue(owner.enable())
        let entered = await gate.waitUntilEntered()
        XCTAssertTrue(entered)
        owner.close()
        XCTAssertFalse(owner.isSettled)
        XCTAssertFalse(owner.enable())
        await gate.release(session)
        await waitForLanguageCoordinator(owner) { _ in session.cancelCount > 0 }
        XCTAssertFalse(session.started)
        XCTAssertFalse(owner.isSettled)
        session.settle()
        let drained = await owner.drain()
        XCTAssertTrue(drained)
        XCTAssertEqual(owner.phase, .closed)
        XCTAssertFalse(owner.canEnable)
        await f.store.close()
    }

    func testLanguageCoordinatorCloseBeforeSupervisorStartsCannotMintResources() async throws {
        let gate = LanguageServiceRegistryPrepareGate()
        let f = WindowHarness(languageServicePrepare: { _ in await gate.waitForRelease() })
        try await open(f.store)
        let owner = try XCTUnwrap(f.store.languageServices)
        XCTAssertTrue(owner.enable())
        owner.close()
        let drained = await owner.drain()
        XCTAssertTrue(drained)
        let factoryEntries = await gate.entries()
        XCTAssertEqual(factoryEntries, 0)
        await f.store.close()
    }

    func testWorkspaceQuitRetainsLanguageOwnerAndFrozenReceiptUntilSettlementThenCancelPreservesCopy() async throws {
        let gate = LanguageServiceRegistryPrepareGate()
        let f = WindowHarness(languageServicePrepare: { _ in await gate.waitForRelease() })
        let workspace = WorkspaceStore(); workspace.projects = f.store
        workspace.nativeCloseIsProtected = { true }
        workspace.requestPreset(.chatCode)
        let paneID = try XCTUnwrap(workspace.layout.panes.first(where: { $0.kind == .code })?.id)
        try await open(f.store)
        let owner = try XCTUnwrap(f.store.languageServices)
        let document = EditorDocument(baseline: try EditorTextCodec.decode(Data("baseline".utf8)))
        let buffer = try f.store.editors.insertCopy(document: document, displayName: "copy.swift", paneID: paneID)
        try buffer.session.replaceText("retained work")
        let session = LanguageServiceRegistryFakeSession(selection: try XCTUnwrap(f.store.selection),
                                                         becomesReadyOnStart: true)
        await gate.release(session)
        XCTAssertTrue(owner.enable())
        await waitForLanguageCoordinator(owner) { $0.phase == .ready }

        guard let preparation = workspace.prepareForNativeQuit() else {
            session.settle(); _ = await workspace.finishNativeClose()?.value
            return XCTFail("Workspace did not prepare for Quit")
        }
        XCTAssertTrue(preparation.hasUnsavedChanges)
        let prior = owner.receipt
        XCTAssertTrue(preparation.freeze())
        let frozen = owner.receipt
        XCTAssertNotEqual(prior, frozen)
        XCTAssertTrue(preparation.isCurrent())
        XCTAssertGreaterThanOrEqual(session.cancelCount, 1)
        XCTAssertFalse(owner.isSettled, "A cancellation request cannot release the helper owner")

        var drainCompleted = false
        let draining = Task {
            let result = await preparation.drain()
            drainCompleted = true
            return result
        }
        await f.access.gates.wait(for: .close, count: 1)
        try? await Task.sleep(for: .milliseconds(20))
        XCTAssertFalse(drainCompleted, "Quit drain cannot complete while the helper remains live")
        XCTAssertFalse(owner.isSettled)
        session.settle()
        let drained = await draining.value
        XCTAssertTrue(drained)
        XCTAssertTrue(preparation.isCurrent())
        XCTAssertEqual(owner.receipt, frozen, "Physical drain must preserve the frozen quit receipt")

        preparation.cancel()
        XCTAssertFalse(workspace.isInputFrozen)
        XCTAssertFalse(buffer.session.isClosed)
        XCTAssertEqual(buffer.document.text, "retained work")
        XCTAssertTrue(buffer.session.undo())
        XCTAssertEqual(buffer.document.text, "baseline")
        XCTAssertFalse(owner.canEnable, "Cancelling Quit does not silently reacquire the detached project selection")
        let factoryEntries = await gate.entries()
        XCTAssertEqual(factoryEntries, 1)
        _ = await workspace.finishNativeClose()?.value
    }

    func testWorkspaceProjectReplacementRetainsRevokedLanguageOwnerInLaterQuitDrain() async throws {
        let gate = LanguageServiceRegistryPrepareGate()
        let first = WindowHarness(languageServicePrepare: { _ in await gate.waitForRelease() })
        let replacement = WindowHarness()
        try await open(first.store)
        let owner = try XCTUnwrap(first.store.languageServices)
        let session = LanguageServiceRegistryFakeSession(selection: try XCTUnwrap(first.store.selection),
                                                         becomesReadyOnStart: true)
        await gate.release(session)
        XCTAssertTrue(owner.enable())
        await waitForLanguageCoordinator(owner) { $0.phase == .ready }

        let workspace = WorkspaceStore(); workspace.nativeCloseIsProtected = { true }
        workspace.projects = first.store
        workspace.projects = replacement.store
        XCTAssertTrue(workspace.projects === replacement.store)
        XCTAssertGreaterThanOrEqual(session.cancelCount, 1)
        XCTAssertFalse(owner.isSettled)

        guard let preparation = workspace.prepareForNativeQuit() else {
            session.settle(); await first.store.close(); _ = await workspace.finishNativeClose()?.value
            return XCTFail("Replacement workspace did not prepare for Quit")
        }
        XCTAssertTrue(preparation.freeze())
        var drainCompleted = false
        let draining = Task {
            let result = await preparation.drain()
            drainCompleted = true
            return result
        }
        await replacement.access.gates.wait(for: .close, count: 1)
        try? await Task.sleep(for: .milliseconds(20))
        XCTAssertFalse(drainCompleted, "A later quit must wait for the replaced helper")
        XCTAssertFalse(owner.isSettled, "Replacement must retain the old helper through the later quit barrier")
        session.settle()
        let drained = await draining.value
        XCTAssertTrue(drained)
        XCTAssertTrue(preparation.isCurrent(), "Pruning a settled retired helper must not stale the frozen receipt")
        preparation.cancel()
        await first.store.close()
        _ = await workspace.finishNativeClose()?.value
    }

    func testWorkspaceCloseRetainsHeldLanguagePreparationAndNeverStartsLateResult() async throws {
        let gate = LanguageServiceRegistryPrepareGate()
        let f = WindowHarness(languageServicePrepare: { _ in await gate.waitForRelease() })
        try await open(f.store)
        let owner = try XCTUnwrap(f.store.languageServices)
        let session = LanguageServiceRegistryFakeSession(selection: try XCTUnwrap(f.store.selection))
        XCTAssertTrue(owner.enable())
        let entered = await gate.waitUntilEntered()
        XCTAssertTrue(entered)

        let workspace = WorkspaceStore(); workspace.projects = f.store
        workspace.nativeCloseIsProtected = { true }
        guard let closing = workspace.finishNativeClose() else {
            await gate.release(session); session.settle(); await f.store.close()
            return XCTFail("Workspace did not start native close")
        }
        XCTAssertFalse(owner.isSettled)
        await gate.release(session)
        await waitForLanguageCoordinator(owner) { _ in session.cancelCount >= 1 }
        XCTAssertFalse(session.started, "A helper returned after close cannot be started")
        XCTAssertFalse(owner.isSettled)
        session.settle()
        let outcome = await closing.value
        XCTAssertFalse(outcome.nonLanguageCleanupWarning)
        XCTAssertFalse(outcome.languageServiceCleanupPending)
    }

    func testLateLanguageSettlementClearsCachedRecoveryCloseAndClosedWorkspaceTimeouts() async throws {
        let gate = LanguageServiceRegistryPrepareGate()
        let f = WindowHarness(languageServicePrepare: { _ in await gate.waitForRelease() })
        let workspace = WorkspaceStore(); workspace.projects = f.store
        workspace.nativeCloseIsProtected = { true }
        try await open(f.store)
        let owner = try XCTUnwrap(f.store.languageServices)
        let session = LanguageServiceRegistryFakeSession(selection: try XCTUnwrap(f.store.selection),
                                                         becomesReadyOnStart: true)
        await gate.release(session)
        XCTAssertTrue(owner.enable())
        await waitForLanguageCoordinator(owner) { $0.phase == .ready }

        let recoveryID = UUID()
        f.store.beginProfileRecovery(recoveryID: recoveryID)
        XCTAssertGreaterThanOrEqual(session.cancelCount, 1)
        let firstRecovery = await f.store.drainProfileRecovery(recoveryID: recoveryID)
        XCTAssertFalse(firstRecovery.nonLanguageCleanupWarning)
        XCTAssertTrue(firstRecovery.languageServiceCleanupPending)
        let repeatedRecovery = await f.store.drainProfileRecovery(recoveryID: recoveryID)
        XCTAssertFalse(repeatedRecovery.nonLanguageCleanupWarning)
        XCTAssertTrue(repeatedRecovery.languageServiceCleanupPending)

        guard let closing = workspace.finishNativeClose() else {
            session.settle(); await f.store.close()
            return XCTFail("Workspace did not start native close")
        }
        let timedOutClose = await closing.value
        XCTAssertFalse(timedOutClose.nonLanguageCleanupWarning)
        XCTAssertTrue(timedOutClose.languageServiceCleanupPending)
        let repeatedClose = await f.store.close()
        XCTAssertFalse(repeatedClose.nonLanguageCleanupWarning)
        XCTAssertTrue(repeatedClose.languageServiceCleanupPending)

        session.settle()
        await waitForLanguageCoordinator(owner) { $0.isSettled }
        let recovered = await f.store.drainProfileRecovery(recoveryID: recoveryID)
        XCTAssertFalse(recovered.cleanupWarning)
        let closed = await f.store.close()
        XCTAssertFalse(closed.cleanupWarning)
        let cleanupFinished = await workspace.finishClosedWindowCleanup()
        XCTAssertTrue(cleanupFinished, "A prior observation timeout cannot permanently poison closed-window cleanup")
    }

    private func waitForLanguageCoordinator(_ owner: ProjectLanguageServiceCoordinator,
        until predicate: @MainActor (ProjectLanguageServiceCoordinator) -> Bool,
        file: StaticString = #filePath, line: UInt = #line) async {
        let deadline = ContinuousClock.now.advanced(by: .seconds(2))
        while ContinuousClock.now < deadline {
            if predicate(owner) { return }
            try? await Task.sleep(for: .milliseconds(10))
        }
        XCTFail("Timed out waiting for language coordinator: \(owner.phase)", file: file, line: line)
    }

    func testLanguageServiceRegistryCloseBeforeScheduledPreparationPreventsFactory() async throws {
        let f = WindowHarness(); try await open(f.store)
        let registry = NativeLanguageServiceRegistry(windowID: f.store.windowID)
        let scope = try XCTUnwrap(ProjectLanguageServiceReadScope.request(in: f.store))
        let gate = LanguageServiceRegistryPrepareGate()

        XCTAssertTrue(registry.request(scope: scope) { _ in await gate.waitForRelease() })
        registry.close()
        await waitForLanguageServiceRegistry(registry) { $0.snapshot.isSettled }
        let entries = await gate.entries()
        XCTAssertEqual(entries, 0)
        XCTAssertEqual(registry.snapshot.phase, .closed)
        await f.store.close()
    }

    func testLanguageServiceRegistryRevokedDelayedFactoryRetainsAdmissionUntilSessionSettles() async throws {
        let f = WindowHarness(); try await open(f.store)
        let registry = NativeLanguageServiceRegistry(windowID: f.store.windowID,
                                                     limits: .init(readyTimeout: .seconds(1), drainTimeout: .seconds(1)))
        let scope = try XCTUnwrap(ProjectLanguageServiceReadScope.request(in: f.store))
        let gate = LanguageServiceRegistryPrepareGate()
        let late = LanguageServiceRegistryFakeSession(selection: try XCTUnwrap(f.store.selection))
        XCTAssertTrue(registry.request(scope: scope) { _ in await gate.waitForRelease() })
        let entered = await gate.waitUntilEntered()
        XCTAssertTrue(entered)

        scope.revoke()
        let replacement = try XCTUnwrap(ProjectLanguageServiceReadScope.request(in: f.store))
        XCTAssertFalse(registry.request(scope: replacement) { _ in late })
        XCTAssertEqual(registry.snapshot.phase, .stopping)
        await gate.release(late)
        await waitForLanguageServiceRegistry(registry) { _ in late.cancelCount >= 1 }
        XCTAssertFalse(registry.snapshot.isSettled)

        late.settle()
        await waitForLanguageServiceRegistry(registry) { $0.snapshot.isSettled }
        XCTAssertEqual(registry.snapshot.failure, .accessRevoked)
        let next = LanguageServiceRegistryFakeSession(selection: late.selection, becomesReadyOnStart: true)
        XCTAssertTrue(registry.request(scope: replacement) { _ in next })
        await waitForLanguageServiceRegistry(registry) { $0.currentSession != nil }
        XCTAssertTrue((registry.currentSession as AnyObject?) === next)
        registry.cancel()
        await waitForLanguageServiceRegistry(registry) { _ in next.cancelCount >= 1 }
        next.settle()
        await waitForLanguageServiceRegistry(registry) { $0.snapshot.isSettled }
        await f.store.close()
    }

    func testLanguageServiceRegistryRepeatedDrainDoesNotReleaseUnsettledSession() async throws {
        let f = WindowHarness(); try await open(f.store)
        let registry = NativeLanguageServiceRegistry(windowID: f.store.windowID,
                                                     limits: .init(readyTimeout: .seconds(1), drainTimeout: .milliseconds(150)))
        let scope = try XCTUnwrap(ProjectLanguageServiceReadScope.request(in: f.store))
        let session = LanguageServiceRegistryFakeSession(selection: try XCTUnwrap(f.store.selection))
        XCTAssertTrue(registry.request(scope: scope) { _ in session })
        await waitForLanguageServiceRegistry(registry) { _ in session.started }

        let firstDrain = await registry.drain()
        XCTAssertFalse(firstDrain)
        let repeatedStart = ContinuousClock.now
        let repeatedDrain = await registry.drain()
        let repeatedElapsed = repeatedStart.duration(to: ContinuousClock.now)
        XCTAssertFalse(repeatedDrain, "A second observer cannot extend the original deadline")
        XCTAssertLessThan(repeatedElapsed, .milliseconds(75))
        XCTAssertFalse(registry.snapshot.isSettled)
        XCTAssertGreaterThanOrEqual(session.cancelCount, 1)
        session.settle()
        await waitForLanguageServiceRegistry(registry) { $0.snapshot.isSettled }
        XCTAssertEqual(registry.snapshot.failure, .cancelled)
        await f.store.close()
    }

    func testLanguageServiceRegistryRejectsWrongWindowInvalidLimitsAndOccupiedScopeHandler() async throws {
        let f = WindowHarness(), other = WindowHarness()
        try await open(f.store); try await open(other.store)
        let scope = try XCTUnwrap(ProjectLanguageServiceReadScope.request(in: f.store))
        let session = LanguageServiceRegistryFakeSession(selection: try XCTUnwrap(f.store.selection))
        let invalid = NativeLanguageServiceRegistry(windowID: f.store.windowID,
                                                    limits: .init(readyTimeout: .zero, drainTimeout: .seconds(1)))
        XCTAssertFalse(invalid.request(scope: scope) { _ in session })
        let foreign = NativeLanguageServiceRegistry(windowID: other.store.windowID)
        XCTAssertFalse(foreign.request(scope: scope) { _ in session })

        let handlerScope = try XCTUnwrap(ProjectLanguageServiceReadScope.request(in: f.store))
        XCTAssertTrue(handlerScope.onRevocation {})
        let registry = NativeLanguageServiceRegistry(windowID: f.store.windowID)
        let gate = LanguageServiceRegistryPrepareGate()
        XCTAssertFalse(registry.request(scope: handlerScope) { _ in await gate.waitForRelease() })
        await Task.yield()
        let entries = await gate.entries()
        XCTAssertEqual(entries, 0)
        XCTAssertEqual(registry.snapshot.phase, .idle)
        await other.store.close(); await f.store.close()
    }

    func testLanguageServiceRegistryScopeRevocationHidesReadySessionAndCancelsBeforeSettlement() async throws {
        let f = WindowHarness(); try await open(f.store)
        let registry = NativeLanguageServiceRegistry(windowID: f.store.windowID)
        let scope = try XCTUnwrap(ProjectLanguageServiceReadScope.request(in: f.store))
        let session = LanguageServiceRegistryFakeSession(selection: try XCTUnwrap(f.store.selection), becomesReadyOnStart: true)
        XCTAssertTrue(registry.request(scope: scope) { _ in session })
        await waitForLanguageServiceRegistry(registry) { $0.currentSession != nil }
        XCTAssertTrue((registry.currentSession as AnyObject?) === session)

        scope.revoke()
        XCTAssertNil(registry.currentSession)
        XCTAssertGreaterThanOrEqual(session.cancelCount, 1)
        XCTAssertFalse(registry.snapshot.isSettled)
        session.settle()
        await waitForLanguageServiceRegistry(registry) { $0.snapshot.isSettled }
        XCTAssertEqual(registry.snapshot.failure, .accessRevoked)
        await f.store.close()
    }

    func testLanguageServiceRegistryFactoryFailureAndInvalidTransferredSessionsReleaseSlotAfterSettlement() async throws {
        let f = WindowHarness(), other = WindowHarness()
        try await open(f.store); try await open(other.store)
        let registry = NativeLanguageServiceRegistry(windowID: f.store.windowID)
        let throwingScope = try XCTUnwrap(ProjectLanguageServiceReadScope.request(in: f.store))
        XCTAssertTrue(registry.request(scope: throwingScope) { _ in throw WindowTestError.injected })
        await waitForLanguageServiceRegistry(registry) { $0.snapshot.isSettled }
        XCTAssertEqual(registry.snapshot.failure, .preparationFailed)

        let wrongScope = try XCTUnwrap(ProjectLanguageServiceReadScope.request(in: f.store))
        let wrong = LanguageServiceRegistryFakeSession(selection: try XCTUnwrap(other.store.selection))
        XCTAssertTrue(registry.request(scope: wrongScope) { _ in wrong })
        await waitForLanguageServiceRegistry(registry) { _ in wrong.cancelCount >= 1 }
        XCTAssertFalse(registry.snapshot.isSettled)
        wrong.settle()
        await waitForLanguageServiceRegistry(registry) { $0.snapshot.isSettled }
        XCTAssertEqual(registry.snapshot.failure, .invalidSession)

        let startedScope = try XCTUnwrap(ProjectLanguageServiceReadScope.request(in: f.store))
        let started = LanguageServiceRegistryFakeSession(selection: try XCTUnwrap(f.store.selection), becomesReadyOnStart: true)
        started.start()
        XCTAssertTrue(registry.request(scope: startedScope) { _ in started })
        await waitForLanguageServiceRegistry(registry) { _ in started.cancelCount >= 1 }
        started.settle()
        await waitForLanguageServiceRegistry(registry) { $0.snapshot.isSettled }
        XCTAssertEqual(registry.snapshot.failure, .invalidSession)
        await other.store.close(); await f.store.close()
    }

    func testLanguageServiceRegistryReadyTimeoutLateResultAndNaturalStopPermitEventualReplacement() async throws {
        let f = WindowHarness(); try await open(f.store)
        let registry = NativeLanguageServiceRegistry(windowID: f.store.windowID,
                                                     limits: .init(readyTimeout: .milliseconds(120), drainTimeout: .seconds(1)))
        let timeoutScope = try XCTUnwrap(ProjectLanguageServiceReadScope.request(in: f.store))
        let gate = LanguageServiceRegistryPrepareGate()
        let late = LanguageServiceRegistryFakeSession(selection: try XCTUnwrap(f.store.selection))
        XCTAssertTrue(registry.request(scope: timeoutScope) { _ in await gate.waitForRelease() })
        let entered = await gate.waitUntilEntered()
        XCTAssertTrue(entered)
        await waitForLanguageServiceRegistry(registry) { $0.snapshot.failure == .readyTimedOut }
        await gate.release(late)
        await waitForLanguageServiceRegistry(registry) { _ in late.cancelCount >= 1 }
        late.settle()
        await waitForLanguageServiceRegistry(registry) { $0.snapshot.isSettled }

        let stuckScope = try XCTUnwrap(ProjectLanguageServiceReadScope.request(in: f.store))
        let stuck = LanguageServiceRegistryFakeSession(selection: try XCTUnwrap(f.store.selection))
        XCTAssertTrue(registry.request(scope: stuckScope) { _ in stuck })
        await waitForLanguageServiceRegistry(registry) { _ in stuck.started }
        await waitForLanguageServiceRegistry(registry) { $0.snapshot.failure == .readyTimedOut }
        XCTAssertGreaterThanOrEqual(stuck.cancelCount, 1)
        XCTAssertFalse(registry.snapshot.isSettled)
        stuck.settle()
        await waitForLanguageServiceRegistry(registry) { $0.snapshot.isSettled }

        let healthyScope = try XCTUnwrap(ProjectLanguageServiceReadScope.request(in: f.store))
        let healthy = LanguageServiceRegistryFakeSession(selection: try XCTUnwrap(f.store.selection), becomesReadyOnStart: true)
        XCTAssertTrue(registry.request(scope: healthyScope) { _ in healthy })
        await waitForLanguageServiceRegistry(registry) { $0.currentSession != nil }
        try? await Task.sleep(for: .milliseconds(180))
        XCTAssertTrue((registry.currentSession as AnyObject?) === healthy, "Readiness timeout is not a healthy-session TTL")
        registry.cancel()
        await waitForLanguageServiceRegistry(registry) { _ in healthy.cancelCount >= 1 }
        healthy.settle()
        await waitForLanguageServiceRegistry(registry) { $0.snapshot.isSettled }

        let naturalScope = try XCTUnwrap(ProjectLanguageServiceReadScope.request(in: f.store))
        let natural = LanguageServiceRegistryFakeSession(selection: try XCTUnwrap(f.store.selection), becomesReadyOnStart: true)
        XCTAssertTrue(registry.request(scope: naturalScope) { _ in natural })
        await waitForLanguageServiceRegistry(registry) { $0.currentSession != nil }
        natural.stopNaturally()
        await waitForLanguageServiceRegistry(registry) { $0.snapshot.failure == .sessionStopped }
        XCTAssertNil(registry.currentSession)
        natural.settle()
        await waitForLanguageServiceRegistry(registry) { $0.snapshot.isSettled }

        let replacementScope = try XCTUnwrap(ProjectLanguageServiceReadScope.request(in: f.store))
        let replacement = LanguageServiceRegistryFakeSession(selection: try XCTUnwrap(f.store.selection))
        XCTAssertTrue(registry.request(scope: replacementScope) { _ in replacement })
        await waitForLanguageServiceRegistry(registry) { _ in replacement.started }
        replacement.settle()
        await waitForLanguageServiceRegistry(registry) { $0.snapshot.isSettled }
        await f.store.close()
    }

    func testLanguageServiceRegistryRechecksReadyDeadlineAfterMainActorDelay() async throws {
        let f = WindowHarness(); try await open(f.store)
        let registry = NativeLanguageServiceRegistry(windowID: f.store.windowID,
                                                     limits: .init(readyTimeout: .milliseconds(40), drainTimeout: .seconds(1)))
        let scope = try XCTUnwrap(ProjectLanguageServiceReadScope.request(in: f.store))
        // Deliberately hold the main actor across the deadline. A timer alone
        // cannot reject readiness if its callback has not been scheduled yet.
        let session = LanguageServiceRegistryFakeSession(selection: try XCTUnwrap(f.store.selection),
                                                         becomesReadyOnStart: true, startDelay: 0.08)
        XCTAssertTrue(registry.request(scope: scope) { _ in session })
        await waitForLanguageServiceRegistry(registry) { _ in session.started }
        XCTAssertNil(registry.currentSession)
        XCTAssertEqual(registry.snapshot.failure, .readyTimedOut)
        registry.close(); session.settle()
        await waitForLanguageServiceRegistry(registry) { $0.snapshot.isSettled }
        await f.store.close()
    }

    private func waitForLanguageServiceRegistry(_ registry: NativeLanguageServiceRegistry,
                                                timeout: Duration = .seconds(2),
                                                until predicate: @MainActor (NativeLanguageServiceRegistry) -> Bool,
                                                file: StaticString = #filePath, line: UInt = #line) async {
        let deadline = ContinuousClock.now.advanced(by: timeout)
        while ContinuousClock.now < deadline {
            if predicate(registry) { return }
            try? await Task.sleep(for: .milliseconds(10))
        }
        XCTFail("Timed out waiting for language-service registry: \(registry.snapshot.phase)", file: file, line: line)
    }

    private func consent(_ store: ProjectWindowStore) throws {
        let request = try XCTUnwrap(store.chooseFolder())
        store.pickerCompleted(.success([pickerURL]), request: request)
        XCTAssertEqual(store.phase, .awaitingConsent)
    }
    private func open(_ store: ProjectWindowStore, remember: Bool = false) async throws {
        try consent(store); store.rememberAccess = remember; store.confirmConsent(); await store.waitForOpening()
    }
}

private enum WindowTestError: Error { case injected }
private enum WindowHook: Hashable, Sendable { case prepare, publish, acknowledge, cancel, close, profile, recents, forget, rememberAgentReading, readerCancel }

private actor LanguageServiceRegistryPrepareGate {
    private var entered = 0
    private var released: (any NativeLanguageServiceSession)?
    private var releaseWaiters: [CheckedContinuation<any NativeLanguageServiceSession, Never>] = []

    func waitForRelease() async -> any NativeLanguageServiceSession {
        entered += 1
        if let released { return released }
        return await withCheckedContinuation { releaseWaiters.append($0) }
    }

    func waitUntilEntered(timeout: Duration = .seconds(2)) async -> Bool {
        let deadline = ContinuousClock.now.advanced(by: timeout)
        while ContinuousClock.now < deadline {
            if entered > 0 { return true }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return entered > 0
    }

    func entries() -> Int { entered }

    func release(_ session: any NativeLanguageServiceSession) {
        guard released == nil else { return }
        released = session
        let waiters = releaseWaiters; releaseWaiters.removeAll()
        for waiter in waiters { waiter.resume(returning: session) }
    }
}

private final class LanguageServiceRegistryFakeSession: NativeLanguageServiceSession, @unchecked Sendable {
    let selection: ProjectSelectionContext
    private let lock = NSLock()
    private let becomesReadyOnStart: Bool
    private let startDelay: TimeInterval
    private let supportsDocuments: Bool
    private let diagnosticMessage: String?
    private var nextID: UInt64 = 1
    private var results: [UInt64: NativeLanguageServiceConnection.Outcome] = [:]
    private var value: NativeLanguageServiceSessionState = .notStarted
    private var starts = 0
    private var cancels = 0

    init(selection: ProjectSelectionContext, becomesReadyOnStart: Bool = false, startDelay: TimeInterval = 0,
         supportsDocuments: Bool = false, diagnosticMessage: String? = nil) {
        self.selection = selection; self.becomesReadyOnStart = becomesReadyOnStart; self.startDelay = startDelay
        self.supportsDocuments = supportsDocuments
        self.diagnosticMessage = diagnosticMessage
    }

    var state: NativeLanguageServiceSessionState { lock.withLock { value } }
    var started: Bool { lock.withLock { starts > 0 } }
    var cancelCount: Int { lock.withLock { cancels } }

    func start() {
        lock.withLock {
            guard value == .notStarted else { return }
            if startDelay > 0 { Thread.sleep(forTimeInterval: startDelay) }
            starts += 1
            value = becomesReadyOnStart ? .ready : .starting
        }
    }

    // Cancellation records a request to stop, but never manufactures physical
    // settlement. Tests call settle() only after observing retained admission.
    func cancel() {
        lock.withLock {
            cancels += 1
            if value != .settled { value = .stopping }
        }
    }

    func stopNaturally() { lock.withLock { if value != .settled { value = .stopping } } }
    func settle() { lock.withLock { value = .settled } }

    func submit(_ command: NativeLanguageServiceConnection.Command) async throws -> UInt64 {
        try lock.withLock {
            guard supportsDocuments, value == .ready else { throw WindowTestError.injected }
            let id = nextID; nextID += 1
            let generation = UUID().uuidString
            var request: [String: Any] = ["version": 1, "generation": generation, "id": id, "method": command.method.rawValue]
            var reply: [String: Any] = ["version": 1, "generation": generation, "id": id, "status": "ok"]
            if let document = command.documentID { request["documentID"] = document.uuidString; reply["documentID"] = document.uuidString }
            if let revision = command.revision { request["revision"] = revision; reply["revision"] = revision }
            if let text = command.text { request["text"] = text }
            if let path = command.relativePath { request["relativePath"] = path }
            if let offset = command.offset { request["offset"] = offset }
            if command.method == .diagnostics {
                reply["diagnostics"] = diagnosticMessage.map { [["message": $0, "severity": "warning", "offset": 0, "length": 0] as [String: Any]] } ?? []
                reply["truncated"] = false
            }
            if command.method == .completion { reply["completions"] = []; reply["truncated"] = false }
            let decoded = try FusionLanguageServiceRequest.decode(JSONSerialization.data(withJSONObject: request))
            results[id] = .reply(try FusionLanguageServiceResponse.decode(JSONSerialization.data(withJSONObject: reply), for: decoded))
            return id
        }
    }
    func takeResult(_ requestID: UInt64) async throws -> NativeLanguageServiceConnection.Outcome? {
        try lock.withLock {
            guard supportsDocuments else { throw WindowTestError.injected }
            return results.removeValue(forKey: requestID)
        }
    }
    func retire(_ requestID: UInt64) -> Bool { _ = requestID; return false }
}

private actor WindowGates {
    private var counts: [WindowHook: Int] = [:]
    private var next: [WindowHook: [UUID]] = [:]
    private var held: [UUID: CheckedContinuation<Void, Never>] = [:]
    private var waiters: [WindowHook: [(Int, CheckedContinuation<Void, Never>)]] = [:]
    private var failures: [WindowHook: Int] = [:]
    func holdNext(_ hook: WindowHook) -> UUID { let id = UUID(); next[hook, default: []].append(id); return id }
    func failNext(_ hook: WindowHook) { failures[hook, default: 0] += 1 }
    func count(_ hook: WindowHook) -> Int { counts[hook, default: 0] }
    func wait(for hook: WindowHook, count: Int) async {
        if counts[hook, default: 0] >= count { return }
        await withCheckedContinuation { waiters[hook, default: []].append((count, $0)) }
    }
    func resume(_ id: UUID) { held.removeValue(forKey: id)?.resume() }
    func visit(_ hook: WindowHook) async throws {
        counts[hook, default: 0] += 1
        if var ids = next[hook], !ids.isEmpty {
            let id = ids.removeFirst(); next[hook] = ids
            await withCheckedContinuation { held[id] = $0; notify(hook) }
        } else { notify(hook) }
        if failures[hook, default: 0] > 0 { failures[hook, default: 0] -= 1; throw WindowTestError.injected }
    }
    private func notify(_ hook: WindowHook) {
        let ready = waiters[hook, default: []].filter { $0.0 <= counts[hook, default: 0] }
        waiters[hook] = waiters[hook, default: []].filter { $0.0 > counts[hook, default: 0] }
        for (_, continuation) in ready { continuation.resume() }
    }
}

@MainActor
private struct WindowHarness {
    let access = WindowAccessStub()
    let reader = WindowEmptyReader()
    let budget = ProjectResourceBudget()
    let store: ProjectWindowStore
    init(withFilePreview: Bool = false, languageServicePrepare: NativeLanguageServiceRegistry.Prepare? = nil,
         cleanupIssue: @escaping @MainActor (String) -> Void = { _ in }) {
        let windowID = UUID()
        let preview = withFilePreview ? ProjectFilePreviewStore(windowID: windowID,
            access: WindowPreviewAccess(), reader: WindowPreviewReader(), budget: budget) : nil
        store = ProjectWindowStore(windowID: windowID, access: access, reader: reader, budget: budget,
                                   filePreview: preview, languageServicePrepare: languageServicePrepare, cleanupIssue: cleanupIssue)
    }
    func accessRecord() throws -> ProjectGrantRecord {
        try ProjectGrantRecord(ownerID: access.profileID, revision: 1, bookmark: Data([1]), displayName: "fixture",
                               createdAt: Date(timeIntervalSince1970: 1000), updatedAt: Date(timeIntervalSince1970: 1000))
    }
}

private actor WindowAccessStub: ProjectAccessServing, ProjectRepositoryReadServing {
    struct Request: Equatable, Sendable { let requestID: UUID; let windowID: UUID; let persistence: ProjectGrantPersistence }
    private struct Pending { let context: ProjectSelectionContext; let prior: ProjectSelectionContext?; var published = false }
    nonisolated let gates = WindowGates()
    nonisolated let profileID = LocalProfileID()
    private var prepared: [Request] = []
    private var cancelled: [Request] = []
    private var closed: [UUID] = []
    private var records: [ProjectGrantRecord] = []
    private var agentReadFailure: ProjectAccessError?
    private var pending: [UUID: Pending] = [:]
    private var selected: [UUID: ProjectSelectionContext] = [:]
    private var rememberedProjects: [NativeChatProjectReference: (url: URL, allowsAgentReading: Bool)] = [:]
    private var projectURLs: [ProjectGrantID: URL] = [:]
    func prepareCalls() -> [Request] { prepared }
    func cancelledRequests() -> [Request] { cancelled }
    func closedWindows() -> [UUID] { closed }
    func savedRecords() -> [ProjectGrantRecord] { records }
    func setSavedRecords(_ values: [ProjectGrantRecord]) { records = values }
    func setAgentReadFailure(_ failure: ProjectAccessError?) { agentReadFailure = failure }
    func setRememberedProject(_ reference: NativeChatProjectReference, url: URL,
                              allowsAgentReading: Bool = true) {
        rememberedProjects[reference] = (url, allowsAgentReading)
    }
    func loadProfile() async throws -> LocalProfileID { try await gates.visit(.profile); return profileID }
    func rememberedGrants() async throws -> [ProjectGrantRecord] { let snapshot = records; try await gates.visit(.recents); return snapshot }
    func prepareSelection(pickerURL: URL, windowID: UUID, requestID: UUID, persistence: ProjectGrantPersistence) async throws -> ProjectSelectionContext {
        prepared.append(Request(requestID: requestID, windowID: windowID, persistence: persistence))
        let context = ProjectSelectionContext(requestID: requestID, windowID: windowID, profileID: profileID,
            grantID: ProjectGrantID(), grantRevision: 1, rootIdentity: try ProjectFileIdentity(bytes: Data([1])),
            displayName: "fixture", persistence: persistence.isRemembered ? .remembered : .sessionOnly,
            allowsAgentReading: persistence.remembersAgentReading)
        pending[requestID] = Pending(context: context, prior: selected[windowID])
        projectURLs[context.grantID] = pickerURL
        if persistence.isRemembered {
            records.append(try ProjectGrantRecord(id: context.grantID, ownerID: profileID, revision: 1, bookmark: Data([1]), displayName: "fixture",
                allowsAgentReading: persistence.remembersAgentReading,
                createdAt: Date(timeIntervalSince1970: 1000), updatedAt: Date(timeIntervalSince1970: 1000)))
        }
        try await gates.visit(.prepare)
        return context // Deliberately permits late completion after cancellation.
    }
    func prepareRememberedSelection(project: NativeChatProjectReference, grantID: ProjectGrantID?, windowID: UUID,
                                    requestID: UUID) async throws -> ProjectSelectionContext {
        guard let remembered = rememberedProjects[project] else { throw ProjectAccessError.grantUnavailable }
        return try await prepareSelection(pickerURL: remembered.url, windowID: windowID,
            requestID: requestID,
            persistence: remembered.allowsAgentReading ? .rememberedWithAgentReading : .remembered)
    }
    func projectURL(for selection: ProjectSelectionContext) async throws -> URL {
        guard selected[selection.windowID] == selection, let url = projectURLs[selection.grantID] else {
            throw ProjectAccessError.staleSelection
        }
        return url
    }
    func rememberAgentReading(pickerURL: URL, current selection: ProjectSelectionContext) async throws {
        guard selected[selection.windowID] == selection else { throw ProjectAccessError.staleSelection }
        try await gates.visit(.rememberAgentReading)
        if let agentReadFailure { throw agentReadFailure }
    }
    func publishSelection(_ selection: ProjectSelectionContext) async throws -> ProjectSelectionContext {
        guard pending[selection.requestID] != nil else { throw WindowTestError.injected }
        pending[selection.requestID]?.published = true; selected[selection.windowID] = selection
        try await gates.visit(.publish)
        return selection
    }
    func acknowledgeSelection(_ selection: ProjectSelectionContext) async throws {
        try await gates.visit(.acknowledge)
        guard !closed.contains(selection.windowID), pending.removeValue(forKey: selection.requestID) != nil else { throw WindowTestError.injected }
    }
    func cancelSelection(requestID: UUID, windowID: UUID) async throws {
        cancelled.append(Request(requestID: requestID, windowID: windowID, persistence: pending[requestID]?.context.persistence ?? .sessionOnly))
        try await gates.visit(.cancel)
        rollback(requestID, windowID: windowID)
    }
    func closeWindow(_ windowID: UUID) async throws {
        closed.append(windowID); selected.removeValue(forKey: windowID)
        for id in pending.filter({ $0.value.context.windowID == windowID }).map(\.key) { rollback(id, windowID: windowID) }
        try await gates.visit(.close)
    }
    func forget(_ prior: ProjectGrantRecord) async throws {
        try await gates.visit(.forget)
        records.removeAll { $0 == prior }
        for windowID in selected.filter({ $0.value.grantID == prior.id }).map(\.key) { selected.removeValue(forKey: windowID) }
    }
    func childLease(grantID: ProjectGrantID, windowID: UUID) throws -> any ProjectReaderRootLease {
        guard let context = selected[windowID], context.grantID == grantID else { throw WindowTestError.injected }
        return WindowLease(context)
    }
    func repositoryReadLease(
        authorization: ProjectRepositoryReadAuthorization
    ) async throws -> any ProjectRepositoryReadLease {
        try authorization.claimMint()
        try await authorization.validateOwner()
        return WindowRepositoryReadLease(selection: authorization.selection)
    }
    private func rollback(_ id: UUID, windowID: UUID) {
        guard let transaction = pending[id], transaction.context.windowID == windowID else { return }
        pending.removeValue(forKey: id)
        records.removeAll { $0.id == transaction.context.grantID }
        if transaction.published, selected[windowID]?.requestID == id {
            selected[windowID] = closed.contains(windowID) ? nil : transaction.prior
        }
    }
}

private actor WindowRepositoryReadLease: ProjectRepositoryReadLease {
    nonisolated let id = UUID()
    nonisolated let selection: ProjectSelectionContext
    nonisolated let descriptor: Int32 = -1
    private var claimed = false
    private var closed = false

    init(selection: ProjectSelectionContext) { self.selection = selection }

    func claim() throws {
        guard !claimed, !closed else { throw WindowTestError.injected }
        claimed = true
    }
    func validate() throws {
        guard claimed, !closed else { throw WindowTestError.injected }
    }
    func closeAfterDrain() { closed = true }
}

private actor WindowEmptyReader: ProjectDirectoryReading {
    nonisolated let gates = WindowGates()
    private var sourceEntryName: String?
    func enableSourceEntry(name: String = "source.txt") { sourceEntryName = name }
    func start(root: any ProjectReaderRootLease, binding: ProjectCursorBinding) async throws -> DirectoryPage {
        await root.close()
        let entries = sourceEntryName != nil ? [try ProjectEntry(id: .init(grantID: binding.grantID,
            relativePath: ProjectRelativePath(components: [ProjectRawName(bytes: Data(sourceEntryName!.utf8))])),
            kind: .regularFile, fileIdentity: ProjectFileIdentity(bytes: Data([2])))] : []
        return try DirectoryPage(binding: binding, entries: entries, nextCursor: nil, completeness: .complete)
    }
    func next(_ cursor: DirectoryCursor, expecting: ProjectCursorBinding) throws -> DirectoryPage { throw WindowTestError.injected }
    func close(_ cursor: DirectoryCursor) async {}
    func cancel(windowID: UUID, paneID: UUID) async { try? await gates.visit(.readerCancel) }
    func quiesce(windowID: UUID, paneID: UUID) async { await cancel(windowID: windowID, paneID: paneID) }
    func shutdown() async {}
}

private struct WindowPreviewAccess: ProjectContentAccessServing {
    func contentLease(authorization: ProjectFileReadAuthorization) async throws -> any ProjectContentReadLease {
        try await authorization.validateOwner()
        return WindowPreviewLease(source: authorization.source)
    }
}
private struct WindowPreviewLease: ProjectContentReadLease {
    let source: EditorSourceBinding
    let descriptor: Int32 = -1
    func claim() async throws {}
    func validate() async throws {}
    func close() async {}
}
private struct WindowPreviewReader: ProjectFileContentReading {
    func read(consuming lease: any ProjectContentReadLease) async throws -> EditorDocument {
        try await lease.claim(); await lease.close()
        return EditorDocument(source: lease.source, baseline: try EditorTextCodec.decode(Data("source".utf8)))
    }
}

private struct WindowLease: ProjectReaderRootLease {
    let profileID: LocalProfileID
    let grantID: ProjectGrantID
    let grantRevision: UInt64
    let windowID: UUID
    let rootIdentity: ProjectFileIdentity
    let descriptor: Int32 = -1 // No descriptor is ever opened or used by this fake.
    init(_ context: ProjectSelectionContext) {
        profileID = context.profileID; grantID = context.grantID; grantRevision = context.grantRevision
        windowID = context.windowID; rootIdentity = context.rootIdentity
    }
    func validate() async throws {}
    func close() async {}
}

private actor ProjectChatProfile: NativeDeviceProfileProviding {
    let owner: LocalProfileID
    private var sequence: UInt64 = 0
    init(owner: LocalProfileID) { self.owner = owner }
    func bootstrap() -> LocalProfileID { owner }
    func mintChatMutationID(for ownerID: LocalProfileID) throws -> NativeChatMutationID {
        guard ownerID == owner else { throw NativeDeviceProfileError.ownerConflict }
        sequence += 1
        return try NativeChatMutationID(sequence: sequence)
    }
}

private struct ProjectChatUnusedRuntime: NativeChatRuntime {
    func events(for request: NativeRuntimeGenerateRequest) -> AsyncThrowingStream<NativeRuntimeEvent, Error> {
        AsyncThrowingStream { $0.finish(throwing: NativeRuntimeError.cancelled) }
    }
    func cancel(requestID: String) async {}
}

private actor GitSessionTestGate<Value: Sendable> {
    private var value: Value?
    private var entries = 0
    private var waiters: [CheckedContinuation<Value, Never>] = []
    private var entryWaiters: [(Int, CheckedContinuation<Void, Never>)] = []

    func recordEntry() {
        entries += 1
        let ready = entryWaiters.filter { entries >= $0.0 }
        entryWaiters.removeAll { entries >= $0.0 }
        for (_, waiter) in ready { waiter.resume() }
    }
    func wait() async -> Value {
        recordEntry()
        if let value { return value }
        return await withCheckedContinuation { waiters.append($0) }
    }
    func waitUntilEntered(count: Int = 1) async {
        guard entries < count else { return }
        await withCheckedContinuation { entryWaiters.append((count, $0)) }
    }
    func complete(_ value: Value) {
        self.value = value
        let pending = waiters; waiters.removeAll()
        for waiter in pending { waiter.resume(returning: value) }
    }
}

private final class GitSessionTestOperation: NativeGitReadOperating, @unchecked Sendable {
    let operationID: UUID
    let generation: UUID
    let selection: ProjectSelectionContext
    let gate = GitSessionTestGate<NativeGitReadOperation.Outcome>()
    private let lock = NSLock()
    private var settled = false
    private var cancellations = 0
    private let heldDrain: GitSessionTestGate<Bool>?
    var cancelCount: Int { lock.withLock { cancellations } }
    var isSettled: Bool { lock.withLock { settled } }
    init(id: UUID, generation: UUID, selection: ProjectSelectionContext, heldDrain: GitSessionTestGate<Bool>? = nil) {
        operationID = id; self.generation = generation; self.selection = selection
        self.heldDrain = heldDrain
    }
    func result() async -> NativeGitReadOperation.Outcome { await gate.wait() }
    func cancel() { lock.withLock { cancellations += 1 } }
    func drain() async -> Bool {
        cancel()
        if let heldDrain { return await heldDrain.wait() }
        return isSettled
    }
    func markSettled() { lock.withLock { settled = true } }
    func finishReady(receiptID: UUID? = nil, status: GitStatusSnapshot? = nil) async throws {
        let status = try status ?? GitStatusParser.parse(Data("# branch.oid (initial)\0# branch.head main\0".utf8))
        markSettled()
        await gate.complete(.ready(.init(operationID: receiptID ?? operationID, generation: generation,
                                        selection: selection, status: status)))
    }
    func finishPreview(anchor: NativeGitPreviewSelection, receiptID: UUID? = nil) async {
        markSettled()
        await gate.complete(.previewReady(.init(operationID: receiptID ?? operationID, generation: generation,
            selection: selection, anchor: anchor, payload: .metadataOnly)))
    }
}

private final class GitSessionMutationTestOperation: NativeGitIndexMutationOperating, @unchecked Sendable {
    let operationID: UUID
    let generation: UUID
    let selection: ProjectSelectionContext
    let intent: NativeGitIndexMutationIntent
    let gate = GitSessionTestGate<NativeGitIndexMutationOperation.Outcome>()
    private let lock = NSLock()
    private var settled = false
    private var cancellations = 0
    private var completed: NativeGitIndexMutationOperation.Outcome?
    var isSettled: Bool { lock.withLock { settled } }
    var cancelCount: Int { lock.withLock { cancellations } }
    var latestOutcome: NativeGitIndexMutationOperation.Outcome? { lock.withLock { completed } }
    init(id: UUID, generation: UUID, selection: ProjectSelectionContext, intent: NativeGitIndexMutationIntent) {
        operationID = id; self.generation = generation; self.selection = selection; self.intent = intent
    }
    func result() async -> NativeGitIndexMutationOperation.Outcome { await gate.wait() }
    func cancel() { lock.withLock { cancellations += 1 } }
    func drain() async -> Bool { isSettled }
    func finish(index: NativeGitIndexMutationOperation.IndexDisposition,
                failure: NativeGitIndexMutationOperation.Failure?, settled: Bool) async {
        let outcome = NativeGitIndexMutationOperation.Outcome(operationID: operationID, generation: generation,
            selection: selection, intent: intent, index: index, blob: nil, failure: failure,
            needsInspection: index == .publicationUnknown, isSettled: settled)
        lock.withLock { self.settled = settled; completed = outcome }
        await gate.complete(outcome)
    }
    func markSettled() {
        lock.withLock {
            settled = true
            if let previous = completed {
                completed = .init(operationID: operationID, generation: generation, selection: selection,
                    intent: intent, index: previous.index, blob: nil, failure: previous.failure,
                    needsInspection: previous.needsInspection, isSettled: true)
            }
        }
    }
}
