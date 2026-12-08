import Foundation
import FusionCore
import Observation
import XCTest
@testable import FusionMac

@MainActor
final class NativeAgentEditorMutationLeaseTests: XCTestCase {
    func testChatCommandLeaseKeepsCleanSourceOpenInAnotherWindow() async throws {
        let harness = RecoveryHarness()
        let owner = harness.services.makeWindow(), other = harness.services.makeWindow()
        try await harness.open(owner)
        try await harness.open(other)
        let selected = try XCTUnwrap(owner.selection)
        let (pane, buffer) = try commandTab(in: other, selected: selected)
        XCTAssertTrue(try harness.services.agentCommandTabBlockers(selection: selected, scope: .fullAccess).isEmpty)
        let lease = try harness.services.acquireChatAgentCommand(selection: selected, scope: .fullAccess)
        XCTAssertTrue(owner.agentMutationHold)
        XCTAssertTrue(other.agentMutationHold)
        XCTAssertTrue(pane.selectedBuffer === buffer)
        XCTAssertFalse(buffer.session.isClosed)
        lease.release()
        XCTAssertTrue(pane.selectedBuffer === buffer)
        XCTAssertEqual(buffer.document.text, "Saved source")
        await owner.close()
        await other.close()
    }

    func testChatCommandLeaseFindsOnlyUnsavedSourceForItsWriteScope() async throws {
        let harness = RecoveryHarness()
        let owner = harness.services.makeWindow(), other = harness.services.makeWindow()
        try await harness.open(owner)
        try await harness.open(other)
        let selected = try XCTUnwrap(owner.selection)
        let (pane, buffer) = try commandTab(in: other, selected: selected)
        try buffer.session.replaceText("Original unsaved bytes")
        let expected = NativeAgentCommandTabBlocker(windowID: other.windowID, paneID: pane.paneID,
            bufferID: buffer.id, sourceGeneration: buffer.sourceGeneration, revision: buffer.document.revision)
        XCTAssertEqual(try harness.services.agentCommandTabBlockers(selection: selected, scope: .fullAccess), [expected])
        XCTAssertTrue(try harness.services.agentCommandTabBlockers(selection: selected, scope: .readOnly).isEmpty)
        XCTAssertThrowsError(try harness.services.acquireChatAgentCommand(selection: selected, scope: .fullAccess))
        let readOnlyLease = try harness.services.acquireChatAgentCommand(selection: selected, scope: .readOnly)
        readOnlyLease.release()
        XCTAssertFalse(buffer.session.isClosed)
        XCTAssertEqual(buffer.document.text, "Original unsaved bytes")
        await owner.close()
        await other.close()
    }

    func testClosingCommandBlockersKeepsExactDraftBeforeTabCloses() async throws {
        let harness = RecoveryHarness()
        let owner = harness.services.makeWindow(), editorWindow = harness.services.makeWindow()
        try await harness.open(owner)
        try await harness.open(editorWindow)
        let ownerSelection = try XCTUnwrap(owner.selection)
        let editorSelection = try XCTUnwrap(editorWindow.selection)
        let layout = WorkspaceLayout(preset: .chatCode)
        let codePane = try XCTUnwrap(layout.panes.first(where: { $0.kind == .code })?.id)
        let scene = try WorkspaceScenePresentation(sceneID: UUID(), revision: 1, layout: layout,
            chatSelections: layout.panes.filter { $0.kind == .chat }.map { .init(paneID: $0.id, threadID: nil) })
        let document = try WorkspacePresentationDocument(profileID: ownerSelection.profileID, revision: 1,
            preferredSceneID: scene.sceneID, scenes: [scene])
        let storage = WorkspacePresentationMemoryStorage(document)
        let presentation = WorkspacePresentationCoordinator(ownerID: ownerSelection.profileID, storage: storage)
        await presentation.load()
        let workspace = WorkspaceStore(presentationSession: presentation.claim(sceneID: scene.sceneID))
        workspace.projects = editorWindow
        let chats = NativeChatLibraryService(ownerID: ownerSelection.profileID,
            profile: ChatCleanupTestProfile(ownerSelection.profileID), storage: NativeChatThreadMemoryStorage())
        await chats.load()
        workspace.bindChatLibrary(chats)
        let (pane, dirty) = try commandTab(in: editorWindow, selected: editorSelection, paneID: codePane)
        let clean = try pane.insert(EditorDocument(baseline: EditorTextCodec.decode(Data("Other tab".utf8))), displayName: "Other")
        try dirty.session.replaceText("Keep these edits e\u{301}\n")
        let expectedBytes = dirty.document.bytesForExportedCopy()
        let blockers = try harness.services.agentCommandTabBlockers(selection: ownerSelection, scope: .fullAccess)
        XCTAssertEqual(blockers.map(\.bufferID), [dirty.id])
        try await harness.services.closeAgentCommandTabs(selection: ownerSelection, scope: .fullAccess,
            expected: blockers, isCurrent: { true })
        let persisted = await storage.load()
        let draft = try XCTUnwrap(persisted?.scenes.first(where: { $0.sceneID == scene.sceneID })?.retainedEditorDrafts.first)
        XCTAssertEqual(draft.bytes, expectedBytes)
        XCTAssertTrue(dirty.session.isClosed)
        XCTAssertFalse(clean.session.isClosed)
        XCTAssertTrue(workspace.hasKeptEditorDrafts)
        let lease = try harness.services.acquireChatAgentCommand(selection: ownerSelection, scope: .fullAccess)
        lease.release()
        await owner.close()
        await editorWindow.close()
    }

    private func commandTab(in window: ProjectWindowStore, selected: ProjectSelectionContext, paneID: UUID = UUID())
        throws -> (EditorPaneStore, EditorBufferStore) {
        let pane = try window.editors.ensurePane(paneID: paneID)
        let source = try EditorSourceBinding(profileID: selected.profileID, windowID: window.windowID, paneID: paneID,
            grantID: selected.grantID, grantRevision: selected.grantRevision, authorityEpoch: UUID(), rootIdentity: selected.rootIdentity,
            relativePath: ProjectRelativePath(components: [ProjectRawName(bytes: Data("source.swift".utf8))]),
            fileIdentity: ProjectFileIdentity(bytes: Data([111])))
        let document = try EditorDocument(source: source, baseline: EditorTextCodec.decode(Data("Saved source".utf8)))
        return (pane, try pane.insert(document, displayName: "source.swift"))
    }

    private func review() async throws -> (URL, NativeAgentWorkspaceHost, NativeAgentMutationReview) {
        let url = URL(fileURLWithPath: "/private/tmp", isDirectory: true).appendingPathComponent("FusionMutationLease-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
        let host = try NativeAgentWorkspaceHost(rootURL: url, allowsEditing: true)
        let review = try await host.prepareMutation(.init(callID: UUID().uuidString.lowercased(), grantID: host.grantID,
            toolName: "createFile", arguments: .init(path: "target.swift", text: "complete file")))
        return (url, host, review)
    }

    func testLeaseHoldsAllWindowsAndNewWindowsUntilSettlement() async throws {
        let h = RecoveryHarness(), owner = h.services.makeWindow(), other = h.services.makeWindow()
        try await h.open(owner)
        let (url, host, review) = try await review()
        defer { try? FileManager.default.removeItem(at: url) }
        let selected = try XCTUnwrap(owner.selection)
        let lease = try h.services.acquireAgentMutation(selection: selected, review: review)
        XCTAssertTrue(owner.agentMutationHold); XCTAssertTrue(other.agentMutationHold)
        XCTAssertNil(owner.chooseFolder()); XCTAssertNil(other.chooseFolder())
        XCTAssertFalse(owner.canPrepareForQuit)
        XCTAssertNil(h.services.requestProfileRecovery(from: owner.windowID))
        XCTAssertThrowsError(try h.services.acquireAgentMutation(selection: selected, review: review))
        let fresh = h.services.makeWindow()
        XCTAssertTrue(fresh.agentMutationHold); XCTAssertTrue(fresh.editors.isEditingSuspended)
        lease.release(); lease.release()
        for window in [owner, other, fresh] {
            XCTAssertFalse(window.agentMutationHold); XCTAssertFalse(window.editors.isEditingSuspended)
            XCTAssertTrue(window.canChooseFolder)
        }
        await host.revoke()
        await owner.close(); await other.close(); await fresh.close()
    }

    func testOpenPathWithOldIdentityInAnotherWindowRejectsCreate() async throws {
        let h = RecoveryHarness(), owner = h.services.makeWindow(), other = h.services.makeWindow()
        try await h.open(owner); try await h.open(other)
        let selected = try XCTUnwrap(owner.selection), paneID = UUID()
        let pane = try other.editors.ensurePane(paneID: paneID)
        let source = try EditorSourceBinding(profileID: selected.profileID, windowID: other.windowID, paneID: paneID,
            grantID: selected.grantID, grantRevision: selected.grantRevision, authorityEpoch: UUID(), rootIdentity: selected.rootIdentity,
            relativePath: ProjectRelativePath(components: [ProjectRawName(bytes: Data("TARGET.swift".utf8))]),
            fileIdentity: ProjectFileIdentity(bytes: Data([99])))
        let buffer = try pane.insert(EditorDocument(source: source, baseline: EditorTextCodec.decode(Data("old disk text".utf8))), displayName: "TARGET.swift")
        try buffer.session.replaceText("unsaved user changes")
        let (url, host, review) = try await review()
        defer { try? FileManager.default.removeItem(at: url) }
        XCTAssertNil(review.sourceIdentity) // File was deleted/replaced outside the editor.
        XCTAssertThrowsError(try h.services.acquireAgentMutation(selection: selected, review: review))
        XCTAssertEqual(buffer.document.text, "unsaved user changes")
        XCTAssertTrue(buffer.isModified)
        XCTAssertFalse(owner.agentMutationHold)
        await host.revoke()
        await owner.close(); await other.close()
    }

    func testOpenMoveDestinationWithStaleIdentityBlocksCommitAdmission() async throws {
        let h = RecoveryHarness(), owner = h.services.makeWindow(), other = h.services.makeWindow()
        try await h.open(owner); try await h.open(other)
        let selected = try XCTUnwrap(owner.selection), paneID = UUID()
        let pane = try other.editors.ensurePane(paneID: paneID)
        let source = try EditorSourceBinding(profileID: selected.profileID, windowID: other.windowID, paneID: paneID,
            grantID: selected.grantID, grantRevision: selected.grantRevision, authorityEpoch: UUID(), rootIdentity: selected.rootIdentity,
            relativePath: ProjectRelativePath(components: [ProjectRawName(bytes: Data("DESTINATION.swift".utf8))]),
            fileIdentity: ProjectFileIdentity(bytes: Data([101])))
        let buffer = try pane.insert(EditorDocument(source: source, baseline: EditorTextCodec.decode(Data("old destination".utf8))), displayName: "DESTINATION.swift")
        try buffer.session.replaceText("unsaved destination")
        let url = URL(fileURLWithPath: "/private/tmp/FusionMoveLease-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: url) }
        try Data("source file".utf8).write(to: url.appendingPathComponent("source.swift"))
        let host = try NativeAgentWorkspaceHost(rootURL: url, allowsEditing: true)
        let review = try await host.prepareMutation(.init(callID: UUID().uuidString.lowercased(), grantID: host.grantID,
            toolName: "movePath", arguments: .init(path: "source.swift", destination: "destination.swift")))
        XCTAssertThrowsError(try h.services.acquireAgentMutation(selection: selected, review: review))
        XCTAssertEqual(buffer.document.text, "unsaved destination")
        XCTAssertTrue(buffer.isModified)
        XCTAssertFalse(owner.agentMutationHold)
        XCTAssertTrue(FileManager.default.fileExists(atPath: url.appendingPathComponent("source.swift").path))
        await host.revoke()
        await owner.close(); await other.close()
    }
    func testCleanSourceInAnotherWindowRequiresCloseAndExplicitCommandAcquisition() async throws {
        let h = RecoveryHarness(), owner = h.services.makeWindow(), other = h.services.makeWindow()
        try await h.open(owner); try await h.open(other)
        let selected = try XCTUnwrap(owner.selection), paneID = UUID()
        let pane = try other.editors.ensurePane(paneID: paneID)
        let source = try EditorSourceBinding(profileID: selected.profileID, windowID: other.windowID, paneID: paneID,
            grantID: selected.grantID, grantRevision: selected.grantRevision, authorityEpoch: UUID(), rootIdentity: selected.rootIdentity,
            relativePath: ProjectRelativePath(components: [ProjectRawName(bytes: Data("clean.swift".utf8))]),
            fileIdentity: ProjectFileIdentity(bytes: Data([106])))
        let buffer = try pane.insert(EditorDocument(source: source, baseline: EditorTextCodec.decode(Data("saved text".utf8))), displayName: "clean.swift")
        XCTAssertFalse(buffer.isModified)
        XCTAssertThrowsError(try h.services.acquireAgentCommand(selection: selected)) { error in
            guard let refusal = error as? NativeAgentEditorMutationError, case .openCommandFiles = refusal else {
                return XCTFail("Expected open-source refusal, got \(error)")
            }
        }
        XCTAssertTrue(pane.selectedBuffer === buffer)
        XCTAssertEqual(buffer.document.text, "saved text")
        XCTAssertFalse(buffer.session.isClosed)
        for window in [owner, other] {
            XCTAssertFalse(window.agentMutationHold)
            XCTAssertFalse(window.editors.isEditingSuspended)
        }

        XCTAssertEqual(try pane.requestClose(buffer.id), .closed)
        XCTAssertTrue(buffer.session.isClosed)
        XCTAssertTrue(pane.buffers.isEmpty)
        for window in [owner, other] {
            XCTAssertFalse(window.agentMutationHold, "Closing a tab must not acquire command access")
            XCTAssertFalse(window.editors.isEditingSuspended)
            XCTAssertTrue(window.canPrepareForQuit)
        }

        let lease = try h.services.acquireAgentCommand(selection: selected)
        for window in [owner, other] {
            XCTAssertTrue(window.agentMutationHold)
            XCTAssertTrue(window.editors.isEditingSuspended)
        }
        lease.release()
        await owner.close(); await other.close()
    }

    func testCommandLeaseHoldsAllWindowsAndRejectsOpenSourceBuffers() async throws {
        let h = RecoveryHarness(), owner = h.services.makeWindow(), other = h.services.makeWindow()
        try await h.open(owner); try await h.open(other)
        let selected = try XCTUnwrap(owner.selection)
        let lease = try h.services.acquireAgentCommand(selection: selected)
        XCTAssertTrue(owner.agentMutationHold); XCTAssertTrue(other.agentMutationHold)
        XCTAssertFalse(owner.canPrepareForQuit)
        let fresh = h.services.makeWindow()
        XCTAssertTrue(fresh.agentMutationHold)
        lease.release()
        XCTAssertFalse(fresh.agentMutationHold)
        let paneID = UUID(), pane = try other.editors.ensurePane(paneID: paneID)
        let source = try EditorSourceBinding(profileID: selected.profileID, windowID: other.windowID, paneID: paneID,
            grantID: selected.grantID, grantRevision: selected.grantRevision, authorityEpoch: UUID(), rootIdentity: selected.rootIdentity,
            relativePath: ProjectRelativePath(components: [ProjectRawName(bytes: Data("open.swift".utf8))]),
            fileIdentity: ProjectFileIdentity(bytes: Data([105])))
        let buffer = try pane.insert(EditorDocument(source: source, baseline: EditorTextCodec.decode(Data("original".utf8))), displayName: "open.swift")
        try buffer.session.replaceText("unsaved work")
        XCTAssertThrowsError(try h.services.acquireAgentCommand(selection: selected))
        XCTAssertEqual(buffer.document.text, "unsaved work")
        XCTAssertFalse(owner.agentMutationHold)
        await owner.close(); await other.close(); await fresh.close()
    }

    func testSourceInsertedDuringCommandFreezeRefusesAndReleasesAllHolds() async throws {
        let h = RecoveryHarness(), owner = h.services.makeWindow(), other = h.services.makeWindow()
        try await h.open(owner); try await h.open(other)
        let selected = try XCTUnwrap(owner.selection), paneID = UUID()
        let pane = try other.editors.ensurePane(paneID: paneID)
        let source = try EditorSourceBinding(profileID: selected.profileID, windowID: other.windowID, paneID: paneID,
            grantID: selected.grantID, grantRevision: selected.grantRevision, authorityEpoch: UUID(), rootIdentity: selected.rootIdentity,
            relativePath: ProjectRelativePath(components: [ProjectRawName(bytes: Data("late.swift".utf8))]),
            fileIdentity: ProjectFileIdentity(bytes: Data([107])))
        withObservationTracking { _ = other.agentMutationHold } onChange: {
            MainActor.assumeIsolated {
                do {
                    _ = try pane.insert(EditorDocument(source: source,
                        baseline: EditorTextCodec.decode(Data("retained late source".utf8))), displayName: "late.swift")
                } catch { XCTFail("Could not insert reentrant source: \(error)") }
            }
        }
        XCTAssertThrowsError(try h.services.acquireAgentCommand(selection: selected)) { error in
            guard let refusal = error as? NativeAgentEditorMutationError, case .openCommandFiles = refusal else {
                return XCTFail("Expected post-freeze source refusal, got \(error)")
            }
        }
        XCTAssertEqual(pane.buffers.count, 1)
        XCTAssertEqual(pane.selectedBuffer?.document.text, "retained late source")
        for window in [owner, other] {
            XCTAssertFalse(window.agentMutationHold)
            XCTAssertFalse(window.editors.isEditingSuspended)
        }
        XCTAssertFalse(try XCTUnwrap(pane.selectedBuffer).session.isEditingSuspended)
        await owner.close(); await other.close()
    }

    func testRecoveryConfirmationDuringCommandFreezeRefusesWithoutConsumingConfirmation() async throws {
        let h = RecoveryHarness(), owner = h.services.makeWindow(), other = h.services.makeWindow()
        try await h.open(owner); try await h.open(other)
        let selected = try XCTUnwrap(owner.selection), confirmationID = UUID()
        withObservationTracking { _ = other.agentMutationHold } onChange: {
            MainActor.assumeIsolated {
                XCTAssertTrue(other.holdProfileRecoveryConfirmation(confirmationID))
            }
        }
        XCTAssertThrowsError(try h.services.acquireAgentCommand(selection: selected)) { error in
            guard let refusal = error as? NativeAgentEditorMutationError, case .busy = refusal else {
                return XCTFail("Expected post-freeze confirmation refusal, got \(error)")
            }
        }
        XCTAssertTrue(other.ownsProfileRecoveryConfirmation(confirmationID))
        for window in [owner, other] {
            XCTAssertFalse(window.agentMutationHold)
            XCTAssertFalse(window.editors.isEditingSuspended)
            XCTAssertFalse(window.canContinueHeldAgentCommand)
        }
        other.releaseProfileRecoveryConfirmation(confirmationID)
        let lease = try h.services.acquireAgentCommand(selection: selected)
        XCTAssertTrue(owner.canContinueHeldAgentCommand)
        XCTAssertTrue(other.canContinueHeldAgentCommand)
        lease.release()
        await owner.close(); await other.close()
    }

}
