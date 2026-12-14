import Foundation
import FusionCore
import XCTest
@testable import FusionMac

@MainActor
final class WorkspaceDocumentSaveCommandTests: XCTestCase {
    func testCreateCommandUsesExactFocusedDraftAndLeavesOtherPaneUntouched() async throws {
        let workspace = makeWorkspace()
        let first = try addDraft(workspace, text: "first")
        workspace.add(.code)
        let second = try addDraft(workspace, text: "second")
        XCTAssertEqual(workspace.focusedDocumentSaveTitle, "Create File…")
        XCTAssertTrue(workspace.canSaveFocusedDocument)
        second.chooser.callback = { XCTAssertFalse(workspace.canSaveFocusedDocument) }
        workspace.saveFocusedDocument()
        await settle(second.buffer.copyExport)
        let firstCalls = await first.writer.calls, secondCalls = await second.writer.calls
        XCTAssertTrue(firstCalls.isEmpty)
        XCTAssertEqual(secondCalls, [Data("second".utf8)])
        XCTAssertEqual(second.buffer.copyExport.phase, .created("created.txt"))
        XCTAssertNil(second.buffer.document.source)
        XCTAssertEqual(second.buffer.document.baseline.bytes, Data())
        XCTAssertTrue(second.buffer.isModified)
        XCTAssertTrue(second.buffer.session.undo())
        XCTAssertEqual(second.buffer.document.text, "")
        _ = await workspace.finishNativeClose()?.value
    }

    func testCancelledCreateLeavesDirtyDraftAndNeverCallsWriter() async throws {
        let workspace = makeWorkspace(), draft = try addDraft(workspace, text: "keep me")
        draft.chooser.destination = nil
        workspace.saveFocusedDocument()
        let calls = await draft.writer.calls
        XCTAssertTrue(calls.isEmpty)
        XCTAssertEqual(draft.buffer.copyExport.phase, .idle)
        XCTAssertEqual(draft.buffer.document.text, "keep me")
        XCTAssertTrue(draft.buffer.isModified)
        XCTAssertEqual(draft.buffer.document.baseline.bytes, Data())
        _ = await workspace.finishNativeClose()?.value
    }

    func testPickerChangingSelectedBufferOrProjectOwnerCannotRetargetCreate() async throws {
        for changeOwner in [false, true] {
            let workspace = makeWorkspace(), draft = try addDraft(workspace, text: "original")
            let pane = try XCTUnwrap(workspace.projects?.editors.pane(paneID: workspace.layout.focusedPaneID))
            let other = try pane.createUntitledDraft()
            try other.session.replaceText("other")
            try pane.select(draft.buffer.id)
            draft.chooser.callback = {
                if changeOwner {
                    // Force a genuine owner change inside the native picker;
                    // UI tab-switch refusal must not replace stale-owner checks.
                    workspace.projects = nil
                } else { try! pane.select(other.id) }
            }
            workspace.saveFocusedDocument()
            let calls = await draft.writer.calls
            XCTAssertTrue(calls.isEmpty)
            XCTAssertEqual(draft.buffer.copyExport.phase, .idle)
            XCTAssertEqual(draft.buffer.document.text, "original")
            XCTAssertEqual(other.document.text, "other")
            _ = await workspace.finishNativeClose()?.value
        }
    }

    func testPickerBlocksPaneHidingAndCancellationLeavesDraftUntouched() async throws {
        let workspace = makeWorkspace(), draft = try addDraft(workspace, text: "original")
        let code = workspace.layout.focusedPaneID
        let main = try XCTUnwrap(workspace.layout.panes.first(where: { $0.kind == .chat })?.id)
        draft.chooser.callback = {
            workspace.focus(main); workspace.setPanelCollapsed(true)
            XCTAssertEqual(workspace.layout.focusedPaneID, code)
            XCTAssertTrue(workspace.isPaneVisible(code))
            draft.chooser.destination = nil
        }
        workspace.saveFocusedDocument()
        let calls = await draft.writer.calls
        XCTAssertTrue(calls.isEmpty); XCTAssertEqual(draft.buffer.copyExport.phase, .idle)
        XCTAssertEqual(draft.buffer.document.text, "original")
        _ = await workspace.finishNativeClose()?.value
    }

    func testChatFocusAndCompositionRefuseCreateAndNativeCallbackRevalidatesOwner() async throws {
        let workspace = makeWorkspace(), draft = try addDraft(workspace, text: "retain")
        let paneID = workspace.layout.focusedPaneID
        workspace.focus(try XCTUnwrap(workspace.layout.panes.first(where: { $0.kind == .chat })?.id))
        XCTAssertFalse(workspace.canSaveFocusedDocument)
        XCTAssertEqual(workspace.focusedDocumentSaveTitle, "Save")
        workspace.saveFocusedDocument()
        workspace.focus(paneID)
        workspace.nativeCompositionIsClear = { false }
        XCTAssertFalse(workspace.canSaveFocusedDocument)
        workspace.saveFocusedDocument()
        workspace.nativeCompositionIsClear = {
            workspace.projects = nil
            return true
        }
        workspace.saveFocusedDocument()
        XCTAssertEqual(draft.chooser.calls, 0)
        let calls = await draft.writer.calls
        XCTAssertTrue(calls.isEmpty)
        XCTAssertEqual(draft.buffer.document.text, "retain")
        draft.buffer.session.dispose()
        _ = await workspace.finishNativeClose()?.value
    }

    func testFocusedSourceStillUsesAcceptedSourceSaveAndDetachedCopyIsDisabled() async throws {
        let workspace = makeWorkspace()
        let paneID = workspace.layout.focusedPaneID
        let f = try await NativeSourceSaveUIFixture(paneID: paneID)
        defer { f.files.remove() }
        workspace.projects = f.owner
        try f.buffer.session.replaceText("B")
        XCTAssertEqual(workspace.focusedDocumentSaveTitle, "Save")
        XCTAssertTrue(workspace.canSaveFocusedDocument)
        workspace.saveFocusedDocument(); await f.controller.drain()
        XCTAssertEqual(f.controller.state, .saved)
        XCTAssertEqual(try Data(contentsOf: f.files.source), Data("B".utf8))
        f.buffer.detachSource(); try f.buffer.session.replaceText("copy")
        XCTAssertFalse(workspace.canSaveFocusedDocument)
        workspace.saveFocusedDocument()
        XCTAssertEqual(f.picker.calls, 0)
        _ = await workspace.finishNativeClose()?.value
    }

    func testTabCloseSaveWritesExactDraftBeforeClosingOnlyThatTab() async throws {
        let workspace = makeWorkspace(), draft = try addDraft(workspace, text: "save this draft")
        let sibling = try addDraft(workspace, text: "keep this sibling")
        let paneID = workspace.layout.focusedPaneID
        workspace.requestTabClose(paneID: paneID, bufferID: draft.buffer.id)
        workspace.savePendingChange(id: try XCTUnwrap(workspace.pendingChange?.id))
        XCTAssertFalse(draft.buffer.session.isClosed)
        await workspace.waitForUnsavedEditorSave()
        let written = await draft.writer.calls, other = await sibling.writer.calls
        XCTAssertEqual(written, [Data("save this draft".utf8)])
        XCTAssertTrue(other.isEmpty)
        XCTAssertTrue(draft.buffer.session.isClosed)
        XCTAssertFalse(sibling.buffer.session.isClosed)
        XCTAssertEqual(sibling.buffer.document.text, "keep this sibling")
        _ = await workspace.finishNativeClose()?.value
    }

    func testCloseSaveCancellationFailureAndNewerEditKeepTheDraftOpen() async throws {
        for scenario in 0..<4 {
            let workspace = makeWorkspace(), draft = try addDraft(workspace, text: "keep this edit")
            if scenario == 0 { draft.chooser.destination = nil }
            if scenario == 1 { await draft.writer.setOutcome(.uncertain) }
            if scenario == 2 { draft.chooser.callback = { try! draft.buffer.session.replaceText("newer edit") } }
            workspace.requestTabClose(paneID: workspace.layout.focusedPaneID, bufferID: draft.buffer.id)
            if scenario == 3 { try draft.buffer.session.replaceText("newer edit") }
            workspace.savePendingChange(id: try XCTUnwrap(workspace.pendingChange?.id))
            await workspace.waitForUnsavedEditorSave()
            XCTAssertFalse(draft.buffer.session.isClosed)
            XCTAssertTrue(draft.buffer.isModified)
            XCTAssertEqual(draft.buffer.document.text, scenario >= 2 ? "newer edit" : "keep this edit")
            XCTAssertNil(workspace.pendingChange)
            XCTAssertNotNil(workspace.errorMessage)
            if scenario != 1 {
                let writes = await draft.writer.calls
                XCTAssertTrue(writes.isEmpty)
            }
            XCTAssertTrue(draft.buffer.session.undo())
            _ = await workspace.finishNativeClose()?.value
        }
    }

    func testWindowCloseSaveWritesBeforeRetryAndDisposesOnlyAtNativeClose() async throws {
        let workspace = makeWorkspace(), draft = try addDraft(workspace, text: "save on window close")
        var allowed = false
        XCTAssertFalse(workspace.requestNativeWindowClose {
            allowed = workspace.requestNativeWindowClose(retry: {})
        })
        workspace.savePendingChange(id: try XCTUnwrap(workspace.pendingChange?.id))
        XCTAssertFalse(allowed)
        XCTAssertFalse(draft.buffer.session.isClosed)
        await workspace.waitForUnsavedEditorSave()
        let writes = await draft.writer.calls
        XCTAssertEqual(writes, [Data("save on window close".utf8)])
        XCTAssertTrue(allowed)
        XCTAssertFalse(draft.buffer.session.isClosed)
        _ = await workspace.finishNativeClose()?.value
        XCTAssertTrue(draft.buffer.session.isClosed)
    }

    func testQuitSaveUsesExactDraftAndCancellationLeavesUndoAvailable() async throws {
        for cancel in [false, true] {
            let workspace = makeWorkspace(), draft = try addDraft(workspace, text: "save on quit")
            if cancel { draft.chooser.destination = nil }
            let preparation = try XCTUnwrap(workspace.prepareForNativeQuit())
            let saved = await preparation.save()
            XCTAssertEqual(saved, !cancel)
            XCTAssertFalse(draft.buffer.session.isClosed)
            XCTAssertTrue(preparation.isCurrent())
            if cancel {
                preparation.cancel()
                XCTAssertTrue(draft.buffer.session.undo())
            } else {
                XCTAssertTrue(preparation.freeze())
                XCTAssertTrue(preparation.isCurrent())
                let drained = await preparation.drain()
                XCTAssertTrue(drained)
                preparation.finish()
            }
            _ = await workspace.finishNativeClose()?.value
        }
    }

    func test77BUpdateReviewListsTheEditedFileAndSavesToItsProject() async throws {
        let workspace = makeWorkspace(), paneID = workspace.layout.focusedPaneID
        let fixture = try await NativeSourceSaveUIFixture(paneID: paneID)
        defer { fixture.files.remove() }
        workspace.projects = fixture.owner
        let chatID = try XCTUnwrap(workspace.layout.panes.first(where: { $0.kind == .chat })?.id)
        workspace.chatStore(for: chatID)?.draft = "Keep this unpublished text"
        try fixture.buffer.session.replaceText("save from the update sheet")

        let preparation = try XCTUnwrap(workspace.prepareForNativeUpdate())
        XCTAssertEqual(preparation.updateItems().count, 1)
        let file = try XCTUnwrap(preparation.updateItems().first)
        XCTAssertEqual(file.kind, .file)
        XCTAssertEqual(file.name, fixture.buffer.displayName)
        XCTAssertEqual(file.detail, try XCTUnwrap(fixture.owner.selection?.displayName))
        let saved = await file.perform()
        XCTAssertTrue(saved)
        XCTAssertTrue(preparation.isCurrent())
        XCTAssertTrue(preparation.updateItems().isEmpty)
        XCTAssertEqual(try Data(contentsOf: fixture.files.source), Data("save from the update sheet".utf8))
        XCTAssertEqual(workspace.chatStore(for: chatID)?.draft, "Keep this unpublished text")
        preparation.cancel()
        _ = await workspace.finishNativeClose()?.value
    }

    func testCloseSaveUsesVerifiedSourceWriterBeforeDiscardingBuffer() async throws {
        let workspace = makeWorkspace(), paneID = workspace.layout.focusedPaneID
        let fixture = try await NativeSourceSaveUIFixture(paneID: paneID)
        defer { fixture.files.remove() }
        workspace.projects = fixture.owner
        try fixture.buffer.session.replaceText("saved before closing")
        workspace.requestTabClose(paneID: paneID, bufferID: fixture.buffer.id)
        workspace.savePendingChange(id: try XCTUnwrap(workspace.pendingChange?.id))
        await workspace.waitForUnsavedEditorSave()
        XCTAssertEqual(fixture.controller.state, .saved)
        XCTAssertEqual(try Data(contentsOf: fixture.files.source), Data("saved before closing".utf8))
        XCTAssertTrue(fixture.buffer.session.isClosed)
        _ = await workspace.finishNativeClose()?.value
    }

    func testPartialSaveThenCancelKeepsCreatedDraftCleanAndRetrySkipsItsPicker() async throws {
        for quit in [false, true] {
            for insideProject in [false, true] {
                let workspace = makeWorkspace(), paneID = workspace.layout.focusedPaneID
                let fixture = try await NativeSourceSaveUIFixture(paneID: paneID)
                defer { fixture.files.remove() }
                workspace.projects = fixture.owner
                let first = try addDraft(workspace, text: "first saved draft")
                let second = try addDraft(workspace, text: "second retained draft")
                if insideProject {
                    // Canonicalize only the disposable fixture root. The native
                    // writer deliberately refuses the system /var symlink.
                    first.chooser.destination = sourceSaveTestPrivateURL(fixture.files.projectRoot).appendingPathComponent("created-draft.txt")
                }
                let destination = try XCTUnwrap(first.chooser.destination)
                second.chooser.destination = nil
                let revision = first.buffer.document.revision
                if quit {
                    let preparation = try XCTUnwrap(workspace.prepareForNativeQuit())
                    let saved = await preparation.save()
                    XCTAssertFalse(saved)
                    preparation.cancel()
                } else {
                    XCTAssertFalse(workspace.requestNativeWindowClose(retry: {}))
                    workspace.savePendingChange(id: try XCTUnwrap(workspace.pendingChange?.id))
                    await workspace.waitForUnsavedEditorSave()
                }
                XCTAssertFalse(first.buffer.session.isClosed)
                XCTAssertFalse(first.buffer.isModified)
                XCTAssertEqual(first.buffer.document.revision, revision)
                XCTAssertEqual(first.buffer.document.baseline.bytes, Data("first saved draft".utf8))
                XCTAssertEqual(try Data(contentsOf: destination), Data("first saved draft".utf8))
                XCTAssertEqual(first.buffer.document.source != nil, insideProject)
                XCTAssertEqual(fixture.owner.isSourceSaveEligible(bufferID: first.buffer.id, paneID: paneID), insideProject)
                XCTAssertTrue(second.buffer.isModified)
                XCTAssertFalse(second.buffer.session.isClosed)
                if insideProject {
                    let tree = try XCTUnwrap(fixture.owner.trees[paneID])
                    let deadline = ContinuousClock.now.advanced(by: .seconds(3))
                    func showsCreatedFile() -> Bool {
                        tree.directories[.root]?.entries.contains {
                            $0.id.relativePath.components.last?.bytes == Data("created-draft.txt".utf8)
                        } == true
                    }
                    while !showsCreatedFile(), ContinuousClock.now < deadline {
                        try await Task.sleep(for: .milliseconds(10))
                    }
                    XCTAssertTrue(showsCreatedFile(), "The earlier saved file must appear after a later picker cancels")
                }
                XCTAssertTrue(first.buffer.session.undo())
                XCTAssertTrue(first.buffer.isModified)
                XCTAssertTrue(first.buffer.session.redo())
                XCTAssertFalse(first.buffer.isModified)
                XCTAssertFalse(workspace.requestNativeWindowClose(retry: {}))
                workspace.savePendingChange(id: try XCTUnwrap(workspace.pendingChange?.id))
                await workspace.waitForUnsavedEditorSave()
                XCTAssertEqual(first.chooser.calls, 1)
                XCTAssertEqual(second.chooser.calls, 2)
                _ = await workspace.finishNativeClose()?.value
            }
        }
    }

    func testCreateSuccessWithoutVerifiedReceiptCannotCloseOrMarkClean() async throws {
        let workspace = makeWorkspace(), draft = try addDraft(workspace, text: "keep unverified")
        await draft.writer.setReturnsReceipt(false)
        workspace.requestTabClose(paneID: workspace.layout.focusedPaneID, bufferID: draft.buffer.id)
        workspace.savePendingChange(id: try XCTUnwrap(workspace.pendingChange?.id))
        await workspace.waitForUnsavedEditorSave()
        XCTAssertFalse(draft.buffer.session.isClosed)
        XCTAssertTrue(draft.buffer.isModified)
        XCTAssertEqual(draft.buffer.document.baseline.bytes, Data())
        XCTAssertNil(draft.buffer.document.source)
        _ = await workspace.finishNativeClose()?.value
    }

    func testSiblingSourceSaveInFlightNeverOpensCreatePickerForClosingBoundTab() async throws {
        let workspace = makeWorkspace(), paneID = workspace.layout.focusedPaneID
        let gate = SourceSaveApprovedSelectionGate()
        let fixture = try await NativeSourceSaveUIFixture(paneID: paneID, accessMode: .gated(gate))
        defer { fixture.files.remove() }
        workspace.projects = fixture.owner
        let sibling = try addDraft(workspace, text: "created sibling")
        let origin = try XCTUnwrap(sibling.buffer.makeCreatedFileOrigin())
        let created = await AtomicEditedCopyWriter().createNewFile(Data("created sibling".utf8),
            to: sourceSaveTestPrivateURL(fixture.files.projectRoot).appendingPathComponent("sibling.txt"))
        let receipt = try XCTUnwrap(created.receipt)
        XCTAssertTrue(receipt.bindOrigin(origin))
        let pane = try XCTUnwrap(fixture.owner.editors.pane(paneID: paneID))
        XCTAssertTrue(pane.adoptCreatedFile(receipt, bufferID: sibling.buffer.id,
            selection: try XCTUnwrap(fixture.owner.selection), authorityEpoch: fixture.owner.createdFileAuthorityEpoch,
            ownerIsCurrent: { true }))
        try sibling.buffer.session.replaceText("changed sibling")
        try fixture.buffer.session.replaceText("saving first source")
        XCTAssertTrue(fixture.save())
        await gate.waitUntilEntered()
        XCTAssertTrue(fixture.controller.isBusy)
        XCTAssertTrue(fixture.owner.isSourceSaveEligible(bufferID: sibling.buffer.id, paneID: paneID))
        workspace.requestTabClose(paneID: paneID, bufferID: sibling.buffer.id)
        workspace.savePendingChange(id: try XCTUnwrap(workspace.pendingChange?.id))
        await workspace.waitForUnsavedEditorSave()
        XCTAssertEqual(sibling.chooser.calls, 0)
        XCTAssertFalse(sibling.buffer.session.isClosed)
        XCTAssertTrue(sibling.buffer.isModified)
        XCTAssertTrue(fixture.controller.isBusy)
        XCTAssertTrue(workspace.errorMessage?.contains("busy or needs review") == true)
        fixture.controller.cancel()
        await gate.release()
        await fixture.controller.drain()
        _ = await workspace.finishNativeClose()?.value
    }

    func testUnavailableBoundSourceNeverFallsThroughToCreateFile() async throws {
        let workspace = makeWorkspace(), paneID = workspace.layout.focusedPaneID
        let fixture = try await NativeSourceSaveUIFixture(paneID: paneID)
        defer { fixture.files.remove() }
        workspace.projects = fixture.owner
        try fixture.buffer.session.replaceText("retained source draft")
        fixture.controller.suspendAndCancel()
        workspace.requestTabClose(paneID: paneID, bufferID: fixture.buffer.id)
        workspace.savePendingChange(id: try XCTUnwrap(workspace.pendingChange?.id))
        await workspace.waitForUnsavedEditorSave()
        XCTAssertFalse(fixture.buffer.session.isClosed)
        XCTAssertTrue(fixture.buffer.isModified)
        XCTAssertEqual(fixture.buffer.copyExport.phase, .idle)
        XCTAssertEqual(try Data(contentsOf: fixture.files.source), Data("A".utf8))
        XCTAssertTrue(workspace.errorMessage?.contains("busy or needs review") == true)
        _ = await workspace.finishNativeClose()?.value
    }

    func testDetachedSaveAsRequiresExactReceiptAndNeverRegainsHistoricalSourceAuthority() async throws {
        for scenario in 0..<5 {
            let workspace = makeWorkspace(), paneID = workspace.layout.focusedPaneID
            let fixture = try await NativeSourceSaveUIFixture(paneID: paneID)
            defer { fixture.files.remove() }
            workspace.projects = fixture.owner
            let chooser = try CommandCreateChooser(), writer = CommandCreateWriter()
            addTeardownBlock { try? FileManager.default.removeItem(at: chooser.root) }
            let destination = sourceSaveTestPrivateURL(fixture.files.projectRoot).appendingPathComponent("detached-copy.txt")
            chooser.destination = destination
            let historical = try XCTUnwrap(fixture.buffer.document.source)
            let pane = try XCTUnwrap(fixture.owner.editors.pane(paneID: paneID))
            let buffer = try pane.insert(EditorDocument(source: historical, baseline: fixture.buffer.document.baseline),
                displayName: "Detached copy", copyExport: EditedCopyExportStore(chooser: chooser, writer: writer))
            buffer.detachSource()
            try buffer.session.replaceText("saved detached copy")
            if scenario == 1 { chooser.destination = nil }
            if scenario == 2 { await writer.setOutcome(.uncertain) }
            if scenario == 3 { await writer.setReturnsReceipt(false) }
            if scenario == 4 { chooser.callback = { try! buffer.session.replaceText("newer detached edit") } }
            let preparation = try XCTUnwrap(workspace.prepareForNativeQuit())
            let saved = await preparation.save()
            XCTAssertEqual(saved, scenario == 0)
            XCTAssertFalse(buffer.session.isClosed)
            XCTAssertEqual(buffer.sourceStatus, .detachedSnapshot)
            XCTAssertEqual(buffer.document.source, historical)
            XCTAssertFalse(pane.isAdmittedSourceEditor(buffer.id))
            XCTAssertFalse(fixture.owner.isSourceSaveEligible(bufferID: buffer.id, paneID: paneID))
            XCTAssertEqual(try Data(contentsOf: fixture.files.source), Data("A".utf8))
            XCTAssertEqual(fixture.picker.calls, 0)
            if scenario == 0 {
                XCTAssertFalse(buffer.isModified)
                XCTAssertEqual(try Data(contentsOf: destination), Data("saved detached copy".utf8))
                XCTAssertEqual(buffer.document.baseline.bytes, Data("saved detached copy".utf8))
            } else {
                XCTAssertTrue(buffer.isModified)
                XCTAssertEqual(buffer.document.baseline.bytes, Data("A".utf8))
                XCTAssertFalse(FileManager.default.fileExists(atPath: destination.path))
            }
            preparation.cancel()
            XCTAssertTrue(buffer.session.undo())
            XCTAssertTrue(buffer.session.redo())
            _ = await workspace.finishNativeClose()?.value
        }
    }

    private func makeWorkspace() -> WorkspaceStore {
        let workspace = WorkspaceStore()
        workspace.projects = NativeProjectServices(profileID: LocalProfileID()).makeWindow()
        workspace.nativeCloseIsProtected = { true }
        workspace.nativeCompositionIsClear = { true }
        workspace.add(.code)
        return workspace
    }

    private func addDraft(_ workspace: WorkspaceStore, text: String) throws
        -> (buffer: EditorBufferStore, chooser: CommandCreateChooser, writer: CommandCreateWriter) {
        let chooser = try CommandCreateChooser(), writer = CommandCreateWriter()
        addTeardownBlock { try? FileManager.default.removeItem(at: chooser.root) }
        let pane = try XCTUnwrap(workspace.projects?.editors.pane(paneID: workspace.layout.focusedPaneID))
        let buffer = try pane.insert(EditorDocument(baseline: EditorTextCodec.decode(Data())),
            displayName: "Untitled", copyExport: EditedCopyExportStore(chooser: chooser, writer: writer))
        try buffer.session.replaceText(text)
        return (buffer, chooser, writer)
    }

    private func settle(_ store: EditedCopyExportStore) async {
        let deadline = ContinuousClock.now.advanced(by: .seconds(3))
        while store.isBusy, ContinuousClock.now < deadline { await Task.yield() }
        XCTAssertFalse(store.isBusy)
    }
}

@MainActor
private final class CommandCreateChooser: EditedCopyDestinationChoosing {
    let root: URL
    var destination: URL?
    init() throws {
        root = URL(fileURLWithPath: "/private/tmp/fusion-command-create-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        destination = root.appendingPathComponent("created.txt")
    }
    var callback: () -> Void = {}
    var calls = 0
    func chooseDestination(suggestedName: String, purpose: EditedCopyPurpose) -> URL? {
        calls += 1
        XCTAssertEqual(purpose, .createFile)
        callback()
        return destination
    }
}

private actor CommandCreateWriter: EditedCopyWriting {
    private(set) var calls: [Data] = []
    private var outcome: EditedCopyWriteOutcome = .exported
    private var returnsReceipt = true
    func setReturnsReceipt(_ value: Bool) { returnsReceipt = value }
    func createNewFile(_ bytes: Data, to destination: URL) async -> EditedCopyCreationResult {
        calls.append(bytes)
        guard outcome == .exported else { return .init(outcome: outcome, receipt: nil) }
        guard returnsReceipt else { return .init(outcome: .exported, receipt: nil) }
        return await AtomicEditedCopyWriter().createNewFile(bytes, to: destination)
    }
    func setOutcome(_ value: EditedCopyWriteOutcome) { outcome = value }
    func writeNewCopy(_ bytes: Data, to destination: URL) async -> EditedCopyWriteOutcome {
        calls.append(bytes)
        return outcome
    }
}
