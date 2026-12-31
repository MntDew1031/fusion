import Darwin
import Foundation
import FusionCore
import Observation
import XCTest
@testable import FusionMac

@MainActor
final class ProjectSourceSaveControllerTests: XCTestCase {
    func testRealPreviewSaveAndSecondSaveReuseApprovedFolderWithoutPicker() async throws {
        let f = try await NativeSourceSaveUIFixture(accessMode: .approved)
        defer { f.files.remove() }
        f.picker.isAvailable = false
        XCTAssertTrue(f.controller.canPresent)
        try f.buffer.session.replaceText("B")
        XCTAssertTrue(f.save())
        XCTAssertFalse(f.save())
        await f.controller.drain()
        XCTAssertEqual(f.controller.state, .saved)
        XCTAssertFalse(f.buffer.isModified)
        XCTAssertEqual(try Data(contentsOf: f.files.source), Data("B".utf8))
        let firstIdentity = f.buffer.document.source?.fileIdentity
        try f.buffer.session.replaceText("C")
        XCTAssertTrue(f.save()); await f.controller.drain()
        XCTAssertEqual(f.controller.state, .saved)
        XCTAssertFalse(f.buffer.isModified)
        XCTAssertNotEqual(f.buffer.document.source?.fileIdentity, firstIdentity)
        XCTAssertEqual(f.picker.calls, 0)
        XCTAssertEqual(f.budget.snapshot().count(.activeSourceSave), 0)
        _ = await f.owner.close()
    }

    func testLegacyReadOnlyAccessRequiresProjectLevelUpgradeWithoutSavePicker() async throws {
        let f = try await NativeSourceSaveUIFixture(accessMode: .legacy)
        defer { f.files.remove() }
        try f.buffer.session.replaceText("B")
        XCTAssertTrue(f.save())
        await f.controller.drain()
        XCTAssertEqual(f.controller.state, .needsProjectAccess)
        XCTAssertEqual(f.picker.calls, 0)
        XCTAssertTrue(f.buffer.isModified)
        XCTAssertEqual(try Data(contentsOf: f.files.source), Data("A".utf8))

        let priorSelection = f.owner.selection
        let request = try XCTUnwrap(f.owner.chooseFolder())
        f.owner.pickerCompleted(.success([f.files.projectRoot]), request: request)
        f.owner.confirmConsent()
        await f.owner.waitForOpening()
        XCTAssertNotEqual(f.owner.selection, priorSelection)
        XCTAssertEqual(f.buffer.document.text, "B")
        XCTAssertTrue(f.buffer.isModified)
        XCTAssertEqual(f.buffer.sourceStatus, .detachedSnapshot)
        XCTAssertEqual(f.controller.state, .idle)
        XCTAssertNil(f.controller.bufferID)
        XCTAssertEqual(try Data(contentsOf: f.files.source), Data("A".utf8))
        _ = await f.owner.close()
    }

    func testApprovedFolderLookupErrorDoesNotFallBackToPickerOrCleanBuffer() async throws {
        let f = try await NativeSourceSaveUIFixture(accessMode: .failure)
        defer { f.files.remove() }
        try f.buffer.session.replaceText("B")
        XCTAssertTrue(f.save())
        await f.controller.drain()
        XCTAssertEqual(f.controller.state, .failed)
        XCTAssertEqual(f.picker.calls, 0)
        XCTAssertTrue(f.buffer.isModified)
        XCTAssertEqual(try Data(contentsOf: f.files.source), Data("A".utf8))
        XCTAssertEqual(f.budget.snapshot().count(.activeSourceSave), 0)
        _ = await f.owner.close()
    }

    func testLaterEditsAndDifferentSelectedTabDoNotRetargetRunningSave() async throws {
        let gate = SourceSaveApprovedSelectionGate()
        let f = try await NativeSourceSaveUIFixture(accessMode: .gated(gate))
        defer { f.files.remove() }
        try f.buffer.session.replaceText("B")
        XCTAssertTrue(f.save()); await gate.waitUntilEntered()
        let pane = try XCTUnwrap(f.owner.editors.pane(paneID: f.paneID))
        let other = try pane.createUntitledDraft()
        await gate.release()
        // The immutable consent owns B; focus can move to another retained tab.
        await f.controller.drain()
        XCTAssertEqual(f.controller.state, .saved)
        XCTAssertEqual(pane.selectedBufferID, other.id)
        XCTAssertEqual(other.document.baseline.bytes, Data())
        XCTAssertEqual(try Data(contentsOf: f.files.source), Data("B".utf8))
        _ = await f.owner.close()
    }

    func testCancelledApprovedRootLookupJoinsRequestAndKeepsBufferDirty() async throws {
        let gate = SourceSaveApprovedSelectionGate()
        let f = try await NativeSourceSaveUIFixture(accessMode: .gated(gate))
        defer { f.files.remove() }
        try f.buffer.session.replaceText("B")
        XCTAssertTrue(f.save()); await gate.waitUntilEntered()
        f.controller.cancel(); await gate.release(); await f.controller.drain()
        XCTAssertEqual(f.controller.state, .cancelled)
        XCTAssertEqual(f.picker.calls, 0)
        XCTAssertTrue(f.buffer.isModified)
        XCTAssertEqual(try Data(contentsOf: f.files.source), Data("A".utf8))
        XCTAssertEqual(f.budget.snapshot().count(.activeSourceSave), 0)
        XCTAssertEqual(f.budget.snapshot().count(.retainedSourceSaveByte), 0)
        _ = await f.owner.close()
    }

    func testVerifiedPrecommitSourceConflictHasDistinctPresentation() async throws {
        let f = try await NativeSourceSaveUIFixture(beforeSourceObservation: { source in
            try Data("X".utf8).write(to: source)
        })
        defer { f.files.remove() }
        try f.buffer.session.replaceText("B")
        XCTAssertTrue(f.save()); await f.controller.drain()
        XCTAssertEqual(f.controller.state, .conflict)
        XCTAssertTrue(f.buffer.isModified)
        XCTAssertEqual(f.buffer.document.baseline.bytes, Data("A".utf8))
        XCTAssertEqual(try Data(contentsOf: f.files.source), Data("X".utf8))
        _ = await f.owner.close()
    }

    func testSecondWindowSaveCannotOverwriteFirstWindowDraftOrAcceptItsStaleBaseline() async throws {
        let first = try await NativeSourceSaveUIFixture()
        defer { first.files.remove() }
        let second = try await NativeSourceSaveUIFixture(sharing: first)
        XCTAssertNotEqual(first.owner.windowID, second.owner.windowID)
        try first.buffer.session.replaceText("First window draft")
        try second.buffer.session.replaceText("Second window saved")
        XCTAssertTrue(second.save())
        _ = await second.controller.drain()
        XCTAssertEqual(second.controller.state, .saved)
        XCTAssertTrue(first.save())
        _ = await first.controller.drain()
        XCTAssertEqual(first.controller.state, .conflict)
        XCTAssertEqual(first.buffer.document.text, "First window draft")
        XCTAssertTrue(first.buffer.isModified)
        XCTAssertEqual(try Data(contentsOf: first.files.source), Data("Second window saved".utf8))
        _ = await second.owner.close()
        _ = await first.owner.close()
    }

    func testDeletingFixtureProjectRetainsItsUnsavedEditor() async throws {
        let f = try await NativeSourceSaveUIFixture()
        defer { f.files.remove() }
        try f.buffer.session.replaceText("Retained deleted-folder draft")
        try FileManager.default.removeItem(at: f.files.projectRoot)
        _ = f.save()
        _ = await f.controller.drain()
        XCTAssertNotEqual(f.controller.state, .saved)
        XCTAssertTrue(f.buffer.isModified)
        XCTAssertEqual(f.buffer.document.text, "Retained deleted-folder draft")
        XCTAssertFalse(FileManager.default.fileExists(atPath: f.files.projectRoot.path))
        _ = await f.owner.close()
    }

    func testInitialSourceLengthDriftIsConflictAndPreservesDraft() async throws {
        let f = try await NativeSourceSaveUIFixture(accessMode: .approved)
        defer { f.files.remove() }
        try f.buffer.session.replaceText("Synthetic draft")
        let external = Data("external length drift".utf8)
        try external.write(to: f.files.source)
        XCTAssertTrue(f.save()); await f.controller.drain()
        XCTAssertEqual(f.controller.state, .conflict)
        XCTAssertEqual(f.buffer.document.text, "Synthetic draft")
        XCTAssertTrue(f.buffer.isModified)
        XCTAssertEqual(f.buffer.document.baseline.bytes, Data("A".utf8))
        XCTAssertEqual(try Data(contentsOf: f.files.source), external)
        XCTAssertEqual(f.budget.snapshot().count(.activeSourceSave), 0)
        _ = await f.owner.close()
    }

    func testInitialAtomicSourceReplacementIsConflictAndPreservesDraft() async throws {
        let f = try await NativeSourceSaveUIFixture(accessMode: .approved)
        defer { f.files.remove() }
        try f.buffer.session.replaceText("Synthetic draft")
        let before = try FileManager.default.attributesOfItem(atPath: f.files.source.path)[.systemFileNumber] as? NSNumber
        let external = Data("Z".utf8)
        try external.write(to: f.files.source, options: .atomic)
        let after = try FileManager.default.attributesOfItem(atPath: f.files.source.path)[.systemFileNumber] as? NSNumber
        XCTAssertNotNil(before)
        XCTAssertNotNil(after)
        XCTAssertNotEqual(before, after, "Fixture must replace the file identity")
        XCTAssertTrue(f.save()); await f.controller.drain()
        XCTAssertEqual(f.controller.state, .conflict)
        XCTAssertEqual(f.buffer.document.text, "Synthetic draft")
        XCTAssertTrue(f.buffer.isModified)
        XCTAssertEqual(f.buffer.document.baseline.bytes, Data("A".utf8))
        XCTAssertEqual(try Data(contentsOf: f.files.source), external)
        XCTAssertEqual(f.budget.snapshot().count(.activeSourceSave), 0)
        _ = await f.owner.close()
    }

    func testWrongApprovedFolderIsFailureAndPreservesDraft() async throws {
        let f = try await NativeSourceSaveUIFixture(accessMode: .wrongFolder)
        defer { f.files.remove() }
        try f.buffer.session.replaceText("Synthetic draft")
        XCTAssertTrue(f.save()); await f.controller.drain()
        XCTAssertEqual(f.controller.state, .failed)
        XCTAssertEqual(f.buffer.document.text, "Synthetic draft")
        XCTAssertTrue(f.buffer.isModified)
        XCTAssertEqual(f.buffer.document.baseline.bytes, Data("A".utf8))
        XCTAssertEqual(try Data(contentsOf: f.files.source), Data("A".utf8))
        XCTAssertEqual(f.budget.snapshot().count(.activeSourceSave), 0)
        _ = await f.owner.close()
    }

    func testGenericCopyDetachedAndClosedOwnersCannotStartSave() async throws {
        let f = try await NativeSourceSaveUIFixture()
        defer { f.files.remove() }
        try f.buffer.session.replaceText("B")
        let pane = try XCTUnwrap(f.owner.editors.pane(paneID: f.paneID))
        var genericDocument = EditorDocument(source: f.buffer.document.source, baseline: f.buffer.document.baseline)
        try genericDocument.replaceText("generic")
        let generic = try pane.insert(genericDocument, displayName: "generic")
        XCTAssertFalse(f.controller.save(bufferID: generic.id, paneID: f.paneID))
        f.buffer.detachSource()
        XCTAssertFalse(f.save())
        _ = await f.owner.close()
        XCTAssertFalse(f.save())
        XCTAssertEqual(f.picker.calls, 0)
    }

    func testTypedUncertaintyKeepsDraftAndAcknowledgmentChangesNoSavedState() async throws {
        let f = try await NativeSourceSaveUIFixture(finalizationCheckpoint: { boundary in
            if boundary == .beforePendingPublication { throw ProjectFileWritePostCommitFailure.verifiedRecoveryRetained }
        })
        defer { f.files.remove() }
        try f.buffer.session.replaceText("B")
        XCTAssertTrue(f.save()); let drained = await f.controller.drain(); XCTAssertFalse(drained)
        XCTAssertEqual(f.controller.state, .uncertain)
        XCTAssertTrue(f.buffer.isModified)
        let baseline = f.buffer.document.baseline.bytes
        let retained = try FileManager.default.subpathsOfDirectory(atPath: f.files.appRoot.path).sorted()
        XCTAssertFalse(retained.isEmpty)
        f.controller.acknowledgeReview()
        XCTAssertEqual(f.controller.state, .uncertaintyAcknowledged)
        let acknowledgedDrain = await f.controller.drain(); XCTAssertTrue(acknowledgedDrain)
        XCTAssertEqual(f.buffer.document.baseline.bytes, baseline)
        XCTAssertTrue(f.buffer.isModified)
        XCTAssertEqual(try FileManager.default.subpathsOfDirectory(atPath: f.files.appRoot.path).sorted(), retained)
        XCTAssertEqual(try Data(contentsOf: f.files.source), Data("B".utf8))
        _ = await f.owner.close()
    }

    func testLateCancelStillConsumesVerifiedResultForExactBuffer() async throws {
        let holder = SourceSaveControllerHolder()
        let f = try await NativeSourceSaveUIFixture(finalizationCheckpoint: { boundary in
            if boundary == .beforePendingPublication {
                DispatchQueue.main.sync { holder.controller?.cancel() }
            }
        })
        holder.controller = f.controller
        defer { f.files.remove() }
        try f.buffer.session.replaceText("B")
        XCTAssertTrue(f.save()); await f.controller.drain()
        XCTAssertEqual(f.controller.state, .saved)
        XCTAssertFalse(f.buffer.isModified)
        XCTAssertEqual(f.buffer.document.baseline.bytes, Data("B".utf8))
        XCTAssertEqual(f.budget.snapshot().count(.activeSourceSave), 0)
        _ = await f.owner.close()
    }

    func testInjectedReadServicesRequireExplicitWriteComposition() async throws {
        let f = try await NativeSourceSaveUIFixture()
        defer { f.files.remove() }
        let profile = try XCTUnwrap(f.owner.selection?.profileID)
        let readOnly = NativeProjectServices(profileID: profile, budget: f.budget,
            access: f.service, contentAccess: f.service)
        let readWindow = readOnly.makeWindow()
        XCTAssertNil(readWindow.sourceSaves)
        let explicit = NativeProjectServices(profileID: profile, budget: f.budget,
            access: f.service, contentAccess: f.service, writeAccess: f.service,
            sourceSaveRuntime: ProjectSourceSaveRuntime(appRoot: sourceSaveTestPrivateURL(f.files.appRoot), budget: f.budget),
            savePickerFactory: { SourceSaveTestPicker(result: f.files.projectRoot) })
        let writeWindow = explicit.makeWindow()
        XCTAssertNotNil(writeWindow.sourceSaves)
        XCTAssertFalse(writeWindow.sourceSaves?.canSave(bufferID: f.buffer.id, paneID: f.paneID) == true)
        _ = await readWindow.close(); _ = await writeWindow.close(); _ = await f.owner.close()
    }

    func testWindowCloseCancelsApprovedRootLookupAndJoinsSaveResources() async throws {
        let gate = SourceSaveApprovedSelectionGate()
        let f = try await NativeSourceSaveUIFixture(accessMode: .gated(gate))
        defer { f.files.remove() }
        try f.buffer.session.replaceText("B")
        XCTAssertTrue(f.save()); await gate.waitUntilEntered()
        let close = Task { await f.owner.close() }
        await Task.yield()
        await gate.release()
        _ = await close.value
        XCTAssertFalse(f.controller.isBusy)
        XCTAssertEqual(f.picker.calls, 0)
        XCTAssertEqual(f.budget.snapshot().count(.activeSourceSave), 0)
        XCTAssertEqual(f.budget.snapshot().count(.retainedSourceSaveByte), 0)
        XCTAssertEqual(try Data(contentsOf: f.files.source), Data("A".utf8))
    }
}

enum SourceSaveAccessMode {
    case approved
    case legacy
    case failure
    case wrongFolder
    case gated(SourceSaveApprovedSelectionGate)
}

private struct SourceSaveLegacyAccess: ProjectFileWriteAccessServing {
    let base: ProjectAccessService
    func beginFileWriteSelection(authorization: ProjectFileWriteAuthorization) async throws
        -> ProjectFileWriteSelectionRequest {
        try await base.beginFileWriteSelection(authorization: authorization)
    }
    func fileWriteLease(selection: ProjectFileWriteSelectionCallback) async throws
        -> ProjectFileWriteAccessLease {
        try await base.fileWriteLease(selection: selection)
    }
}

private struct SourceSaveFailingApprovedAccess: ProjectFileWriteAccessServing {
    let base: ProjectAccessService
    func beginFileWriteSelection(authorization: ProjectFileWriteAuthorization) async throws
        -> ProjectFileWriteSelectionRequest {
        try await base.beginFileWriteSelection(authorization: authorization)
    }
    func selectApprovedProjectFolder(for request: ProjectFileWriteSelectionRequest,
                                     context: ProjectFileWriteConsentContext) async throws
        -> ProjectFileWriteSelectionCallback? {
        throw ProjectAccessError.grantUnavailable
    }
    func fileWriteLease(selection: ProjectFileWriteSelectionCallback) async throws
        -> ProjectFileWriteAccessLease {
        try await base.fileWriteLease(selection: selection)
    }
}

private struct SourceSaveWrongFolderAccess: ProjectFileWriteAccessServing {
    let base: ProjectAccessService
    let root: URL
    func beginFileWriteSelection(authorization: ProjectFileWriteAuthorization) async throws
        -> ProjectFileWriteSelectionRequest {
        try await base.beginFileWriteSelection(authorization: authorization)
    }
    func selectApprovedProjectFolder(for request: ProjectFileWriteSelectionRequest,
                                     context: ProjectFileWriteConsentContext) async throws
        -> ProjectFileWriteSelectionCallback? {
        try request.selectedProjectFolder(root)
    }
    func fileWriteLease(selection: ProjectFileWriteSelectionCallback) async throws
        -> ProjectFileWriteAccessLease {
        try await base.fileWriteLease(selection: selection)
    }
}

private struct SourceSaveGatedApprovedAccess: ProjectFileWriteAccessServing {
    let base: ProjectAccessService
    let gate: SourceSaveApprovedSelectionGate
    func beginFileWriteSelection(authorization: ProjectFileWriteAuthorization) async throws
        -> ProjectFileWriteSelectionRequest {
        try await base.beginFileWriteSelection(authorization: authorization)
    }
    func selectApprovedProjectFolder(for request: ProjectFileWriteSelectionRequest,
                                     context: ProjectFileWriteConsentContext) async throws
        -> ProjectFileWriteSelectionCallback? {
        guard let callback = try await base.selectApprovedProjectFolder(
            for: request, context: context) else { return nil }
        return await gate.hold(callback)
    }
    func fileWriteLease(selection: ProjectFileWriteSelectionCallback) async throws
        -> ProjectFileWriteAccessLease {
        try await base.fileWriteLease(selection: selection)
    }
}

actor SourceSaveApprovedSelectionGate {
    private var entered = false
    private var releaseRequested = false
    private var held: CheckedContinuation<ProjectFileWriteSelectionCallback, Never>?
    private var heldCallback: ProjectFileWriteSelectionCallback?
    private var enteredWaiters: [CheckedContinuation<Void, Never>] = []

    func hold(_ callback: ProjectFileWriteSelectionCallback) async
        -> ProjectFileWriteSelectionCallback {
        entered = true
        let waiters = enteredWaiters
        enteredWaiters.removeAll()
        waiters.forEach { $0.resume() }
        return await withCheckedContinuation { continuation in
            if releaseRequested {
                continuation.resume(returning: callback)
            } else {
                held = continuation
                heldCallback = callback
            }
        }
    }

    func waitUntilEntered() async {
        if entered { return }
        await withCheckedContinuation { enteredWaiters.append($0) }
    }

    func release() {
        releaseRequested = true
        let continuation = held
        let callback = heldCallback
        held = nil
        heldCallback = nil
        if let continuation, let callback {
            continuation.resume(returning: callback)
        }
    }
}

@MainActor
final class NativeSourceSaveUIFixture {
    let files: RecoveryStoreFixture
    let budget = ProjectResourceBudget()
    let owner: ProjectWindowStore
    let service: ProjectAccessService
    let picker: SourceSaveTestPicker
    let controller: ProjectSourceSaveController
    let buffer: EditorBufferStore
    let paneID: UUID

    init(paneID: UUID = UUID(), accessMode: SourceSaveAccessMode = .approved,
         sharing: NativeSourceSaveUIFixture? = nil,
         beforeSourceObservation: (@Sendable (URL) throws -> Void)? = nil,
         finalizationCheckpoint: (@Sendable (ProjectFileWriteFinalizationBoundary) throws -> Void)? = nil) async throws {
        self.paneID = paneID
        let files = try sharing?.files ?? RecoveryStoreFixture()
        self.files = files
        if sharing == nil {
            try Data("A".utf8).write(to: files.source)
            XCTAssertEqual(Darwin.chmod(files.source.path, 0o644), 0)
        }
        let service = sharing?.service ?? ProjectAccessService(storage: ProjectGrantStorage(rootURL: sourceSaveTestPrivateURL(files.root).appendingPathComponent("metadata"), budget: budget),
            bookmarks: WriteAccessBookmarks(), opener: SourceSaveRootOpener(), budget: budget,
            writeSecurityScoping: WriteAccessScopes(), profileID: LocalProfileID())
        self.service = service
        let windowID = UUID()
        let preview = ProjectFilePreviewStore(windowID: windowID, access: service,
            reader: LocalProjectFileContentReader(budget: budget), budget: budget)
        let picker = SourceSaveTestPicker(result: files.projectRoot); self.picker = picker
        let runtime: any ProjectSourceSaveExecuting
        if finalizationCheckpoint != nil || beforeSourceObservation != nil {
            runtime = SourceSaveCheckpointRuntime(files: files, budget: budget,
                beforeSourceObservation: beforeSourceObservation, checkpoint: finalizationCheckpoint ?? { _ in })
        } else { runtime = ProjectSourceSaveRuntime(appRoot: sourceSaveTestPrivateURL(files.appRoot), budget: budget) }
        let writeAccess: any ProjectFileWriteAccessServing
        switch accessMode {
        case .approved:
            writeAccess = service
        case .legacy:
            writeAccess = SourceSaveLegacyAccess(base: service)
        case .failure:
            writeAccess = SourceSaveFailingApprovedAccess(base: service)
        case .wrongFolder:
            writeAccess = SourceSaveWrongFolderAccess(base: service, root: files.appRoot)
        case let .gated(gate):
            writeAccess = SourceSaveGatedApprovedAccess(base: service, gate: gate)
        }
        let controller = ProjectSourceSaveController(
            access: writeAccess, runtime: runtime, picker: picker, budget: budget)
        self.controller = controller
        owner = ProjectWindowStore(windowID: windowID, access: service, reader: LocalDirectoryReader(budget: budget),
            budget: budget, filePreview: preview, sourceSaves: controller)
        await owner.syncPanes([paneID]); try owner.editors.ensurePane(paneID: paneID)
        let request = try XCTUnwrap(owner.chooseFolder())
        owner.pickerCompleted(.success([files.projectRoot]), request: request)
        owner.confirmConsent(); await owner.waitForOpening()
        let tree = try XCTUnwrap(owner.trees[paneID])
        tree.openRoot(); await tree.waitForPendingRequests()
        let entry = try XCTUnwrap(tree.directories[.root]?.entries.first(where: { $0.id.relativePath.components.last?.bytes == Data("source.txt".utf8) }))
        XCTAssertTrue(owner.requestFilePreview(entry, paneID: paneID))
        XCTAssertTrue(preview.confirmConsent(id: try XCTUnwrap(preview.consent?.id)))
        await preview.drain()
        buffer = try owner.openPreviewInEditor(previewID: XCTUnwrap(preview.consent?.id),
            documentID: XCTUnwrap(preview.document?.id), paneID: paneID, isCurrent: { true })
    }
    func save() -> Bool { controller.save(bufferID: buffer.id, paneID: paneID) }
}

@MainActor
final class SourceSaveTestPicker: ProjectSourceSaveFolderPicking {
    var isAvailable = true
    var result: URL?
    var hold = false
    var calls = 0, cancels = 0
    let presented = XCTestExpectation(description: "Exact save folder picker presented")
    private var continuation: CheckedContinuation<URL?, Never>?
    private var observers: [CheckedContinuation<Void, Never>] = []
    init(result: URL?) { self.result = result }
    func chooseFolder(sourceName: String, projectName: String) async -> URL? {
        calls += 1
        if calls == 1 { presented.fulfill() }
        if !hold { return result }
        return await withCheckedContinuation { continuation in
            self.continuation = continuation
            let waiting = observers; observers.removeAll(); waiting.forEach { $0.resume() }
        }
    }
    func waitUntilPresented() async { if continuation == nil { await withCheckedContinuation { observers.append($0) } } }
    func complete(_ result: URL?) { let pending = continuation; continuation = nil; pending?.resume(returning: result) }
    func cancel() { cancels += 1; complete(nil) }
}

private struct SourceSaveRootOpener: ProjectSelectedRootOpening {
    func open(_ pickerURL: URL, budget: ProjectResourceBudget) throws -> ProjectOpenedRoot {
        let reservation = try budget.reserve([.init(.fileDescriptor)])
        let descriptor = Darwin.open(pickerURL.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard descriptor >= 0 else { reservation.release(); throw ProjectError.permissionLost }
        do { return try ProjectOpenedRoot(descriptor: descriptor, reservation: reservation) }
        catch { Darwin.close(descriptor); reservation.release(); throw error }
    }
}

@MainActor
private final class SourceSaveControllerHolder { weak var controller: ProjectSourceSaveController? }
private struct SourceSaveCheckpointRuntime: ProjectSourceSaveExecuting {
    let bootstrap: ProjectFileWriteRecoveryBootstrap
    let writer: ProjectFileWriter
    init(files: RecoveryStoreFixture, budget: ProjectResourceBudget,
         beforeSourceObservation: (@Sendable (URL) throws -> Void)? = nil,
         checkpoint: @escaping @Sendable (ProjectFileWriteFinalizationBoundary) throws -> Void) {
        bootstrap = ProjectFileWriteRecoveryBootstrap(appRoot: sourceSaveTestPrivateURL(files.appRoot), budget: budget)
        writer = ProjectFileWriter(coordinatorFactory: ProjectFileWriteCoordinatorFactory(),
            sourceObserver: SourceSaveMutationObserver(source: files.source, beforeObserve: beforeSourceObservation),
            worker: ProjectFileWriteCommitWorker(store: ProjectFileWriteRecoveryStore(appRoot: bootstrap.appRoot,
                budget: budget, finalizationCheckpoint: checkpoint)))
    }
    func prepare() async throws { _ = try bootstrap.prepare() }
    func execute(_ operation: ProjectFileWriteOperation) async throws -> ProjectFileWriteOperation.TerminalObservation {
        return try await writer.execute(operation)
    }
}

private struct SourceSaveMutationObserver: ProjectFileWriteSourceObserving {
    let source: URL
    let beforeObserve: (@Sendable (URL) throws -> Void)?
    func observe(descriptor: Int32, expectedIdentity: ProjectDescriptorIdentity,
                 baseline: UnsafeRawBufferPointer) throws -> ProjectFileWriteSourceObservation {
        try beforeObserve?(source)
        return try ProjectFileWriteSourceObserver().observe(descriptor: descriptor,
            expectedIdentity: expectedIdentity, baseline: baseline)
    }
}
