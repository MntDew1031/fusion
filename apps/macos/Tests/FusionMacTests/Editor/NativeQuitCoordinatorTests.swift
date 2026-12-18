import AppKit
import FusionCore
import XCTest
@testable import FusionMac

@MainActor
final class NativeQuitCoordinatorTests: XCTestCase {
    func testUpdateWithChatDraftOnlySkipsQuitReviewAndDrains() async {
        let owner = QuitOwner(), replies = QuitReplies()
        let coordinator = NativeQuitCoordinator { _, _ in XCTFail("Chat drafts alone need no update review") }
        owner.dirty = true
        coordinator.register(id: id(1), owner: owner, prepare: { owner.prepare() })
        let result = coordinator.requestTermination(forUpdate: true, reply: replies.receive)
        XCTAssertEqual(result, .terminateLater)
        guard result == .terminateLater else { return }
        await assertReply(replies, equals: true)
        XCTAssertEqual(owner.saveCount, 0)
        XCTAssertEqual(owner.freezeCount, 1)
        XCTAssertEqual(owner.drainCount, 1)
    }

    func testUpdateCapturedActiveRunUsesQuiesceAndDrain() async {
        let owner = QuitOwner(), replies = QuitReplies()
        let coordinator = NativeQuitCoordinator { _, _ in XCTFail("No file or terminal items to review") }
        coordinator.register(id: id(1), owner: owner, prepare: { owner.prepare() })
        owner.dirty = false
        let result = coordinator.requestTermination(forUpdate: true, reply: replies.receive)
        XCTAssertEqual(result, .terminateLater)
        guard result == .terminateLater else { return }
        await assertReply(replies, equals: true)
        XCTAssertEqual(owner.quiesceCount, 1)
        XCTAssertEqual(owner.drainCount, 1)
    }

    func testUpdateReviewSavesAndStopsExactItemsBeforeExistingCloseBarriers() async {
        let owner = QuitOwner(), replies = QuitReplies(), prompt = UpdatePrompt()
        let fileID = UUID(), terminalID = UUID()
        var pending: Set<UUID> = [fileID, terminalID]
        var stage: [String] = []
        let items = [
            NativeUpdateRestartItem(id: fileID, kind: .file, name: "Draft.swift", detail: "Project A",
                perform: { stage.append("save file"); pending.remove(fileID); return true }),
            NativeUpdateRestartItem(id: terminalID, kind: .terminal, name: "Build", detail: "swift build",
                perform: { stage.append("stop terminal"); pending.remove(terminalID); return true })
        ]
        let coordinator = NativeQuitCoordinator(present: { _, _ in XCTFail("Ordinary Quit review is separate") },
            presentUpdate: prompt.present)
        coordinator.register(id: id(1), owner: owner, prepareForUpdate: {
            NativeQuitPreparation(hasUnsavedChanges: true, isCurrent: { true },
                freeze: { stage.append("freeze"); return true }, cancel: {},
                drain: { stage.append("drain"); return true },
                quiesce: { stage.append("quiesce"); return true },
                commitClose: { stage.append("commit") },
                updateItems: { items.filter { pending.contains($0.id) } })
        }, prepare: { XCTFail("Update must use its exact preparation"); return nil })
        XCTAssertEqual(coordinator.requestTermination(forUpdate: true,
            prepareToAccept: { stage.append("accept"); return true }, reply: replies.receive), .terminateLater)
        await prompt.waitForPresentation(count: 1)
        XCTAssertEqual(prompt.items[0].map(\.id), [fileID, terminalID])
        prompt.callbacks[0](.perform(fileID))
        await prompt.waitForPresentation(count: 2)
        XCTAssertEqual(prompt.items[1].map(\.id), [terminalID])
        prompt.callbacks[1](.saveAllAndRestart)
        await assertReply(replies, equals: true)
        XCTAssertEqual(stage, ["save file", "stop terminal", "freeze", "quiesce", "drain", "commit", "accept"])
    }

    func testUpdateReviewCancelAndRestartAnywayKeepDistinctOutcomes() async {
        for decision in [NativeUpdateRestartDecision.cancel, .restartAnyway] {
            let owner = QuitOwner(), replies = QuitReplies(), prompt = UpdatePrompt()
            let item = NativeUpdateRestartItem(id: UUID(), kind: .file, name: "Draft", detail: "Project",
                perform: { XCTFail("Only explicit Save may write"); return false })
            var freeze = 0, drain = 0, cancel = 0
            let coordinator = NativeQuitCoordinator(present: { _, _ in XCTFail("Wrong review") },
                presentUpdate: prompt.present)
            coordinator.register(id: id(1), owner: owner, prepareForUpdate: {
                NativeQuitPreparation(hasUnsavedChanges: true, isCurrent: { true },
                    freeze: { freeze += 1; return true }, cancel: { cancel += 1 },
                    drain: { drain += 1; return true }, updateItems: { [item] })
            }, prepare: { nil })
            XCTAssertEqual(coordinator.requestTermination(forUpdate: true, reply: replies.receive), .terminateLater)
            await prompt.waitForPresentation()
            prompt.callbacks[0](decision)
            await assertReply(replies, equals: decision == .restartAnyway)
            XCTAssertEqual(freeze, decision == .restartAnyway ? 1 : 0)
            XCTAssertEqual(drain, decision == .restartAnyway ? 1 : 0)
            XCTAssertEqual(cancel, decision == .restartAnyway ? 0 : 1)
        }
    }

    func testUpdateItemReceiptChangeRejectsBeforeFreezeOrDrain() async {
        let owner = QuitOwner(), replies = QuitReplies(), prompt = UpdatePrompt()
        let itemID = UUID()
        var current = true, pending = true, frozen = false, drained = false
        let item = NativeUpdateRestartItem(id: itemID, kind: .file, name: "Draft", detail: "Project",
            perform: { pending = false; current = false; return true })
        let coordinator = NativeQuitCoordinator(present: { _, _ in XCTFail("Wrong review") },
            presentUpdate: prompt.present)
        coordinator.register(id: id(1), owner: owner, prepareForUpdate: {
            NativeQuitPreparation(hasUnsavedChanges: true, isCurrent: { current },
                freeze: { frozen = true; return true }, cancel: {},
                drain: { drained = true; return true },
                updateItems: { pending ? [item] : [] })
        }, prepare: { nil })
        XCTAssertEqual(coordinator.requestTermination(forUpdate: true, reply: replies.receive), .terminateLater)
        await prompt.waitForPresentation()
        prompt.callbacks[0](.perform(itemID))
        await assertReply(replies, equals: false)
        XCTAssertFalse(frozen)
        XCTAssertFalse(drained)
        XCTAssertEqual(coordinator.errorMessage, "Work changed. Review it and try the update again.")
    }

    func testUpdateAcrossWindowsSeparatesActiveRunDrainFromUnsafeWindowPreflight() {
        let active = QuitOwner(), unsafe = QuitOwner()
        var cancelled = false, quiesced = false, drained = false
        let coordinator = NativeQuitCoordinator { _, _ in XCTFail("Unsafe window must block review") }
        coordinator.register(id: id(1), owner: active,
            prepareForUpdate: {
                NativeQuitPreparation(hasUnsavedChanges: false, isCurrent: { true },
                    freeze: { true }, cancel: { cancelled = true },
                    drain: { drained = true; return true },
                    quiesce: { quiesced = true; return true })
            }, prepare: { nil })
        coordinator.register(id: id(2), owner: unsafe,
            prepareForUpdate: { nil }, prepare: { nil })
        XCTAssertEqual(coordinator.requestTermination(forUpdate: true,
            reply: { _ in XCTFail("Preflight refusal is synchronous") }), .terminateCancel)
        XCTAssertTrue(cancelled)
        XCTAssertFalse(quiesced)
        XCTAssertFalse(drained)
        XCTAssertEqual(coordinator.errorMessage, "A workspace is busy. Try the update again.")
    }

    private func assertUpdateRefusal(reason: String?, expected: String, file: StaticString = #filePath, line: UInt = #line) {
        let owner = QuitOwner()
        let coordinator = NativeQuitCoordinator { _, _ in XCTFail("Refused update must not enter review", file: file, line: line) }
        coordinator.register(id: id(90), owner: owner, refusalReason: { reason }, prepareForUpdate: { nil }, prepare: { nil })
        let result = coordinator.requestTermination(forUpdate: true, reply: { _ in
            XCTFail("Preflight refusal must be synchronous", file: file, line: line)
        })
        XCTAssertEqual(result, .terminateCancel, file: file, line: line)
        XCTAssertEqual(coordinator.errorMessage, expected, file: file, line: line)
    }

    func testUpdateRefusalFallsBackToGenericOnlyWhenNoReasonExists() {
        assertUpdateRefusal(reason: nil, expected: "A workspace is busy. Try the update again.")
        assertUpdateRefusal(reason: "   \n\t  ", expected: "A workspace is busy. Try the update again.")
    }

    func testUpdateRefusalNamesSideChatKeeping() {
        assertUpdateRefusal(
            reason: "Fusion is keeping the Side Chat. Try Quit once it finishes.",
            expected: "Fusion is keeping the Side Chat. Try the update once it finishes."
        )
    }

    func testUpdateRefusalNamesSSHConnectionCheck() {
        assertUpdateRefusal(
            reason: "Fusion is stopping an SSH connection check. Try Quit once it finishes.",
            expected: "Fusion is stopping an SSH connection check. Try the update once it finishes."
        )
    }

    func testUpdateRefusalNamesAgentActionPendingReview() {
        assertUpdateRefusal(
            reason: "An agent action is awaiting your decision. Cancel or resolve its review, then try Quit again.",
            expected: "An agent action is awaiting your decision. Cancel or resolve its review, then try the update again."
        )
    }

    func testUpdateRefusalNamesAgentCommandRunning() {
        assertUpdateRefusal(
            reason: "An agent command is still running. Project editing remains paused. Stop its response or wait for the command to finish, then try Quit again.",
            expected: "An agent command is still running. Project editing remains paused. Stop its response or wait for the command to finish, then try the update again."
        )
    }

    func testUpdateRefusalNamesUnverifiedCommandCleanup() {
        let message = "Command cleanup has not been verified. Project editing remains paused. Keep Fusion open until cleanup is confirmed; report the blocked cleanup if no command is running."
        assertUpdateRefusal(reason: message, expected: message)
    }

    func testUpdateRefusalNamesAgentActionApplying() {
        assertUpdateRefusal(
            reason: "An agent action is still being applied. Project editing remains paused. Wait for it to finish, then try Quit again.",
            expected: "An agent action is still being applied. Project editing remains paused. Wait for it to finish, then try the update again."
        )
    }

    func testUpdateRefusalNamesProjectNotReadyForQuit() {
        let hold = "Project editing remains paused because an agent operation or command cleanup is unfinished. Stop any running response and wait for cleanup. If no response is running, keep Fusion open and report the blocked cleanup."
        assertUpdateRefusal(reason: hold, expected: hold)
        assertUpdateRefusal(
            reason: "A project window is still closing. Wait for its cleanup, then try Quit again.",
            expected: "A project window is still closing. Wait for its cleanup, then try the update again."
        )
        assertUpdateRefusal(
            reason: "A project is already preparing to close. Wait for that Quit attempt to finish or cancel it, then try again.",
            expected: "A project is already preparing to close. Wait for that Quit attempt to finish or cancel it, then try the update again."
        )
        assertUpdateRefusal(
            reason: "Project recovery is awaiting a decision. Cancel or resolve its confirmation, then try Quit again.",
            expected: "Project recovery is awaiting a decision. Cancel or resolve its confirmation, then try the update again."
        )
        assertUpdateRefusal(
            reason: "A file preview is awaiting consent. Cancel or resolve its consent dialog, then try Quit again.",
            expected: "A file preview is awaiting consent. Cancel or resolve its consent dialog, then try the update again."
        )
        assertUpdateRefusal(
            reason: "Project selection is awaiting a decision. Cancel or finish selecting the folder, then try Quit again.",
            expected: "Project selection is awaiting a decision. Cancel or finish selecting the folder, then try the update again."
        )
        assertUpdateRefusal(
            reason: "A project change or recovery operation is still in progress. Wait for it to finish, then try Quit again.",
            expected: "A project change or recovery operation is still in progress. Wait for it to finish, then try the update again."
        )
    }

    func testUpdateRefusalNamesWorkspaceChangeInProgress() {
        assertUpdateRefusal(
            reason: "A workspace change is still in progress. Wait for it to finish, then try Quit again.",
            expected: "A workspace change is still in progress. Wait for it to finish, then try the update again."
        )
    }

    func testUpdateRefusalNamesWorkspaceAlreadyPreparingToClose() async throws {
        let workspace = WorkspaceStore()
        workspace.nativeCloseIsProtected = { true }
        workspace.nativeCompositionIsClear = { true }
        let existing = try XCTUnwrap(workspace.prepareForNativeQuit())
        defer { existing.cancel() }
        let coordinator = NativeQuitCoordinator { _, _ in XCTFail("Refused update must not enter review") }
        coordinator.register(id: id(91), owner: workspace,
            refusalReason: { [weak workspace] in workspace?.nativeQuitRefusalReason },
            prepareForUpdate: { [weak workspace] in workspace?.prepareForNativeUpdate() },
            prepare: { [weak workspace] in workspace?.prepareForNativeQuit() })
        XCTAssertEqual(coordinator.requestTermination(forUpdate: true, reply: { _ in XCTFail("Expected synchronous refusal") }), .terminateCancel)
        XCTAssertEqual(coordinator.errorMessage, "This workspace is already preparing to close. Wait for that Quit attempt to finish or cancel it, then try the update again.")
    }

    func testUpdateRefusalNamesPendingWorkspaceDecision() {
        assertUpdateRefusal(
            reason: "A workspace decision is pending. Cancel or resolve its dialog, then try Quit again.",
            expected: "A workspace decision is pending. Cancel or resolve its dialog, then try the update again."
        )
    }

    func testUpdateRefusalNamesUnprotectedWindowClose() {
        let workspace = WorkspaceStore()
        let coordinator = NativeQuitCoordinator { _, _ in XCTFail("Refused update must not enter review") }
        coordinator.register(id: id(92), owner: workspace,
            refusalReason: { [weak workspace] in workspace?.nativeQuitRefusalReason },
            prepareForUpdate: { [weak workspace] in workspace?.prepareForNativeUpdate() },
            prepare: { [weak workspace] in workspace?.prepareForNativeQuit() })
        XCTAssertEqual(coordinator.requestTermination(forUpdate: true, reply: { _ in XCTFail("Expected synchronous refusal") }), .terminateCancel)
        XCTAssertEqual(coordinator.errorMessage, "This workspace cannot safely prepare to close. Keep it open, check the window status and report the blocked close if it persists.")
    }

    func testUpdateRefusalNamesActiveTextComposition() {
        let workspace = WorkspaceStore()
        workspace.nativeCloseIsProtected = { true }
        workspace.nativeCompositionIsClear = { false }
        let coordinator = NativeQuitCoordinator { _, _ in XCTFail("Refused update must not enter review") }
        coordinator.register(id: id(93), owner: workspace,
            refusalReason: { [weak workspace] in workspace?.nativeQuitRefusalReason },
            prepareForUpdate: { [weak workspace] in workspace?.prepareForNativeUpdate() },
            prepare: { [weak workspace] in workspace?.prepareForNativeQuit() })
        XCTAssertEqual(coordinator.requestTermination(forUpdate: true, reply: { _ in XCTFail("Expected synchronous refusal") }), .terminateCancel)
        XCTAssertEqual(coordinator.errorMessage, "Text composition is active in a workspace. Finish or cancel the composition, then try the update again.")
    }

    func testUpdateRefusalNamesEditorStatePreservationFailure() {
        let message = "A workspace could not preserve its editor state. Keep this workspace open, check the editor status and report the blocked close if it persists."
        assertUpdateRefusal(reason: message, expected: message)
    }

    func testUpdateRefusalNamesChatHistoryAndServiceRefusals() {
        assertUpdateRefusal(
            reason: "Chat history is still loading. Wait for it to finish, then try Quit again.",
            expected: "Chat history is still loading. Wait for it to finish, then try the update again."
        )
        assertUpdateRefusal(
            reason: "Chat history is unavailable. Keep Fusion open and use the chat history recovery notice before trying Quit again.",
            expected: "Chat history is unavailable. Keep Fusion open and use the chat history recovery notice before trying the update again."
        )
        assertUpdateRefusal(
            reason: "Fusion is still reopening local data after a cancelled Quit. Wait for that work to finish, then try Quit again.",
            expected: "Fusion is still reopening local data after a cancelled Quit. Wait for that work to finish, then try the update again."
        )
        assertUpdateRefusal(
            reason: "Finish the local Memory vault operation before quitting.",
            expected: "Finish the local Memory vault operation before updating."
        )
        assertUpdateRefusal(
            reason: "Finish the Memory Vault operation before quitting.",
            expected: "Finish the Memory Vault operation before updating."
        )
        assertUpdateRefusal(
            reason: "Galaxy is waiting for its local reader or runtime to settle.",
            expected: "Galaxy is waiting for its local reader or runtime to settle."
        )
    }

    func testUpdateAllowsOnlyIndependentTerminalDisappearanceDuringReviewAndSaveAll() async {
        for exitDuringSave in [false, true] {
            let owner = QuitOwner(), replies = QuitReplies(), prompt = UpdatePrompt()
            let fileID = UUID(), terminalID = UUID()
            var fileDirty = exitDuringSave, terminalRunning = true
            var fileSaves = 0, terminalStops = 0
            let file = NativeUpdateRestartItem(id: fileID, kind: .file, name: "Draft", detail: "Project",
                perform: {
                    fileSaves += 1
                    fileDirty = false
                    if exitDuringSave { terminalRunning = false }
                    return true
                })
            let terminal = NativeUpdateRestartItem(id: terminalID, kind: .terminal,
                name: "Terminal", detail: "shell", perform: {
                    terminalStops += 1; terminalRunning = false; return true
                })
            let coordinator = NativeQuitCoordinator(present: { _, _ in XCTFail("Wrong review") },
                presentUpdate: prompt.present)
            coordinator.register(id: id(1), owner: owner, prepareForUpdate: {
                NativeQuitPreparation(hasUnsavedChanges: true, isCurrent: { true },
                    freeze: { true }, cancel: {}, drain: { true },
                    updateItems: { (fileDirty ? [file] : []) + (terminalRunning ? [terminal] : []) })
            }, prepare: { nil })
            XCTAssertEqual(coordinator.requestTermination(forUpdate: true, reply: replies.receive), .terminateLater)
            await prompt.waitForPresentation()
            if !exitDuringSave { terminalRunning = false }
            prompt.callbacks[0](.saveAllAndRestart)
            await assertReply(replies, equals: true)
            XCTAssertEqual(fileSaves, exitDuringSave ? 1 : 0)
            XCTAssertEqual(terminalStops, 0)
        }
    }

    func testFailedItemKeepsUpdateReviewOpenWithInlineErrorAndRestartAnyway() async {
        let owner = QuitOwner(), replies = QuitReplies(), prompt = UpdatePrompt()
        let itemID = UUID()
        var attempts = 0
        let item = NativeUpdateRestartItem(id: itemID, kind: .file, name: "Draft", detail: "Project",
            perform: { attempts += 1; return false })
        let coordinator = NativeQuitCoordinator(present: { _, _ in XCTFail("Wrong review") },
            presentUpdate: prompt.present)
        coordinator.register(id: id(1), owner: owner, prepareForUpdate: {
            NativeQuitPreparation(hasUnsavedChanges: true, isCurrent: { true },
                freeze: { true }, cancel: {}, drain: { true }, updateItems: { [item] })
        }, prepare: { nil })
        XCTAssertEqual(coordinator.requestTermination(forUpdate: true, reply: replies.receive), .terminateLater)
        await prompt.waitForPresentation()
        prompt.callbacks[0](.perform(itemID))
        await prompt.waitForPresentation(count: 2)
        XCTAssertEqual(attempts, 1)
        XCTAssertEqual(coordinator.updateReviewError,
            "Could not save or stop that item. Try again or choose Restart Anyway.")
        XCTAssertTrue(replies.values.isEmpty)
        prompt.callbacks[1](.restartAnyway)
        await assertReply(replies, equals: true)
    }

    func testUnapprovedFileDisappearanceRejectsUpdateReview() async {
        let owner = QuitOwner(), replies = QuitReplies(), prompt = UpdatePrompt()
        var dirty = true
        let item = NativeUpdateRestartItem(id: UUID(), kind: .file, name: "Draft", detail: "Project",
            perform: { XCTFail("Unapproved Save must not run"); return false })
        let coordinator = NativeQuitCoordinator(present: { _, _ in XCTFail("Wrong review") },
            presentUpdate: prompt.present)
        coordinator.register(id: id(1), owner: owner, prepareForUpdate: {
            NativeQuitPreparation(hasUnsavedChanges: true, isCurrent: { true },
                freeze: { true }, cancel: {}, drain: { true }, updateItems: { dirty ? [item] : [] })
        }, prepare: { nil })
        XCTAssertEqual(coordinator.requestTermination(forUpdate: true, reply: replies.receive), .terminateLater)
        await prompt.waitForPresentation()
        dirty = false
        prompt.callbacks[0](.saveAllAndRestart)
        await assertReply(replies, equals: false)
        XCTAssertEqual(coordinator.errorMessage, "Work changed. Review it and try the update again.")
    }

    func testCommitCloseWaitsForEveryOwnerAndNeverRunsAfterRefusal() async {
        for success in [false, true] {
            let first = QuitOwner(), second = QuitOwner(), replies = QuitReplies()
            let coordinator = NativeQuitCoordinator { _, _ in XCTFail("No review expected") }
            var stage: [String] = []
            coordinator.register(id: id(1), owner: first, prepare: {
                NativeQuitPreparation(hasUnsavedChanges: false, isCurrent: { true },
                    freeze: { true }, cancel: {}, drain: { stage.append("first"); return true },
                    commitClose: { stage.append("commit") })
            })
            coordinator.register(id: id(2), owner: second, prepare: {
                NativeQuitPreparation(hasUnsavedChanges: false, isCurrent: { true },
                    freeze: { true }, cancel: {}, drain: { stage.append("second"); return success })
            })
            XCTAssertEqual(coordinator.requestTermination(reply: replies.receive), .terminateLater)
            await assertReply(replies, equals: success)
            XCTAssertEqual(stage, success ? ["first", "second", "commit"] : ["first", "second"])
        }
    }

    func testReadOnlyRecoveryCopyAllowsDiscardAndPreservesDurableKeptBytes() async throws {
        let fixture = try ProjectDirectoryFixture(); defer { try? fixture.remove() }
        let root = fixture.root.appendingPathComponent("presentation")
        let storage = WorkspacePresentationFileStorage(rootURL: root)
        let owner = LocalProfileID(), layout = WorkspaceLayout(preset: .chatCode)
        let codeID = try XCTUnwrap(layout.panes.first(where: { $0.kind == .code })?.id)
        let draft = try WorkspaceRetainedEditorDraft(id: UUID(), paneID: codeID, name: "Draft.txt",
            bytes: Data("kept before".utf8), format: .utf8)
        let scene = try WorkspaceScenePresentation(sceneID: UUID(), revision: 1, layout: layout,
            chatSelections: [.init(paneID: layout.panes[0].id, threadID: nil)], retainedEditorDrafts: [draft])
        let document = try WorkspacePresentationDocument(profileID: owner, revision: 1,
            preferredSceneID: scene.sceneID, scenes: [scene])
        _ = try await storage.replace(document, expecting: nil)
        let shadow = root.appendingPathComponent("workspace-drafts.json")
        try Data("corrupt recovery copy".utf8).write(to: shadow)
        let presentations = WorkspacePresentationCoordinator(ownerID: owner, storage: storage)
        await presentations.load()
        XCTAssertTrue(presentations.isReadOnly)
        let harness = RecoveryHarness()
        let workspace = WorkspaceStore(presentationSession: presentations.claim(sceneID: nil))
        workspace.projects = harness.services.makeWindow()
        workspace.nativeCloseIsProtected = { true }
        workspace.openKeptEditorDrafts()
        XCTAssertEqual(workspace.projects?.editors.pane(paneID: codeID)?.selectedBuffer?.id, draft.id)
        let prompt = QuitPrompt(), replies = QuitReplies()
        let quit = NativeQuitCoordinator(present: prompt.present)
        quit.register(id: id(1), owner: workspace, prepare: workspace.prepareForNativeQuit)
        XCTAssertEqual(quit.requestTermination(reply: replies.receive), .terminateLater)
        await prompt.waitForPresentation()
        prompt.callbacks[0](.dontSave)
        await assertReply(replies, equals: true)
        let persisted = try await storage.load()
        XCTAssertEqual(persisted?.scenes.first?.retainedEditorDrafts, [draft])
    }

    func testRefusalReasonIsCapturedBeforeEarlierPreparationCancellationChangesIt() {
        let first = QuitOwner(), blocked = QuitOwner()
        var reason = "Command cleanup has not been verified. Keep Fusion open."
        let coordinator = NativeQuitCoordinator { _, _ in XCTFail("Refusal must not present") }
        coordinator.register(id: id(1), owner: first, prepare: {
            NativeQuitPreparation(hasUnsavedChanges: false, isCurrent: { true }, freeze: { true },
                cancel: { reason = "changed by cancellation" }, drain: { true })
        })
        coordinator.register(id: id(2), owner: blocked, refusalReason: { reason }, prepare: { nil })
        XCTAssertEqual(coordinator.requestTermination { _ in XCTFail("Refusal must be synchronous") }, .terminateCancel)
        XCTAssertEqual(reason, "changed by cancellation")
        XCTAssertEqual(coordinator.errorMessage, "Command cleanup has not been verified. Keep Fusion open.")
    }

    func testUnknownParticipantRefusalDoesNotInventTextComposition() {
        let owner = QuitOwner(), coordinator = NativeQuitCoordinator { _, _ in XCTFail("Refusal must not present") }
        coordinator.register(id: id(1), owner: owner, prepare: { nil })
        XCTAssertEqual(coordinator.requestTermination { _ in XCTFail("Refusal must be synchronous") }, .terminateCancel)
        XCTAssertTrue(coordinator.errorMessage?.contains("could not prepare to quit") == true)
        XCTAssertFalse(coordinator.errorMessage?.contains("composition") == true)
    }

    func testWorkspaceRefusalSeparatesProjectConsentAndComposition() throws {
        let h = RecoveryHarness(), projects = h.services.makeWindow(), workspace = WorkspaceStore()
        workspace.projects = projects
        workspace.nativeCloseIsProtected = { false }
        XCTAssertNil(workspace.prepareForNativeQuit())
        XCTAssertTrue(workspace.nativeQuitRefusalReason?.contains("cannot safely prepare to close") == true)
        XCTAssertFalse(workspace.nativeQuitRefusalReason?.contains("opening") == true)
        workspace.nativeCloseIsProtected = { true }
        let request = try XCTUnwrap(projects.chooseFolder())
        XCTAssertNil(workspace.prepareForNativeQuit())
        XCTAssertTrue(workspace.nativeQuitRefusalReason?.contains("Project selection") == true)
        projects.pickerCancelled(request: request)
        workspace.nativeCompositionIsClear = { false }
        XCTAssertNil(workspace.prepareForNativeQuit())
        XCTAssertTrue(workspace.nativeQuitRefusalReason?.contains("Text composition is active") == true)
        workspace.nativeCompositionIsClear = { true }
        let quit = try XCTUnwrap(workspace.prepareForNativeQuit())
        XCTAssertNil(workspace.nativeQuitRefusalReason)
        quit.cancel()
    }

    func testUnloadedChatLibraryRefusalNamesChatHistoryInsteadOfComposition() throws {
        let owner = LocalProfileID()
        let library = NativeChatLibraryService(ownerID: owner, profile: ChatCleanupTestProfile(owner),
            storage: NativeChatThreadMemoryStorage())
        let delegate = NativeApplicationDelegate()
        delegate.bindChatLibrary(library)
        XCTAssertEqual(delegate.quitCoordinator.requestTermination { _ in XCTFail("Refusal must be synchronous") }, .terminateCancel)
        XCTAssertEqual(delegate.quitCoordinator.errorMessage,
            "Chat history is still loading. Wait for it to finish, then try Quit again.")
        XCTAssertEqual(library.state, .loading)
    }

    func testCancelPreservesAllWindowsWithoutFreezeDrainOrDisposal() async {
        let prompt = QuitPrompt(), replies = QuitReplies()
        let coordinator = NativeQuitCoordinator(present: prompt.present)
        let first = QuitOwner(), second = QuitOwner()
        register(first, number: 1, with: coordinator); register(second, number: 2, with: coordinator)
        XCTAssertEqual(coordinator.requestTermination(reply: replies.receive), .terminateLater)
        await prompt.waitForPresentation()
        XCTAssertEqual(first.text, "unsaved"); XCTAssertEqual(second.text, "unsaved")
        prompt.answer(false)
        await assertReply(replies, equals: false)
        for owner in [first, second] {
            XCTAssertEqual(owner.freezeCount, 0); XCTAssertEqual(owner.drainCount, 0)
            XCTAssertEqual(owner.finishCount, 0); XCTAssertEqual(owner.text, "unsaved")
            XCTAssertEqual(owner.undoCount, 3); XCTAssertFalse(owner.frozen)
        }
        XCTAssertEqual(coordinator.state, .idle)
    }

    func testAllOwnersFreezeBeforeAnyDrainAndFinishOnlyAtRealTermination() async {
        let prompt = QuitPrompt(), replies = QuitReplies(), gate = QuitGate()
        let coordinator = NativeQuitCoordinator(present: prompt.present)
        let first = QuitOwner(), second = QuitOwner()
        first.gate = gate
        register(first, number: 1, with: coordinator); register(second, number: 2, with: coordinator)
        _ = coordinator.requestTermination(reply: replies.receive)
        await prompt.waitForPresentation(); prompt.answer(true)
        await gate.waitUntilEntered()
        XCTAssertTrue(first.frozen); XCTAssertTrue(second.frozen)
        XCTAssertTrue(replies.values.isEmpty)
        coordinator.applicationWillTerminate() // Not accepted; must do nothing.
        XCTAssertEqual(first.finishCount, 0); XCTAssertEqual(second.finishCount, 0)
        gate.release()
        await assertReply(replies, equals: true)
        XCTAssertEqual(first.finishCount, 0); XCTAssertEqual(second.finishCount, 0)
        XCTAssertTrue(coordinator.isQuitting)
        coordinator.applicationWillTerminate(); coordinator.applicationWillTerminate()
        XCTAssertEqual(first.finishCount, 1); XCTAssertEqual(second.finishCount, 1)
        XCTAssertEqual(replies.values, [true])
    }

    func testExistingDialogOrCompositionBlocksBeforePresenterAndBeforeReplyContract() {
        let prompt = QuitPrompt(), replies = QuitReplies()
        let coordinator = NativeQuitCoordinator(present: prompt.present)
        let owner = QuitOwner(); owner.canPrepare = false
        register(owner, number: 1, with: coordinator)
        XCTAssertEqual(coordinator.requestTermination(reply: replies.receive), .terminateCancel)
        XCTAssertTrue(prompt.callbacks.isEmpty); XCTAssertTrue(replies.values.isEmpty)
        XCTAssertEqual(owner.freezeCount, 0); XCTAssertNotNil(coordinator.errorMessage)
    }

    func testDismissingQuitErrorDoesNotAlterPreparationOrResolveAnotherAttempt() {
        let prompt = QuitPrompt(), replies = QuitReplies()
        let coordinator = NativeQuitCoordinator(present: prompt.present)
        let owner = QuitOwner(); owner.canPrepare = false
        register(owner, number: 1, with: coordinator)
        XCTAssertEqual(coordinator.requestTermination(reply: replies.receive), .terminateCancel)
        XCTAssertNotNil(coordinator.errorMessage)
        coordinator.dismissError()
        XCTAssertNil(coordinator.errorMessage)
        XCTAssertEqual(coordinator.state, .idle)
        XCTAssertEqual(owner.freezeCount, 0); XCTAssertEqual(owner.finishCount, 0)
        XCTAssertTrue(replies.values.isEmpty)
    }

    func testCleanParticipantMutationDuringReviewInvalidatesDirtyQuit() async {
        let prompt = QuitPrompt(), replies = QuitReplies()
        let coordinator = NativeQuitCoordinator(present: prompt.present)
        let dirty = QuitOwner(), clean = QuitOwner(); clean.dirty = false
        register(dirty, number: 1, with: coordinator); register(clean, number: 2, with: coordinator)
        _ = coordinator.requestTermination(reply: replies.receive)
        await prompt.waitForPresentation()
        clean.revision += 1
        prompt.answer(true)
        await assertReply(replies, equals: false)
        XCTAssertEqual(dirty.freezeCount, 0); XCTAssertEqual(clean.freezeCount, 0)
        XCTAssertEqual(dirty.finishCount, 0); XCTAssertEqual(clean.finishCount, 0)
    }

    func testMutationBeforeDeferredPresenterNeverMovesFocusWithObsoletePrompt() async {
        let prompt = QuitPrompt(), replies = QuitReplies()
        let coordinator = NativeQuitCoordinator(present: prompt.present)
        let owner = QuitOwner(); register(owner, number: 1, with: coordinator)
        _ = coordinator.requestTermination(reply: replies.receive)
        owner.revision += 1 // No suspension between the request and newer input.
        await assertReply(replies, equals: false)
        XCTAssertTrue(prompt.callbacks.isEmpty)
        XCTAssertEqual(owner.freezeCount, 0); XCTAssertEqual(owner.finishCount, 0)
    }

    func testPartialFreezeFailureThawsEveryCapturedOwnerWithoutStartingDrains() async {
        let prompt = QuitPrompt(), replies = QuitReplies()
        let coordinator = NativeQuitCoordinator(present: prompt.present)
        let first = QuitOwner(), failed = QuitOwner(), last = QuitOwner()
        failed.freezeResult = false
        register(first, number: 1, with: coordinator); register(failed, number: 2, with: coordinator)
        register(last, number: 3, with: coordinator)
        _ = coordinator.requestTermination(reply: replies.receive)
        await prompt.waitForPresentation(); prompt.answer(true)
        await assertReply(replies, equals: false)
        for owner in [first, failed, last] {
            XCTAssertEqual(owner.cancelCount, 1); XCTAssertFalse(owner.frozen)
            XCTAssertEqual(owner.drainCount, 0); XCTAssertEqual(owner.finishCount, 0)
        }
    }

    func testLaterFreezeCannotInvalidateEarlierOwnerAndStillBeginDraining() async {
        let prompt = QuitPrompt(), replies = QuitReplies()
        let coordinator = NativeQuitCoordinator(present: prompt.present)
        let first = QuitOwner(), second = QuitOwner()
        second.onFreeze = { first.revision += 1 }
        register(first, number: 1, with: coordinator); register(second, number: 2, with: coordinator)
        _ = coordinator.requestTermination(reply: replies.receive)
        await prompt.waitForPresentation(); prompt.answer(true)
        await assertReply(replies, equals: false)
        XCTAssertEqual(first.drainCount, 0); XCTAssertEqual(second.drainCount, 0)
        XCTAssertFalse(first.frozen); XCTAssertFalse(second.frozen)
    }

    func testNewWindowDuringReviewInvalidatesCapturedSet() async {
        let prompt = QuitPrompt(), replies = QuitReplies()
        let coordinator = NativeQuitCoordinator(present: prompt.present)
        let first = QuitOwner(), added = QuitOwner()
        register(first, number: 1, with: coordinator)
        _ = coordinator.requestTermination(reply: replies.receive)
        await prompt.waitForPresentation()
        register(added, number: 2, with: coordinator)
        prompt.answer(true)
        await assertReply(replies, equals: false)
        XCTAssertEqual(first.freezeCount, 0); XCTAssertEqual(added.freezeCount, 0)
    }

    func testRegistryChangeDuringDrainWaitsForEveryDrainThenCancels() async {
        let prompt = QuitPrompt(), replies = QuitReplies(), gate = QuitGate()
        let coordinator = NativeQuitCoordinator(present: prompt.present)
        let first = QuitOwner(), second = QuitOwner(), added = QuitOwner()
        first.gate = gate
        register(first, number: 1, with: coordinator); register(second, number: 2, with: coordinator)
        _ = coordinator.requestTermination(reply: replies.receive)
        await prompt.waitForPresentation(); prompt.answer(true); await gate.waitUntilEntered()
        register(added, number: 3, with: coordinator)
        XCTAssertTrue(replies.values.isEmpty)
        gate.release()
        await assertReply(replies, equals: false)
        XCTAssertEqual(first.drainCount, 1); XCTAssertEqual(second.drainCount, 1)
        XCTAssertFalse(first.frozen); XCTAssertFalse(second.frozen)
        XCTAssertEqual(added.drainCount, 0)
    }

    func testFailedDrainDoesNotSkipOtherOwnersAndDoesNotDisposeAny() async {
        let prompt = QuitPrompt(), replies = QuitReplies()
        let coordinator = NativeQuitCoordinator(present: prompt.present)
        let first = QuitOwner(), second = QuitOwner(); first.drainResult = false
        register(first, number: 1, with: coordinator); register(second, number: 2, with: coordinator)
        _ = coordinator.requestTermination(reply: replies.receive)
        await prompt.waitForPresentation(); prompt.answer(true)
        await assertReply(replies, equals: false)
        for owner in [first, second] {
            XCTAssertEqual(owner.drainCount, 1); XCTAssertEqual(owner.finishCount, 0)
            XCTAssertEqual(owner.text, "unsaved"); XCTAssertFalse(owner.frozen)
        }
    }

    func testDuplicateQuitAndOldPromptCallbackCannotReplaceNewAttemptOrReplyTwice() async {
        let prompt = QuitPrompt(), replies = QuitReplies(), duplicate = QuitReplies(), next = QuitReplies()
        let coordinator = NativeQuitCoordinator(present: prompt.present)
        let owner = QuitOwner(); register(owner, number: 1, with: coordinator)
        _ = coordinator.requestTermination(reply: replies.receive)
        await prompt.waitForPresentation()
        XCTAssertEqual(coordinator.requestTermination(reply: duplicate.receive), .terminateLater)
        XCTAssertEqual(prompt.callbacks.count, 1)
        let stale = prompt.callbacks[0]
        stale(.cancel)
        await assertReply(replies, equals: false)
        _ = coordinator.requestTermination(reply: next.receive)
        await prompt.waitForPresentation(count: 2)
        stale(.dontSave); stale(.cancel)
        XCTAssertTrue(next.values.isEmpty); XCTAssertTrue(duplicate.values.isEmpty)
        prompt.answer(false, index: 1)
        await assertReply(next, equals: false)
        XCTAssertEqual(replies.values, [false]); XCTAssertEqual(next.values, [false])
    }

    func testStaleUnregisterCannotRemoveNewerRegistrationWithSameWindowID() async {
        let prompt = QuitPrompt(), replies = QuitReplies()
        let coordinator = NativeQuitCoordinator(present: prompt.present)
        let old = QuitOwner(), current = QuitOwner()
        let oldToken = register(old, number: 1, with: coordinator)
        register(current, number: 1, with: coordinator)
        coordinator.unregister(id: id(1), registrationID: oldToken)
        _ = coordinator.requestTermination(reply: replies.receive)
        await prompt.waitForPresentation(); prompt.answer(true)
        await assertReply(replies, equals: true)
        XCTAssertEqual(old.freezeCount, 0); XCTAssertEqual(current.freezeCount, 1)
        coordinator.applicationWillTerminate()
    }

    func testWeakRegistrationDoesNotOwnWorkspaceButActiveAttemptDoes() async {
        let prompt = QuitPrompt(), replies = QuitReplies(), gate = QuitGate()
        let coordinator = NativeQuitCoordinator(present: prompt.present)
        var owner: QuitOwner? = QuitOwner(); owner?.gate = gate
        let weakOwner = QuitWeakOwner(owner)
        register(owner!, number: 1, with: coordinator)
        _ = coordinator.requestTermination(reply: replies.receive)
        await prompt.waitForPresentation()
        owner = nil
        XCTAssertNotNil(weakOwner.value, "Attempt owns its exact participants even when SwiftUI detaches")
        prompt.answer(true); await gate.waitUntilEntered()
        XCTAssertNotNil(weakOwner.value)
        gate.release()
        await assertReply(replies, equals: true)
        XCTAssertNotNil(weakOwner.value, "Accepted preparations survive until real termination")
        coordinator.applicationWillTerminate()
    }

    func testExpiredWeakRegistrationIsNotCalledDuringFreshQuit() async {
        let prompt = QuitPrompt(), replies = QuitReplies()
        let coordinator = NativeQuitCoordinator(present: prompt.present)
        var owner: QuitOwner? = QuitOwner()
        let weakOwner = QuitWeakOwner(owner)
        coordinator.register(id: id(1), owner: owner!) { XCTFail("Dead owner must not prepare"); return nil }
        owner = nil
        XCTAssertNil(weakOwner.value)
        _ = coordinator.requestTermination(reply: replies.receive)
        await assertReply(replies, equals: true)
        XCTAssertTrue(prompt.callbacks.isEmpty)
        coordinator.applicationWillTerminate()
    }

    func testCleanWindowsSkipPromptButStillWaitForActualCleanup() async {
        let prompt = QuitPrompt(), replies = QuitReplies(), gate = QuitGate()
        let coordinator = NativeQuitCoordinator(present: prompt.present)
        let owner = QuitOwner(); owner.dirty = false; owner.gate = gate
        register(owner, number: 1, with: coordinator)
        XCTAssertEqual(coordinator.requestTermination(reply: replies.receive), .terminateLater)
        await gate.waitUntilEntered()
        XCTAssertTrue(prompt.callbacks.isEmpty); XCTAssertTrue(replies.values.isEmpty)
        XCTAssertTrue(owner.frozen)
        gate.release()
        await assertReply(replies, equals: true)
        coordinator.applicationWillTerminate()
    }

    func testRegistrationMutationWhilePreparingCancelsBeforeShowingDialog() {
        let prompt = QuitPrompt(), replies = QuitReplies()
        let coordinator = NativeQuitCoordinator(present: prompt.present)
        let first = QuitOwner(), added = QuitOwner()
        coordinator.register(id: id(1), owner: first) { [weak first] in
            self.register(added, number: 2, with: coordinator)
            return first?.prepare()
        }
        XCTAssertEqual(coordinator.requestTermination(reply: replies.receive), .terminateCancel)
        XCTAssertTrue(prompt.callbacks.isEmpty); XCTAssertTrue(replies.values.isEmpty)
        XCTAssertEqual(first.freezeCount, 0)
    }

    func testEveryAsyncHoldFinishesBeforeAnyDestructiveDrain() async {
        let prompt = QuitPrompt(), replies = QuitReplies()
        let firstGate = QuitGate(), secondGate = QuitGate()
        let coordinator = NativeQuitCoordinator(present: prompt.present)
        let first = QuitOwner(), second = QuitOwner()
        first.quiesceGate = firstGate; second.quiesceGate = secondGate
        first.onDrain = { XCTAssertTrue(second.quiesceCompleted) }
        register(first, number: 1, with: coordinator); register(second, number: 2, with: coordinator)
        _ = coordinator.requestTermination(reply: replies.receive)
        await prompt.waitForPresentation(); prompt.answer(true)
        await firstGate.waitUntilEntered()
        XCTAssertTrue(first.frozen); XCTAssertTrue(second.frozen)
        XCTAssertEqual(first.drainCount, 0); XCTAssertEqual(second.quiesceCount, 0)
        firstGate.release(); await secondGate.waitUntilEntered()
        XCTAssertTrue(first.held); XCTAssertTrue(second.held)
        XCTAssertEqual(first.drainCount, 0); XCTAssertEqual(second.drainCount, 0)
        secondGate.release(); await assertReply(replies, equals: true)
        XCTAssertEqual(first.drainCount, 1); XCTAssertEqual(second.drainCount, 1)
        XCTAssertEqual(first.rollbackCount, 0); XCTAssertEqual(second.rollbackCount, 0)
        coordinator.applicationWillTerminate()
    }

    func testFailedLaterAsyncHoldRollsBackEveryOwnerBeforeReopeningInput() async {
        let prompt = QuitPrompt(), replies = QuitReplies(), rollbackGate = QuitGate()
        let coordinator = NativeQuitCoordinator(present: prompt.present)
        let first = QuitOwner(), failed = QuitOwner(), last = QuitOwner()
        failed.quiesceResult = false; first.rollbackGate = rollbackGate
        register(first, number: 1, with: coordinator); register(failed, number: 2, with: coordinator)
        register(last, number: 3, with: coordinator)
        _ = coordinator.requestTermination(reply: replies.receive)
        await prompt.waitForPresentation(); prompt.answer(true)
        await rollbackGate.waitUntilEntered()
        if case .cancelling = coordinator.state {} else { XCTFail("rollback must retain attempt") }
        XCTAssertTrue(replies.values.isEmpty)
        for owner in [first, failed, last] {
            XCTAssertTrue(owner.frozen); XCTAssertEqual(owner.cancelCount, 0)
            XCTAssertEqual(owner.drainCount, 0); XCTAssertEqual(owner.finishCount, 0)
        }
        XCTAssertTrue(first.held); XCTAssertTrue(failed.held)
        XCTAssertEqual(last.quiesceCount, 0)
        rollbackGate.release(); await assertReply(replies, equals: false)
        for owner in [first, failed, last] {
            XCTAssertEqual(owner.rollbackCount, 1); XCTAssertEqual(owner.cancelCount, 1)
            XCTAssertFalse(owner.held); XCTAssertFalse(owner.frozen)
        }
    }

    func testMutationWhileAsyncHoldIsAwaitedRejectsBeforeAnyDrain() async {
        let prompt = QuitPrompt(), replies = QuitReplies(), gate = QuitGate()
        let coordinator = NativeQuitCoordinator(present: prompt.present)
        let first = QuitOwner(), second = QuitOwner()
        first.quiesceGate = gate
        register(first, number: 1, with: coordinator); register(second, number: 2, with: coordinator)
        _ = coordinator.requestTermination(reply: replies.receive)
        await prompt.waitForPresentation(); prompt.answer(true); await gate.waitUntilEntered()
        second.revision += 1
        gate.release(); await assertReply(replies, equals: false)
        XCTAssertEqual(first.drainCount, 0); XCTAssertEqual(second.drainCount, 0)
        XCTAssertEqual(second.quiesceCount, 0)
        XCTAssertFalse(first.held); XCTAssertFalse(first.frozen)
    }

    func testMutationBeforeDeferredQuiescenceAcquiresNoActorHold() async {
        let prompt = QuitPrompt(), replies = QuitReplies()
        let coordinator = NativeQuitCoordinator(present: prompt.present)
        let owner = QuitOwner(); register(owner, number: 1, with: coordinator)
        _ = coordinator.requestTermination(reply: replies.receive)
        await prompt.waitForPresentation(); prompt.answer(true)
        owner.revision += 1 // No await between synchronous freeze and mutation.
        await assertReply(replies, equals: false)
        XCTAssertEqual(owner.quiesceCount, 0); XCTAssertEqual(owner.rollbackCount, 0)
        XCTAssertEqual(owner.drainCount, 0); XCTAssertFalse(owner.frozen)
    }

    func testNewWindowDuringQuiescenceRollsBackOnlyCapturedSet() async {
        let prompt = QuitPrompt(), replies = QuitReplies(), gate = QuitGate()
        let coordinator = NativeQuitCoordinator(present: prompt.present)
        let first = QuitOwner(), added = QuitOwner(); first.quiesceGate = gate
        register(first, number: 1, with: coordinator)
        _ = coordinator.requestTermination(reply: replies.receive)
        await prompt.waitForPresentation(); prompt.answer(true); await gate.waitUntilEntered()
        register(added, number: 2, with: coordinator)
        gate.release(); await assertReply(replies, equals: false)
        XCTAssertEqual(first.drainCount, 0); XCTAssertFalse(first.held)
        XCTAssertEqual(added.freezeCount, 0); XCTAssertEqual(added.quiesceCount, 0)
        XCTAssertEqual(added.rollbackCount, 0); XCTAssertEqual(added.cancelCount, 0)
    }

    func testDuplicateQuitDuringAwaitedRollbackCannotOverlapNextAttempt() async {
        let prompt = QuitPrompt(), replies = QuitReplies(), duplicate = QuitReplies(), next = QuitReplies()
        let gate = QuitGate(), owner = QuitOwner()
        owner.quiesceResult = false; owner.rollbackGate = gate
        let coordinator = NativeQuitCoordinator(present: prompt.present)
        register(owner, number: 1, with: coordinator)
        _ = coordinator.requestTermination(reply: replies.receive)
        await prompt.waitForPresentation(); let stale = prompt.callbacks[0]; prompt.answer(true)
        await gate.waitUntilEntered()
        XCTAssertEqual(coordinator.requestTermination(reply: duplicate.receive), .terminateLater)
        XCTAssertEqual(prompt.callbacks.count, 1); XCTAssertTrue(duplicate.values.isEmpty)
        stale(.cancel); stale(.dontSave)
        XCTAssertTrue(replies.values.isEmpty)
        gate.release(); await assertReply(replies, equals: false)
        owner.quiesceResult = true; owner.rollbackGate = nil
        _ = coordinator.requestTermination(reply: next.receive)
        await prompt.waitForPresentation(count: 2)
        stale(.cancel); XCTAssertTrue(next.values.isEmpty)
        prompt.answer(true, index: 1); await assertReply(next, equals: true)
        coordinator.applicationWillTerminate()
        XCTAssertEqual(replies.values, [false]); XCTAssertEqual(next.values, [true])
    }

    func testSaveCompletesForAllParticipantsBeforeAnyFreezeAndFailureCancelsQuit() async {
        for succeeds in [false, true] {
            let prompt = QuitPrompt(), replies = QuitReplies(), gate = QuitGate()
            let coordinator = NativeQuitCoordinator(present: prompt.present)
            let first = QuitOwner(), second = QuitOwner()
            first.saveGate = gate
            second.saveResult = succeeds
            first.onFreeze = { XCTAssertEqual(second.saveCount, 1) }
            register(first, number: 1, with: coordinator)
            register(second, number: 2, with: coordinator)
            _ = coordinator.requestTermination(reply: replies.receive)
            await prompt.waitForPresentation()
            prompt.callbacks[0](.save)
            await gate.waitUntilEntered()
            XCTAssertEqual(first.freezeCount, 0)
            XCTAssertEqual(second.freezeCount, 0)
            XCTAssertEqual(first.drainCount, 0)
            gate.release()
            await assertReply(replies, equals: succeeds)
            XCTAssertEqual(first.saveCount, 1)
            XCTAssertEqual(second.saveCount, 1)
            if succeeds { coordinator.applicationWillTerminate() }
            else {
                XCTAssertEqual(first.freezeCount, 0)
                XCTAssertEqual(second.freezeCount, 0)
                XCTAssertEqual(first.finishCount, 0)
                XCTAssertEqual(second.finishCount, 0)
                XCTAssertFalse(first.frozen)
            }
        }
    }

    func testEditDuringAwaitedSaveRejectsQuitBeforeFreeze() async {
        let prompt = QuitPrompt(), replies = QuitReplies(), gate = QuitGate()
        let coordinator = NativeQuitCoordinator(present: prompt.present)
        let owner = QuitOwner()
        owner.saveGate = gate
        register(owner, number: 1, with: coordinator)
        _ = coordinator.requestTermination(reply: replies.receive)
        await prompt.waitForPresentation()
        prompt.callbacks[0](.save)
        await gate.waitUntilEntered()
        owner.revision += 1
        gate.release()
        await assertReply(replies, equals: false)
        XCTAssertEqual(owner.freezeCount, 0)
        XCTAssertEqual(owner.drainCount, 0)
        XCTAssertEqual(owner.finishCount, 0)
    }

    private func assertReply(_ replies: QuitReplies, equals expected: Bool, file: StaticString = #filePath, line: UInt = #line) async {
        let value = await replies.value()
        XCTAssertEqual(value, expected, file: file, line: line)
    }

    @discardableResult
    private func register(_ owner: QuitOwner, number: Int, with coordinator: NativeQuitCoordinator) -> UUID {
        coordinator.register(id: id(number), owner: owner) { [weak owner] in owner?.prepare() }
    }
    private func id(_ number: Int) -> UUID {
        UUID(uuidString: String(format: "00000000-0000-0000-0000-%012d", number))!
    }
}

@MainActor
private final class QuitOwner {
    var text = "unsaved", undoCount = 3, revision = 1
    var dirty = true, canPrepare = true, freezeResult = true, drainResult = true, frozen = false
    var freezeCount = 0, cancelCount = 0, drainCount = 0, finishCount = 0
    var onFreeze: (() -> Void)?
    var onDrain: (() -> Void)?
    var saveCount = 0, saveResult = true
    var saveGate: QuitGate?
    var gate: QuitGate?
    var quiesceGate: QuitGate?, rollbackGate: QuitGate?
    var quiesceCount = 0, rollbackCount = 0
    var quiesceResult = true, quiesceCompleted = false, held = false

    func prepare() -> NativeQuitPreparation? {
        guard canPrepare else { return nil }
        let expectedRevision = revision
        return NativeQuitPreparation(hasUnsavedChanges: dirty,
            isCurrent: { [weak self] in self?.revision == expectedRevision },
            freeze: { [weak self] in
                guard let self else { return false }
                freezeCount += 1; frozen = true; onFreeze?(); return freezeResult
            }, cancel: { [weak self] in self?.cancelCount += 1; self?.frozen = false },
            drain: { [weak self] in
                guard let self else { return false }
                drainCount += 1; onDrain?()
                if let gate { await gate.enter() }
                return drainResult
            }, finish: { [weak self] in self?.finishCount += 1 },
            quiesce: { [weak self] in
                guard let self else { return false }
                quiesceCount += 1; held = true
                if let quiesceGate { await quiesceGate.enter() }
                quiesceCompleted = quiesceResult
                return quiesceResult
            }, cancelQuiescence: { [weak self] in
                guard let self else { return }
                rollbackCount += 1
                if let rollbackGate { await rollbackGate.enter() }
                held = false
            }, save: { [weak self] in
                guard let self else { return false }
                saveCount += 1
                if let saveGate { await saveGate.enter() }
                return saveResult
            })
    }
}

@MainActor
private final class QuitWeakOwner {
    weak var value: QuitOwner?
    init(_ value: QuitOwner?) { self.value = value }
}

@MainActor
private final class QuitPrompt {
    var callbacks: [@MainActor (NativeQuitDecision) -> Void] = []
    private var waits: [(Int, CheckedContinuation<Void, Never>)] = []
    func present(_ id: UUID, completion: @escaping @MainActor (NativeQuitDecision) -> Void) {
        callbacks.append(completion)
        let ready = waits.filter { callbacks.count >= $0.0 }
        waits.removeAll { callbacks.count >= $0.0 }
        ready.forEach { $0.1.resume() }
    }
    func waitForPresentation(count: Int = 1) async {
        if callbacks.count >= count { return }
        await withCheckedContinuation { waits.append((count, $0)) }
    }
    func answer(_ answer: Bool, index: Int = 0) { callbacks[index](answer ? .dontSave : .cancel) }
}

@MainActor
private final class UpdatePrompt {
    var items: [[NativeUpdateRestartItem]] = []
    var callbacks: [@MainActor (NativeUpdateRestartDecision) -> Void] = []
    private var waits: [(Int, CheckedContinuation<Void, Never>)] = []
    func present(_ id: UUID, items: [NativeUpdateRestartItem],
                 completion: @escaping @MainActor (NativeUpdateRestartDecision) -> Void) {
        self.items.append(items)
        callbacks.append(completion)
        let ready = waits.filter { callbacks.count >= $0.0 }
        waits.removeAll { callbacks.count >= $0.0 }
        ready.forEach { $0.1.resume() }
    }
    func waitForPresentation(count: Int = 1) async {
        if callbacks.count >= count { return }
        await withCheckedContinuation { waits.append((count, $0)) }
    }
}

@MainActor
private final class QuitReplies {
    var values: [Bool] = []
    private var waits: [CheckedContinuation<Bool, Never>] = []
    func receive(_ value: Bool) {
        values.append(value)
        let pending = waits; waits.removeAll()
        pending.forEach { $0.resume(returning: value) }
    }
    func value() async -> Bool {
        if let first = values.first { return first }
        return await withCheckedContinuation { waits.append($0) }
    }
}

@MainActor
private final class QuitGate {
    private var entered = false, released = false
    private var waits: [CheckedContinuation<Void, Never>] = []
    private var operation: CheckedContinuation<Void, Never>?
    func enter() async {
        entered = true
        let pending = waits; waits.removeAll(); pending.forEach { $0.resume() }
        if !released { await withCheckedContinuation { operation = $0 } }
    }
    func waitUntilEntered() async {
        if entered { return }
        await withCheckedContinuation { waits.append($0) }
    }
    func release() { released = true; operation?.resume(); operation = nil }
}
