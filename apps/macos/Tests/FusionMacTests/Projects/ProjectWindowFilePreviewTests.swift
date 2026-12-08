import AppKit
import Foundation
import SwiftUI
import FusionCore
import XCTest
@testable import FusionMac

/// Window coordination with supplied entries/bytes and gated dependency doubles.
/// No picker, real descriptor, disk content or application is opened. The IDE
/// canvas regression additionally mounts one hidden native window.
@MainActor
final class ProjectWindowFilePreviewTests: XCTestCase {
    func testWorkspaceFileOpenStartsWithoutReadSheetAndTransfersEditableSource() async throws {
        let workspace = WorkspaceStore(); workspace.requestPreset(.code)
        workspace.nativeCloseIsProtected = { true }; workspace.nativeCompositionIsClear = { true }
        let paneID = workspace.layout.focusedPaneID
        let fixture = PreviewWindowHarness(paneID: paneID)
        workspace.projects = fixture.window
        let entry = try await fixture.open()

        workspace.openProjectFile(entry, paneID: paneID)
        XCTAssertFalse(fixture.window.isConfirmingFileRead)
        XCTAssertNotEqual(fixture.preview.state, .awaitingConsent)
        await fixture.preview.drain()

        let pane = try XCTUnwrap(fixture.window.editors.pane(paneID: paneID))
        let buffer = try XCTUnwrap(pane.selectedBuffer)
        XCTAssertEqual(buffer.document.text, "supplied file text")
        XCTAssertTrue(pane.isAdmittedSourceEditor(buffer.id))
        XCTAssertEqual(fixture.preview.state, .idle)
        let mints = await fixture.access.mintCount
        XCTAssertEqual(mints, 1)
        await fixture.window.close()
    }

    func testExplicitReadToEditableWorkspaceCopyDoesNotReadAgainAndRecoveryRetainsUndo() async throws {
        let workspace = WorkspaceStore(); workspace.requestPreset(.chatCode)
        let pane = try XCTUnwrap(workspace.layout.panes.first(where: { $0.kind == .code })?.id)
        let fixture = PreviewWindowHarness(paneID: pane)
        workspace.projects = fixture.window
        let entry = try await fixture.open()
        workspace.requestFilePreview(entry, paneID: pane)
        let consent = try XCTUnwrap(fixture.preview.consent?.id)
        XCTAssertTrue(fixture.preview.confirmConsent(id: consent))
        await fixture.preview.drain()
        let documentID = try XCTUnwrap(fixture.preview.document?.id)
        workspace.editPreviewCopy(paneID: pane, previewID: consent, documentID: documentID)
        XCTAssertTrue(fixture.window.editors.pane(paneID: pane)?.buffers.isEmpty == true,
                      "Copy activation requires the live native close protection")
        workspace.nativeCloseIsProtected = { true }
        workspace.editPreviewCopy(paneID: pane, previewID: consent, documentID: documentID)
        let buffer = try XCTUnwrap(fixture.window.editors.pane(paneID: pane)?.selectedBuffer)
        XCTAssertEqual(buffer.document.text, "supplied file text")
        XCTAssertNotEqual(buffer.id, documentID)
        XCTAssertEqual(buffer.sourceStatus, .detachedSnapshot)
        XCTAssertEqual(fixture.preview.state, .idle)
        let mints = await fixture.access.mintCount
        XCTAssertEqual(mints, 1)
        try buffer.session.replaceText("in-memory edit")
        workspace.editPreviewCopy(paneID: pane, previewID: consent, documentID: documentID)
        XCTAssertEqual(fixture.window.editors.pane(paneID: pane)?.buffers.count, 1)
        let recovery = UUID()
        fixture.window.beginProfileRecovery(recoveryID: recovery)
        _ = await fixture.window.drainProfileRecovery(recoveryID: recovery)
        XCTAssertNil(fixture.window.selection)
        XCTAssertEqual(buffer.document.text, "in-memory edit")
        XCTAssertTrue(buffer.session.undo())
        XCTAssertEqual(buffer.document.text, "supplied file text")
        let snapshot = try fixture.window.editors.snapshot(paneIDs: [pane])
        XCTAssertTrue(fixture.window.editors.discard(snapshot))
        await fixture.window.close()
    }

    func testOnlyCurrentRegularRowCanRequestAndExactConsentOpensReadOnlySnapshot() async throws {
        let fixture = PreviewWindowHarness()
        let entry = try await fixture.open()
        let stale = try ProjectEntry(id: entry.id, kind: .regularFile, fileIdentity: ProjectFileIdentity(bytes: Data([9])))
        XCTAssertFalse(fixture.window.requestFilePreview(stale, paneID: fixture.paneID))
        XCTAssertFalse(fixture.window.requestFilePreview(entry, paneID: UUID()))
        XCTAssertTrue(fixture.window.requestFilePreview(entry, paneID: fixture.paneID))
        XCTAssertTrue(fixture.window.isConfirmingFileRead)
        XCTAssertFalse(fixture.window.canChooseFolder)
        let before = await fixture.access.mintCount
        XCTAssertEqual(before, 0)
        let consent = try XCTUnwrap(fixture.preview.consent)
        XCTAssertFalse(fixture.preview.confirmConsent(id: UUID()))
        XCTAssertTrue(fixture.preview.confirmConsent(id: consent.id))
        await fixture.preview.drain()
        XCTAssertEqual(fixture.preview.state, .preview)
        XCTAssertEqual(fixture.preview.session?.mode, .readOnlySnapshot)
        XCTAssertEqual(fixture.preview.document?.text, "supplied file text")
        XCTAssertFalse(fixture.window.canRequestFilePreview)
        fixture.preview.closePreview()
        XCTAssertTrue(fixture.window.canRequestFilePreview)
        await fixture.window.close()
    }

    func testTreeGenerationChangeRejectsOldConsentWithoutReading() async throws {
        let fixture = PreviewWindowHarness()
        let entry = try await fixture.open()
        XCTAssertTrue(fixture.window.requestFilePreview(entry, paneID: fixture.paneID))
        let consent = try XCTUnwrap(fixture.preview.consent)
        await fixture.window.setShowHidden(true)
        XCTAssertFalse(fixture.preview.confirmConsent(id: consent.id))
        XCTAssertEqual(fixture.preview.state, .idle)
        let count = await fixture.access.mintCount
        XCTAssertEqual(count, 0)
        await fixture.window.close()
    }

    func testWorkspacePaneRemovalInvalidatesConsentBeforeAsyncTreeSync() async throws {
        let workspace = WorkspaceStore()
        workspace.requestPreset(.allThree)
        let paneID = try XCTUnwrap(workspace.layout.panes.first { $0.kind == .code }?.id)
        let fixture = PreviewWindowHarness(paneID: paneID)
        workspace.projects = fixture.window
        let entry = try await fixture.open()
        workspace.requestFilePreview(entry, paneID: paneID)
        let consent = try XCTUnwrap(fixture.preview.consent)
        workspace.requestClose(paneID)
        // Deliberately do not call syncPanes: the synchronous workspace action
        // must invalidate before SwiftUI's later onChange task is scheduled.
        XCTAssertNotNil(fixture.window.trees[paneID])
        XCTAssertEqual(fixture.preview.state, .idle)
        XCTAssertFalse(fixture.preview.confirmConsent(id: consent.id))
        await fixture.window.close()
    }

    func testContentConsentPreventsCompetingDraftFolderAndForgetDialogs() async throws {
        let workspace = WorkspaceStore()
        workspace.requestPreset(.allThree)
        let paneID = try XCTUnwrap(workspace.layout.panes.first { $0.kind == .code }?.id)
        let chat = try XCTUnwrap(workspace.layout.panes.first { $0.kind == .chat }?.id)
        let fixture = PreviewWindowHarness(paneID: paneID)
        workspace.projects = fixture.window
        let entry = try await fixture.open()
        workspace.requestFilePreview(entry, paneID: paneID)
        let consent = try XCTUnwrap(fixture.preview.consent)
        workspace.drafts[chat] = "keep draft"
        workspace.requestClose(chat)
        workspace.requestPreset(.code)
        workspace.openProject()
        workspace.requestProjectForget(try fixture.record())
        XCTAssertTrue(workspace.hasPendingConfirmation)
        XCTAssertNil(workspace.pendingChange)
        XCTAssertNil(workspace.pendingProjectForget)
        XCTAssertEqual(fixture.window.phase, .idle)
        XCTAssertNil(fixture.window.chooseFolder())
        XCTAssertFalse(fixture.window.holdProfileRecoveryConfirmation(UUID()))
        XCTAssertEqual(workspace.drafts[chat], "keep draft")
        fixture.preview.cancelConsent(id: consent.id)
        await fixture.window.close()
    }

    func testStartingAnotherFolderCancelsReadButHoldsItUntilActualReturn() async throws {
        let fixture = PreviewWindowHarness()
        let entry = try await fixture.open()
        await fixture.readGate.holdNext()
        try fixture.startRead(entry)
        await fixture.readGate.waitForEntry()
        let picker = try XCTUnwrap(fixture.window.chooseFolder())
        XCTAssertEqual(fixture.preview.state, .cancelling)
        XCTAssertNil(fixture.preview.document)
        fixture.window.pickerCancelled(request: picker)
        XCTAssertFalse(fixture.window.canRequestFilePreview)
        await fixture.readGate.release()
        await fixture.preview.drain()
        XCTAssertEqual(fixture.preview.state, .idle)
        XCTAssertTrue(fixture.window.canRequestFilePreview)
        await fixture.window.close()
    }

    func testNativeWillCloseRetiresConsentSynchronouslyBeforeAsyncCloseTask() async throws {
        let fixture = PreviewWindowHarness()
        let entry = try await fixture.open()
        XCTAssertTrue(fixture.window.requestFilePreview(entry, paneID: fixture.paneID))
        let consent = try XCTUnwrap(fixture.preview.consent)
        fixture.window.prepareForWindowClose()
        XCTAssertEqual(fixture.preview.state, .closed)
        XCTAssertFalse(fixture.preview.confirmConsent(id: consent.id))
        let count = await fixture.access.mintCount
        XCTAssertEqual(count, 0)
        await fixture.window.close()
    }

    func testWindowCloseDrainsReadBeforeClosingAccessAndRejectsLateBytes() async throws {
        let fixture = PreviewWindowHarness()
        let entry = try await fixture.open()
        await fixture.readGate.holdNext()
        try fixture.startRead(entry)
        await fixture.readGate.waitForEntry()
        fixture.window.prepareForWindowClose()
        let closing = Task { await fixture.window.close() }
        XCTAssertEqual(fixture.preview.state, .closed)
        await fixture.readGate.release()
        await closing.value
        XCTAssertNil(fixture.preview.document)
        XCTAssertEqual(fixture.window.phase, .closed)
        let closedWhileBlocked = await fixture.access.closedWhileReadBlocked
        XCTAssertFalse(closedWhileBlocked)
    }

    func testRecoveryInvalidatesConsentBeforeAnyDrainAwait() async throws {
        let fixture = PreviewWindowHarness()
        let entry = try await fixture.open()
        XCTAssertTrue(fixture.window.requestFilePreview(entry, paneID: fixture.paneID))
        let consent = try XCTUnwrap(fixture.preview.consent), recovery = UUID()
        fixture.window.beginProfileRecovery(recoveryID: recovery)
        XCTAssertEqual(fixture.preview.state, .idle)
        XCTAssertFalse(fixture.preview.confirmConsent(id: consent.id))
        XCTAssertNil(fixture.window.selection)
        _ = await fixture.window.drainProfileRecovery(recoveryID: recovery)
        await fixture.window.close()
    }

    func testForgetClosesLoadedSnapshotWithoutModifyingItsDocument() async throws {
        let fixture = PreviewWindowHarness()
        let entry = try await fixture.open()
        try fixture.startRead(entry)
        await fixture.preview.drain()
        let session = try XCTUnwrap(fixture.preview.session)
        await fixture.window.forget(try fixture.record())
        XCTAssertTrue(session.isClosed)
        XCTAssertFalse(session.document.isModified)
        XCTAssertEqual(fixture.preview.state, .idle)
        XCTAssertNil(fixture.window.selection)
        await fixture.window.close()
    }

    func testGlobalPreviewSlotFailureIsVisibleInWindowErrorBannerSource() async throws {
        let budget = ProjectResourceBudget()
        let reservations = try (0..<4).map { _ in try budget.reserve([.init(.contentPreview)], windowID: UUID()) }
        defer { reservations.forEach { $0.release() } }
        let fixture = PreviewWindowHarness(budget: budget)
        let entry = try await fixture.open()
        XCTAssertFalse(fixture.window.requestFilePreview(entry, paneID: fixture.paneID))
        XCTAssertEqual(fixture.preview.state, .idle)
        XCTAssertNil(fixture.preview.ownerPaneID)
        XCTAssertNotNil(fixture.window.errorMessage)
        XCTAssertEqual(fixture.window.errorMessage, fixture.preview.errorMessage)
        await fixture.window.close()
    }
}

@MainActor
private struct PreviewWindowHarness {
    let paneID: UUID
    let readGate = PreviewReadGate()
    let access: PreviewWindowAccess
    let preview: ProjectFilePreviewStore
    let window: ProjectWindowStore

    init(paneID: UUID = UUID(), budget: ProjectResourceBudget = ProjectResourceBudget()) {
        self.paneID = paneID
        let windowID = UUID()
        access = PreviewWindowAccess(readGate: readGate)
        preview = ProjectFilePreviewStore(windowID: windowID, access: access,
            reader: PreviewContentReader(gate: readGate), budget: budget)
        window = ProjectWindowStore(windowID: windowID, access: access, reader: PreviewDirectoryReader(),
            budget: budget, filePreview: preview)
    }
    func open() async throws -> ProjectEntry {
        await window.syncPanes([paneID])
        let request = try XCTUnwrap(window.chooseFolder())
        window.pickerCompleted(.success([URL(fileURLWithPath: "/synthetic/folder")]), request: request)
        window.confirmConsent(); await window.waitForOpening()
        let tree = try XCTUnwrap(window.trees[paneID])
        tree.openRoot(); await tree.waitForPendingRequests()
        return try XCTUnwrap(tree.visibleRows.first?.entry)
    }
    func startRead(_ entry: ProjectEntry) throws {
        XCTAssertTrue(window.requestFilePreview(entry, paneID: paneID))
        XCTAssertTrue(preview.confirmConsent(id: try XCTUnwrap(preview.consent?.id)))
    }
    func record() throws -> ProjectGrantRecord {
        let selected = try XCTUnwrap(window.selection)
        return try ProjectGrantRecord(id: selected.grantID, ownerID: selected.profileID, revision: 1,
            bookmark: Data([1]), displayName: "synthetic", createdAt: .distantFuture, updatedAt: .distantFuture)
    }
}

private actor PreviewReadGate {
    private var shouldHold = false
    private var held: CheckedContinuation<Void, Never>?
    private var waiters: [CheckedContinuation<Void, Never>] = []
    func holdNext() { shouldHold = true }
    func isBlocked() -> Bool { held != nil }
    func enter() async {
        guard shouldHold else { return }
        shouldHold = false
        await withCheckedContinuation { continuation in
            held = continuation
            let waiting = waiters; waiters.removeAll()
            waiting.forEach { $0.resume() }
        }
    }
    func waitForEntry() async {
        if held != nil { return }
        await withCheckedContinuation { waiters.append($0) }
    }
    func release() { let old = held; held = nil; old?.resume() }
}

private actor PreviewWindowAccess: ProjectAccessServing, ProjectContentAccessServing {
    private let profileID = LocalProfileID()
    private let readGate: PreviewReadGate
    private var selected: ProjectSelectionContext?
    private(set) var mintCount = 0
    private(set) var closedWhileReadBlocked = false
    init(readGate: PreviewReadGate) { self.readGate = readGate }
    func loadProfile() async throws -> LocalProfileID { profileID }
    func rememberedGrants() async throws -> [ProjectGrantRecord] { [] }
    func prepareSelection(pickerURL: URL, windowID: UUID, requestID: UUID,
                          persistence: ProjectGrantPersistence) async throws -> ProjectSelectionContext {
        ProjectSelectionContext(requestID: requestID, windowID: windowID, profileID: profileID,
            grantID: ProjectGrantID(), grantRevision: 1, rootIdentity: try ProjectFileIdentity(bytes: Data([1])),
            displayName: "synthetic", persistence: persistence)
    }
    func publishSelection(_ value: ProjectSelectionContext) async throws -> ProjectSelectionContext { selected = value; return value }
    func acknowledgeSelection(_ selection: ProjectSelectionContext) async throws {}
    func cancelSelection(requestID: UUID, windowID: UUID) async throws {}
    func closeWindow(_ windowID: UUID) async throws { closedWhileReadBlocked = await readGate.isBlocked(); selected = nil }
    func forget(_ prior: ProjectGrantRecord) async throws { selected = nil }
    func childLease(grantID: ProjectGrantID, windowID: UUID) async throws -> any ProjectReaderRootLease {
        guard let selected else { throw ProjectError.permissionLost }
        return PreviewMetadataLease(selection: selected)
    }
    func contentLease(authorization: ProjectFileReadAuthorization) async throws -> any ProjectContentReadLease {
        try authorization.claimMint()
        try await authorization.validateOwner()
        guard authorization.selection == selected else { throw ProjectError.permissionLost }
        mintCount += 1
        return PreviewContentLease(authorization: authorization)
    }
}

private struct PreviewMetadataLease: ProjectReaderRootLease {
    let selection: ProjectSelectionContext
    var profileID: LocalProfileID { selection.profileID }
    var grantID: ProjectGrantID { selection.grantID }
    var grantRevision: UInt64 { selection.grantRevision }
    var windowID: UUID { selection.windowID }
    var rootIdentity: ProjectFileIdentity { selection.rootIdentity }
    let descriptor: Int32 = -1
    func validate() async throws {}
    func close() async {}
}

private struct PreviewDirectoryReader: ProjectDirectoryReading {
    func start(root: any ProjectReaderRootLease, binding: ProjectCursorBinding) async throws -> DirectoryPage {
        await root.close()
        let path = try ProjectRelativePath(components: [ProjectRawName(bytes: Data("file.swift".utf8))])
        let entry = try ProjectEntry(id: ProjectNodeID(grantID: binding.grantID, relativePath: path), kind: .regularFile,
            fileIdentity: ProjectFileIdentity(bytes: Data([2])))
        return try DirectoryPage(binding: binding, entries: [entry], nextCursor: nil, completeness: .complete)
    }
    func next(_ cursor: DirectoryCursor, expecting: ProjectCursorBinding) async throws -> DirectoryPage { throw ProjectError.invalidCursor }
    func close(_ cursor: DirectoryCursor) async {}
    func cancel(windowID: UUID, paneID: UUID) async {}
    func quiesce(windowID: UUID, paneID: UUID) async {} // No retained work or descriptors.
    func shutdown() async {}
}

private actor PreviewContentLease: ProjectContentReadLease {
    nonisolated let source: EditorSourceBinding
    nonisolated let descriptor: Int32 = -1
    private let authorization: ProjectFileReadAuthorization
    private var claimed = false, closed = false
    init(authorization: ProjectFileReadAuthorization) { self.authorization = authorization; source = authorization.source }
    func claim() async throws { guard !claimed, !closed else { throw ProjectError.cancelled }; claimed = true }
    func validate() async throws { guard !closed else { throw ProjectError.cancelled }; try await authorization.validateOwner() }
    func close() async { closed = true }
}

private struct PreviewContentReader: ProjectFileContentReading {
    let gate: PreviewReadGate
    func read(consuming lease: any ProjectContentReadLease) async throws -> EditorDocument {
        try await lease.claim()
        do {
            await gate.enter()
            try Task.checkCancellation()
            try await lease.validate()
            let result = EditorDocument(source: lease.source, baseline: try EditorTextCodec.decode(Data("supplied file text".utf8)))
            await lease.close()
            return result
        } catch { await lease.close(); throw error }
    }
}


extension ProjectWindowFilePreviewTests {
    func testNewFileReplacesOwnedSettledPreviewInHostedEditorCanvas() async throws {
        let workspace = WorkspaceStore()
        workspace.requestPreset(.code)
        workspace.nativeCloseIsProtected = { true }
        let paneID = workspace.layout.focusedPaneID
        let fixture = PreviewWindowHarness(paneID: paneID)
        workspace.projects = fixture.window
        let entry = try await fixture.open()
        workspace.requestFilePreview(entry, paneID: paneID)
        XCTAssertTrue(fixture.preview.confirmConsent(id: try XCTUnwrap(fixture.preview.consent?.id)))
        await fixture.preview.drain()
        let previewSession = try XCTUnwrap(fixture.preview.session)
        let pane = try XCTUnwrap(fixture.window.editors.pane(paneID: paneID))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 600, height: 400),
            styleMask: [.titled], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        let hosting = NSHostingView(rootView: NativeEditorPaneView(workspace: workspace, pane: pane))
        window.contentView = hosting
        hosting.layoutSubtreeIfNeeded()
        for _ in 0..<20 { await Task.yield() }
        XCTAssertEqual(fixture.preview.state, .preview)
        workspace.createNewFile(paneID: paneID)
        let draft = try XCTUnwrap(pane.selectedBuffer)
        try draft.session.replaceText("new draft is visible")
        for _ in 0..<30 { await Task.yield() }
        hosting.layoutSubtreeIfNeeded()
        XCTAssertEqual(fixture.preview.state, .idle)
        XCTAssertTrue(previewSession.isClosed)
        XCTAssertTrue(Self.editorViews(hosting).contains { $0.string == "new draft is visible" && $0.isEditable })
        XCTAssertNil(draft.document.source)
        XCTAssertTrue(draft.isModified)
        window.contentView = nil; window.orderOut(nil)
        let snapshot = try fixture.window.editors.snapshot(paneIDs: [paneID])
        XCTAssertTrue(fixture.window.editors.discard(snapshot))
        _ = await fixture.window.close()
    }

    private static func editorViews(_ root: NSView) -> [NSTextView] {
        (root as? NSTextView).map { [$0] } ?? root.subviews.flatMap(editorViews)
    }
}
