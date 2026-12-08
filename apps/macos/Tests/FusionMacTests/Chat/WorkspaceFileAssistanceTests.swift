import Foundation
import FusionCore
import XCTest
@testable import FusionMac

@MainActor
final class WorkspaceFileAssistanceTests: XCTestCase {
    func testCapturedContextRunsThroughDurableChatAndExplicitEditorApplication() async throws {
        let runtime = AssistanceWorkflowRuntime()
        let workspace = WorkspaceStore(makeChatRuntime: { runtime })
        workspace.projects = NativeProjectServices(profileID: LocalProfileID()).makeWindow()
        workspace.nativeCloseIsProtected = { true }; workspace.requestPreset(.chatCode)
        let chatPaneID = try XCTUnwrap(workspace.layout.panes.first(where: { $0.kind == .chat })?.id)
        let editorPaneID = try XCTUnwrap(workspace.layout.panes.first(where: { $0.kind == .code })?.id)
        let projects = try XCTUnwrap(workspace.projects)
        let buffer = try projects.editors.insertCopy(document: .init(baseline: EditorTextCodec.decode(Data("before".utf8))),
            displayName: "example.swift", paneID: editorPaneID)
        let owner = LocalProfileID(), profile = AssistanceWorkflowProfile(owner)
        let library = NativeChatLibraryService(ownerID: owner, profile: profile, storage: NativeChatThreadMemoryStorage())
        await library.load(); _ = try await library.createThread(); workspace.bindChatLibrary(library)
        let chat = try XCTUnwrap(workspace.chatStore(for: chatPaneID))
        workspace.useFileInChat(chatPaneID: chatPaneID, editorPaneID: editorPaneID)
        chat.draft = "Change the selected file"; XCTAssertTrue(chat.send())
        XCTAssertThrowsError(try chat.bindFileAssistance(projects.makeFileAssistanceStore(paneID: chatPaneID)))
        let deadline = ContinuousClock.now.advanced(by: .seconds(3))
        while chat.isRunning, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(chat.state, .idle)
        XCTAssertEqual(chat.messages.last?.fileAssistance, .proposalGenerated)
        XCTAssertEqual(buffer.document.text, "before")
        let review = try XCTUnwrap(chat.fileAssistance?.reviewPresentation?.id)
        workspace.applyFileProposal(chatPaneID: chatPaneID, reviewID: review)
        XCTAssertEqual(buffer.document.text, "generated")
        XCTAssertTrue(buffer.session.undo()); XCTAssertEqual(buffer.document.text, "before")
        XCTAssertNil(buffer.document.source)
    }

    func testReplacementAppliesToExactEditorWithUndoRedoAndNoSaveClaim() throws {
        let f = try Fixture()
        let buffer = try f.projects.editors.insertCopy(document: .init(baseline: EditorTextCodec.decode(Data("before".utf8))),
            displayName: "example.swift", paneID: f.editorPaneID)
        f.workspace.useFileInChat(chatPaneID: f.chatPaneID, editorPaneID: f.editorPaneID)
        let assistance = try XCTUnwrap(f.chat.fileAssistance)
        let review = try f.propose(assistance, text: "\u{FEFF}after\r\n")
        f.workspace.applyFileProposal(chatPaneID: f.chatPaneID, reviewID: review)
        XCTAssertEqual(Array(buffer.document.text.utf8), Array("\u{FEFF}after\r\n".utf8))
        XCTAssertTrue(buffer.isModified)
        XCTAssertEqual(f.workspace.keyboardFocusRequest?.paneID, f.editorPaneID)
        XCTAssertTrue(buffer.session.undo()); XCTAssertEqual(buffer.document.text, "before")
        XCTAssertTrue(buffer.session.redo()); XCTAssertEqual(Array(buffer.document.text.utf8), Array("\u{FEFF}after\r\n".utf8))
        XCTAssertEqual(assistance.lastApplication?.text, "Applied to Editor. Use Save to write the changes.")
        let revision = buffer.document.revision
        f.workspace.applyFileProposal(chatPaneID: f.chatPaneID, reviewID: review)
        XCTAssertEqual(buffer.document.revision, revision)
        XCTAssertNil(buffer.document.source)
    }

    func testNewFileActionAddsEditorButNoDraftUntilExplicitOpenAndKeepsSharedBudget() throws {
        let workspace = WorkspaceStore()
        workspace.nativeCloseIsProtected = { true }
        let services = NativeProjectServices(profileID: LocalProfileID()), projects = services.makeWindow()
        workspace.projects = projects
        let chatPaneID = try XCTUnwrap(workspace.layout.panes.first?.id)
        workspace.askForNewFile(chatPaneID: chatPaneID)
        let editorID = try XCTUnwrap(workspace.layout.panes.first(where: { $0.kind == .code })?.id)
        let editor = try XCTUnwrap(projects.editors.pane(paneID: editorID))
        XCTAssertTrue(editor.buffers.isEmpty)
        XCTAssertEqual(workspace.keyboardFocusRequest?.paneID, chatPaneID)
        let chat = try XCTUnwrap(workspace.chatStore(for: chatPaneID)), assistance = try XCTUnwrap(chat.fileAssistance)
        let lease = try XCTUnwrap(assistance.begin(scope: chat.assistanceScope, requestID: "new"))
        XCTAssertEqual(lease.context.mode, .create)
        try assistance.stage(.init(contextID: lease.context.contextID, mode: .create, text: "new text", suggestedName: "new.swift"), lease: lease, requestID: "new")
        XCTAssertTrue(assistance.publish(lease: lease, scope: chat.assistanceScope, messageID: UUID()))
        let review = try XCTUnwrap(assistance.reviewPresentation?.id)
        workspace.applyFileProposal(chatPaneID: chatPaneID, reviewID: review)
        XCTAssertEqual(editor.buffers.count, 1)
        XCTAssertEqual(editor.selectedBuffer?.document.text, "new text")
        XCTAssertEqual(editor.selectedBuffer?.displayName, "new.swift")
        XCTAssertNil(editor.selectedBuffer?.document.source)
        XCTAssertEqual(assistance.lastApplication?.text, "Draft opened in Editor. Choose Create File to save it.")
    }

    func testNewFileWithNoEditorAndFullLayoutExplainsHowToProceed() throws {
        let workspace = WorkspaceStore()
        workspace.projects = NativeProjectServices(profileID: LocalProfileID()).makeWindow()
        workspace.nativeCloseIsProtected = { true }
        let chatPaneID = try XCTUnwrap(workspace.layout.panes.first?.id)
        for _ in 1..<WorkspaceLayout.maximumPaneCount { workspace.add(.chat) }
        workspace.askForNewFile(chatPaneID: chatPaneID)
        XCTAssertEqual(workspace.layout.panes.count, WorkspaceLayout.maximumPaneCount)
        XCTAssertFalse(workspace.layout.panes.contains { $0.kind == .code })
        XCTAssertEqual(workspace.errorMessage, "Close a pane, then choose Ask for a New File to open an editor.")
    }

    func testChangedEditorProjectOwnerThreadAndLayoutRefuseApplication() throws {
        for change in ["editor", "project", "thread", "layout"] {
            let f = try Fixture()
            let buffer = try f.projects.editors.insertCopy(document: .init(baseline: EditorTextCodec.decode(Data("before".utf8))),
                displayName: "example.swift", paneID: f.editorPaneID)
            f.workspace.useFileInChat(chatPaneID: f.chatPaneID, editorPaneID: f.editorPaneID)
            let assistance = try XCTUnwrap(f.chat.fileAssistance), review = try f.propose(assistance, text: "after")
            switch change {
            case "editor": try buffer.session.replaceText("newer")
            case "project": f.workspace.projects = NativeProjectServices(profileID: LocalProfileID()).makeWindow()
            case "thread": f.chat.select(threadID: UUID())
            default: f.workspace.add(.chat)
            }
            f.workspace.applyFileProposal(chatPaneID: f.chatPaneID, reviewID: review)
            XCTAssertEqual(buffer.document.text, change == "editor" ? "newer" : "before")
        }
    }

    func testFullDraftPanePreservesProposalForExplicitCapacityRetry() throws {
        let f = try Fixture()
        let editor = try XCTUnwrap(f.projects.editors.pane(paneID: f.editorPaneID))
        f.workspace.askForNewFile(chatPaneID: f.chatPaneID, editorPaneID: f.editorPaneID)
        let assistance = try XCTUnwrap(f.chat.fileAssistance)
        let lease = try XCTUnwrap(assistance.begin(scope: f.chat.assistanceScope, requestID: "create"))
        try assistance.stage(.init(contextID: lease.context.contextID, mode: .create, text: "", suggestedName: "empty.swift"), lease: lease, requestID: "create")
        XCTAssertTrue(assistance.publish(lease: lease, scope: f.chat.assistanceScope, messageID: UUID()))
        let review = try XCTUnwrap(assistance.reviewPresentation?.id)
        for _ in 0..<EditorPaneStore.maximumBufferCount { _ = try editor.createUntitledDraft() }
        f.workspace.applyFileProposal(chatPaneID: f.chatPaneID, reviewID: review)
        XCTAssertEqual(assistance.reviewPresentation?.id, review)
        XCTAssertEqual(editor.buffers.count, EditorPaneStore.maximumBufferCount)
        XCTAssertNotNil(f.workspace.errorMessage)
    }

    func testNoOpIsConsumedWithoutChangingRevision() throws {
        let f = try Fixture()
        let buffer = try f.projects.editors.insertCopy(document: .init(baseline: EditorTextCodec.decode(Data("same".utf8))),
            displayName: "example.swift", paneID: f.editorPaneID)
        f.workspace.useFileInChat(chatPaneID: f.chatPaneID, editorPaneID: f.editorPaneID)
        let assistance = try XCTUnwrap(f.chat.fileAssistance), review = try f.propose(assistance, text: "same")
        f.workspace.applyFileProposal(chatPaneID: f.chatPaneID, reviewID: review)
        XCTAssertEqual(buffer.document.revision, 1)
        XCTAssertFalse(buffer.isModified)
        XCTAssertEqual(assistance.lastApplication?.text, "The editor already has this text. No changes were needed.")
        XCTAssertNil(assistance.reviewPresentation)
    }

    @MainActor private struct Fixture {
        let workspace: WorkspaceStore
        let projects: ProjectWindowStore
        let chat: NativeChatPaneStore
        let chatPaneID: UUID
        let editorPaneID: UUID
        init() throws {
            workspace = WorkspaceStore()
            projects = NativeProjectServices(profileID: LocalProfileID()).makeWindow()
            workspace.projects = projects; workspace.nativeCloseIsProtected = { true }
            workspace.requestPreset(.chatCode)
            chatPaneID = try XCTUnwrap(workspace.layout.panes.first(where: { $0.kind == .chat })?.id)
            editorPaneID = try XCTUnwrap(workspace.layout.panes.first(where: { $0.kind == .code })?.id)
            chat = try XCTUnwrap(workspace.chatStore(for: chatPaneID))
        }
        func propose(_ assistance: NativeFileAssistanceStore, text: String) throws -> UUID {
            let lease = try XCTUnwrap(assistance.begin(scope: chat.assistanceScope, requestID: "replacement"))
            try assistance.stage(.init(contextID: lease.context.contextID, mode: .replace, text: text), lease: lease, requestID: "replacement")
            XCTAssertTrue(assistance.publish(lease: lease, scope: chat.assistanceScope, messageID: UUID()))
            return try XCTUnwrap(assistance.reviewPresentation?.id)
        }
    }
}

private actor AssistanceWorkflowProfile: NativeDeviceProfileProviding {
    let owner: LocalProfileID
    private var sequence: UInt64 = 0
    init(_ owner: LocalProfileID) { self.owner = owner }
    func bootstrap() -> LocalProfileID { owner }
    func mintChatMutationID(for ownerID: LocalProfileID) throws -> NativeChatMutationID {
        guard ownerID == owner else { throw NativeDeviceProfileError.ownerConflict }
        sequence += 1
        return try NativeChatMutationID(sequence: sequence)
    }
}

private actor AssistanceWorkflowRuntime: LegacyPreparedTestRuntime {
    nonisolated func events(for request: NativeRuntimeGenerateRequest) -> AsyncThrowingStream<NativeRuntimeEvent, Error> {
        AsyncThrowingStream { continuation in
            do {
                guard let context = request.fileAssistance else { throw NativeRuntimeError.malformedResponse }
                continuation.yield(.accepted)
                continuation.yield(.fileProposal(text: "", finishReason: "tool-calls", usage: nil,
                    proposal: try .init(contextID: context.contextID, mode: context.mode, text: "generated",
                        suggestedName: context.mode == .create ? "generated.swift" : nil)))
                continuation.finish()
            } catch { continuation.finish(throwing: error) }
        }
    }
    func cancel(requestID: String) {}
}
