import Foundation
import FusionCore
import XCTest
@testable import FusionMac

@MainActor
final class WorkspacePresentationCoordinatorTests: XCTestCase {
    func testSavedDraftDismissalPreservesBytesAndIsLocalUntilThatSceneChanges() async throws {
        let (coordinator, storage, session, scenes) = try await savedDraftFixture()
        let loadedBefore = await storage.document()
        let before = try XCTUnwrap(loadedBefore)
        let offered = try XCTUnwrap(session.savedDraftWindowOffer)
        session.dismissSavedDraftWindow()
        XCTAssertNil(session.savedDraftWindowID)
        let otherObserver = coordinator.claim(sceneID: UUID())
        XCTAssertEqual(otherObserver.savedDraftWindowID, offered.sceneID, "Dismissal belongs only to the requesting window")
        let flushed = await session.flush()
        XCTAssertTrue(flushed)
        let loadedAfter = await storage.document()
        let after = try XCTUnwrap(loadedAfter)
        XCTAssertEqual(try after.encoded(), try before.encoded(), "Dismiss is never a storage mutation")
        var changedLayout = scenes[2].layout
        try changedLayout.focus(try XCTUnwrap(changedLayout.panes.last?.id))
        session.update(layout: changedLayout, chatSelections: scenes[2].chatSelections,
            composerDrafts: scenes[2].composerDrafts, projectSelection: scenes[2].projectSelection)
        let unrelatedSaved = await session.flush()
        XCTAssertTrue(unrelatedSaved)
        XCTAssertNil(session.savedDraftWindowID, "An unrelated window save must not resurrect this offer")
        let reopened = coordinator.claim(sceneID: offered.sceneID)
        reopened.update(layout: scenes[1].layout, chatSelections: scenes[1].chatSelections, composerDrafts: [])
        let saved = await reopened.flush()
        XCTAssertTrue(saved)
        reopened.release()
        XCTAssertEqual(session.savedDraftWindowID, offered.sceneID, "A new revision is a new offer")
    }

    func testConfirmedSavedDraftDiscardSurvivesReloadAndPreservesOtherWindowsAndMetadata() async throws {
        let (coordinator, storage, session, scenes) = try await savedDraftFixture()
        let confirmation = try XCTUnwrap(session.makeSavedDraftDiscardConfirmation())
        XCTAssertEqual(confirmation.offer.composerDraftCount, 1)
        XCTAssertEqual(confirmation.offer.editorDraftCount, 1)
        // A harmless change in the current window must not invalidate this offer.
        var changedLayout = scenes[2].layout
        try changedLayout.focus(try XCTUnwrap(changedLayout.panes.last?.id))
        session.update(layout: changedLayout, chatSelections: scenes[2].chatSelections,
            composerDrafts: scenes[2].composerDrafts, projectSelection: scenes[2].projectSelection)
        let flushed = await session.flush()
        XCTAssertTrue(flushed)
        let discarded = await session.discardSavedDraftWindow(confirmation)
        XCTAssertTrue(discarded)
        let loadedStored = await storage.document()
        let stored = try XCTUnwrap(loadedStored)
        let target = try XCTUnwrap(stored.scenes.first { $0.sceneID == confirmation.offer.sceneID })
        XCTAssertTrue(target.composerDrafts.isEmpty)
        XCTAssertTrue(target.retainedEditorDrafts.isEmpty)
        XCTAssertEqual(target.layout, scenes[1].layout)
        XCTAssertEqual(target.chatSelections, scenes[1].chatSelections)
        XCTAssertEqual(target.projectSelection, scenes[1].projectSelection)
        XCTAssertEqual(target.editorRecoveryReserved, scenes[1].editorRecoveryReserved)
        XCTAssertEqual(target.editorRecoveryReference, scenes[1].editorRecoveryReference)
        XCTAssertEqual(stored.scenes.first { $0.sceneID == scenes[0].sceneID }, scenes[0])
        let restarted = WorkspacePresentationCoordinator(ownerID: coordinator.ownerID, storage: storage)
        await restarted.load()
        let restored = try XCTUnwrap(restarted.claim(sceneID: target.sceneID).initialPresentation)
        XCTAssertTrue(restored.composerDrafts.isEmpty)
        XCTAssertTrue(restored.retainedEditorDrafts.isEmpty)
        XCTAssertEqual(session.savedDraftWindowID, scenes[0].sceneID)
    }

    func testSavedDraftDiscardRejectsClaimedRevisedAndForeignSessionConfirmations() async throws {
        for mode in 0..<3 {
            let (coordinator, storage, session, scenes) = try await savedDraftFixture()
            let confirmation = try XCTUnwrap(session.makeSavedDraftDiscardConfirmation())
            let claimant = coordinator.claim(sceneID: confirmation.offer.sceneID)
            if mode == 1 {
                claimant.update(layout: scenes[1].layout, chatSelections: scenes[1].chatSelections, composerDrafts: [])
                let flushed = await claimant.flush()
                XCTAssertTrue(flushed)
                claimant.release()
            }
            if mode == 2 { claimant.release() }
            let before = await storage.document()
            let receiver = mode == 2 ? coordinator.claim(sceneID: UUID()) : session
            let result = await receiver.discardSavedDraftWindow(confirmation)
            XCTAssertFalse(result)
            let after = await storage.document()
            XCTAssertEqual(after, before)
        }
    }

    func testFailedSavedDraftDiscardKeepsTheOfferAndExactDraftsReopenable() async throws {
        let (coordinator, storage, session, scenes) = try await savedDraftFixture()
        let confirmation = try XCTUnwrap(session.makeSavedDraftDiscardConfirmation())
        let before = await storage.document()
        await storage.failNextReplace()
        let result = await session.discardSavedDraftWindow(confirmation)
        XCTAssertFalse(result)
        XCTAssertEqual(session.savedDraftWindowID, confirmation.offer.sceneID)
        let after = await storage.document()
        XCTAssertEqual(after, before)
        let reopened = coordinator.claim(sceneID: confirmation.offer.sceneID)
        XCTAssertEqual(reopened.initialPresentation, scenes[1])
    }

    func testUncertainSavedDraftDiscardRestoresExactDraftsBeforeFailureAndReload() async throws {
        let (coordinator, storage, session, scenes) = try await savedDraftFixture()
        let confirmation = try XCTUnwrap(session.makeSavedDraftDiscardConfirmation())
        await storage.failAfterCommittingNextReplace()
        let discarded = await session.discardSavedDraftWindow(confirmation)
        XCTAssertFalse(discarded, "Uncertain replacement never acknowledges discard")
        XCTAssertEqual(session.savedDraftWindowID, confirmation.offer.sceneID)
        let document = await storage.document()
        XCTAssertEqual(document?.scenes.first { $0.sceneID == scenes[1].sceneID }, scenes[1])
        let restarted = WorkspacePresentationCoordinator(ownerID: coordinator.ownerID, storage: storage)
        await restarted.load()
        XCTAssertEqual(restarted.claim(sceneID: scenes[1].sceneID).initialPresentation, scenes[1])
    }

    func testFailedDiscardRepairKeepsReopenableDraftsAndRequiresDurableRetry() async throws {
        let (coordinator, storage, session, scenes) = try await savedDraftFixture()
        let confirmation = try XCTUnwrap(session.makeSavedDraftDiscardConfirmation())
        await storage.failAfterCommitAndFailRepair()
        let discarded = await session.discardSavedDraftWindow(confirmation)
        XCTAssertFalse(discarded)
        XCTAssertEqual(session.savedDraftWindowID, confirmation.offer.sceneID)
        XCTAssertNotNil(session.notice)
        XCTAssertFalse(session.canContinueWithoutSaving)
        session.continueWithoutSaving()
        XCTAssertFalse(session.isSavingDisabled)
        let reopened = coordinator.claim(sceneID: confirmation.offer.sceneID)
        XCTAssertEqual(reopened.initialPresentation, scenes[1])
        reopened.release()
        let restored = await session.retrySave()
        XCTAssertTrue(restored)
        let restarted = WorkspacePresentationCoordinator(ownerID: coordinator.ownerID, storage: storage)
        await restarted.load()
        XCTAssertEqual(restarted.claim(sceneID: scenes[1].sceneID).initialPresentation, scenes[1])
    }

    func testDiscardReadbackFailureRetainsDurabilityDebtUntilVerifiedRetryAndReload() async throws {
        let (coordinator, storage, session, scenes) = try await savedDraftFixture()
        let confirmation = try XCTUnwrap(session.makeSavedDraftDiscardConfirmation())
        await storage.failAfterCommittingNextReplace()
        await storage.failNextLoad()
        let discarded = await session.discardSavedDraftWindow(confirmation)
        XCTAssertFalse(discarded)
        XCTAssertEqual(session.savedDraftWindowID, confirmation.offer.sceneID)
        XCTAssertFalse(session.canContinueWithoutSaving, "Unavailable readback cannot waive uncertain draft retention")
        session.continueWithoutSaving()
        XCTAssertFalse(session.isSavingDisabled)
        let restored = await session.retrySave()
        XCTAssertTrue(restored)
        XCTAssertNil(session.notice)
        let document = await storage.document()
        XCTAssertEqual(document?.scenes.first { $0.sceneID == scenes[1].sceneID }, scenes[1])
        let restarted = WorkspacePresentationCoordinator(ownerID: coordinator.ownerID, storage: storage)
        await restarted.load()
        XCTAssertEqual(restarted.claim(sceneID: scenes[1].sceneID).initialPresentation, scenes[1])
    }

    func testDiscardDebtRefusesRebasingOverUnrecognizedExternalDocument() async throws {
        let (coordinator, storage, session, scenes) = try await savedDraftFixture()
        let confirmation = try XCTUnwrap(session.makeSavedDraftDiscardConfirmation())
        await storage.failAfterCommittingNextReplace()
        await storage.failNextLoad()
        let discarded = await session.discardSavedDraftWindow(confirmation)
        XCTAssertFalse(discarded)
        let current = await storage.document()
        let cleared = try XCTUnwrap(current)
        let external = try WorkspacePresentationDocument(profileID: coordinator.ownerID, revision: cleared.revision + 1,
            preferredSceneID: scenes[0].sceneID, scenes: cleared.scenes)
        let changed = try await storage.replace(external, expecting: cleared)
        XCTAssertTrue(changed)
        let restored = await session.retrySave()
        XCTAssertFalse(restored, "A discard retry may only rebase its own exact known candidates")
        let after = await storage.document()
        XCTAssertEqual(after, external)
        XCTAssertFalse(session.canContinueWithoutSaving)
        XCTAssertEqual(coordinator.claim(sceneID: scenes[1].sceneID).initialPresentation, scenes[1])
    }

    func testHeldDraftDiscardPublishesOnlyAfterSaveAndCannotLeaseItsTargetMidWrite() async throws {
        let (coordinator, storage, session, scenes) = try await savedDraftFixture()
        let confirmation = try XCTUnwrap(session.makeSavedDraftDiscardConfirmation())
        await storage.holdNextReplace()
        let operation = Task { await session.discardSavedDraftWindow(confirmation) }
        await storage.waitUntilReplaceEntered()
        XCTAssertEqual(session.savedDraftWindowID, confirmation.offer.sceneID)
        XCTAssertTrue(session.isDiscardingSavedDraft)
        let during = await storage.document()
        XCTAssertEqual(during?.scenes.first { $0.sceneID == scenes[1].sceneID }, scenes[1])
        let competing = coordinator.claim(sceneID: confirmation.offer.sceneID)
        XCTAssertNotEqual(competing.sceneID, confirmation.offer.sceneID, "An in-flight discard reserves its exact unleased target")
        XCTAssertNil(competing.initialPresentation)
        var changed = scenes[2].layout
        try changed.focus(try XCTUnwrap(changed.panes.last?.id))
        session.update(layout: changed, chatSelections: scenes[2].chatSelections,
            projectSelection: scenes[2].projectSelection)
        await storage.releaseReplace()
        let discarded = await operation.value
        XCTAssertTrue(discarded)
        let document = await storage.document()
        XCTAssertEqual(document?.scenes.first { $0.sceneID == session.sceneID }?.layout, changed)
        XCTAssertTrue(document?.scenes.first { $0.sceneID == scenes[1].sceneID }?.composerDrafts.isEmpty == true)
        XCTAssertTrue(document?.scenes.first { $0.sceneID == scenes[1].sceneID }?.retainedEditorDrafts.isEmpty == true)
    }

    func testStaleDisplayedDraftActionsCannotDismissOrConfirmTheNextOffer() async throws {
        let (coordinator, _, session, _) = try await savedDraftFixture()
        let old = try XCTUnwrap(session.savedDraftWindowOffer)
        let claimed = coordinator.claim(sceneID: old.sceneID)
        let next = try XCTUnwrap(session.savedDraftWindowOffer)
        XCTAssertNotEqual(old.sceneID, next.sceneID)
        session.dismissSavedDraftWindow(old)
        XCTAssertEqual(session.savedDraftWindowOffer, next)
        XCTAssertNil(session.makeSavedDraftDiscardConfirmation(old))
        claimed.release()
    }

    private func savedDraftFixture() async throws -> (WorkspacePresentationCoordinator, PresentationCoordinatorStorage,
        WorkspacePresentationSession, [WorkspaceScenePresentation]) {
        let owner = LocalProfileID()
        let scenes = try (0..<3).map { index in
            let layout = WorkspaceLayout(preset: .chatCode)
            let chat = try XCTUnwrap(layout.panes.first { $0.kind == .chat }?.id)
            let code = try XCTUnwrap(layout.panes.first { $0.kind == .code }?.id)
            let reference = try WorkspaceEditorRecoveryReference(snapshotID: UUID(), revision: 1, slot: .a,
                sha256: String(repeating: "a", count: 64), editorLayoutFingerprint: String(repeating: "b", count: 64))
            let project = try XCTUnwrap(NativeChatProjectReference.forFolder(URL(fileURLWithPath: "/synthetic/saved-draft-\(index)"), displayName: "Synthetic"))
            return try WorkspaceScenePresentation(sceneID: UUID(), revision: 1, layout: layout,
                chatSelections: selections(for: layout), composerDrafts: [
                    .init(ownerID: owner, paneID: chat, threadID: nil, revision: UUID(), text: "Composer \(index)")
                ], retainedEditorDrafts: [
                    .init(id: UUID(), paneID: code, name: "Unsaved \(index)", bytes: Data("Editor \(index)\n".utf8), format: .utf8)
                ], projectSelection: .remembered(grantID: ProjectGrantID(), reference: project),
                editorRecoveryReserved: true, editorRecoveryReference: reference)
        }
        let storage = PresentationCoordinatorStorage(try WorkspacePresentationDocument(profileID: owner, revision: 1,
            preferredSceneID: scenes[2].sceneID, scenes: scenes))
        let coordinator = WorkspacePresentationCoordinator(ownerID: owner, storage: storage)
        await coordinator.load()
        return (coordinator, storage, coordinator.claim(sceneID: nil), scenes)
    }

    func testSavedDraftWindowsCanBeReopenedWithoutMovingASecondWindowsDrafts() async throws {
        let owner = LocalProfileID()
        let scenes = try (1...2).map { number in
            let layout = WorkspaceLayout()
            return try WorkspaceScenePresentation(sceneID: UUID(), revision: 1, layout: layout,
                chatSelections: selections(for: layout), composerDrafts: [
                    .init(ownerID: owner, paneID: layout.focusedPaneID, threadID: nil,
                          revision: UUID(), text: "Window \(number)")
                ])
        }
        let disk = WorkspacePresentationMemoryStorage(try WorkspacePresentationDocument(profileID: owner,
            revision: 1, preferredSceneID: scenes[1].sceneID, scenes: scenes))
        let coordinator = WorkspacePresentationCoordinator(ownerID: owner, storage: disk)
        await coordinator.load()
        let opened = coordinator.claim(sceneID: nil)
        XCTAssertEqual(opened.initialPresentation, scenes[1])
        let offeredID = try XCTUnwrap(opened.savedDraftWindowID)
        XCTAssertEqual(offeredID, scenes[0].sceneID)
        let other = coordinator.claim(sceneID: offeredID)
        XCTAssertEqual(other.initialPresentation, scenes[0])
        XCTAssertNil(opened.savedDraftWindowID)
        other.release()
        XCTAssertEqual(opened.savedDraftWindowID, offeredID)
    }

    func testProjectLayoutsRoundTripAndReuseOnlyCurrentWindowPaneIDs() async throws {
        let owner = LocalProfileID(), storage = WorkspacePresentationMemoryStorage()
        let coordinator = WorkspacePresentationCoordinator(ownerID: owner, storage: storage)
        await coordinator.load()
        let first = coordinator.claim(sceneID: UUID()), second = coordinator.claim(sceneID: UUID())
        let firstGrant = ProjectGrantID(), secondGrant = ProjectGrantID()
        let firstProject = try XCTUnwrap(NativeChatProjectReference.forFolder(
            URL(fileURLWithPath: "/synthetic/project-one"), displayName: "Fixture One"))
        let secondProject = try XCTUnwrap(NativeChatProjectReference.forFolder(
            URL(fileURLWithPath: "/synthetic/project-two"), displayName: "Fixture Two"))
        var firstLayout = WorkspaceLayout(preset: .twoChats)
        let secondLayout = WorkspaceLayout(preset: .chatCode)
        let focused = firstLayout.panes[1].id
        let frame = try XCTUnwrap(WorkspacePaneFrame(x: 10, y: 10, width: 500, height: 400))
        try firstLayout.setPoppedPane(focused, frame: frame)
        try firstLayout.focus(focused)
        let draft = try WorkspaceComposerDraft(ownerID: owner, paneID: focused, threadID: nil,
                                                revision: UUID(), text: "Durable fixture draft")
        first.update(layout: firstLayout, chatSelections: selections(for: firstLayout), composerDrafts: [draft],
                     projectSelection: .remembered(grantID: firstGrant, reference: firstProject), rememberProjectLayout: true)
        second.update(layout: secondLayout, chatSelections: selections(for: secondLayout),
                      projectSelection: .remembered(grantID: secondGrant, reference: secondProject), rememberProjectLayout: true)
        let saved = await second.flush()
        XCTAssertTrue(saved)
        let storedDocument = await storage.load()
        let document = try XCTUnwrap(storedDocument)
        XCTAssertEqual(try WorkspacePresentationDocument.decode(document.encoded()), document)
        let restored = WorkspacePresentationCoordinator(ownerID: owner, storage: storage)
        await restored.load()
        let firstAgain = restored.claim(sceneID: first.sceneID)
        XCTAssertEqual(firstAgain.initialPresentation?.composerDrafts, [draft])
        XCTAssertEqual(firstAgain.initialPresentation?.layout.poppedPanes[focused], frame)
        let snapshot = try XCTUnwrap(firstAgain.projectLayout(firstGrant))
        XCTAssertTrue(snapshot.poppedPanes.isEmpty)
        XCTAssertEqual(firstAgain.projectLayout(secondGrant), secondLayout)
        let projected = try secondLayout.restoringProjectArrangement(snapshot)
        XCTAssertTrue(Set(secondLayout.panes.map(\.id)).isSubset(of: Set(projected.panes.map(\.id))))
        XCTAssertTrue(Set(firstLayout.panes.map(\.id)).isDisjoint(with: Set(projected.panes.map(\.id))))
        XCTAssertEqual(projected.panes.map(\.kind), [.chat, .chat, .code])
        XCTAssertEqual(projected.panes.first { $0.id == projected.focusedPaneID }?.kind, .chat)
        firstAgain.release()
        XCTAssertNil(firstAgain.projectLayout(firstGrant))
    }

    func testEncodedDraftOverflowRefusesFlushWithoutReplacingOrWaivingPriorDocument() async throws {
        let owner = LocalProfileID(), storage = PresentationCoordinatorStorage()
        let coordinator = WorkspacePresentationCoordinator(ownerID: owner, storage: storage)
        await coordinator.load()
        let session = coordinator.claim(sceneID: nil), layout = WorkspaceLayout()
        session.update(layout: layout, chatSelections: selections(for: layout))
        let firstFlush = await session.flush()
        XCTAssertTrue(firstFlush)
        let prior = await storage.document()
        let pane = try XCTUnwrap(layout.panes.first(where: { $0.kind == .chat })?.id)
        let drafts = try (0..<2).map { _ in
            try WorkspaceComposerDraft(ownerID: owner, paneID: pane, threadID: UUID(), revision: UUID(),
                text: String(repeating: "\u{0}", count: WorkspaceComposerDraft.maximumTextBytes))
        }
        session.update(layout: layout, chatSelections: selections(for: layout), composerDrafts: drafts)
        let refused = await session.flush()
        XCTAssertFalse(refused)
        XCTAssertFalse(session.canContinueWithoutSaving)
        let after = await storage.document()
        XCTAssertEqual(after, prior)
    }

    func testDraftBearingRetiredScenesAreNeverEvictedToFitANewScene() async throws {
        let owner = LocalProfileID()
        let scenes = try (0..<WorkspacePresentationDocument.maximumScenes).map { _ in
            let layout = WorkspaceLayout()
            let pane = try XCTUnwrap(layout.panes.first(where: { $0.kind == .chat })?.id)
            return try WorkspaceScenePresentation(sceneID: UUID(), revision: 1, layout: layout,
                chatSelections: selections(for: layout), composerDrafts: [
                    .init(ownerID: owner, paneID: pane, threadID: nil, revision: UUID(), text: "retained")
                ])
        }
        let prior = try WorkspacePresentationDocument(profileID: owner, revision: 1,
            preferredSceneID: scenes.first?.sceneID, scenes: scenes)
        let storage = PresentationCoordinatorStorage(prior)
        let coordinator = WorkspacePresentationCoordinator(ownerID: owner, storage: storage)
        await coordinator.load()
        let session = coordinator.claim(sceneID: UUID()), layout = WorkspaceLayout()
        session.update(layout: layout, chatSelections: selections(for: layout))
        let refused = await session.flush()
        XCTAssertFalse(refused)
        let after = await storage.document()
        XCTAssertEqual(after, prior)
    }

    func testUncertainDraftWriteCannotBeWaivedAndRetryRestoresExactBytes() async throws {
        let owner = LocalProfileID(), storage = PresentationCoordinatorStorage()
        let coordinator = WorkspacePresentationCoordinator(ownerID: owner, storage: storage)
        await coordinator.load()
        let session = coordinator.claim(sceneID: nil), layout = WorkspaceLayout()
        let pane = try XCTUnwrap(layout.panes.first(where: { $0.kind == .chat })?.id)
        let draft = try WorkspaceComposerDraft(ownerID: owner, paneID: pane, threadID: UUID(),
            revision: UUID(), text: " \ne\u{301}\n ")
        await storage.failAfterCommittingNextReplace()
        session.update(layout: layout, chatSelections: selections(for: layout), composerDrafts: [draft])
        let failed = await session.flush()
        XCTAssertFalse(failed)
        XCTAssertFalse(session.canContinueWithoutSaving)
        session.continueWithoutSaving()
        XCTAssertFalse(session.isSavingDisabled)
        let retried = await session.retrySave()
        XCTAssertTrue(retried)
        let restart = WorkspacePresentationCoordinator(ownerID: owner, storage: storage)
        await restart.load()
        let restored = try XCTUnwrap(restart.claim(sceneID: nil).initialPresentation?.composerDrafts.first)
        XCTAssertEqual(Array(restored.text.utf8), Array(draft.text.utf8))
    }

    func testReadOnlyOrPreviouslyOptedOutLayoutCannotAcknowledgeNewDraft() async throws {
        for readOnly in [false, true] {
            let owner = LocalProfileID(), storage = PresentationCoordinatorStorage()
            if readOnly { await storage.failNextLoad() }
            let coordinator = WorkspacePresentationCoordinator(ownerID: owner, storage: storage)
            await coordinator.load()
            let session = coordinator.claim(sceneID: nil), layout = WorkspaceLayout()
            if !readOnly {
                await storage.failNextReplace()
                session.update(layout: layout, chatSelections: selections(for: layout))
                let failed = await session.flush()
                XCTAssertFalse(failed)
                session.continueWithoutSaving()
                XCTAssertTrue(session.isSavingDisabled)
            }
            let pane = try XCTUnwrap(layout.panes.first(where: { $0.kind == .chat })?.id)
            let draft = try WorkspaceComposerDraft(ownerID: owner, paneID: pane, threadID: nil,
                revision: UUID(), text: "still unsaved")
            session.update(layout: layout, chatSelections: selections(for: layout), composerDrafts: [draft])
            let flushed = await session.flush()
            XCTAssertFalse(flushed, "Layout opt-out/read-only is never draft durability")
        }
    }

    func testFreshSessionSavesAndRestartClaimsPreferredPresentation() async throws {
        let owner = LocalProfileID(), storage = PresentationCoordinatorStorage()
        let firstCoordinator = WorkspacePresentationCoordinator(ownerID: owner, storage: storage)
        await firstCoordinator.load()
        let first = firstCoordinator.claim(sceneID: nil)
        XCTAssertNil(first.initialPresentation)

        let layout = WorkspaceLayout()
        first.update(layout: layout, chatSelections: selections(for: layout))
        let saved = await first.flush()
        XCTAssertTrue(saved)
        first.release()

        let restarted = WorkspacePresentationCoordinator(ownerID: owner, storage: storage)
        await restarted.load()
        let restored = restarted.claim(sceneID: nil)
        let presentation = try XCTUnwrap(restored.initialPresentation)
        XCTAssertEqual(restored.sceneID, first.sceneID)
        XCTAssertEqual(presentation.sceneID, first.sceneID)
        XCTAssertEqual(presentation.layout, layout)
        XCTAssertEqual(presentation.chatSelections, selections(for: layout))
    }

    func testTwoNilClaimsAreDistinctSessions() async {
        let coordinator = WorkspacePresentationCoordinator(
            ownerID: LocalProfileID(), storage: PresentationCoordinatorStorage()
        )
        await coordinator.load()

        let first = coordinator.claim(sceneID: nil)
        let second = coordinator.claim(sceneID: nil)

        XCTAssertNotEqual(first.sceneID, second.sceneID)
        XCTAssertNil(first.initialPresentation)
        XCTAssertNil(second.initialPresentation)
    }

    func testClaimingAnAlreadyLeasedSceneCreatesFreshSceneAndPaneIdentities() async throws {
        let owner = LocalProfileID(), sceneID = UUID()
        let restoredLayout = WorkspaceLayout()
        let restoredScene = try scene(
            id: sceneID, revision: 1, layout: restoredLayout
        )
        let document = try WorkspacePresentationDocument(
            profileID: owner, revision: 1, preferredSceneID: sceneID, scenes: [restoredScene]
        )
        let storage = PresentationCoordinatorStorage(document)
        let coordinator = WorkspacePresentationCoordinator(ownerID: owner, storage: storage)
        await coordinator.load()

        let claimed = coordinator.claim(sceneID: sceneID)
        let collision = coordinator.claim(sceneID: sceneID)
        XCTAssertEqual(claimed.sceneID, sceneID)
        XCTAssertEqual(claimed.initialPresentation, restoredScene)
        XCTAssertNotEqual(collision.sceneID, sceneID)
        XCTAssertNil(collision.initialPresentation)

        let freshLayout = WorkspaceLayout()
        collision.update(layout: freshLayout, chatSelections: selections(for: freshLayout))
        let didFlush = await collision.flush()
        XCTAssertTrue(didFlush)
        let savedDocument = await storage.document()
        let saved = try XCTUnwrap(savedDocument)
        let freshScene = try XCTUnwrap(saved.scenes.first(where: { $0.sceneID == collision.sceneID }))
        XCTAssertTrue(Set(freshScene.layout.panes.map(\.id)).isDisjoint(with: Set(restoredLayout.panes.map(\.id))))
    }

    func testReleasedSessionCannotUpdateOrReleaseReplacementLease() async throws {
        let owner = LocalProfileID(), storage = PresentationCoordinatorStorage()
        let coordinator = WorkspacePresentationCoordinator(ownerID: owner, storage: storage)
        await coordinator.load()
        let stale = coordinator.claim(sceneID: nil)
        let sceneID = stale.sceneID
        stale.release()

        let current = coordinator.claim(sceneID: sceneID)
        let staleLayout = WorkspaceLayout()
        stale.update(layout: staleLayout, chatSelections: selections(for: staleLayout))
        stale.release()

        var currentLayout = WorkspaceLayout()
        _ = try currentLayout.add(.code)
        current.update(layout: currentLayout, chatSelections: selections(for: currentLayout))
        let didFlush = await current.flush()
        XCTAssertTrue(didFlush)

        let savedDocument = await storage.document()
        let document = try XCTUnwrap(savedDocument)
        let scene = try XCTUnwrap(document.scenes.first(where: { $0.sceneID == sceneID }))
        XCTAssertEqual(scene.layout, currentLayout)
        let replacements = await storage.replaceCount()
        XCTAssertEqual(replacements, 1)
    }

    func testUpdatesQueuedDuringHeldWritePersistLatestSnapshot() async throws {
        let owner = LocalProfileID(), storage = PresentationCoordinatorStorage()
        let coordinator = WorkspacePresentationCoordinator(ownerID: owner, storage: storage)
        await coordinator.load()
        let session = coordinator.claim(sceneID: nil)
        await storage.holdNextReplace()

        let firstLayout = WorkspaceLayout()
        session.update(layout: firstLayout, chatSelections: selections(for: firstLayout))
        await storage.waitUntilReplaceEntered()

        var latestLayout = WorkspaceLayout()
        _ = try latestLayout.add(.code)
        session.update(layout: latestLayout, chatSelections: selections(for: latestLayout))
        await storage.releaseReplace()

        let didFlush = await session.flush()
        XCTAssertTrue(didFlush)
        let savedDocument = await storage.document()
        let document = try XCTUnwrap(savedDocument)
        let scene = try XCTUnwrap(document.scenes.first(where: { $0.sceneID == session.sceneID }))
        XCTAssertEqual(document.revision, 2)
        XCTAssertEqual(scene.revision, 2)
        XCTAssertEqual(scene.layout, latestLayout)
        let replacements = await storage.replaceCount()
        XCTAssertEqual(replacements, 2)
    }

    func testUncertainReplacementReadbackRequiresExplicitRetryAtNextDocumentRevision() async throws {
        let owner = LocalProfileID(), storage = PresentationCoordinatorStorage()
        let coordinator = WorkspacePresentationCoordinator(ownerID: owner, storage: storage)
        await coordinator.load()
        let session = coordinator.claim(sceneID: nil)
        await storage.failAfterCommittingNextReplace()

        let layout = WorkspaceLayout()
        session.update(layout: layout, chatSelections: selections(for: layout))

        let firstFlush = await session.flush()
        XCTAssertFalse(firstFlush)
        XCTAssertNotNil(coordinator.notice)
        let savedDocument = await storage.document()
        let document = try XCTUnwrap(savedDocument)
        XCTAssertEqual(document.revision, 1)
        XCTAssertEqual(document.scenes.first?.layout, layout)
        let replacements = await storage.replaceCount()
        let loads = await storage.loadCount()
        XCTAssertEqual(replacements, 1)
        XCTAssertEqual(loads, 2, "The post-commit failure was reconciled by an exact readback")

        let didRetry = await session.retrySave()
        XCTAssertTrue(didRetry)
        XCTAssertNil(coordinator.notice)
        let retriedStoredDocument = await storage.document()
        let retriedDocument = try XCTUnwrap(retriedStoredDocument)
        XCTAssertEqual(retriedDocument.revision, 2)
        XCTAssertEqual(retriedDocument.scenes.first?.layout, layout)
        let retriedReplacementCount = await storage.replaceCount()
        XCTAssertEqual(retriedReplacementCount, 2)
    }

    func testLoadFailureLeavesTemporarySessionAndDoesNotWritePersistedDocument() async throws {
        let owner = LocalProfileID(), sceneID = UUID(), layout = WorkspaceLayout()
        let preserved = try WorkspacePresentationDocument(
            profileID: owner, revision: 1, preferredSceneID: sceneID,
            scenes: [try scene(id: sceneID, revision: 1, layout: layout)]
        )
        let storage = PresentationCoordinatorStorage(preserved)
        await storage.failNextLoad()
        let coordinator = WorkspacePresentationCoordinator(ownerID: owner, storage: storage)
        await coordinator.load()
        let temporary = coordinator.claim(sceneID: nil)

        XCTAssertNil(temporary.initialPresentation)
        let temporaryLayout = WorkspaceLayout()
        temporary.update(layout: temporaryLayout, chatSelections: selections(for: temporaryLayout))
        let didFlush = await temporary.flush()
        XCTAssertTrue(didFlush)
        XCTAssertNotNil(coordinator.notice)
        let saved = await storage.document()
        let replacements = await storage.replaceCount()
        XCTAssertEqual(saved, preserved)
        XCTAssertEqual(replacements, 0)
    }

    func testFailedReplacementRequiresExplicitRetry() async throws {
        let owner = LocalProfileID(), storage = PresentationCoordinatorStorage()
        let coordinator = WorkspacePresentationCoordinator(ownerID: owner, storage: storage)
        await coordinator.load()
        let session = coordinator.claim(sceneID: nil)
        await storage.failNextReplace()

        let layout = WorkspaceLayout()
        session.update(layout: layout, chatSelections: selections(for: layout))

        let firstFlush = await session.flush()
        XCTAssertFalse(firstFlush)
        XCTAssertNotNil(coordinator.notice)
        let afterFailure = await storage.document()
        let firstReplacementCount = await storage.replaceCount()
        XCTAssertNil(afterFailure)
        XCTAssertEqual(firstReplacementCount, 1)

        let didRetry = await session.retrySave()
        XCTAssertTrue(didRetry)
        XCTAssertNil(coordinator.notice)
        let afterRetry = await storage.document()
        let replacementCount = await storage.replaceCount()
        XCTAssertEqual(afterRetry?.revision, 1)
        XCTAssertEqual(replacementCount, 2)
    }

    func testContinueWithoutSavingRetainsLatestMemorySnapshotForExplicitRetry() async throws {
        let owner = LocalProfileID(), storage = PresentationCoordinatorStorage()
        let coordinator = WorkspacePresentationCoordinator(ownerID: owner, storage: storage)
        await coordinator.load()
        let session = coordinator.claim(sceneID: nil)
        await storage.failNextReplace()

        let firstLayout = WorkspaceLayout()
        session.update(layout: firstLayout, chatSelections: selections(for: firstLayout))
        let firstFlush = await session.flush()
        XCTAssertFalse(firstFlush)
        session.continueWithoutSaving()

        var laterLayout = WorkspaceLayout()
        _ = try laterLayout.add(.code)
        session.update(layout: laterLayout, chatSelections: selections(for: laterLayout))
        let disabledFlush = await session.flush()
        XCTAssertTrue(disabledFlush)
        let replacements = await storage.replaceCount()
        let document = await storage.document()
        XCTAssertEqual(replacements, 1)
        XCTAssertNil(document)
        XCTAssertEqual(
            coordinator.notice,
            "Window layouts are not being saved for this session. Your previous saved layouts are retained."
        )

        let didRetry = await session.retrySave()
        XCTAssertTrue(didRetry)
        let retriedStoredDocument = await storage.document()
        let retriedDocument = try XCTUnwrap(retriedStoredDocument)
        let retriedScene = try XCTUnwrap(retriedDocument.scenes.first(where: { $0.sceneID == session.sceneID }))
        XCTAssertEqual(retriedDocument.revision, 1)
        XCTAssertEqual(retriedScene.revision, 2)
        XCTAssertEqual(retriedScene.layout, laterLayout)
        let retriedReplacementCount = await storage.replaceCount()
        XCTAssertEqual(retriedReplacementCount, 2)
    }

    func testInvalidChatSelectionMappingLeavesSceneUnrecordedAndFlushRefusesSuccess() async {
        let storage = PresentationCoordinatorStorage()
        let coordinator = WorkspacePresentationCoordinator(ownerID: LocalProfileID(), storage: storage)
        await coordinator.load()
        let session = coordinator.claim(sceneID: nil)
        let layout = WorkspaceLayout()

        session.update(layout: layout, chatSelections: [])

        let didFlush = await session.flush()
        XCTAssertFalse(didFlush)
        XCTAssertNotNil(coordinator.notice)
        let replacements = await storage.replaceCount()
        XCTAssertEqual(replacements, 0)
    }

    func testInvalidUpdateDuringHeldWriteMakesAwaitingFlushFailWithoutSavingAnotherGeneration() async {
        let storage = PresentationCoordinatorStorage()
        let coordinator = WorkspacePresentationCoordinator(ownerID: LocalProfileID(), storage: storage)
        await coordinator.load()
        let session = coordinator.claim(sceneID: nil)
        let validLayout = WorkspaceLayout()
        await storage.holdNextReplace()
        session.update(layout: validLayout, chatSelections: selections(for: validLayout))
        await storage.waitUntilReplaceEntered()

        let flushEntered = expectation(description: "flush started while replacement is held")
        let awaitingFlush = Task { @MainActor in
            flushEntered.fulfill()
            return await session.flush()
        }
        await fulfillment(of: [flushEntered], timeout: 1)
        session.update(layout: validLayout, chatSelections: [])
        await storage.releaseReplace()
        let didFlush = await awaitingFlush.value

        XCTAssertFalse(didFlush)
        XCTAssertNotNil(coordinator.notice)
        let replacements = await storage.replaceCount()
        let savedDocument = await storage.document()
        XCTAssertEqual(replacements, 1)
        XCTAssertEqual(savedDocument?.revision, 1)
        XCTAssertEqual(savedDocument?.scenes.first?.layout, validLayout)
    }

    func testContinueWithoutSavingIsRefusedWhileHeldSaveThenKeepsLaterUpdateOffDisk() async throws {
        let storage = PresentationCoordinatorStorage()
        let coordinator = WorkspacePresentationCoordinator(ownerID: LocalProfileID(), storage: storage)
        await coordinator.load()
        let session = coordinator.claim(sceneID: nil)
        let savedLayout = WorkspaceLayout()
        await storage.holdNextReplace()
        session.update(layout: savedLayout, chatSelections: selections(for: savedLayout))
        await storage.waitUntilReplaceEntered()

        let flushEntered = expectation(description: "flush waits for the held successful replacement")
        let awaitingFlush = Task { @MainActor in
            flushEntered.fulfill()
            return await session.flush()
        }
        await fulfillment(of: [flushEntered], timeout: 1)

        session.update(layout: savedLayout, chatSelections: [])
        XCTAssertNotNil(coordinator.notice)
        XCTAssertTrue(coordinator.isSaving)
        XCTAssertFalse(coordinator.canContinueWithoutSaving)
        session.continueWithoutSaving()
        XCTAssertFalse(coordinator.isSavingDisabled)
        XCTAssertFalse(session.canContinueWithoutSaving)

        await storage.releaseReplace()
        let didFlush = await awaitingFlush.value
        XCTAssertFalse(didFlush)
        XCTAssertFalse(coordinator.isSaving)
        XCTAssertTrue(coordinator.canContinueWithoutSaving)

        session.continueWithoutSaving()
        XCTAssertTrue(coordinator.isSavingDisabled)
        var laterLayout = WorkspaceLayout()
        _ = try laterLayout.add(.code)
        session.update(layout: laterLayout, chatSelections: selections(for: laterLayout))
        let disabledFlush = await session.flush()
        XCTAssertTrue(disabledFlush)

        let stored = await storage.document()
        let storedDocument = try XCTUnwrap(stored)
        XCTAssertEqual(storedDocument.scenes.first?.layout, savedLayout)
        let replacements = await storage.replaceCount()
        XCTAssertEqual(replacements, 1)
    }

    func testSynchronousRetryAdmissionBlocksSameTurnContinueAndLaterOptOutStaysDisabled() async throws {
        let storage = PresentationCoordinatorStorage()
        let coordinator = WorkspacePresentationCoordinator(ownerID: LocalProfileID(), storage: storage)
        await coordinator.load()
        let session = coordinator.claim(sceneID: nil)
        let firstLayout = WorkspaceLayout()
        await storage.failNextReplace()
        session.update(layout: firstLayout, chatSelections: selections(for: firstLayout))

        let failedFlush = await session.flush()
        XCTAssertFalse(failedFlush)
        XCTAssertNotNil(coordinator.notice)

        await storage.holdNextReplace()
        session.requestRetrySave()
        XCTAssertTrue(coordinator.isSaving)
        XCTAssertFalse(session.canContinueWithoutSaving)
        session.continueWithoutSaving()
        XCTAssertFalse(session.isSavingDisabled)
        await storage.waitUntilReplaceEntered()
        await storage.releaseReplace()

        let retriedFlush = await session.flush()
        XCTAssertTrue(retriedFlush)
        let retriedStoredDocument = await storage.document()
        let afterRetry = try XCTUnwrap(retriedStoredDocument)
        XCTAssertEqual(afterRetry.revision, 1)
        XCTAssertEqual(afterRetry.scenes.first?.layout, firstLayout)

        var laterLayout = WorkspaceLayout()
        _ = try laterLayout.add(.code)
        await storage.failNextReplace()
        session.update(layout: laterLayout, chatSelections: selections(for: laterLayout))
        let laterFailure = await session.flush()
        XCTAssertFalse(laterFailure)
        XCTAssertTrue(session.canContinueWithoutSaving)

        session.continueWithoutSaving()
        XCTAssertTrue(session.isSavingDisabled)
        let finalFlush = await session.flush()
        XCTAssertTrue(finalFlush)
        XCTAssertTrue(session.isSavingDisabled)
        let finalStoredDocument = await storage.document()
        let finalDocument = try XCTUnwrap(finalStoredDocument)
        let replacements = await storage.replaceCount()
        XCTAssertEqual(finalDocument.revision, 1)
        XCTAssertEqual(finalDocument.scenes.first?.layout, firstLayout)
        XCTAssertEqual(replacements, 3)
    }

    func testReturningToExactPreviouslyValidPresentationClearsUnrecordedFailure() async {
        let storage = PresentationCoordinatorStorage()
        let coordinator = WorkspacePresentationCoordinator(ownerID: LocalProfileID(), storage: storage)
        await coordinator.load()
        let session = coordinator.claim(sceneID: nil)
        let layout = WorkspaceLayout()
        let validSelections = selections(for: layout)

        session.update(layout: layout, chatSelections: validSelections)
        let firstFlush = await session.flush()
        XCTAssertTrue(firstFlush)

        session.update(layout: layout, chatSelections: [])
        let rejectedFlush = await session.flush()
        XCTAssertFalse(rejectedFlush)

        session.update(layout: layout, chatSelections: validSelections)
        let recoveredFlush = await session.flush()
        XCTAssertTrue(recoveredFlush)
        XCTAssertNil(coordinator.notice)
        let replacements = await storage.replaceCount()
        XCTAssertEqual(replacements, 1)
    }

    func testConcurrentLoadsShareOneStorageReadAndPublishOneCoordinatorState() async {
        let owner = LocalProfileID(), storage = PresentationCoordinatorStorage()
        let coordinator = WorkspacePresentationCoordinator(ownerID: owner, storage: storage)
        await storage.holdNextLoad()

        let first = Task { await coordinator.load() }
        await storage.waitUntilLoadEntered()
        let second = Task { await coordinator.load() }
        await storage.releaseLoad()
        await first.value
        await second.value

        let loads = await storage.loadCount()
        XCTAssertEqual(loads, 1)
        XCTAssertNil(coordinator.notice)
        XCTAssertNil(coordinator.claim(sceneID: nil).initialPresentation)
    }

    func testSixtyFifthSceneEvictsLeastRecentUnleasedRecordAndPreservesLiveClaim() async throws {
        let owner = LocalProfileID()
        let sceneIDs = (0..<WorkspacePresentationDocument.maximumScenes).map { _ in UUID() }
        let storedScenes = try sceneIDs.map { id in
            let layout = WorkspaceLayout()
            return try scene(id: id, revision: 1, layout: layout)
        }
        let initial = try WorkspacePresentationDocument(
            profileID: owner, revision: 1, preferredSceneID: sceneIDs.last, scenes: storedScenes
        )
        let storage = PresentationCoordinatorStorage(initial)
        let coordinator = WorkspacePresentationCoordinator(ownerID: owner, storage: storage)
        await coordinator.load()

        let live = coordinator.claim(sceneID: sceneIDs[0])
        let newSceneID = UUID()
        let newSession = coordinator.claim(sceneID: newSceneID)
        let layout = WorkspaceLayout()
        newSession.update(layout: layout, chatSelections: selections(for: layout))

        let didFlush = await newSession.flush()
        XCTAssertTrue(didFlush)
        let savedDocument = await storage.document()
        let document = try XCTUnwrap(savedDocument)
        XCTAssertEqual(document.revision, 2)
        XCTAssertEqual(document.scenes.count, WorkspacePresentationDocument.maximumScenes)
        XCTAssertTrue(document.scenes.contains(where: { $0.sceneID == live.sceneID }))
        XCTAssertFalse(document.scenes.contains(where: { $0.sceneID == sceneIDs[1] }))
        XCTAssertTrue(document.scenes.contains(where: { $0.sceneID == newSceneID && $0.layout == layout }))
    }

    private func selections(for layout: WorkspaceLayout) -> [WorkspaceChatSelection] {
        layout.panes.filter { $0.kind == .chat }.map { WorkspaceChatSelection(paneID: $0.id, threadID: nil) }
    }

    private func scene(id: UUID, revision: UInt64, layout: WorkspaceLayout) throws -> WorkspaceScenePresentation {
        try WorkspaceScenePresentation(
            sceneID: id, revision: revision, layout: layout, chatSelections: selections(for: layout)
        )
    }
}

private enum PresentationCoordinatorTestError: Error { case load, replace }

private actor PresentationCoordinatorStorage: WorkspacePresentationStoring {
    private var stored: WorkspacePresentationDocument?
    private var loads = 0
    private var replacements = 0
    private var shouldFailLoad = false
    private var shouldFailReplace = false
    private var shouldCommitThenFail = false
    private var shouldFailRepair = false
    private var shouldHoldLoad = false
    private var shouldHoldReplace = false
    private var loadEntered = false
    private var replaceEntered = false
    private var loadWaiters: [CheckedContinuation<Void, Never>] = []
    private var loadReleaseWaiters: [CheckedContinuation<Void, Never>] = []
    private var replaceWaiters: [CheckedContinuation<Void, Never>] = []
    private var releaseWaiters: [CheckedContinuation<Void, Never>] = []
    private var loadReleased = false
    private var released = false

    init(_ document: WorkspacePresentationDocument? = nil) { stored = document }

    func load() async throws -> WorkspacePresentationDocument? {
        loads += 1
        if shouldHoldLoad {
            shouldHoldLoad = false
            loadEntered = true
            let waiters = loadWaiters
            loadWaiters.removeAll()
            waiters.forEach { $0.resume() }
            if !loadReleased { await withCheckedContinuation { loadReleaseWaiters.append($0) } }
        }
        if shouldFailLoad {
            shouldFailLoad = false
            throw PresentationCoordinatorTestError.load
        }
        return stored
    }

    func replace(_ document: WorkspacePresentationDocument,
                 expecting prior: WorkspacePresentationDocument?) async throws -> Bool {
        replacements += 1
        if shouldHoldReplace {
            shouldHoldReplace = false
            replaceEntered = true
            let waiters = replaceWaiters
            replaceWaiters.removeAll()
            waiters.forEach { $0.resume() }
            if !released { await withCheckedContinuation { releaseWaiters.append($0) } }
        }
        guard stored == prior else { return false }
        if shouldFailReplace {
            shouldFailReplace = false
            throw PresentationCoordinatorTestError.replace
        }
        stored = document
        if shouldCommitThenFail {
            shouldCommitThenFail = false
            if shouldFailRepair { shouldFailReplace = true; shouldFailRepair = false }
            throw PresentationCoordinatorTestError.replace
        }
        return true
    }

    func failNextLoad() { shouldFailLoad = true }
    func failNextReplace() { shouldFailReplace = true }
    func failAfterCommittingNextReplace() { shouldCommitThenFail = true }
    func failAfterCommitAndFailRepair() { shouldCommitThenFail = true; shouldFailRepair = true }
    func holdNextLoad() { shouldHoldLoad = true; loadEntered = false; loadReleased = false }
    func holdNextReplace() { shouldHoldReplace = true; replaceEntered = false; released = false }

    func waitUntilLoadEntered() async {
        if loadEntered { return }
        await withCheckedContinuation { loadWaiters.append($0) }
    }

    func releaseLoad() {
        loadReleased = true
        let waiters = loadReleaseWaiters
        loadReleaseWaiters.removeAll()
        waiters.forEach { $0.resume() }
    }

    func waitUntilReplaceEntered() async {
        if replaceEntered { return }
        await withCheckedContinuation { replaceWaiters.append($0) }
    }

    func releaseReplace() {
        released = true
        let waiters = releaseWaiters
        releaseWaiters.removeAll()
        waiters.forEach { $0.resume() }
    }

    func document() -> WorkspacePresentationDocument? { stored }
    func replaceCount() -> Int { replacements }
    func loadCount() -> Int { loads }
}
