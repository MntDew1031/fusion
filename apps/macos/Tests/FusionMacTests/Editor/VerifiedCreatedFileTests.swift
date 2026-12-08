import AppKit
import Darwin
import Foundation
import FusionCore
import XCTest
@testable import FusionMac

@MainActor
final class VerifiedCreatedFileTests: XCTestCase {
    private var root: URL!
    private var panes: [EditorPaneStore] = []
    override func setUpWithError() throws {
        root = URL(fileURLWithPath: "/private/tmp/FusionCreatedFileTests-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
    }
    override func tearDownWithError() throws {
        panes.forEach { $0.retireAfterWindowPreflight() }; panes = []
        try FileManager.default.removeItem(at: root)
    }
    private func pane() -> EditorPaneStore {
        let value = EditorPaneStore(windowID: UUID(), paneID: UUID()); panes.append(value); return value
    }
    private func selection(_ pane: EditorPaneStore, root selectedRoot: URL? = nil) throws -> ProjectSelectionContext {
        let root = try AgentWorkspaceRoot.openAbsoluteDirectory((selectedRoot ?? self.root).path)
        return ProjectSelectionContext(requestID: UUID(), windowID: pane.windowID, profileID: LocalProfileID(),
            grantID: ProjectGrantID(), grantRevision: 1, rootIdentity: try ProjectDescriptorIdentity.read(root.value).fileIdentity,
            displayName: "Project", persistence: .sessionOnly,
            capturedRootDisplayPath: ProjectDisplayPath.capture(selectedRoot ?? self.root))
    }
    private func created(_ bytes: Data, for buffer: EditorBufferStore, name: String = "manual.txt") async throws -> VerifiedCreatedFile {
        let origin = try XCTUnwrap(buffer.makeCreatedFileOrigin())
        let result = await AtomicEditedCopyWriter().createNewFile(bytes, to: root.appendingPathComponent(name))
        XCTAssertEqual(result.outcome, .exported)
        let receipt = try XCTUnwrap(result.receipt)
        XCTAssertTrue(receipt.bindOrigin(origin))
        return receipt
    }
    private func adopt(_ receipt: VerifiedCreatedFile, pane: EditorPaneStore, buffer: EditorBufferStore,
                       isCurrent: @escaping () -> Bool = { true }) throws -> Bool {
        pane.adoptCreatedFile(receipt, bufferID: buffer.id, selection: try selection(pane),
            authorityEpoch: UUID(), ownerIsCurrent: isCurrent)
    }

    func testVerifiedCreateAdoptsSameTabCleanSourceAndKeepsUndo() async throws {
        let pane = pane(), buffer = try pane.createUntitledDraft()
        try buffer.session.replaceText("Fusion manual create.\n")
        XCTAssertNil(buffer.capturedSourceDisplayPath)
        let id = buffer.id, revision = buffer.document.revision
        let receipt = try await created(buffer.document.bytesForExportedCopy(), for: buffer)
        XCTAssertTrue(try adopt(receipt, pane: pane, buffer: buffer))
        XCTAssertEqual(buffer.id, id); XCTAssertEqual(buffer.document.revision, revision)
        XCTAssertEqual(buffer.displayName, "manual.txt")
        XCTAssertEqual(buffer.capturedSourceDisplayPath, try XCTUnwrap(ProjectDisplayPath.capture(root)) + "/manual.txt")
        XCTAssertEqual(buffer.document.baseline.bytes, Data("Fusion manual create.\n".utf8))
        XCTAssertFalse(buffer.isModified)
        XCTAssertTrue(pane.isAdmittedSourceEditor(id)); XCTAssertTrue(pane.isSourceSaveEligible(id))
        XCTAssertEqual(buffer.document.source?.relativePath.components.map(\.displayName), ["manual.txt"])
        XCTAssertTrue(buffer.session.undo()); XCTAssertEqual(buffer.document.text, "")
        XCTAssertTrue(buffer.isModified)
        XCTAssertTrue(buffer.session.redo()); XCTAssertFalse(buffer.isModified)
        XCTAssertEqual(try pane.requestClose(id), .closed)
        XCTAssertTrue(buffer.session.isClosed)
        XCTAssertEqual(try Data(contentsOf: root.appendingPathComponent("manual.txt")), Data("Fusion manual create.\n".utf8))
    }

    func testLaterEditsRemainDirtyAgainstActualCreatedBytes() async throws {
        let pane = pane(), buffer = try pane.createUntitledDraft()
        try buffer.session.replaceText("submitted\r\n")
        let receipt = try await created(buffer.document.bytesForExportedCopy(), for: buffer)
        try buffer.session.replaceText("newer text\n")
        let revision = buffer.document.revision
        XCTAssertTrue(try adopt(receipt, pane: pane, buffer: buffer))
        XCTAssertEqual(buffer.document.text, "newer text\n")
        XCTAssertEqual(buffer.document.revision, revision)
        XCTAssertEqual(buffer.document.baseline.bytes, Data("submitted\r\n".utf8))
        XCTAssertTrue(buffer.isModified)
        XCTAssertTrue(buffer.session.undo()); XCTAssertEqual(buffer.document.text, "submitted\r\n")
        XCTAssertFalse(buffer.isModified)
    }

    func testCreatedEmptyAndLeadingBOMTextAdoptWithoutChangingBytes() async throws {
        for (index, value) in ["", "\u{FEFF}héllo\r\n"].enumerated() {
            let pane = pane(), buffer = try pane.createUntitledDraft()
            try buffer.session.replaceText(value)
            let receipt = try await created(buffer.document.bytesForExportedCopy(), for: buffer, name: "file\(index).txt")
            XCTAssertTrue(try adopt(receipt, pane: pane, buffer: buffer))
            XCTAssertEqual(buffer.document.text, value)
            XCTAssertEqual(buffer.document.baseline.bytes, Data(value.utf8))
            XCTAssertFalse(buffer.isModified)
        }
    }

    func testReplayCannotAdmitAnotherDraft() async throws {
        let pane = pane(), first = try pane.createUntitledDraft(), second = try pane.createUntitledDraft()
        try first.session.replaceText("saved"); try second.session.replaceText("saved")
        let receipt = try await created(Data("saved".utf8), for: first)
        XCTAssertTrue(try adopt(receipt, pane: pane, buffer: first))
        XCTAssertFalse(try adopt(receipt, pane: pane, buffer: second))
        XCTAssertNil(second.document.source); XCTAssertTrue(second.isModified)
        XCTAssertFalse(pane.isAdmittedSourceEditor(second.id))
    }

    func testWrongRootStaleOwnerAndClosedDraftNeverGainSaveAdmission() async throws {
        let pane = pane(), buffer = try pane.createUntitledDraft()
        try buffer.session.replaceText("saved")
        let receipt = try await created(Data("saved".utf8), for: buffer)
        let other = root.appendingPathComponent("other")
        try FileManager.default.createDirectory(at: other, withIntermediateDirectories: false)
        XCTAssertFalse(pane.adoptCreatedFile(receipt, bufferID: buffer.id, selection: try selection(pane, root: other),
            authorityEpoch: UUID(), ownerIsCurrent: { true }))
        XCTAssertFalse(try adopt(receipt, pane: pane, buffer: buffer, isCurrent: { false }))
        XCTAssertNil(buffer.document.source); XCTAssertTrue(buffer.isModified)
        XCTAssertNil(buffer.capturedSourceDisplayPath)
        buffer.session.dispose()
        XCTAssertFalse(try adopt(receipt, pane: pane, buffer: buffer))
        XCTAssertFalse(pane.isSourceSaveEligible(buffer.id))
    }

    func testCollisionAndSymlinkParentNeverMintCreationReceipt() async throws {
        let destination = root.appendingPathComponent("existing")
        try Data("preserved".utf8).write(to: destination)
        let collision = await AtomicEditedCopyWriter().createNewFile(Data("changed".utf8), to: destination)
        XCTAssertEqual(collision.outcome, .destinationExists); XCTAssertNil(collision.receipt)
        let directory = root.appendingPathComponent("real")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        try FileManager.default.createSymbolicLink(at: root.appendingPathComponent("link"), withDestinationURL: directory)
        let symlink = await AtomicEditedCopyWriter().createNewFile(Data("new".utf8), to: root.appendingPathComponent("link/new"))
        XCTAssertEqual(symlink.outcome, .uncertain); XCTAssertNil(symlink.receipt)
        XCTAssertFalse(FileManager.default.fileExists(atPath: directory.appendingPathComponent("new").path))
    }

    func testRetainedWindowCreatePathAdoptsAndRefreshesProjectTree() async throws {
        let gates = RecoveryTestGates()
        let reader = RecoveryReaderStub(label: "creation", gates: gates)
        await reader.returnMetadataPage()
        let access = CreatedFileProjectAccess(gates: gates)
        let owner = ProjectWindowStore(access: access, reader: reader, budget: ProjectResourceBudget())
        let paneID = UUID()
        try owner.editors.ensurePane(paneID: paneID)
        await owner.syncPanes([paneID])
        let request = try XCTUnwrap(owner.chooseFolder())
        owner.pickerCompleted(.success([root]), request: request); owner.confirmConsent()
        await owner.waitForOpening()
        let tree = try XCTUnwrap(owner.trees[paneID])
        tree.openRoot()
        await tree.waitForPendingRequests()
        let initialReads = await gates.count("creation.start")
        XCTAssertEqual(initialReads, 1)
        let pane = try XCTUnwrap(owner.editors.pane(paneID: paneID))
        let export = EditedCopyExportStore(chooser: CreatedFileChooser(destination: root.appendingPathComponent("manual.txt")), writer: AtomicEditedCopyWriter())
        let buffer = try pane.insert(EditorDocument(baseline: EditorTextCodec.decode(Data())), displayName: "Untitled", copyExport: export)
        try buffer.session.replaceText("manual\n")
        owner.createFileFromDraft(bufferID: buffer.id, paneID: paneID, isCurrent: { true })
        for _ in 0..<300 where export.isBusy { try await Task.sleep(nanoseconds: 10_000_000) }
        XCTAssertFalse(export.isBusy)
        XCTAssertEqual(export.phase, .created("manual.txt"))
        XCTAssertFalse(buffer.isModified)
        XCTAssertTrue(owner.isSourceSaveEligible(bufferID: buffer.id, paneID: paneID))
        for _ in 0..<300 {
            if await gates.count("creation.start") >= 2 { break }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        let refreshedReads = await gates.count("creation.start")
        XCTAssertEqual(refreshedReads, 2) // A new root metadata page was requested.
        try buffer.session.replaceText("manual edited\n")
        let selection = try XCTUnwrap(owner.selection)
        XCTAssertNotNil(buffer.makeFileWriteConsentOwnerTicket(selection: selection, paneID: paneID,
            bufferID: buffer.id, documentID: buffer.document.id, sourceGeneration: buffer.sourceGeneration))
        _ = await owner.close()
    }
}

@MainActor private struct CreatedFileChooser: EditedCopyDestinationChoosing {
    let destination: URL
    func chooseDestination(suggestedName: String, purpose: EditedCopyPurpose) -> URL? { destination }
}

/// Existing metadata-only service double with the disposable root's real inode
/// observation. No content lease or source-save result is fabricated here.
private actor CreatedFileProjectAccess: ProjectAccessServing {
    let base: RecoveryAccessStub
    init(gates: RecoveryTestGates) { base = RecoveryAccessStub(gates: gates) }
    func loadProfile() async throws -> LocalProfileID { try await base.loadProfile() }
    func rememberedGrants() async throws -> [ProjectGrantRecord] { [] }
    func prepareSelection(pickerURL: URL, windowID: UUID, requestID: UUID, persistence: ProjectGrantPersistence) async throws -> ProjectSelectionContext {
        let prior = try await base.prepareSelection(pickerURL: pickerURL, windowID: windowID, requestID: requestID, persistence: persistence)
        let root = try AgentWorkspaceRoot.openAbsoluteDirectory(pickerURL.path)
        return ProjectSelectionContext(requestID: prior.requestID, windowID: prior.windowID, profileID: prior.profileID,
            grantID: prior.grantID, grantRevision: prior.grantRevision, rootIdentity: try ProjectDescriptorIdentity.read(root.value).fileIdentity,
            displayName: prior.displayName, persistence: prior.persistence)
    }
    func publishSelection(_ selection: ProjectSelectionContext) async throws -> ProjectSelectionContext { try await base.publishSelection(selection) }
    func acknowledgeSelection(_ selection: ProjectSelectionContext) async throws { try await base.acknowledgeSelection(selection) }
    func cancelSelection(requestID: UUID, windowID: UUID) async throws { try await base.cancelSelection(requestID: requestID, windowID: windowID) }
    func childLease(grantID: ProjectGrantID, windowID: UUID) async throws -> any ProjectReaderRootLease { try await base.childLease(grantID: grantID, windowID: windowID) }
    func closeWindow(_ windowID: UUID) async throws { try await base.closeWindow(windowID) }
    func forget(_ prior: ProjectGrantRecord) async throws { try await base.forget(prior) }
}
