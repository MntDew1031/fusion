import Foundation
import FusionCore
import XCTest
@testable import FusionMac

@MainActor
final class WorkspaceComposerRecoveryTests: XCTestCase {
    func test77BHiddenRestoredDraftDoesNotBlockRestartToUpdate() async throws {
        let f = try await ComposerFixture.make()
        addTeardownBlock { await f.close() }
        let hidden = try await f.library.createThread(), visible = try await f.library.createThread()
        f.pane.select(threadID: hidden.id)
        f.pane.draft = "Unsent in another chat"
        f.pane.select(threadID: visible.id)
        let saved = try await f.save()
        let restarted = try await ComposerFixture.make(owner: f.owner, chats: f.storage.snapshot(f.owner), presentation: saved)
        addTeardownBlock { await restarted.close() }
        XCTAssertEqual(restarted.pane.selectedThreadID, visible.id)
        XCTAssertEqual(restarted.pane.draft, "")
        let quit = NativeQuitCoordinator { _, _ in XCTFail("An unsent chat does not need restart review") }
        quit.register(id: UUID(), owner: restarted.workspace, prepareForUpdate: restarted.workspace.prepareForNativeUpdate,
            prepare: restarted.workspace.prepareForNativeQuit)
        var accepted: Bool?
        let result = quit.requestTermination(forUpdate: true) { accepted = $0 }
        XCTAssertEqual(result, .terminateLater, quit.errorMessage ?? "Restart should proceed")
        guard result == .terminateLater else { return }
        try await eventually { accepted != nil }
        XCTAssertEqual(accepted, true)
        quit.applicationWillTerminate()
    }

    func test77BTwoChatDraftsKeepExactAttachmentBytesAcrossRestart() async throws {
        let f = try await ComposerFixture.make()
        addTeardownBlock { await f.close() }
        let first = try await f.library.createThread(), second = try await f.library.createThread()
        let inputs = [(first.id, "First unsent question", "first.txt", "first \u{301}\r\n"),
                      (second.id, "Second unsent question", "second.txt", "second\n")]
        for (threadID, text, name, body) in inputs {
            f.workspace.selectChat(threadID: threadID)
            f.pane.draft = text
            let attachments = try NativeComposerAttachment.admittingProjectText(name: name, bytes: Data(body.utf8), existing: [])
            f.pane.replaceComposerAttachments(attachments, generation: f.pane.selectionGeneration)
        }
        let quit = NativeQuitCoordinator { _, _ in XCTFail("Drafts and attachments do not need restart review") }
        quit.register(id: UUID(), owner: f.workspace, prepareForUpdate: f.workspace.prepareForNativeUpdate,
            prepare: f.workspace.prepareForNativeQuit)
        var accepted: Bool?
        XCTAssertEqual(quit.requestTermination(forUpdate: true) { accepted = $0 }, .terminateLater)
        try await eventually { accepted != nil }
        XCTAssertEqual(accepted, true)
        quit.applicationWillTerminate()
        _ = await f.workspace.finishNativeClose()?.value
        let stored = await f.presentation.load()
        let saved = try WorkspacePresentationDocument.decode(XCTUnwrap(stored).encoded())
        let snapshots = await f.presentation.loadComposerAttachments(snapshotIDs: saved.attachmentSnapshotIDs)
        XCTAssertEqual(snapshots.count, 2)
        let restarted = try await ComposerFixture.make(owner: f.owner, chats: f.storage.snapshot(f.owner), presentation: saved,
            attachmentSnapshots: snapshots)
        addTeardownBlock { await restarted.close() }
        for (threadID, text, name, body) in inputs {
            restarted.workspace.selectChat(threadID: threadID)
            XCTAssertEqual(restarted.pane.draft, text)
            let attachment = try XCTUnwrap(restarted.pane.composerAttachments.first)
            XCTAssertEqual(attachment.name, name)
            guard case .text(let attachmentText) = attachment.content else { return XCTFail("Expected the original text file") }
            XCTAssertEqual(Array(attachmentText.utf8), Array(body.utf8))
        }
        let calls = await restarted.runtime.count()
        XCTAssertEqual(calls, 0)
    }

    func testChatSwitchAndTwoPanesRestoreIndependentExactDraftsWithoutSend() async throws {
        let f = try await ComposerFixture.make()
        addTeardownBlock { await f.close() }
        let first = try await f.library.createThread(), second = try await f.library.createThread()
        f.pane.select(threadID: first.id)
        let original = " \ne\u{301} original\n "
        f.pane.draft = original
        f.pane.select(threadID: second.id)
        XCTAssertEqual(f.pane.draft, "")
        f.pane.draft = "second chat"
        f.pane.select(threadID: first.id)
        XCTAssertEqual(Array(f.pane.draft.utf8), Array(original.utf8))
        f.workspace.add(.chat)
        let otherID = try XCTUnwrap(f.workspace.layout.panes.first { $0.kind == .chat && $0.id != f.pane.paneID }?.id)
        let other = try XCTUnwrap(f.workspace.chatStore(for: otherID))
        other.select(threadID: first.id); other.draft = "another pane, same chat"
        let snapshot = try await f.save()
        XCTAssertEqual(snapshot.scenes[0].composerDrafts.count, 3)
        let restarted = try await ComposerFixture.make(owner: f.owner, chats: f.storage.snapshot(f.owner), presentation: snapshot)
        addTeardownBlock { await restarted.close() }
        let restoredFirst = try XCTUnwrap(restarted.workspace.chatStore(for: f.pane.paneID))
        let restoredOther = try XCTUnwrap(restarted.workspace.chatStore(for: otherID))
        XCTAssertEqual(Array(restoredFirst.draft.utf8), Array(original.utf8))
        XCTAssertEqual(restoredOther.draft, "another pane, same chat")
        restoredFirst.select(threadID: second.id)
        XCTAssertEqual(restoredFirst.draft, "second chat")
        let calls = await restarted.runtime.count()
        XCTAssertEqual(calls, 0)
    }

    func testDeletedOriginalDraftDoesNotBecomeNewChatInput() async throws {
        let f = try await ComposerFixture.make()
        addTeardownBlock { await f.close() }
        f.pane.draft = "distinct fresh composer"
        let thread = try await f.library.createThread()
        f.pane.select(threadID: thread.id); f.pane.draft = "belongs only to deleted original"
        let confirmation = try XCTUnwrap(f.library.makeDeleteConfirmation(threadID: thread.id))
        try await f.library.delete(confirmation)
        XCTAssertNil(f.pane.selectedThreadID)
        XCTAssertEqual(f.pane.unavailableComposerThreadID, thread.id)
        XCTAssertEqual(f.pane.draft, "belongs only to deleted original")
        XCTAssertFalse(f.workspace.canSubmitChat(from: f.pane.paneID))
        let snapshot = try await f.save()
        XCTAssertEqual(snapshot.scenes[0].chatSelections.first?.threadID, thread.id)
        XCTAssertEqual(snapshot.scenes[0].composerDrafts.first(where: { $0.threadID == thread.id })?.text,
                       "belongs only to deleted original")
        XCTAssertEqual(snapshot.scenes[0].composerDrafts.first(where: { $0.threadID == nil })?.text,
                       "distinct fresh composer")
        let restarted = try await ComposerFixture.make(owner: f.owner, chats: f.storage.snapshot(f.owner), presentation: snapshot)
        addTeardownBlock { await restarted.close() }
        XCTAssertEqual(restarted.pane.draft, "belongs only to deleted original")
        XCTAssertFalse(restarted.workspace.canSubmitChat(from: restarted.pane.paneID))
        restarted.pane.select(threadID: nil)
        XCTAssertEqual(restarted.pane.draft, "distinct fresh composer", "Only explicit fresh selection changes provenance")
        let calls = await restarted.runtime.count()
        XCTAssertEqual(calls, 0)
    }

    func testDelayedNewChatCreationDoesNotSendByteDifferentEquivalentEdit() async throws {
        let f = try await ComposerFixture.make()
        addTeardownBlock { await f.close() }
        f.pane.draft = "e\u{301}"
        await f.storage.holdCreate()
        f.workspace.sendChat(from: f.pane.paneID)
        try await eventually { await f.storage.isHeld() }
        f.pane.draft = "é"
        await f.storage.release()
        try await eventually { f.library.recentThreads.count == 1 }
        await Task.yield()
        XCTAssertNil(f.pane.selectedThreadID)
        XCTAssertEqual(Array(f.pane.draft.utf8), Array("é".utf8))
        let calls = await f.runtime.count()
        XCTAssertEqual(calls, 0)
        let saved = try await f.save()
        XCTAssertNil(saved.scenes[0].composerDrafts.first?.threadID)
    }

    func testReturningToTheFreshComposerDoesNotResumeItsEarlierSend() async throws {
        let f = try await ComposerFixture.make()
        addTeardownBlock { await f.close() }
        let existing = try await f.library.createThread()
        f.pane.select(threadID: nil)
        f.pane.draft = "Retained fresh draft"
        let revision = f.pane.draftRevision
        await f.storage.holdCreate()
        f.workspace.sendChat(from: f.pane.paneID)
        try await eventually { await f.storage.isHeld() }
        f.pane.select(threadID: existing.id)
        f.pane.draft = "Draft in the existing chat"
        XCTAssertTrue(f.workspace.canSubmitChat(from: f.pane.paneID))
        f.pane.select(threadID: nil)
        XCTAssertEqual(f.pane.draftRevision, revision)
        XCTAssertEqual(f.pane.draft, "Retained fresh draft")
        await f.storage.release()

        try await eventually { f.workspace.canSubmitChat(from: f.pane.paneID) }
        XCTAssertNil(f.pane.selectedThreadID)
        XCTAssertEqual(f.pane.draft, "Retained fresh draft")
        let calls = await f.runtime.count()
        XCTAssertEqual(calls, 0)
    }

    func testFailedDeletionKeepsExactOriginalDraftAndRestorationAnchor() async throws {
        let f = try await ComposerFixture.make()
        addTeardownBlock { await f.close() }
        f.pane.draft = "different fresh text"
        let thread = try await f.library.createThread()
        f.pane.select(threadID: thread.id); f.pane.draft = "original after failed delete"
        await f.storage.refuseNextDelete()
        let confirmation = try XCTUnwrap(f.library.makeDeleteConfirmation(threadID: thread.id))
        var refused = false
        do { try await f.library.delete(confirmation) }
        catch { refused = true }
        XCTAssertTrue(refused)
        XCTAssertNotNil(f.library.thread(id: thread.id))
        XCTAssertNil(f.pane.selectedThreadID)
        XCTAssertEqual(f.pane.unavailableComposerThreadID, thread.id)
        XCTAssertEqual(f.pane.draft, "original after failed delete")
        XCTAssertFalse(f.workspace.canSubmitChat(from: f.pane.paneID))
        let saved = try await f.save()
        XCTAssertEqual(saved.scenes[0].chatSelections.first?.threadID, thread.id)
        let restarted = try await ComposerFixture.make(owner: f.owner, chats: f.storage.snapshot(f.owner), presentation: saved)
        addTeardownBlock { await restarted.close() }
        XCTAssertEqual(restarted.pane.selectedThreadID, thread.id)
        XCTAssertEqual(restarted.pane.draft, "original after failed delete")
        let calls = await restarted.runtime.count()
        XCTAssertEqual(calls, 0)
    }

    func testFreshDraftTransfersOnlyToCreatedChatAndSuccessfulSendConsumesIt() async throws {
        let f = try await ComposerFixture.make()
        addTeardownBlock { await f.close() }
        f.pane.draft = " \n fresh text \n "
        XCTAssertTrue(f.workspace.canSubmitChat(from: f.pane.paneID))
        f.workspace.sendChat(from: f.pane.paneID)
        try await eventually { f.pane.selectedThreadID != nil && f.pane.state == .idle }
        let threadID = try XCTUnwrap(f.pane.selectedThreadID)
        XCTAssertEqual(f.library.thread(id: threadID)?.messages.first?.content, "fresh text")
        XCTAssertEqual(f.pane.draft, "")
        let saved = try await f.save()
        XCTAssertTrue(saved.scenes[0].composerDrafts.isEmpty)
        let calls = await f.runtime.count()
        XCTAssertEqual(calls, 1)
    }

    func testHeldCanonicalBeginRetainsRawTextAndAckDoesNotEraseNewerTyping() async throws {
        let f = try await ComposerFixture.make()
        addTeardownBlock { await f.close() }
        let thread = try await f.library.createThread()
        f.pane.select(threadID: thread.id)
        let raw = " \n original e\u{301}\n "
        f.pane.draft = raw
        await f.storage.holdBegin()
        XCTAssertTrue(f.pane.send(), f.pane.errorMessage ?? "Send refused without a diagnostic")
        try await eventually { await f.storage.isHeld() }
        XCTAssertEqual(Array(f.pane.draft.utf8), Array(raw.utf8))
        let pending = try await f.save()
        XCTAssertNotNil(pending.scenes[0].composerDrafts.first?.pendingUserMessageID)
        f.pane.draft = "newer follow-up"
        await f.storage.release()
        try await eventually { f.pane.state == .idle }
        XCTAssertEqual(f.pane.draft, "newer follow-up")
        XCTAssertEqual(f.library.thread(id: thread.id)?.messages.first?.content, raw.trimmingCharacters(in: .whitespacesAndNewlines))
        let saved = try await f.save()
        XCTAssertEqual(saved.scenes[0].composerDrafts.first?.text, "newer follow-up")
    }

    func testRetryKeepsTheCurrentDraftAndDoesNotSendUntilItIsCleared() async throws {
        let f = try await ComposerFixture.make()
        addTeardownBlock { await f.close() }
        let original = try await f.library.createThread()
        f.pane.select(threadID: original.id); f.pane.draft = "completed original"
        XCTAssertTrue(f.pane.send(), f.pane.errorMessage ?? "Send refused without a diagnostic")
        try await eventually { f.pane.canRetryLastResponse }
        f.pane.draft = "unsent follow-up belongs to original"
        f.pane.requestRetry()
        XCTAssertEqual(f.pane.selectedThreadID, original.id)
        XCTAssertEqual(f.library.threads.count, 1)
        XCTAssertEqual(f.pane.draft, "unsent follow-up belongs to original")
        let saved = try await f.save()
        XCTAssertEqual(saved.scenes[0].composerDrafts.first?.threadID, original.id)
        let calls = await f.runtime.count()
        XCTAssertEqual(calls, 1)
        f.pane.draft = ""
        f.pane.requestRetry()
        try await eventually { f.library.thread(id: original.id)?.executions.count == 2 }
        XCTAssertEqual(f.pane.selectedThreadID, original.id)
        XCTAssertEqual(f.library.threads.count, 1)
    }

    func testHeldCommittedAckAfterChatSwitchConsumesOnlyOriginalKey() async throws {
        let f = try await ComposerFixture.make()
        addTeardownBlock { await f.close() }
        let first = try await f.library.createThread(), second = try await f.library.createThread()
        f.pane.select(threadID: first.id); f.pane.draft = "first captured raw"
        await f.storage.holdBegin(afterCommit: true)
        XCTAssertTrue(f.pane.send(), f.pane.errorMessage ?? "Send refused without a diagnostic")
        try await eventually { await f.storage.isHeld() }
        f.pane.select(threadID: second.id); f.pane.draft = "second untouched draft"
        await f.storage.release()
        await f.pane.drain().value
        try await eventually { f.library.canStartRun(threadID: first.id) }
        let saved = try await f.save()
        XCTAssertEqual(f.pane.selectedThreadID, second.id)
        XCTAssertEqual(f.pane.draft, "second untouched draft")
        XCTAssertFalse(saved.scenes[0].composerDrafts.contains { $0.threadID == first.id })
        XCTAssertEqual(saved.scenes[0].composerDrafts.first?.threadID, second.id)
        XCTAssertEqual(f.library.thread(id: first.id)?.messages.first?.content, "first captured raw")
        let calls = await f.runtime.count()
        XCTAssertEqual(calls, 0)
    }

    func testClosingDuringFreshChatCreationRetainsUnsentDraftWithoutDispatch() async throws {
        let f = try await ComposerFixture.make()
        addTeardownBlock { await f.close() }
        f.pane.draft = "fresh creation cancelled by close"
        await f.storage.holdCreate()
        f.workspace.sendChat(from: f.pane.paneID)
        try await eventually { await f.storage.isHeld() }
        let closing = f.workspace.finishNativeClose()
        await f.storage.release()
        _ = await closing?.value
        let stored = await f.presentation.load()
        let saved = try XCTUnwrap(stored)
        XCTAssertEqual(saved.scenes[0].composerDrafts.first?.text, "fresh creation cancelled by close")
        XCTAssertNil(saved.scenes[0].composerDrafts.first?.threadID)
        let calls = await f.runtime.count()
        XCTAssertEqual(calls, 0)
    }

    func testPendingRecordRestoresBeforeCommitAndIsConsumedOnlyByExactCanonicalProof() async throws {
        let f = try await ComposerFixture.make()
        addTeardownBlock { await f.close() }
        let thread = try await f.library.createThread()
        f.pane.select(threadID: thread.id); f.pane.draft = "  raw pending\n"
        let before = try await f.storage.snapshot(f.owner)
        await f.storage.holdBegin()
        XCTAssertTrue(f.pane.send(), f.pane.errorMessage ?? "Send refused without a diagnostic")
        try await eventually { await f.storage.isHeld() }
        let pending = try await f.save()
        let beforeRestart = try await ComposerFixture.make(owner: f.owner, chats: before, presentation: pending)
        addTeardownBlock { await beforeRestart.close() }
        XCTAssertEqual(beforeRestart.pane.draft, "  raw pending\n")
        await f.storage.release()
        try await eventually { f.pane.state == .idle }
        let afterRestart = try await ComposerFixture.make(owner: f.owner, chats: f.storage.snapshot(f.owner), presentation: pending)
        addTeardownBlock { await afterRestart.close() }
        XCTAssertEqual(afterRestart.pane.draft, "")
        let beforeCalls = await beforeRestart.runtime.count(), afterCalls = await afterRestart.runtime.count()
        XCTAssertEqual(beforeCalls, 0); XCTAssertEqual(afterCalls, 0)
        let scene = try XCTUnwrap(pending.scenes.first)
        let record = try XCTUnwrap(scene.composerDrafts.first)
        let wrongText = try WorkspaceComposerDraft(ownerID: record.ownerID, paneID: record.paneID,
            threadID: record.threadID, revision: record.revision, text: "different saved text",
            pendingUserMessageID: record.pendingUserMessageID)
        let mismatched = try WorkspacePresentationDocument(profileID: f.owner, revision: pending.revision,
            preferredSceneID: scene.sceneID, scenes: [
                .init(sceneID: scene.sceneID, revision: scene.revision, layout: scene.layout,
                    chatSelections: scene.chatSelections, composerDrafts: [wrongText])
            ])
        let mismatchRestart = try await ComposerFixture.make(owner: f.owner,
            chats: f.storage.snapshot(f.owner), presentation: mismatched)
        addTeardownBlock { await mismatchRestart.close() }
        XCTAssertEqual(mismatchRestart.pane.draft, "different saved text", "A matching UUID alone cannot consume text")
        let mismatchCalls = await mismatchRestart.runtime.count()
        XCTAssertEqual(mismatchCalls, 0)
    }

    func testStoppedBeginAcknowledgementConsumesCapturedDraftWhileQuitInputIsFrozen() async throws {
        let f = try await ComposerFixture.make()
        addTeardownBlock { await f.close() }
        let thread = try await f.library.createThread()
        f.pane.select(threadID: thread.id); f.pane.draft = " raw before Stop "
        await f.storage.holdBegin()
        XCTAssertTrue(f.pane.send(), f.pane.errorMessage ?? "Send refused without a diagnostic")
        try await eventually { await f.storage.isHeld() }
        f.pane.cancel()
        let quit = try XCTUnwrap(f.workspace.prepareForNativeQuit())
        XCTAssertTrue(quit.freeze())
        await f.storage.release()
        await f.pane.drain().value
        // Pane drain intentionally cannot join a prepared producer. The real
        // application Quit also settles the library before its final review.
        try await eventually { f.library.canStartRun(threadID: thread.id) }
        let libraryDrained = await f.library.drain(threadID: thread.id)
        XCTAssertTrue(libraryDrained)
        let drained = await quit.drain()
        XCTAssertTrue(drained)
        XCTAssertTrue(quit.isCurrent(), "Exact acknowledged consumption must preserve the frozen quit receipt")
        XCTAssertEqual(f.pane.draft, "")
        let stored = await f.presentation.load()
        let saved = try XCTUnwrap(stored)
        XCTAssertTrue(saved.scenes[0].composerDrafts.isEmpty)
        let canonical = try await f.storage.snapshot(f.owner)
        let committed = try XCTUnwrap(canonical.threads.first { $0.id == thread.id })
        XCTAssertEqual(committed.messages.map(\.role), [.user])
        XCTAssertEqual(committed.messages.map(\.content), ["raw before Stop"])
        XCTAssertEqual(committed.executions.map(\.status), [.cancelled])
        let calls = await f.runtime.count()
        XCTAssertEqual(calls, 0)
        quit.cancel()
    }

    func testNormalQuitFlushesUnsentDraftBeforeClosingAndFreshWorkspaceDoesNotSend() async throws {
        let f = try await ComposerFixture.make()
        addTeardownBlock { await f.close() }
        f.pane.draft = "QA_DRAFT_NORMAL_RESTART\n e\u{301} "
        let original = Array(f.pane.draft.utf8)
        let quit = try XCTUnwrap(f.workspace.prepareForNativeQuit())
        XCTAssertTrue(quit.freeze())
        let drained = await quit.drain()
        XCTAssertTrue(drained)
        quit.finish()
        _ = await f.workspace.finishNativeClose()?.value
        let stored = await f.presentation.load()
        let saved = try XCTUnwrap(stored)
        let restarted = try await ComposerFixture.make(owner: f.owner, chats: f.storage.snapshot(f.owner), presentation: saved)
        addTeardownBlock { await restarted.close() }
        XCTAssertEqual(Array(restarted.pane.draft.utf8), original)
        XCTAssertNil(restarted.pane.selectedThreadID)
        XCTAssertTrue(restarted.library.recentThreads.isEmpty)
        let calls = await restarted.runtime.count()
        XCTAssertEqual(calls, 0)
    }

    func testFailedDraftSaveRefusesQuitAndRetainsExactEditableText() async throws {
        let f = try await ComposerFixture.make()
        addTeardownBlock { await f.close() }
        await f.presentation.setFailure(true)
        let raw = " \ne\u{301} cannot lose this\n "
        f.pane.draft = raw
        let quit = try XCTUnwrap(f.workspace.prepareForNativeQuit())
        XCTAssertTrue(quit.freeze())
        let drained = await quit.drain()
        XCTAssertFalse(drained)
        XCTAssertEqual(Array(f.pane.draft.utf8), Array(raw.utf8))
        XCTAssertFalse(f.workspace.isClosed)
        quit.cancel()
        await f.presentation.setFailure(false)
        let saved = try await f.save()
        XCTAssertEqual(Array(try XCTUnwrap(saved.scenes[0].composerDrafts.first?.text).utf8), Array(raw.utf8))
        let calls = await f.runtime.count()
        XCTAssertEqual(calls, 0)
    }

    func testNormalWindowCloseWaitsForSuccessfulSaveInsteadOfDroppingOnlyCopy() async throws {
        let f = try await ComposerFixture.make()
        addTeardownBlock { await f.close() }
        await f.presentation.setFailure(true)
        f.pane.draft = "window close recovery"
        var closePermitted = false
        func retryClose() { closePermitted = f.workspace.requestNativeWindowClose(retry: retryClose) }
        XCTAssertFalse(f.workspace.requestNativeWindowClose(retry: retryClose))
        f.workspace.confirmPendingChange()
        try await eventually { f.workspace.errorMessage != nil }
        XCTAssertFalse(closePermitted)
        XCTAssertFalse(f.workspace.isClosed)
        XCTAssertEqual(f.pane.draft, "window close recovery")
        await f.presentation.setFailure(false)
        XCTAssertFalse(f.workspace.requestNativeWindowClose(retry: retryClose))
        f.workspace.confirmPendingChange()
        try await eventually { closePermitted }
        _ = await f.workspace.finishNativeClose()?.value
        let stored = await f.presentation.load()
        let saved = try XCTUnwrap(stored)
        XCTAssertEqual(saved.scenes[0].composerDrafts.first?.text, "window close recovery")
        let calls = await f.runtime.count()
        XCTAssertEqual(calls, 0)
    }

    func testOriginalWindowDelegateVetoDoesNotRetainRestoredCloseConsent() async throws {
        let f = try await ComposerFixture.make()
        addTeardownBlock { await f.close() }
        f.pane.draft = "keep after original delegate veto"
        var vetoObserved = false
        XCTAssertFalse(f.workspace.requestNativeWindowClose {
            _ = f.workspace.requestNativeWindowClose { vetoObserved = true }
        })
        f.workspace.confirmPendingChange()
        try await eventually { vetoObserved }
        XCTAssertFalse(f.workspace.isInputFrozen)
        XCTAssertFalse(f.workspace.requestNativeWindowClose(retry: {}))
        XCTAssertTrue(f.workspace.isConfirmingChange, "A delegate veto consumes the previous loss consent")
        XCTAssertEqual(f.pane.draft, "keep after original delegate veto")
        f.workspace.cancelPendingChange()
    }

    func testUnboundAndNotReadyDraftRefusesQuitUntilBoundOrExplicitlyCleared() async throws {
        for notReady in [false, true] {
            let f = try await ComposerFixture.make(bindLibrary: notReady, loadLibrary: !notReady)
            addTeardownBlock { await f.close() }
            f.pane.draft = "unresolved owner e\u{301}"
            let quit = try XCTUnwrap(f.workspace.prepareForNativeQuit())
            XCTAssertTrue(quit.freeze())
            let refused = await quit.drain()
            XCTAssertFalse(refused)
            XCTAssertEqual(f.pane.draft, "unresolved owner e\u{301}")
            quit.cancel()
            f.pane.draft = ""
            f.workspace.retryPresentationSave()
            let empty = await f.session.flush()
            XCTAssertTrue(empty, "Explicit empty input clears the unbound dirty marker")
            f.pane.draft = "retained until ready"
            if notReady { await f.library.load() }
            f.workspace.bindChatLibrary(f.library)
            let saved = try await f.save()
            XCTAssertEqual(saved.scenes[0].composerDrafts.first?.text, "retained until ready")
            XCTAssertEqual(saved.scenes[0].composerDrafts.first?.ownerID, f.owner)
            let calls = await f.runtime.count()
            XCTAssertEqual(calls, 0)
        }
    }

    func testForeignLibraryWithSameThreadUUIDCannotRebindOrMisattributeNewEdits() async throws {
        let f = try await ComposerFixture.make()
        addTeardownBlock { await f.close() }
        let thread = try await f.library.createThread()
        f.pane.select(threadID: thread.id); f.pane.draft = "original owner text"
        let foreignOwner = LocalProfileID()
        let foreignDocument = try NativeChatLibraryDocument(ownerID: foreignOwner, threads: [thread])
        let foreign = NativeChatLibraryService(ownerID: foreignOwner,
            profile: ComposerProfile(foreignOwner, sequence: 0),
            storage: NativeChatThreadMemoryStorage(document: foreignDocument))
        await foreign.load()
        f.workspace.bindChatLibrary(foreign)
        XCTAssertEqual(f.pane.selectedThreadID, thread.id)
        XCTAssertEqual(f.pane.draft, "original owner text")
        XCTAssertNotNil(f.workspace.errorMessage)
        f.pane.draft = "still original owner"
        let saved = try await f.save()
        XCTAssertEqual(saved.scenes[0].composerDrafts.first?.ownerID, f.owner)
        XCTAssertEqual(saved.scenes[0].composerDrafts.first?.text, "still original owner")
        XCTAssertEqual(foreign.thread(id: thread.id), thread)
        foreign.beginShutdown(attemptID: UUID())
        _ = await foreign.drain()
    }

    private func eventually(_ condition: @escaping @MainActor () async -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(5)
        while !(await condition()) {
            guard ContinuousClock.now < deadline else { throw ComposerFixtureFailure.timedOut }
            await Task.yield()
        }
    }
}

private enum ComposerFixtureFailure: Error { case timedOut, writeRefused }

@MainActor
private final class ComposerFixture {
    let owner: LocalProfileID
    let storage: ComposerChatStorage
    let library: NativeChatLibraryService
    let presentation: ComposerPresentationStorage
    let session: WorkspacePresentationSession
    let workspace: WorkspaceStore
    let pane: NativeChatPaneStore
    let runtime: ComposerRuntime

    static func make(owner: LocalProfileID = LocalProfileID(),
                     chats: NativeChatLibraryDocument? = nil,
                     presentation: WorkspacePresentationDocument? = nil, attachmentSnapshots: [UUID: Data] = [:],
                     bindLibrary: Bool = true, loadLibrary: Bool = true) async throws -> ComposerFixture {
        let storage = ComposerChatStorage(chats)
        let library = NativeChatLibraryService(ownerID: owner,
            profile: ComposerProfile(owner, sequence: chats?.mutationReceipts.last?.mutationID.sequence ?? 0),
            storage: storage)
        if loadLibrary { await library.load() }
        let disk = ComposerPresentationStorage(presentation, attachmentSnapshots: attachmentSnapshots)
        let coordinator = WorkspacePresentationCoordinator(ownerID: owner, storage: disk)
        await coordinator.load()
        return try ComposerFixture(owner, storage, library, disk, coordinator.claim(sceneID: nil), bindLibrary: bindLibrary)
    }

    private init(_ owner: LocalProfileID, _ storage: ComposerChatStorage, _ library: NativeChatLibraryService,
                 _ presentation: ComposerPresentationStorage, _ session: WorkspacePresentationSession,
                 bindLibrary: Bool) throws {
        self.owner = owner; self.storage = storage; self.library = library
        self.presentation = presentation; self.session = session
        let runtime = ComposerRuntime()
        self.runtime = runtime
        workspace = WorkspaceStore(makeChatRuntime: { runtime }, presentationSession: session)
        workspace.nativeCloseIsProtected = { true }
        if bindLibrary { workspace.bindChatLibrary(library) }
        let paneID = try XCTUnwrap(workspace.layout.panes.first(where: { $0.kind == .chat })?.id)
        pane = try XCTUnwrap(workspace.chatStore(for: paneID))
    }

    func save() async throws -> WorkspacePresentationDocument {
        workspace.retryPresentationSave()
        guard await session.flush() else { throw ComposerFixtureFailure.timedOut }
        let saved = await presentation.load()
        return try XCTUnwrap(saved)
    }

    func close() async {
        await storage.release()
        _ = await workspace.finishNativeClose()?.value
        library.beginShutdown(attemptID: UUID())
        let deadline = ContinuousClock.now + .seconds(5)
        while !(await library.drain()) {
            guard ContinuousClock.now < deadline else { return XCTFail("Composer fixture cleanup did not settle") }
            await Task.yield()
        }
    }
}

private actor ComposerPresentationStorage: WorkspacePresentationStoring {
    private var stored: WorkspacePresentationDocument?
    private var attachmentSnapshots: [UUID: Data]
    private var fails = false
    init(_ document: WorkspacePresentationDocument?, attachmentSnapshots: [UUID: Data] = [:]) {
        stored = document
        self.attachmentSnapshots = attachmentSnapshots
    }
    func load() -> WorkspacePresentationDocument? { stored }
    func loadComposerAttachments(snapshotIDs: Set<UUID>) async -> [UUID: Data] {
        attachmentSnapshots.filter { snapshotIDs.contains($0.key) }
    }
    func replace(_ document: WorkspacePresentationDocument, expecting prior: WorkspacePresentationDocument?) throws -> Bool {
        try replace(document, expecting: prior, composerAttachments: [:])
    }
    func replace(_ document: WorkspacePresentationDocument, expecting prior: WorkspacePresentationDocument?,
                 composerAttachments: [UUID: Data]) throws -> Bool {
        guard !fails else { throw ComposerFixtureFailure.writeRefused }
        guard stored == prior else { return false }
        stored = document
        attachmentSnapshots.merge(composerAttachments) { existing, _ in existing }
        attachmentSnapshots = attachmentSnapshots.filter { document.attachmentSnapshotIDs.contains($0.key) }
        return true
    }
    func setFailure(_ value: Bool) { fails = value }
}

private actor ComposerProfile: NativeDeviceProfileProviding {
    let owner: LocalProfileID
    private var sequence: UInt64
    init(_ owner: LocalProfileID, sequence: UInt64) { self.owner = owner; self.sequence = sequence }
    func bootstrap() -> LocalProfileID { owner }
    func mintChatMutationID(for ownerID: LocalProfileID) throws -> NativeChatMutationID {
        guard ownerID == owner else { throw NativeDeviceProfileError.ownerConflict }
        sequence += 1
        return try NativeChatMutationID(sequence: sequence)
    }
}

private actor ComposerChatStorage: NativeChatThreadStoring {
    private let base: NativeChatThreadMemoryStorage
    private var begin = false, create = false, held = false
    private var commitBeforeHold = false
    private var refuseDelete = false
    private var continuation: CheckedContinuation<Void, Never>?
    init(_ document: NativeChatLibraryDocument?) { base = NativeChatThreadMemoryStorage(document: document) }
    func load(ownerID: LocalProfileID) async throws -> NativeChatLibraryDocument { try await base.load(ownerID: ownerID) }
    func snapshot(_ owner: LocalProfileID) async throws -> NativeChatLibraryDocument { try await base.load(ownerID: owner) }
    func mutate(ownerID: LocalProfileID, mutationID: NativeChatMutationID,
                mutation: NativeChatStorageMutation) async throws -> NativeChatStorageMutationResult {
        if refuseDelete, mutation.kind == .deleteThread {
            refuseDelete = false
            throw ComposerFixtureFailure.writeRefused
        }
        if (begin && mutation.kind == .beginExecution) || (create && mutation.kind == .createThread) {
            begin = false; create = false
            if commitBeforeHold {
                commitBeforeHold = false
                let committed = try await base.mutate(ownerID: ownerID, mutationID: mutationID, mutation: mutation)
                held = true
                await withCheckedContinuation { continuation = $0 }
                held = false
                return committed
            }
            held = true
            await withCheckedContinuation { continuation = $0 }
            held = false
        }
        return try await base.mutate(ownerID: ownerID, mutationID: mutationID, mutation: mutation)
    }
    func holdBegin(afterCommit: Bool = false) { begin = true; commitBeforeHold = afterCommit }
    func holdCreate() { create = true }
    func refuseNextDelete() { refuseDelete = true }
    func isHeld() -> Bool { held }
    func release() { continuation?.resume(); continuation = nil; begin = false; create = false; commitBeforeHold = false }
}

private actor ComposerRuntime: LegacyPreparedTestRuntime {
    private var requests = 0
    nonisolated func events(for request: NativeRuntimeGenerateRequest) -> AsyncThrowingStream<NativeRuntimeEvent, Error> {
        AsyncThrowingStream { continuation in
            Task {
                await record()
                continuation.yield(.completed(text: "fixture completion", finishReason: "stop", usage: nil))
                continuation.finish()
            }
        }
    }
    func cancel(requestID: String) {}
    func count() -> Int { requests }
    private func record() { requests += 1 }
}
