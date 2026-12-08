import AppKit
import Foundation
import Observation
import FusionCore
import XCTest
@testable import FusionMac

@MainActor
final class ProjectFilePreviewStoreTests: XCTestCase {
    func testOpenedPathsRemainBoundToTheirOriginalProjectAfterDetachment() async throws {
        let budget = ProjectResourceBudget(), window = UUID(), pane = UUID()
        let editors = EditorWindowStore(windowID: window, budget: budget)
        try editors.ensurePane(paneID: pane)
        var buffers: [EditorBufferStore] = []
        for root in ["/Users/test/first", "/Users/test/second"] {
            let f = try PreviewHarness(window: window, budget: budget, rootPath: root)
            XCTAssertTrue(f.store.requestApprovedFile(selection: f.selection, entry: f.entry, paneID: pane,
                authorityEpoch: f.epoch, onReadReady: { _, _ in }, isCurrent: { true }))
            await f.store.drain()
            let consent = try XCTUnwrap(f.store.consent), document = try XCTUnwrap(f.store.document)
            let buffer = try f.store.openInEditor(into: editors, previewID: consent.id,
                documentID: document.id, paneID: pane)
            XCTAssertEqual(buffer.capturedSourceDisplayPath, root + "/source.swift")
            buffers.append(buffer)
        }
        buffers[0].detachSource()
        XCTAssertEqual(buffers[0].capturedSourceDisplayPath, "/Users/test/first/source.swift")
        XCTAssertEqual(buffers[1].capturedSourceDisplayPath, "/Users/test/second/source.swift")
        buffers.forEach { $0.session.dispose() }
    }

    func testRequestOnlyShowsExactConsentAndDoesNotMintOrRead() async throws {
        let f = try PreviewHarness()
        XCTAssertTrue(f.request())
        XCTAssertEqual(f.store.state, .awaitingConsent)
        XCTAssertEqual(f.store.consent?.displayPath, "source.swift")
        XCTAssertEqual(f.store.ownerPaneID, f.pane)
        let calls = await f.access.calls, reads = await f.reader.calls
        XCTAssertEqual(calls, 0); XCTAssertEqual(reads, 0)
        XCTAssertEqual(f.budget.snapshot().count(.contentPreview), 1)
        XCTAssertFalse(f.store.confirmConsent(id: UUID()))
        XCTAssertFalse(f.store.cancelConsent(id: UUID()))
        XCTAssertTrue(f.store.cancelConsent(id: try XCTUnwrap(f.store.consent?.id)))
        XCTAssertEqual(f.store.state, .idle)
        XCTAssertEqual(f.budget.snapshot().count(.contentPreview), 0)
    }

    func testApprovedIDEFileIntentStartsBoundedReadWithoutPreviewConsent() async throws {
        let f = try PreviewHarness()
        var ready: (UUID, UUID)?
        XCTAssertTrue(f.store.requestApprovedFile(selection: f.selection, entry: f.entry, paneID: f.pane,
            authorityEpoch: f.epoch, onReadReady: { ready = ($0, $1) },
            isCurrent: { [weak f] in f?.live == true }))
        XCTAssertEqual(f.store.state, .reading)
        XCTAssertFalse(f.store.hasPendingConsent)
        let intentID = try XCTUnwrap(f.store.consent?.id)
        XCTAssertFalse(f.store.confirmConsent(id: intentID))
        await f.store.drain()
        XCTAssertEqual(ready?.0, f.store.consent?.id)
        XCTAssertEqual(ready?.1, f.store.document?.id)
        XCTAssertEqual(f.store.state, .preview)
        let calls = await f.access.calls, reads = await f.reader.calls
        XCTAssertEqual(calls, 1); XCTAssertEqual(reads, 1)
        f.store.closePreview()
    }

    func testAttachmentReadUsesFreshLeaseAndRejectsOwnerLoss() async throws {
        let f = try PreviewHarness()
        XCTAssertTrue(f.request())
        let source = try XCTUnwrap(f.store.consent?.source)
        f.store.closePreview()
        let snapshot = try await f.store.readAttachment(selection: f.selection, source: source,
            isCurrent: { [weak f] in f?.live == true })
        XCTAssertEqual(snapshot.source, source)
        XCTAssertEqual(snapshot.text, "line\r\nnext\n")
        XCTAssertEqual(f.store.state, .idle)
        let firstLease = await f.access.lastLease
        let firstCloses = await firstLease?.closeCount
        XCTAssertEqual(firstCloses, 1)

        let staleOwner = try PreviewHarness()
        XCTAssertTrue(staleOwner.request())
        let staleSource = try XCTUnwrap(staleOwner.store.consent?.source)
        staleOwner.store.closePreview()
        await staleOwner.access.gate.hold()
        let stale = Task { try await staleOwner.store.readAttachment(selection: staleOwner.selection,
            source: staleSource, isCurrent: { [weak staleOwner] in staleOwner?.live == true }) }
        await staleOwner.access.gate.waitUntilEntered()
        XCTAssertFalse(staleOwner.request(), "A preview cannot overlap an attachment read")
        staleOwner.live = false
        await staleOwner.access.gate.release()
        do { _ = try await stale.value; XCTFail("Revoked editor owner returned file bytes") }
        catch {}
        let lateLease = await staleOwner.access.lastLease
        let lateCloses = await lateLease?.closeCount
        let reads = await staleOwner.reader.calls
        XCTAssertEqual(lateCloses, 1)
        XCTAssertEqual(reads, 0)
    }

    func testExactConsentLoadsOneReadOnlySnapshotAndCannotReplayOrReplace() async throws {
        let f = try PreviewHarness(); XCTAssertTrue(f.request())
        let id = try XCTUnwrap(f.store.consent?.id)
        XCTAssertTrue(f.store.confirmConsent(id: id)); XCTAssertFalse(f.store.confirmConsent(id: id))
        await f.store.drain()
        XCTAssertEqual(f.store.state, .preview)
        XCTAssertEqual(f.store.document?.text, "line\r\nnext\n")
        XCTAssertEqual(f.store.session?.mode, .readOnlySnapshot)
        XCTAssertFalse(f.request())
        let oldSession = try XCTUnwrap(f.store.session)
        f.store.closePreview()
        XCTAssertTrue(oldSession.isClosed); XCTAssertNil(f.store.document)
        XCTAssertEqual(f.budget.snapshot().count(.contentPreview), 0)
        XCTAssertTrue(f.request()); XCTAssertFalse(f.store.confirmConsent(id: id))
        f.store.closePreview()
    }

    func testChangedOwnerBeforeConsentDoesNotMint() async throws {
        let f = try PreviewHarness(); XCTAssertTrue(f.request()); f.live = false
        XCTAssertFalse(f.store.confirmConsent(id: try XCTUnwrap(f.store.consent?.id)))
        let calls = await f.access.calls
        XCTAssertEqual(calls, 0); XCTAssertEqual(f.store.state, .idle)
        XCTAssertEqual(f.budget.snapshot().count(.contentPreview), 0)
    }

    func testCancellationDuringLeaseMintHoldsSlotAndDrainsLateHandle() async throws {
        let f = try PreviewHarness(); await f.access.gate.hold()
        XCTAssertTrue(f.request()); XCTAssertTrue(f.confirm())
        await f.access.gate.waitUntilEntered()
        f.store.closePreview()
        XCTAssertEqual(f.store.state, .cancelling); XCTAssertFalse(f.request())
        XCTAssertEqual(f.budget.snapshot().count(.contentPreview), 1)
        var drained = false
        let task = Task { await f.store.drain(); drained = true }
        await Task.yield(); XCTAssertFalse(drained)
        await f.access.gate.release(); await task.value
        let lease = await f.access.lastLease, reads = await f.reader.calls
        let closes = await lease?.closeCount
        XCTAssertEqual(closes, 1); XCTAssertEqual(reads, 0)
        XCTAssertEqual(f.store.state, .idle); XCTAssertNil(f.store.document)
        XCTAssertEqual(f.budget.snapshot().count(.contentPreview), 0)
    }

    func testRetirementDuringActualReadWaitsForCleanupAndNeverPublishes() async throws {
        let f = try PreviewHarness(); await f.reader.gate.hold()
        XCTAssertTrue(f.request()); XCTAssertTrue(f.confirm())
        await f.reader.gate.waitUntilEntered()
        f.store.retire(); f.store.retire()
        XCTAssertEqual(f.store.state, .closed)
        XCTAssertEqual(f.budget.snapshot().count(.contentPreview), 1)
        await f.reader.gate.release(); await f.store.drain()
        XCTAssertNil(f.store.document); XCTAssertFalse(f.request())
        XCTAssertEqual(f.budget.snapshot().count(.contentPreview), 0)
        let lease = await f.access.lastLease, closes = await lease?.closeCount
        XCTAssertEqual(closes, 1)
    }

    func testOwnerBecomingStaleWithoutExplicitCancelStillDropsLateResultAndSlot() async throws {
        let f = try PreviewHarness(); await f.reader.gate.hold()
        XCTAssertTrue(f.request()); XCTAssertTrue(f.confirm())
        await f.reader.gate.waitUntilEntered(); f.live = false
        await f.reader.gate.release(); await f.store.drain()
        XCTAssertNil(f.store.document); XCTAssertEqual(f.store.state, .idle)
        XCTAssertEqual(f.budget.snapshot().count(.contentPreview), 0)
    }

    func testWrongSourceAndModifiedReaderResultsAreNeverPublished() async throws {
        for result in [PreviewReader.ResultMode.wrongSource, .modified] {
            let f = try PreviewHarness(); await f.reader.setResult(result)
            XCTAssertTrue(f.request()); XCTAssertTrue(f.confirm()); await f.store.drain()
            XCTAssertNil(f.store.document); XCTAssertEqual(f.store.state, .failed)
            XCTAssertNotNil(f.store.errorMessage)
            XCTAssertEqual(f.budget.snapshot().count(.contentPreview), 0)
            f.store.closePreview(); XCTAssertTrue(f.request()); f.store.closePreview()
        }
    }

    func testDecodeFailureIsVisibleAndDoesNotRetainSlotOrPartialContent() async throws {
        let f = try PreviewHarness(); await f.reader.setResult(.invalidUTF8)
        XCTAssertTrue(f.request()); XCTAssertTrue(f.confirm()); await f.store.drain()
        XCTAssertEqual(f.store.state, .failed); XCTAssertNil(f.store.document)
        XCTAssertTrue(f.store.errorMessage?.contains("UTF-8") == true)
        XCTAssertEqual(f.budget.snapshot().count(.contentPreview), 0)
    }

    func testFourProcessSlotsAndOneWindowSlotIncludePendingConsent() throws {
        let budget = ProjectResourceBudget()
        let fixtures = try (0..<5).map { _ in try PreviewHarness(budget: budget) }
        for f in fixtures.prefix(4) { XCTAssertTrue(f.request()) }
        XCTAssertFalse(fixtures[4].request())
        XCTAssertEqual(budget.snapshot().count(.contentPreview), 4)
        let otherOwner = try PreviewHarness(window: fixtures[0].window, budget: budget)
        fixtures[1].store.closePreview()
        XCTAssertFalse(otherOwner.request(), "One window cannot double its slot by creating another broker")
        XCTAssertTrue(fixtures[4].request())
        for f in fixtures { f.store.closePreview() }
        XCTAssertEqual(budget.snapshot().count(.contentPreview), 0)
    }

    func testUnobservedSpecialAndWrongWindowEntriesNeverReserveOrRead() async throws {
        let f = try PreviewHarness()
        for kind in [ProjectEntryKind.directory, .symbolicLink, .finderAlias, .special, .unknown] {
            let entry = try ProjectEntry(id: f.entry.id, kind: kind, fileIdentity: f.entry.fileIdentity)
            XCTAssertFalse(f.store.request(selection: f.selection, entry: entry, paneID: f.pane,
                authorityEpoch: f.epoch, isCurrent: { true }))
        }
        let unobserved = try ProjectEntry(id: f.entry.id, kind: .regularFile)
        XCTAssertFalse(f.store.request(selection: f.selection, entry: unobserved, paneID: f.pane,
            authorityEpoch: f.epoch, isCurrent: { true }))
        let other = try PreviewHarness()
        XCTAssertFalse(f.store.request(selection: other.selection, entry: other.entry, paneID: other.pane,
            authorityEpoch: f.epoch, isCurrent: { true }))
        XCTAssertEqual(f.budget.snapshot().reservations, 0)
        let calls = await f.access.calls; XCTAssertEqual(calls, 0)
    }

    func testAuthorizationCopiedFromBrokerCannotMintTwiceAndRevokesWithOwner() async throws {
        let f = try PreviewHarness(); await f.reader.gate.hold()
        XCTAssertTrue(f.request()); XCTAssertTrue(f.confirm()); await f.reader.gate.waitUntilEntered()
        let captured = await f.access.authorizationValue()
        let authorization = try XCTUnwrap(captured)
        try authorization.claimMint()
        XCTAssertThrowsError(try authorization.claimMint())
        try await authorization.validateOwner()
        f.store.closePreview()
        do { try await authorization.validateOwner(); XCTFail("Revoked owner remained authorized") } catch {}
        await f.reader.gate.release(); await f.store.drain()
    }

    func testConsentNamesDistinguishInvalidBytesAndLiteralEscapeSpelling() throws {
        let first = try ProjectRawName(bytes: Data([0xFF]))
        let second = try ProjectRawName(bytes: Data([0xFE]))
        let literal = try ProjectRawName(bytes: Data("\\xFF".utf8))
        XCTAssertEqual(first.displayName, second.displayName)
        XCTAssertNotEqual(ProjectFilePreviewStore.consentName(first), ProjectFilePreviewStore.consentName(second))
        XCTAssertNotEqual(ProjectFilePreviewStore.consentName(first), ProjectFilePreviewStore.consentName(literal))
    }

    func testEditCopyTransfersExactBytesToFreshDetachedSessionWithoutRereading() async throws {
        let f = try PreviewHarness(); XCTAssertTrue(f.request()); XCTAssertTrue(f.confirm()); await f.store.drain()
        let preview = try XCTUnwrap(f.store.session), consent = try XCTUnwrap(f.store.consent)
        let document = preview.document
        let editors = EditorWindowStore(windowID: f.window, budget: f.budget)
        try editors.ensurePane(paneID: f.pane)
        let copy = try f.store.editCopy(into: editors, previewID: consent.id, documentID: document.id, paneID: f.pane)
        XCTAssertNotEqual(copy.id, document.id)
        XCTAssertFalse(copy.session === preview)
        XCTAssertEqual(copy.session.mode, .editable); XCTAssertEqual(copy.sourceStatus, .detachedSnapshot)
        XCTAssertEqual(copy.document.baseline.bytes, document.baseline.bytes)
        XCTAssertEqual(copy.document.source, document.source)
        XCTAssertEqual(copy.capturedSourceDisplayPath, "/Users/test/Project/source.swift")
        XCTAssertTrue(preview.isClosed); XCTAssertEqual(f.store.state, .idle)
        XCTAssertNil(f.store.document)
        XCTAssertEqual(f.budget.snapshot().count(.contentPreview), 0)
        XCTAssertEqual(f.budget.snapshot().count(.editorBuffer), 1)
        let reads = await f.reader.calls, mints = await f.access.calls
        XCTAssertEqual(reads, 1); XCTAssertEqual(mints, 1)
        XCTAssertThrowsError(try f.store.editCopy(into: editors, previewID: consent.id, documentID: document.id, paneID: f.pane))
        XCTAssertEqual(editors.pane(paneID: f.pane)?.buffers.count, 1)
        try copy.session.replaceText("in-memory change")
        XCTAssertTrue(copy.isModified); XCTAssertEqual(document.text, "line\r\nnext\n")
    }

    func testEditCopyWrongTokenDocumentWindowPaneAndMissingOwnerLeavePreviewUntouched() async throws {
        let f = try PreviewHarness(); XCTAssertTrue(f.request()); XCTAssertTrue(f.confirm()); await f.store.drain()
        let preview = try XCTUnwrap(f.store.session), consent = try XCTUnwrap(f.store.consent)
        let editors = EditorWindowStore(windowID: f.window, budget: f.budget)
        XCTAssertThrowsError(try f.store.editCopy(into: editors, previewID: consent.id, documentID: preview.document.id, paneID: f.pane))
        try editors.ensurePane(paneID: f.pane)
        XCTAssertThrowsError(try f.store.editCopy(into: editors, previewID: UUID(), documentID: preview.document.id, paneID: f.pane))
        XCTAssertThrowsError(try f.store.editCopy(into: editors, previewID: consent.id, documentID: UUID(), paneID: f.pane))
        XCTAssertThrowsError(try f.store.editCopy(into: editors, previewID: consent.id, documentID: preview.document.id, paneID: UUID()))
        let other = EditorWindowStore(windowID: UUID(), budget: f.budget)
        try other.ensurePane(paneID: f.pane)
        XCTAssertThrowsError(try f.store.editCopy(into: other, previewID: consent.id, documentID: preview.document.id, paneID: f.pane))
        XCTAssertTrue(f.store.session === preview); XCTAssertFalse(preview.isClosed)
        XCTAssertEqual(f.store.state, .preview)
        XCTAssertEqual(f.budget.snapshot().count(.contentPreview), 1)
        XCTAssertEqual(f.budget.snapshot().count(.editorBuffer), 0)
    }

    func testEditCopyCapacityAndSuspensionFailuresPreserveOriginalPreview() async throws {
        let f = try PreviewHarness(); XCTAssertTrue(f.request()); XCTAssertTrue(f.confirm()); await f.store.drain()
        let preview = try XCTUnwrap(f.store.session), consent = try XCTUnwrap(f.store.consent)
        let editors = EditorWindowStore(windowID: f.window, budget: f.budget)
        try editors.ensurePane(paneID: f.pane)
        editors.suspendEditing(true)
        XCTAssertThrowsError(try f.store.editCopy(into: editors, previewID: consent.id, documentID: preview.document.id, paneID: f.pane))
        editors.suspendEditing(false)
        for _ in 0..<8 { try editors.insertCopy(document: preview.document, displayName: "copy", paneID: f.pane) }
        XCTAssertThrowsError(try f.store.editCopy(into: editors, previewID: consent.id, documentID: preview.document.id, paneID: f.pane))
        XCTAssertTrue(f.store.session === preview); XCTAssertFalse(preview.isClosed)
        XCTAssertEqual(f.store.state, .preview)
        XCTAssertEqual(f.budget.snapshot().count(.contentPreview), 1)
        XCTAssertEqual(f.budget.snapshot().count(.editorBuffer), 8)
    }

    func testOldEditCopyActionCannotConsumeNewPreviewOrReviveClosedOwner() async throws {
        let f = try PreviewHarness(); XCTAssertTrue(f.request()); XCTAssertTrue(f.confirm()); await f.store.drain()
        let oldDocument = try XCTUnwrap(f.store.document), oldConsent = try XCTUnwrap(f.store.consent)
        let editors = EditorWindowStore(windowID: f.window, budget: f.budget)
        try editors.ensurePane(paneID: f.pane)
        f.store.closePreview()
        XCTAssertTrue(f.request()); XCTAssertTrue(f.confirm()); await f.store.drain()
        let current = try XCTUnwrap(f.store.session)
        XCTAssertThrowsError(try f.store.editCopy(into: editors, previewID: oldConsent.id, documentID: oldDocument.id, paneID: f.pane))
        XCTAssertTrue(f.store.session === current)
        let consent = try XCTUnwrap(f.store.consent)
        f.store.retire()
        XCTAssertThrowsError(try f.store.editCopy(into: editors, previewID: consent.id, documentID: current.document.id, paneID: f.pane))
        XCTAssertTrue(editors.pane(paneID: f.pane)?.buffers.isEmpty == true)
        XCTAssertEqual(f.budget.snapshot().count(.editorBuffer), 0)
    }
}

@MainActor
private final class PreviewHarness {
    let window: UUID, pane = UUID(), epoch = UUID()
    let budget: ProjectResourceBudget
    let access = PreviewAccess(), reader = PreviewReader()
    let store: ProjectFilePreviewStore
    let selection: ProjectSelectionContext
    let entry: ProjectEntry
    var live = true
    init(window: UUID = UUID(), budget: ProjectResourceBudget = ProjectResourceBudget(),
         rootPath: String = "/Users/test/Project") throws {
        self.window = window; self.budget = budget
        let grant = ProjectGrantID(), root = try ProjectFileIdentity(bytes: Data([1]))
        selection = ProjectSelectionContext(requestID: UUID(), windowID: window, profileID: LocalProfileID(),
            grantID: grant, grantRevision: 1, rootIdentity: root, displayName: "Project", persistence: .sessionOnly, capturedRootDisplayPath: rootPath)
        entry = try ProjectEntry(id: .init(grantID: grant, relativePath: ProjectRelativePath(components: [ProjectRawName(bytes: Data("source.swift".utf8))])),
            kind: .regularFile, fileIdentity: ProjectFileIdentity(bytes: Data([2])))
        store = ProjectFilePreviewStore(windowID: window, access: access, reader: reader, budget: budget)
    }
    func request() -> Bool { store.request(selection: selection, entry: entry, paneID: pane, authorityEpoch: epoch, isCurrent: { [weak self] in self?.live == true }) }
    func confirm() -> Bool { store.consent.map { store.confirmConsent(id: $0.id) } ?? false }
}

private actor PreviewGate {
    private var held = false, entered = false
    private var pending: CheckedContinuation<Void, Never>?
    private var observers: [CheckedContinuation<Void, Never>] = []
    func hold() { held = true }
    func enter() async {
        entered = true
        let observers = observers; self.observers.removeAll(); observers.forEach { $0.resume() }
        if held { await withCheckedContinuation { pending = $0 } }
    }
    func waitUntilEntered() async { if !entered { await withCheckedContinuation { observers.append($0) } } }
    func release() { held = false; pending?.resume(); pending = nil }
}

private actor PreviewAccess: ProjectContentAccessServing {
    let gate = PreviewGate()
    private(set) var calls = 0
    private(set) var lastLease: PreviewLease?
    private var authorization: ProjectFileReadAuthorization?
    func authorizationValue() -> ProjectFileReadAuthorization? { authorization }
    func contentLease(authorization: ProjectFileReadAuthorization) async throws -> any ProjectContentReadLease {
        calls += 1; self.authorization = authorization
        await gate.enter()
        let lease = PreviewLease(source: authorization.source)
        lastLease = lease; return lease
    }
}

private actor PreviewLease: ProjectContentReadLease {
    nonisolated let source: EditorSourceBinding
    nonisolated let descriptor: Int32 = -1
    private var claimed = false
    private(set) var closeCount = 0
    init(source: EditorSourceBinding) { self.source = source }
    func claim() throws { guard !claimed, closeCount == 0 else { throw ProjectError.cancelled }; claimed = true }
    func validate() throws { guard closeCount == 0 else { throw ProjectError.cancelled } }
    func close() { closeCount += 1 }
}

private actor PreviewReader: ProjectFileContentReading {
    enum ResultMode { case valid, wrongSource, modified, invalidUTF8 }
    let gate = PreviewGate()
    private(set) var calls = 0
    private var result: ResultMode = .valid
    func setResult(_ mode: ResultMode) { result = mode }
    func read(consuming lease: any ProjectContentReadLease) async throws -> EditorDocument {
        calls += 1
        try await lease.claim()
        await gate.enter()
        await lease.close()
        if result == .invalidUTF8 { throw EditorTextError.invalidUTF8 }
        var document = EditorDocument(source: result == .wrongSource ? nil : lease.source,
            baseline: try EditorTextCodec.decode(Data("line\r\nnext\n".utf8)))
        if result == .modified { try document.replaceText("different") }
        return document
    }
}

extension ProjectFilePreviewStoreTests {
    func testOpenInEditorTransfersExactPreviewIntoFreshEligibleLifetime() async throws {
        let f = try PreviewHarness(); XCTAssertTrue(f.request()); XCTAssertTrue(f.confirm()); await f.store.drain()
        let preview = try XCTUnwrap(f.store.session), consent = try XCTUnwrap(f.store.consent)
        let editors = EditorWindowStore(windowID: f.window, budget: f.budget)
        let pane = try editors.ensurePane(paneID: f.pane)
        let opened = try f.store.openInEditor(into: editors, previewID: consent.id, documentID: preview.document.id, paneID: f.pane)
        XCTAssertNotEqual(opened.id, preview.document.id)
        XCTAssertFalse(opened.session === preview)
        XCTAssertTrue(preview.isClosed)
        XCTAssertEqual(opened.document.baseline.bytes, preview.document.baseline.bytes)
        XCTAssertEqual(opened.document.source, consent.source)
        XCTAssertEqual(opened.sourceStatus, .suppliedBytes)
        XCTAssertTrue(editors.isSourceSaveEligible(bufferID: opened.id, paneID: f.pane))
        XCTAssertTrue(pane.selectedBuffer === opened)
        XCTAssertEqual(f.store.state, .idle)
        XCTAssertEqual(f.budget.snapshot().count(.contentPreview), 0)
        XCTAssertEqual(f.budget.snapshot().count(.editorBuffer), 1)
        let reads = await f.reader.calls, mints = await f.access.calls
        XCTAssertEqual(reads, 1); XCTAssertEqual(mints, 1)
        XCTAssertThrowsError(try f.store.openInEditor(into: editors, previewID: consent.id, documentID: preview.document.id, paneID: f.pane))
        try opened.session.replaceText("edit source")
        XCTAssertTrue(opened.isModified)
        pane.retireAfterWindowPreflight()
    }

    func testGenericSourceInsertionAndDetachedCopyCannotAcquireProductionEligibility() async throws {
        let f = try PreviewHarness(); XCTAssertTrue(f.request()); XCTAssertTrue(f.confirm()); await f.store.drain()
        let preview = try XCTUnwrap(f.store.session), consent = try XCTUnwrap(f.store.consent)
        let editors = EditorWindowStore(windowID: f.window, budget: f.budget)
        let pane = try editors.ensurePane(paneID: f.pane)
        let generic = try pane.insert(EditorDocument(source: consent.source, baseline: preview.document.baseline), displayName: "arbitrary")
        XCTAssertFalse(editors.isSourceSaveEligible(bufferID: generic.id, paneID: f.pane))
        let copy = try f.store.editCopy(into: editors, previewID: consent.id, documentID: preview.document.id, paneID: f.pane)
        XCTAssertFalse(editors.isSourceSaveEligible(bufferID: copy.id, paneID: f.pane))
        XCTAssertEqual(copy.sourceStatus, .detachedSnapshot)
        pane.retireAfterWindowPreflight()
    }

    func testOpenInEditorRequiresCurrentOwnerAndExactPreviewTuple() async throws {
        let f = try PreviewHarness(); XCTAssertTrue(f.request()); XCTAssertTrue(f.confirm()); await f.store.drain()
        let preview = try XCTUnwrap(f.store.session), consent = try XCTUnwrap(f.store.consent)
        let editors = EditorWindowStore(windowID: f.window, budget: f.budget)
        let pane = try editors.ensurePane(paneID: f.pane)
        for (previewID, documentID, paneID) in [(UUID(), preview.document.id, f.pane), (consent.id, UUID(), f.pane), (consent.id, preview.document.id, UUID())] {
            XCTAssertThrowsError(try f.store.openInEditor(into: editors, previewID: previewID, documentID: documentID, paneID: paneID))
        }
        let foreign = EditorWindowStore(windowID: UUID(), budget: f.budget)
        try foreign.ensurePane(paneID: f.pane)
        XCTAssertThrowsError(try f.store.openInEditor(into: foreign, previewID: consent.id, documentID: preview.document.id, paneID: f.pane))
        f.live = false
        XCTAssertThrowsError(try f.store.openInEditor(into: editors, previewID: consent.id, documentID: preview.document.id, paneID: f.pane))
        XCTAssertTrue(pane.buffers.isEmpty)
        XCTAssertTrue(f.store.session === preview)
        XCTAssertFalse(preview.isClosed)
        f.store.closePreview()
    }

    func testOpenInEditorAdmissionFailuresPreservePreviewAndExistingBuffers() async throws {
        let f = try PreviewHarness(); XCTAssertTrue(f.request()); XCTAssertTrue(f.confirm()); await f.store.drain()
        let preview = try XCTUnwrap(f.store.session), consent = try XCTUnwrap(f.store.consent)
        let editors = EditorWindowStore(windowID: f.window, budget: f.budget)
        let pane = try editors.ensurePane(paneID: f.pane)
        editors.suspendEditing(true)
        XCTAssertThrowsError(try f.store.openInEditor(into: editors, previewID: consent.id, documentID: preview.document.id, paneID: f.pane))
        editors.suspendEditing(false)
        for _ in 0..<EditorPaneStore.maximumBufferCount { _ = try pane.createUntitledDraft() }
        let selected = pane.selectedBufferID
        XCTAssertThrowsError(try f.store.openInEditor(into: editors, previewID: consent.id, documentID: preview.document.id, paneID: f.pane))
        XCTAssertEqual(pane.buffers.count, EditorPaneStore.maximumBufferCount)
        XCTAssertEqual(pane.selectedBufferID, selected)
        XCTAssertTrue(f.store.session === preview)
        XCTAssertFalse(preview.isClosed)
        f.store.closePreview(); pane.retireAfterWindowPreflight()
    }

    func testObservationInvalidationDuringBufferPublicationRollsBackCandidate() async throws {
        for action in 0..<3 {
            let f = try PreviewHarness(); XCTAssertTrue(f.request()); XCTAssertTrue(f.confirm()); await f.store.drain()
            let preview = try XCTUnwrap(f.store.session), consent = try XCTUnwrap(f.store.consent)
            let editors = EditorWindowStore(windowID: f.window, budget: f.budget)
            let pane = try editors.ensurePane(paneID: f.pane)
            withObservationTracking { _ = pane.buffers } onChange: {
                MainActor.assumeIsolated {
                    switch action {
                    case 0: f.store.closePreview()
                    case 1: pane.detachSources()
                    default: pane.retireAfterWindowPreflight()
                    }
                }
            }
            try autoreleasepool {
                XCTAssertThrowsError(try f.store.openInEditor(into: editors, previewID: consent.id, documentID: preview.document.id, paneID: f.pane))
            }
            XCTAssertTrue(pane.buffers.isEmpty)
            XCTAssertNil(pane.selectedBufferID)
            // Native payload quota follows actual text-control deinit, checked below.
            f.store.closePreview(); pane.retireAfterWindowPreflight()
        }
    }

    func testObservationInvalidationDuringSelectionCannotLeaveEligibleBuffer() throws {
        let f = try PreviewHarness()
        let ready = expectation(description: "Supplied preview is ready")
        XCTAssertTrue(f.request()); XCTAssertTrue(f.confirm())
        Task { await f.store.drain(); ready.fulfill() }
        wait(for: [ready], timeout: 2)
        let preview = try XCTUnwrap(f.store.session), consent = try XCTUnwrap(f.store.consent)
        let editors = EditorWindowStore(windowID: f.window, budget: f.budget)
        let pane = try editors.ensurePane(paneID: f.pane)
        let observation = RejectedAdmissionPayloadObservation()
        let viewReleased = expectation(description: "Rejected admission native view deinitializes")
        let storageReleased = expectation(description: "Rejected admission native storage deinitializes")
        withObservationTracking { _ = pane.selectedBufferID } onChange: {
            MainActor.assumeIsolated {
                if let candidate = pane.buffers.first {
                    observation.buffer = candidate; observation.session = candidate.session
                    let host = NativeEditorMountView(); observation.host = host; host.bind(candidate.session)
                    observation.view = (host.subviews.first as? NSScrollView)?.documentView as? NSTextView
                    observation.storage = observation.view?.textStorage
                    if let view = observation.view, let storage = observation.storage {
                        EditorPayloadLifetimeObservation.observe(view, released: viewReleased)
                        EditorPayloadLifetimeObservation.observe(storage, released: storageReleased)
                    }
                }
                editors.detachSources()
            }
        }
        // Keep the synchronous native-release boundary used by the existing
        // payload lifetime harness; async test task pools can retain storage.
        try EditorPayloadLifetimeObservation.releaseView(viewReleased, releaseOwners: {
            XCTAssertThrowsError(try f.store.openInEditor(into: editors, previewID: consent.id, documentID: preview.document.id, paneID: f.pane))
            XCTAssertTrue(pane.buffers.isEmpty)
            XCTAssertNil(pane.selectedBufferID)
            observation.host?.unbind(); observation.host = nil
        })
        EditorPayloadLifetimeObservation.assertReleased(storageReleased)
        autoreleasepool {
            XCTAssertNil(observation.buffer); XCTAssertNil(observation.session)
            XCTAssertNil(observation.view); XCTAssertNil(observation.storage)
        }
        XCTAssertEqual(f.budget.snapshot().count(.editorBuffer), 0)
        f.store.closePreview(); pane.retireAfterWindowPreflight()
    }

    func testDetachRevokesAdmissionAndFreshPreviewDoesNotReviveOldBuffer() async throws {
        let f = try PreviewHarness(), editors = EditorWindowStore(windowID: f.window, budget: f.budget)
        let pane = try editors.ensurePane(paneID: f.pane)
        XCTAssertTrue(f.request()); XCTAssertTrue(f.confirm()); await f.store.drain()
        let old = try f.store.openInEditor(into: editors, previewID: XCTUnwrap(f.store.consent?.id), documentID: XCTUnwrap(f.store.document?.id), paneID: f.pane)
        editors.detachSources()
        XCTAssertFalse(editors.isSourceSaveEligible(bufferID: old.id, paneID: f.pane))
        XCTAssertTrue(f.request()); XCTAssertTrue(f.confirm()); await f.store.drain()
        let fresh = try f.store.openInEditor(into: editors, previewID: XCTUnwrap(f.store.consent?.id), documentID: XCTUnwrap(f.store.document?.id), paneID: f.pane)
        XCTAssertNotEqual(old.sourceGeneration, fresh.sourceGeneration)
        XCTAssertFalse(editors.isSourceSaveEligible(bufferID: old.id, paneID: f.pane))
        XCTAssertTrue(editors.isSourceSaveEligible(bufferID: fresh.id, paneID: f.pane))
        pane.retireAfterWindowPreflight()
        XCTAssertFalse(editors.isSourceSaveEligible(bufferID: fresh.id, paneID: f.pane))
    }
}

@MainActor
private final class RejectedAdmissionPayloadObservation {
    var host: NativeEditorMountView?
    weak var buffer: EditorBufferStore?
    weak var session: NativeEditorSession?
    weak var view: NSTextView?
    weak var storage: NSTextStorage?
}


extension ProjectFilePreviewStoreTests {
    func testEditorIntentRequiresExactConsentAndTransfersOnlyOnceAfterReadCleanup() async throws {
        let f = try PreviewHarness()
        let editors = EditorWindowStore(windowID: f.window, budget: f.budget)
        let pane = try editors.ensurePane(paneID: f.pane)
        var completions = 0
        XCTAssertTrue(f.store.request(selection: f.selection, entry: f.entry, paneID: f.pane,
            authorityEpoch: f.epoch, opensInEditor: true, onReadReady: { previewID, documentID in
                completions += 1
                do {
                    _ = try f.store.openInEditor(into: editors, previewID: previewID,
                        documentID: documentID, paneID: f.pane)
                } catch { XCTFail("Verified editor transfer failed: \(error)") }
            }, isCurrent: { [weak f] in f?.live == true }))
        XCTAssertEqual(f.store.consent?.opensInEditor, true)
        XCTAssertEqual(completions, 0)
        XCTAssertTrue(pane.buffers.isEmpty)
        let initialReads = await f.reader.calls
        XCTAssertEqual(initialReads, 0)
        let consentID = try XCTUnwrap(f.store.consent?.id)
        XCTAssertFalse(f.store.confirmConsent(id: UUID()))
        XCTAssertTrue(f.store.confirmConsent(id: consentID))
        await f.store.drain()
        XCTAssertEqual(completions, 1)
        XCTAssertEqual(pane.selectedBuffer?.document.text, "line\r\nnext\n")
        XCTAssertTrue(pane.selectedBuffer.map { pane.isAdmittedSourceEditor($0.id) } == true)
        XCTAssertEqual(f.store.state, .idle)
        XCTAssertFalse(f.store.confirmConsent(id: consentID))
        XCTAssertEqual(completions, 1)
        let lease = await f.access.lastLease
        let closes = await lease?.closeCount
        XCTAssertEqual(closes, 1)
        pane.retireAfterWindowPreflight()
    }

    func testCancelledOrStaleEditorIntentNeverOpensAndDoesNotLeakIntoNextPreview() async throws {
        for cancelDuringRead in [false, true] {
            let f = try PreviewHarness()
            var completions = 0
            XCTAssertTrue(f.store.request(selection: f.selection, entry: f.entry, paneID: f.pane,
                authorityEpoch: f.epoch, opensInEditor: true, onReadReady: { _, _ in completions += 1 },
                isCurrent: { [weak f] in f?.live == true }))
            if cancelDuringRead {
                await f.reader.gate.hold()
                XCTAssertTrue(f.confirm())
                await f.reader.gate.waitUntilEntered()
                f.live = false
                await f.reader.gate.release()
                await f.store.drain()
            } else {
                XCTAssertTrue(f.store.cancelConsent(id: try XCTUnwrap(f.store.consent?.id)))
            }
            XCTAssertEqual(completions, 0)
            XCTAssertEqual(f.store.state, .idle)
            f.live = true
            XCTAssertTrue(f.request()); XCTAssertTrue(f.confirm())
            await f.store.drain()
            XCTAssertEqual(f.store.state, .preview)
            XCTAssertEqual(f.store.consent?.opensInEditor, false)
            XCTAssertEqual(completions, 0)
            f.store.closePreview()
        }
    }
}
