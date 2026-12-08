import Foundation
import FusionCore
import XCTest
@testable import FusionMac

/// Model-only window lifetime tests. No app, native window, folder picker or OS grant.
@MainActor
final class WorkspaceCloseDrainTests: XCTestCase {
    func testAlreadyClosedWindowRemainsAQuitDrainParticipantUntilActualCleanupCompletes() async throws {
        let access = CloseDrainAccess(), workspace = WorkspaceStore()
        let budget = ProjectResourceBudget()
        workspace.projects = ProjectWindowStore(access: access, reader: LocalDirectoryReader(budget: budget), budget: budget)
        workspace.nativeCloseIsProtected = { true }
        XCTAssertTrue(workspace.requestNativeWindowClose(retry: {}))
        let closing = try XCTUnwrap(workspace.finishNativeClose())
        await access.waitForClose()
        XCTAssertTrue(workspace.isClosed)
        let preparation = try XCTUnwrap(workspace.prepareForNativeQuit())
        XCTAssertFalse(preparation.hasUnsavedChanges)
        XCTAssertTrue(preparation.isCurrent()); XCTAssertTrue(preparation.freeze())
        let started = CloseDrainSignal()
        var completed = false
        let draining = Task {
            started.send()
            let result = await preparation.drain()
            completed = true
            return result
        }
        await started.wait()
        XCTAssertFalse(completed, "Closed presentation is not proof that its access cleanup finished")
        await access.release()
        let outcome = await closing.value
        let drained = await draining.value
        XCTAssertFalse(outcome.cleanupWarning); XCTAssertTrue(drained)
        XCTAssertTrue(completed)
    }

    func testClosedWindowCleanupFailureIsNotReportedAsSuccessfulQuitDrain() async throws {
        let access = CloseDrainAccess(failClose: true), workspace = WorkspaceStore()
        let budget = ProjectResourceBudget()
        workspace.projects = ProjectWindowStore(access: access, reader: LocalDirectoryReader(budget: budget), budget: budget)
        workspace.nativeCloseIsProtected = { true }
        let closing = try XCTUnwrap(workspace.finishNativeClose())
        await access.waitForClose()
        let preparation = try XCTUnwrap(workspace.prepareForNativeQuit())
        await access.release()
        let outcome = await closing.value
        let drained = await preparation.drain()
        XCTAssertTrue(outcome.cleanupWarning)
        XCTAssertFalse(drained)
        XCTAssertNotNil(workspace.projects?.errorMessage)
    }

    func testFailedLiveQuitDrainKeepsCopiesAndUndoWhenCancelled() async throws {
        let access = CloseDrainAccess(failClose: true), workspace = WorkspaceStore()
        let budget = ProjectResourceBudget()
        let projects = ProjectWindowStore(access: access, reader: LocalDirectoryReader(budget: budget), budget: budget)
        workspace.projects = projects; workspace.nativeCloseIsProtected = { true }
        workspace.requestPreset(.chatCode)
        let pane = try XCTUnwrap(workspace.layout.panes.first(where: { $0.kind == .code })?.id)
        let document = EditorDocument(baseline: try EditorTextCodec.decode(Data("baseline".utf8)))
        let buffer = try projects.editors.insertCopy(document: document, displayName: "copy.txt", paneID: pane)
        try buffer.session.replaceText("retained work")
        let preparation = try XCTUnwrap(workspace.prepareForNativeQuit())
        XCTAssertTrue(preparation.freeze())
        let draining = Task { await preparation.drain() }
        await access.waitForClose()
        XCTAssertFalse(buffer.session.isClosed)
        await access.release()
        let result = await draining.value
        XCTAssertFalse(result)
        preparation.cancel()
        XCTAssertFalse(workspace.isInputFrozen); XCTAssertFalse(buffer.session.isClosed)
        XCTAssertEqual(buffer.document.text, "retained work")
        XCTAssertTrue(buffer.session.undo())
        XCTAssertEqual(buffer.document.text, "baseline")
    }
}

private actor CloseDrainAccess: ProjectAccessServing {
    private let failClose: Bool
    private var entered = false, released = false
    private var entryWaiters: [CheckedContinuation<Void, Never>] = []
    private var releaseWaiters: [CheckedContinuation<Void, Never>] = []
    init(failClose: Bool = false) { self.failClose = failClose }
    func waitForClose() async {
        if !entered { await withCheckedContinuation { entryWaiters.append($0) } }
    }
    func release() {
        released = true
        let waiters = releaseWaiters; releaseWaiters.removeAll()
        waiters.forEach { $0.resume() }
    }
    func closeWindow(_ windowID: UUID) async throws {
        entered = true
        let waiters = entryWaiters; entryWaiters.removeAll()
        waiters.forEach { $0.resume() }
        if !released { await withCheckedContinuation { releaseWaiters.append($0) } }
        if failClose { throw ProjectError.permissionLost }
    }
    func loadProfile() throws -> LocalProfileID { throw ProjectError.cancelled }
    func rememberedGrants() -> [ProjectGrantRecord] { [] }
    func prepareSelection(pickerURL: URL, windowID: UUID, requestID: UUID,
                          persistence: ProjectGrantPersistence) throws -> ProjectSelectionContext { throw ProjectError.cancelled }
    func publishSelection(_ selection: ProjectSelectionContext) throws -> ProjectSelectionContext { throw ProjectError.cancelled }
    func acknowledgeSelection(_ selection: ProjectSelectionContext) throws { throw ProjectError.cancelled }
    func cancelSelection(requestID: UUID, windowID: UUID) {}
    func childLease(grantID: ProjectGrantID, windowID: UUID) throws -> any ProjectReaderRootLease { throw ProjectError.cancelled }
    func forget(_ prior: ProjectGrantRecord) throws { throw ProjectError.cancelled }
}

@MainActor
private final class CloseDrainSignal {
    private var signalled = false
    private var waiters: [CheckedContinuation<Void, Never>] = []
    func send() { signalled = true; let pending = waiters; waiters.removeAll(); pending.forEach { $0.resume() } }
    func wait() async { if !signalled { await withCheckedContinuation { waiters.append($0) } } }
}
