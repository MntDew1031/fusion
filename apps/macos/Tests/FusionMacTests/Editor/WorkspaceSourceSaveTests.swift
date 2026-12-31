import AppKit
import Foundation
import FusionCore
import Observation
import XCTest
@testable import FusionMac

@MainActor
final class WorkspaceSourceSaveTests: XCTestCase {
    func testSaveCommandTargetsFocusedSourceAndNeverAnotherPane() async throws {
        let (workspace, f) = try await makeWorkspace()
        defer { f.files.remove() }
        try f.buffer.session.replaceText("B")
        XCTAssertTrue(workspace.canSaveFocusedSource)
        let otherID = try XCTUnwrap(workspace.layout.panes.first(where: { $0.kind == .chat })?.id)
        workspace.focus(otherID)
        XCTAssertFalse(workspace.canSaveFocusedSource)
        workspace.saveFocusedSource()
        XCTAssertEqual(f.picker.calls, 0)
        workspace.focus(f.paneID)
        workspace.saveFocusedSource(); await f.controller.drain()
        XCTAssertEqual(f.controller.state, .saved)
        XCTAssertEqual(try Data(contentsOf: f.files.source), Data("B".utf8))
        _ = await workspace.finishNativeClose()?.value
    }

    func testOpeningDiskVersionAfterConflictKeepsTheDraftInItsOwnTab() async throws {
        let (workspace, f) = try await makeWorkspace()
        defer { f.files.remove() }
        let pane = try XCTUnwrap(f.owner.editors.pane(paneID: f.paneID))
        try f.buffer.session.replaceText("Unsaved garden notes")
        try Data("Garden notes from disk".utf8).write(to: f.files.source, options: .atomic)
        workspace.saveFocusedSource()
        await f.controller.drain()
        XCTAssertEqual(f.controller.state, .conflict)
        workspace.openDiskVersion(of: f.buffer, paneID: f.paneID)
        let deadline = ContinuousClock.now + .seconds(3)
        while pane.selectedBuffer === f.buffer && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertEqual(pane.selectedBuffer?.document.text, "Garden notes from disk")
        XCTAssertFalse(pane.selectedBuffer === f.buffer)
        XCTAssertTrue(pane.buffers.contains { $0 === f.buffer })
        XCTAssertEqual(f.buffer.document.text, "Unsaved garden notes")
        XCTAssertTrue(f.buffer.isModified)
        XCTAssertEqual(try Data(contentsOf: f.files.source), Data("Garden notes from disk".utf8))
        _ = await workspace.finishNativeClose()?.value
    }

    func testTabAndPaneLossJoinSaveBeforeShowingDiscardOrDisposing() async throws {
        for closePane in [false, true] {
            let gate = SourceSaveApprovedSelectionGate()
            let (workspace, f) = try await makeWorkspace(accessMode: .gated(gate))
            try f.buffer.session.replaceText("B")
            workspace.saveFocusedSource(); await gate.waitUntilEntered()
            if closePane { workspace.requestClose(f.paneID) }
            else { workspace.requestTabClose(paneID: f.paneID, bufferID: f.buffer.id) }
            XCTAssertFalse(f.buffer.session.isClosed)
            XCTAssertNil(workspace.pendingChange)
            await gate.release()
            await workspace.waitForSourceSaveLossDrain()
            XCTAssertFalse(f.controller.isBusy)
            XCTAssertEqual(f.budget.snapshot().count(.activeSourceSave), 0)
            XCTAssertNotNil(workspace.pendingChange)
            XCTAssertFalse(f.buffer.session.isClosed)
            workspace.confirmPendingChange()
            XCTAssertTrue(f.buffer.session.isClosed)
            XCTAssertEqual(try Data(contentsOf: f.files.source), Data("A".utf8))
            _ = await workspace.finishNativeClose()?.value
            f.files.remove()
        }
    }

    func testClosingSiblingTabOrOtherPaneDoesNotCancelOriginalSave() async throws {
        let gate = SourceSaveApprovedSelectionGate()
        let (workspace, f) = try await makeWorkspace(accessMode: .gated(gate))
        defer { f.files.remove() }
        try f.buffer.session.replaceText("B")
        workspace.saveFocusedSource(); await gate.waitUntilEntered()
        let pane = try XCTUnwrap(f.owner.editors.pane(paneID: f.paneID))
        let sibling = try pane.createUntitledDraft()
        workspace.requestTabClose(paneID: f.paneID, bufferID: sibling.id)
        await workspace.waitForSourceSaveLossDrain()
        XCTAssertTrue(sibling.session.isClosed)
        XCTAssertTrue(f.controller.isBusy)
        let chatID = try XCTUnwrap(workspace.layout.panes.first(where: { $0.kind == .chat })?.id)
        workspace.requestClose(chatID)
        XCTAssertTrue(f.controller.isBusy)
        f.controller.cancel(); await gate.release(); await f.controller.drain()
        XCTAssertFalse(f.buffer.session.isClosed)
        XCTAssertTrue(f.buffer.isModified)
        _ = await workspace.finishNativeClose()?.value
    }

    func testActualWindowCloseRetainsEditorUntilControllerDrain() async throws {
        let gate = SourceSaveApprovedSelectionGate()
        let (workspace, f) = try await makeWorkspace(accessMode: .gated(gate))
        defer { f.files.remove() }
        try f.buffer.session.replaceText("B")
        workspace.saveFocusedSource(); await gate.waitUntilEntered()
        let closed = workspace.finishNativeClose()
        XCTAssertFalse(f.buffer.session.isClosed)
        await gate.release()
        _ = await closed?.value
        XCTAssertTrue(f.buffer.session.isClosed)
        XCTAssertFalse(f.controller.isBusy)
        XCTAssertEqual(f.budget.snapshot().count(.activeSourceSave), 0)
        XCTAssertEqual(f.budget.snapshot().count(.retainedSourceSaveByte), 0)
    }

    func testActualWindowCloseAfterExchangeDisposesReconciledEditorAfterDrain() async throws {
        let holder = SourceSaveWorkspaceCloseHolder()
        let (workspace, f) = try await makeWorkspace(finalizationCheckpoint: { boundary in
            if boundary == .beforePendingPublication {
                DispatchQueue.main.sync { holder.closeTask = holder.workspace?.finishNativeClose() }
            }
        })
        holder.workspace = workspace
        defer { f.files.remove() }
        try f.buffer.session.replaceText("B")
        workspace.saveFocusedSource(); await f.controller.drain()
        _ = await holder.closeTask?.value
        XCTAssertEqual(f.controller.state, .saved)
        XCTAssertTrue(f.buffer.session.isClosed)
        XCTAssertEqual(try Data(contentsOf: f.files.source), Data("B".utf8))
        XCTAssertEqual(f.budget.snapshot().count(.activeSourceSave), 0)
        XCTAssertEqual(f.budget.snapshot().count(.retainedSourceSaveByte), 0)
    }

    func testActualWindowCloseDoesNotAbsorbNewerEditsDuringVerifiedDrain() async throws {
        let holder = SourceSaveWorkspaceCloseHolder()
        let (workspace, f) = try await makeWorkspace(finalizationCheckpoint: { boundary in
            if boundary == .beforePendingPublication {
                try DispatchQueue.main.sync {
                    holder.closeTask = holder.workspace?.finishNativeClose()
                    try holder.buffer?.session.replaceText("newer")
                }
            }
        })
        holder.workspace = workspace; holder.buffer = f.buffer
        defer { f.files.remove() }
        try f.buffer.session.replaceText("B")
        workspace.saveFocusedSource(); await f.controller.drain()
        _ = await holder.closeTask?.value
        XCTAssertEqual(f.controller.state, .saved)
        XCTAssertFalse(f.buffer.session.isClosed)
        XCTAssertEqual(f.buffer.document.text, "newer")
        XCTAssertTrue(f.buffer.isModified)
        XCTAssertEqual(try Data(contentsOf: f.files.source), Data("B".utf8))
        XCTAssertEqual(f.budget.snapshot().count(.activeSourceSave), 0)
    }

    func testQuitAndProfileRecoveryDrainSaveWithoutDiscardingDraft() async throws {
        for profile in [false, true] {
            let gate = SourceSaveApprovedSelectionGate()
            let (workspace, f) = try await makeWorkspace(accessMode: .gated(gate))
            try f.buffer.session.replaceText("B")
            workspace.saveFocusedSource(); await gate.waitUntilEntered()
            if profile {
                let id = UUID(); f.owner.beginProfileRecovery(recoveryID: id)
                let drain = Task { await f.owner.drainProfileRecovery(recoveryID: id) }
                await gate.release()
                _ = await drain.value
            } else {
                let quit = try XCTUnwrap(workspace.prepareForNativeQuit())
                XCTAssertTrue(quit.freeze())
                let drain = Task { await quit.drain() }
                await gate.release()
                let drained = await drain.value; XCTAssertTrue(drained)
                quit.cancel()
            }
            XCTAssertFalse(f.buffer.session.isClosed)
            XCTAssertEqual(f.buffer.document.text, "B")
            XCTAssertTrue(f.buffer.isModified)
            XCTAssertEqual(f.buffer.sourceStatus, .detachedSnapshot)
            XCTAssertFalse(f.controller.isBusy)
            XCTAssertEqual(f.budget.snapshot().count(.activeSourceSave), 0)
            _ = await workspace.finishNativeClose()?.value
            f.files.remove()
        }
    }

    func testUncertaintyReviewReturnsToExactOriginalBufferAfterFocusMoves() async throws {
        let (workspace, f) = try await makeWorkspace(finalizationCheckpoint: { boundary in
            if boundary == .beforePendingPublication { throw ProjectFileWritePostCommitFailure.verifiedRecoveryRetained }
        })
        defer { f.files.remove() }
        try f.buffer.session.replaceText("B")
        workspace.saveFocusedSource(); await f.controller.drain()
        let pane = try XCTUnwrap(f.owner.editors.pane(paneID: f.paneID))
        let other = try pane.createUntitledDraft()
        XCTAssertEqual(pane.selectedBufferID, other.id)
        workspace.focus(try XCTUnwrap(workspace.layout.panes.first(where: { $0.kind == .chat })?.id))
        XCTAssertTrue(f.controller.needsReview)
        workspace.showSourceSaveReview()
        XCTAssertEqual(workspace.layout.focusedPaneID, f.paneID)
        XCTAssertEqual(pane.selectedBufferID, f.buffer.id)
        let oldBaseline = f.buffer.document.baseline.bytes
        workspace.requestTabClose(paneID: f.paneID, bufferID: f.buffer.id)
        XCTAssertNil(workspace.pendingChange)
        XCTAssertFalse(workspace.requestNativeWindowClose(retry: {}))
        XCTAssertNil(workspace.pendingChange)
        XCTAssertFalse(f.buffer.session.isClosed)
        f.controller.acknowledgeReview()
        XCTAssertFalse(f.controller.needsReview)
        XCTAssertEqual(f.buffer.document.baseline.bytes, oldBaseline)
        XCTAssertTrue(f.buffer.isModified)
        _ = await workspace.finishNativeClose()?.value
    }

    func testClosingOneSavingWindowDoesNotDisposeOrRetargetAnotherWindow() async throws {
        let gate = SourceSaveApprovedSelectionGate()
        let (first, one) = try await makeWorkspace(accessMode: .gated(gate))
        let (second, two) = try await makeWorkspace()
        defer { one.files.remove(); two.files.remove() }
        try one.buffer.session.replaceText("first")
        first.saveFocusedSource(); await gate.waitUntilEntered()
        try two.buffer.session.replaceText("second")
        let close = first.finishNativeClose()
        await gate.release()
        _ = await close?.value
        XCTAssertTrue(one.buffer.session.isClosed)
        XCTAssertFalse(two.buffer.session.isClosed)
        XCTAssertEqual(two.buffer.document.text, "second")
        XCTAssertTrue(second.canSaveFocusedSource)
        second.saveFocusedSource(); await two.controller.drain()
        XCTAssertEqual(two.controller.state, .saved)
        XCTAssertEqual(try Data(contentsOf: two.files.source), Data("second".utf8))
        XCTAssertEqual(try Data(contentsOf: one.files.source), Data("A".utf8))
        _ = await second.finishNativeClose()?.value
    }

    func testNativeWindowAttachmentBeforeProjectCompositionStillEnablesPicker() async throws {
        let f = try await NativeSourceSaveUIFixture()
        defer { f.files.remove() }
        let picker = ProjectSourceSaveFolderPicker()
        let services = try NativeProjectServices(profileID: XCTUnwrap(f.owner.selection?.profileID), budget: f.budget,
            access: f.service, contentAccess: f.service, writeAccess: f.service,
            sourceSaveRuntime: ProjectSourceSaveRuntime(appRoot: sourceSaveTestPrivateURL(f.files.appRoot), budget: f.budget),
            savePickerFactory: { picker })
        let workspace = WorkspaceStore()
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 800, height: 600),
            styleMask: [.titled], backing: .buffered, defer: true)
        XCTAssertFalse(picker.isAvailable)
        workspace.attachSourceSaveWindow(window)
        workspace.projects = services.makeWindow()
        XCTAssertTrue(picker.isAvailable)
        _ = await workspace.finishNativeClose()?.value
        _ = await f.owner.close()
    }

    private func makeWorkspace(
        accessMode: SourceSaveAccessMode = .approved,
        finalizationCheckpoint: (@Sendable (ProjectFileWriteFinalizationBoundary) throws -> Void)? = nil
    ) async throws -> (WorkspaceStore, NativeSourceSaveUIFixture) {
        let workspace = WorkspaceStore()
        workspace.add(.code)
        let paneID = try XCTUnwrap(workspace.layout.panes.first(where: { $0.kind == .code })?.id)
        let f = try await NativeSourceSaveUIFixture(
            paneID: paneID, accessMode: accessMode,
            finalizationCheckpoint: finalizationCheckpoint)
        workspace.nativeCloseIsProtected = { true }
        workspace.nativeCompositionIsClear = { true }
        workspace.projects = f.owner
        workspace.focus(paneID)
        return (workspace, f)
    }
}

@MainActor
private final class SourceSaveWorkspaceCloseHolder {
    weak var workspace: WorkspaceStore?
    weak var buffer: EditorBufferStore?
    var closeTask: Task<ProjectProfileDrainOutcome, Never>?
}
