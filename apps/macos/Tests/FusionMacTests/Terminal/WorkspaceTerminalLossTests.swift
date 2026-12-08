import AppKit
import Foundation
import FusionCore
import SwiftTerm
import XCTest
@testable import FusionMac

/// Real PTYs composed through the production WorkspaceStore close/quit paths.
/// Existing chat/code pane IDs stand in for the not-yet-exposed Terminal pane.
@MainActor
final class WorkspaceTerminalLossTests: XCTestCase {
    func testExitedTerminalClosesWithoutLiveJobReviewButStillRemovesOnlyAfterSettlement() async throws {
        let (workspace, root) = try fixture(twoPanes: true)
        let pane = workspace.layout.panes[1].id
        let renderer = try await start(workspace, root, pane: pane)
        try await renderer.session.stop(identity: renderer.identity)
        try await until { renderer.state == .exited }
        XCTAssertFalse(workspace.terminals.capture(paneIDs: [pane]).requiresStopReview)
        workspace.requestClose(pane)
        XCTAssertNil(workspace.pendingChange)
        await workspace.waitForTerminalLoss()
        XCTAssertFalse(workspace.layout.panes.contains { $0.id == pane })
        XCTAssertTrue(renderer.isDisposed)
        XCTAssertEqual(workspace.terminals.occupiedCount, 0)
    }

    func testExitedTerminalDoesNotSuppressUnsavedDraftReview() async throws {
        let (workspace, root) = try fixture(twoPanes: true)
        let pane = workspace.layout.panes[1].id
        let renderer = try await start(workspace, root, pane: pane)
        try await renderer.session.stop(identity: renderer.identity)
        try await until { renderer.state == .exited }
        workspace.drafts[pane] = "Keep this draft"
        workspace.requestClose(pane)
        XCTAssertNotNil(workspace.pendingChange)
        workspace.cancelPendingChange()
        XCTAssertTrue(workspace.layout.panes.contains { $0.id == pane })
        XCTAssertFalse(renderer.isDisposed)
        XCTAssertEqual(workspace.drafts[pane], "Keep this draft")
    }

    private enum TestFailure: Error { case timeout, missingHelper }
    private func fixture(twoPanes: Bool = false) throws -> (WorkspaceStore, URL) {
        let helper = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent(".build/debug/FusionTerminalBootstrap")
        guard FileManager.default.isExecutableFile(atPath: helper.path) else { throw TestFailure.missingHelper }
        let terminals = WorkspaceTerminalStore(resolveHelper: { helper })
        let workspace = WorkspaceStore(terminals: terminals)
        workspace.nativeCloseIsProtected = { true }
        if twoPanes { workspace.requestPreset(.twoChats) }
        let root = URL(fileURLWithPath: "/private/tmp/fusion-terminal-loss-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        addTeardownBlock {
            try? Data().write(to: root.appendingPathComponent("release-job"))
            _ = await terminals.finishClosedWindow()
        }
        return (workspace, root)
    }
    private func start(_ workspace: WorkspaceStore, _ root: URL, pane: UUID) async throws -> NativeTerminalRendererBinding {
        let started = await workspace.terminals.start(paneID: pane, project: .init(project: nil, grantID: nil, directory: root))
        XCTAssertTrue(started)
        let renderer = try XCTUnwrap(workspace.terminals.renderers[pane])
        try await until { renderer.state == .running }
        return renderer
    }
    private func until(_ condition: () async throws -> Bool) async throws {
        let deadline = ProcessInfo.processInfo.systemUptime + 8
        while ProcessInfo.processInfo.systemUptime < deadline {
            if try await condition() { return }
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        throw TestFailure.timeout
    }

    func testPaneCloseCancellationRetainsOwnerThenApprovedCloseWaitsForExit() async throws {
        let (workspace, root) = try fixture(twoPanes: true)
        let first = workspace.layout.panes[0].id, pane = workspace.layout.panes[1].id
        workspace.drafts[first] = "surviving draft"
        let renderer = try await start(workspace, root, pane: pane)
        workspace.requestClose(pane)
        XCTAssertTrue(workspace.pendingChange?.snapshot.terminals.hasSessions == true)
        workspace.cancelPendingChange()
        XCTAssertTrue(workspace.layout.panes.contains { $0.id == pane })
        XCTAssertTrue(workspace.terminals.renderers[pane] === renderer)
        XCTAssertFalse(renderer.isDisposed)
        workspace.requestClose(pane); workspace.confirmPendingChange()
        XCTAssertTrue(workspace.isInputFrozen)
        XCTAssertTrue(workspace.layout.panes.contains { $0.id == pane })
        await workspace.waitForTerminalLoss()
        XCTAssertFalse(workspace.layout.panes.contains { $0.id == pane })
        XCTAssertTrue(renderer.isDisposed)
        XCTAssertEqual(workspace.terminals.occupiedCount, 0)
        XCTAssertEqual(workspace.drafts[first], "surviving draft")
        XCTAssertFalse(workspace.isInputFrozen)
    }

    func testPresetStopsOnlyRemovedPaneAndKeepsSurvivingShell() async throws {
        let (workspace, root) = try fixture(twoPanes: true)
        let survivor = workspace.layout.panes[0].id, removed = workspace.layout.panes[1].id
        let a = try await start(workspace, root, pane: survivor)
        let b = try await start(workspace, root, pane: removed)
        workspace.requestPreset(.chat)
        workspace.confirmPendingChange()
        await workspace.waitForTerminalLoss()
        XCTAssertEqual(workspace.layout.panes.map(\.id), [survivor])
        XCTAssertTrue(b.isDisposed); XCTAssertFalse(a.isDisposed)
        let status = await a.session.snapshot()
        XCTAssertEqual(status.state, .running)
        XCTAssertTrue(workspace.terminals.renderers[survivor] === a)
        XCTAssertEqual(workspace.terminals.occupiedCount, 1)
    }

    func testNativeWindowVetoRetainsStoppedRendererAndRetryDisposesOnlyOnActualClose() async throws {
        let (workspace, root) = try fixture()
        let pane = workspace.layout.panes[0].id
        let renderer = try await start(workspace, root, pane: pane)
        var retries = 0
        XCTAssertFalse(workspace.requestNativeWindowClose(retry: { retries += 1 }))
        workspace.confirmPendingChange()
        await workspace.waitForTerminalLoss()
        XCTAssertEqual(retries, 1)
        XCTAssertFalse(workspace.isClosed); XCTAssertFalse(workspace.isInputFrozen)
        XCTAssertFalse(renderer.isDisposed)
        let stopped = await renderer.session.snapshot()
        XCTAssertEqual(stopped.state, .exited)
        var permitted = false
        XCTAssertFalse(workspace.requestNativeWindowClose(retry: {
            permitted = workspace.requestNativeWindowClose(retry: {})
        }))
        workspace.confirmPendingChange()
        await workspace.waitForTerminalLoss()
        XCTAssertTrue(permitted)
        XCTAssertFalse(renderer.isDisposed)
        let cleanup = try XCTUnwrap(workspace.finishNativeClose())
        let result = await cleanup.value
        XCTAssertFalse(result.cleanupWarning)
        XCTAssertTrue(renderer.isDisposed); XCTAssertTrue(workspace.isClosed)
    }

    func testTextCompositionBlocksPaneWindowAndQuitWithoutStoppingShell() async throws {
        let (workspace, root) = try fixture(twoPanes: true)
        let pane = workspace.layout.panes[1].id
        let renderer = try await start(workspace, root, pane: pane)
        let view = renderer.hostView as! TerminalView
        view.setMarkedText("に", selectedRange: NSRange(location: 1, length: 0), replacementRange: NSRange(location: NSNotFound, length: 0))
        workspace.requestClose(pane)
        XCTAssertNil(workspace.pendingChange)
        XCTAssertFalse(workspace.requestNativeWindowClose(retry: {}))
        XCTAssertNil(workspace.prepareForNativeQuit())
        XCTAssertFalse(workspace.canChangeWorkPanelPresentation)
        let status = await renderer.session.snapshot()
        XCTAssertEqual(status.state, .running); XCTAssertFalse(status.inputFrozen)
        view.unmarkText()
    }

    func testLaterWorkspaceFailedQuiescenceRestoresBothWindowsWithoutStop() async throws {
        let (first, aRoot) = try fixture(), (second, bRoot) = try fixture()
        let a = try await start(first, aRoot, pane: first.layout.panes[0].id)
        let b = try await start(second, bRoot, pane: second.layout.panes[0].id)
        let foreign = UUID()
        try await b.session.holdInput(identity: b.identity, attemptID: foreign)
        let coordinator = NativeQuitCoordinator { _, reply in reply(.dontSave) }
        let firstID = UUID(uuidString: "00000000-0000-0000-0000-000000000001")!
        let secondID = UUID(uuidString: "00000000-0000-0000-0000-000000000002")!
        coordinator.register(id: firstID, owner: first) { first.prepareForNativeQuit() }
        coordinator.register(id: secondID, owner: second) { second.prepareForNativeQuit() }
        var reply: Bool?
        XCTAssertEqual(coordinator.requestTermination { reply = $0 }, .terminateLater)
        try await until { reply != nil }
        XCTAssertEqual(reply, false)
        XCTAssertFalse(first.isInputFrozen); XCTAssertFalse(second.isInputFrozen)
        let firstState = await a.session.snapshot(), secondState = await b.session.snapshot()
        XCTAssertEqual(firstState.state, .running); XCTAssertEqual(secondState.state, .running)
        XCTAssertNil(firstState.inputHoldAttemptID)
        XCTAssertEqual(secondState.inputHoldAttemptID, foreign)
        try await b.session.releaseInputHold(identity: b.identity, attemptID: foreign)
    }

    func testIncompleteCleanupKeepsEditorDraftAndPaneThenRetryCloses() async throws {
        let (workspace, root) = try fixture()
        workspace.projects = NativeProjectServices(profileID: LocalProfileID()).makeWindow()
        workspace.requestPreset(.chatCode)
        let pane = try XCTUnwrap(workspace.layout.panes.first(where: { $0.kind == .code })?.id)
        let document = EditorDocument(baseline: try EditorTextCodec.decode(Data("baseline".utf8)))
        let buffer = try XCTUnwrap(workspace.projects).editors.insertCopy(document: document, displayName: "kept.txt", paneID: pane)
        try buffer.session.replaceText("unsaved work survives failed close")
        let renderer = try await start(workspace, root, pane: pane)
        let job = root.appendingPathComponent("qa-keep-running")
        try FileManager.default.moveItem(at: await NativeTerminalJobFixture.compile(in: root), to: job)
        let release = root.appendingPathComponent("release-job")
        let command = NativeTerminalJobFixture.shellCommand(
            executable: job, arguments: ["resistant", release.path])
        try await renderer.session.write(Data("\(command) &\n".utf8), identity: renderer.identity)
        try await until {
            let terminal = (renderer.hostView as! TerminalView).getTerminal()
            return (0..<terminal.rows).contains { row in
                terminal.getLine(row: row)?.translateToString(trimRight: true, skipNullCellsFollowingWide: true, characterProvider: { terminal.getCharacter(for: $0) }).contains("SID=\(renderer.session.originalPID)") == true
            }
        }
        workspace.requestClose(pane); workspace.confirmPendingChange()
        await workspace.waitForTerminalLoss()
        XCTAssertTrue(workspace.layout.panes.contains { $0.id == pane })
        XCTAssertFalse(buffer.session.isClosed)
        XCTAssertEqual(buffer.document.text, "unsaved work survives failed close")
        XCTAssertFalse(renderer.isDisposed); XCTAssertNotNil(workspace.errorMessage)
        XCTAssertFalse(workspace.isInputFrozen)
        let warning = try XCTUnwrap(workspace.errorMessage)
        XCTAssertTrue(warning.contains("qa-keep-running"), warning)
        XCTAssertFalse(warning.contains(root.path))
        XCTAssertFalse(warning.contains("release-job"))
        try Data().write(to: release)
        try await until { await renderer.session.snapshot().state == .exited }
        workspace.requestClose(pane); workspace.confirmPendingChange()
        await workspace.waitForTerminalLoss()
        XCTAssertFalse(workspace.layout.panes.contains { $0.id == pane })
        XCTAssertTrue(buffer.session.isClosed); XCTAssertTrue(renderer.isDisposed)
    }

    func testNormalQuitNamesTheOwnedResistantProgramAndRetainsTheWindow() async throws {
        let (workspace, root) = try fixture()
        let renderer = try await start(workspace, root, pane: workspace.layout.panes[0].id)
        let job = root.appendingPathComponent("qa-keep-running")
        try FileManager.default.moveItem(at: await NativeTerminalJobFixture.compile(in: root), to: job)
        let release = root.appendingPathComponent("release-job")
        let command = NativeTerminalJobFixture.shellCommand(executable: job, arguments: ["resistant", release.path])
        try await renderer.session.write(Data("\(command) &\n".utf8), identity: renderer.identity)
        try await until {
            let terminal = (renderer.hostView as! TerminalView).getTerminal()
            return (0..<terminal.rows).contains { row in
                terminal.getLine(row: row)?.translateToString(trimRight: true, skipNullCellsFollowingWide: true,
                    characterProvider: { terminal.getCharacter(for: $0) }).contains("SID=\(renderer.session.originalPID)") == true
            }
        }
        let coordinator = NativeQuitCoordinator { _, reply in reply(.dontSave) }
        coordinator.register(id: UUID(), owner: workspace,
            refusalReason: { workspace.nativeQuitRefusalReason }) { workspace.prepareForNativeQuit() }
        var reply: Bool?
        XCTAssertEqual(coordinator.requestTermination { reply = $0 }, .terminateLater)
        try await until { reply != nil }
        XCTAssertEqual(reply, false)
        XCTAssertFalse(workspace.isClosed)
        let warning = try XCTUnwrap(coordinator.errorMessage)
        XCTAssertEqual(warning, workspace.terminals.issue)
        XCTAssertTrue(warning.contains("qa-keep-running"), warning)
        XCTAssertFalse(warning.contains(root.path))
        XCTAssertFalse(warning.contains("release-job"))
        try Data().write(to: release)
        try await until { await renderer.session.snapshot().state == .exited }
    }

    func testForcedNativeCloseRetainsCleanupRegistrationAndNextQuitRetriesActualOwner() async throws {
        var workspace: WorkspaceStore?
        let root: URL
        do { let fixture = try fixture(); workspace = fixture.0; root = fixture.1 }
        weak var retainedWorkspace = workspace
        let renderer = try await start(try XCTUnwrap(workspace), root, pane: try XCTUnwrap(workspace).layout.panes[0].id)
        let job = try await NativeTerminalJobFixture.compile(in: root)
        let release = root.appendingPathComponent("release-job")
        let command = NativeTerminalJobFixture.shellCommand(
            executable: job, arguments: ["resistant", release.path])
        try await renderer.session.write(Data("\(command) &\n".utf8), identity: renderer.identity)
        try await until {
            let terminal = (renderer.hostView as! TerminalView).getTerminal()
            return (0..<terminal.rows).contains { row in
                terminal.getLine(row: row)?.translateToString(trimRight: true, skipNullCellsFollowingWide: true, characterProvider: { terminal.getCharacter(for: $0) }).contains("SID=\(renderer.session.originalPID)") == true
            }
        }
        let coordinator = NativeQuitCoordinator { _, reply in reply(.dontSave) }, id = UUID()
        var preparations = 0
        let registration = coordinator.register(id: id, owner: try XCTUnwrap(workspace)) { [weak workspace] in
            preparations += 1
            return workspace?.prepareForNativeQuit()
        }
        let closing = try XCTUnwrap(try XCTUnwrap(workspace).finishNativeClose()) // No approved close receipt.
        coordinator.retainClosedWindow(id: id, registrationID: registration, owner: try XCTUnwrap(workspace)) {
            let outcome = await closing.value
            return !outcome.cleanupWarning
        }
        workspace = nil // Only the application cleanup registration may retain this window.
        let initial = await closing.value
        XCTAssertTrue(initial.cleanupWarning)
        try await until { coordinator.errorMessage != nil }
        XCTAssertNotNil(retainedWorkspace)
        XCTAssertTrue(retainedWorkspace?.isClosed == true)
        XCTAssertEqual(retainedWorkspace?.terminals.occupiedCount, 1)
        XCTAssertFalse(renderer.isDisposed)
        // A first quit must still see this closed window and reject while its
        // resistant attached job lives, rather than pruning its registration.
        var firstReply: Bool?
        XCTAssertEqual(coordinator.requestTermination { firstReply = $0 }, .terminateLater)
        try await until { firstReply != nil }
        XCTAssertEqual(firstReply, false); XCTAssertEqual(preparations, 1)
        try Data().write(to: release)
        try await until { await renderer.session.snapshot().state == .exited }
        var nextReply: Bool?
        XCTAssertEqual(coordinator.requestTermination { nextReply = $0 }, .terminateLater)
        try await until { nextReply != nil }
        XCTAssertEqual(nextReply, true); XCTAssertEqual(preparations, 2)
        XCTAssertTrue(renderer.isDisposed); XCTAssertEqual(retainedWorkspace?.terminals.occupiedCount, 0)
    }

    func testQuitStopsBothWindowsButRetainsViewsUntilActualTermination() async throws {
        let (first, aRoot) = try fixture(), (second, bRoot) = try fixture()
        let a = try await start(first, aRoot, pane: first.layout.panes[0].id)
        let b = try await start(second, bRoot, pane: second.layout.panes[0].id)
        let coordinator = NativeQuitCoordinator { _, reply in reply(.dontSave) }
        coordinator.register(id: UUID(), owner: first) { first.prepareForNativeQuit() }
        coordinator.register(id: UUID(), owner: second) { second.prepareForNativeQuit() }
        var reply: Bool?
        XCTAssertEqual(coordinator.requestTermination { reply = $0 }, .terminateLater)
        try await until { reply != nil }
        XCTAssertEqual(reply, true)
        let aState = await a.session.snapshot(), bState = await b.session.snapshot()
        XCTAssertEqual(aState.state, .exited); XCTAssertEqual(bState.state, .exited)
        XCTAssertFalse(a.isDisposed); XCTAssertFalse(b.isDisposed)
        XCTAssertFalse(first.isClosed); XCTAssertFalse(second.isClosed)
        coordinator.applicationWillTerminate()
        let aCleanup = first.finishNativeClose(), bCleanup = second.finishNativeClose()
        _ = await aCleanup?.value; _ = await bCleanup?.value
        XCTAssertTrue(a.isDisposed); XCTAssertTrue(b.isDisposed)
    }
}
