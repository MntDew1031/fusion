import Foundation
import FusionCore
import SwiftTerm
import XCTest
@testable import FusionMac

@MainActor
final class WorkspaceTerminalStoreTests: XCTestCase {
    func testManualInterruptUsesConfiguredCharacterAndLeavesShellAndOutputOwned() async throws {
        let store = try makeStore(), root = try directory(), pane = UUID()
        let binding = try await ready(store, pane: pane, root: root)
        addTeardownBlock { _ = await store.finishClosedWindow() }
        // Record receipt inside the foreground child's SIGINT handler. zsh may
        // abandon the rest of a compound command after an interrupted job.
        try await binding.session.write(Data("/bin/sh -c 'trap \"printf interrupted > signal-received; exit 0\" INT; stty intr \"^X\"; printf ready > ready; while :; do /bin/sleep 1; done'\n".utf8), identity: binding.identity)
        try await until { (try? String(contentsOf: root.appendingPathComponent("ready"), encoding: .utf8)) == "ready" }
        await store.interrupt(paneID: pane)
        try await until { (try? String(contentsOf: root.appendingPathComponent("signal-received"), encoding: .utf8)) == "interrupted" }
        try await binding.session.write(Data("printf interrupted > done\n".utf8), identity: binding.identity)
        try await until { (try? String(contentsOf: root.appendingPathComponent("done"), encoding: .utf8)) == "interrupted" }
        let running = await binding.session.snapshot()
        XCTAssertEqual(running.state, .running)
        XCTAssertTrue(store.renderers[pane] === binding)
        XCTAssertFalse(binding.isDisposed)
        XCTAssertNil(store.issue)
        await store.stop(paneID: pane)
        try await until { await binding.session.snapshot().state == .exited }
        XCTAssertTrue(store.renderers[pane] === binding, "Manual Stop preserves scrollback until pane close")
        XCTAssertEqual(store.initialDirectory(paneID: pane), root)
        try await close(store)
    }

    func testManualInterruptAndStopDoNotBypassReversibleWorkspaceHold() async throws {
        let store = try makeStore(), root = try directory(), pane = UUID()
        let binding = try await ready(store, pane: pane, root: root)
        addTeardownBlock { _ = await store.finishClosedWindow() }
        let receipt = store.capture(), id = UUID()
        XCTAssertTrue(store.freeze(receipt, attemptID: id))
        let held = await store.quiesce(receipt, attemptID: id)
        XCTAssertTrue(held)
        await store.interrupt(paneID: pane)
        await store.stop(paneID: pane)
        let snapshot = await binding.session.snapshot()
        XCTAssertEqual(snapshot.state, .running)
        XCTAssertEqual(snapshot.inputHoldAttemptID, id)
        await store.release(receipt, attemptID: id)
        XCTAssertTrue(store.thaw(receipt, attemptID: id))
        try await close(store)
    }

    func test77BUpdateReviewNamesRunningCommandAndOmitsStoppedTerminal() async throws {
        let root = try directory(), pane = UUID()
        let store = try makeStore { helper, directory, identity, expectedRootIdentity in
            try await NativeTerminalSession.launch(helper: helper, directory: directory, identity: identity,
                homeRoot: root.appendingPathComponent("homes"), expectedRootIdentity: expectedRootIdentity)
        }
        let renderer = try await ready(store, pane: pane, root: root)
        addTeardownBlock {
            _ = await store.finishClosedWindow()
            try FileManager.default.removeItem(at: root)
        }
        try await renderer.session.write(Data("/bin/sleep 20\n".utf8), identity: renderer.identity)
        try await until { await renderer.session.runningCommandNames().contains("sleep") }
        let receipt = store.capture()
        let terminal = try XCTUnwrap(store.terminalsForUpdate(receipt).first)
        XCTAssertEqual(terminal.paneID, pane)
        XCTAssertTrue(store.sessionForUpdate(terminal) === renderer.session)
        let stopped = await store.stopForUpdate(terminal, receipt: receipt)
        XCTAssertTrue(stopped)
        try await until { store.terminalsForUpdate(receipt).isEmpty }
        XCTAssertTrue(store.matches(receipt), "Verified Stop does not replace the terminal owner")
        try await close(store)
    }

    func testManualInterruptReportsDisabledTerminalSignallingWithoutStoppingShell() async throws {
        let store = try makeStore(), root = try directory(), pane = UUID()
        let binding = try await ready(store, pane: pane, root: root)
        addTeardownBlock { _ = await store.finishClosedWindow() }
        try await binding.session.write(Data("stty -isig; printf ready > no-signals\n".utf8), identity: binding.identity)
        try await until { (try? String(contentsOf: root.appendingPathComponent("no-signals"), encoding: .utf8)) == "ready" }
        // zsh restores its own interactive settings at the prompt, so keep a
        // foreground child alive with ISIG disabled while checking the API.
        try await binding.session.write(Data("/bin/sh -c 'stty -isig; printf child > no-signals; exec /bin/sleep 30'\n".utf8), identity: binding.identity)
        try await until { (try? String(contentsOf: root.appendingPathComponent("no-signals"), encoding: .utf8)) == "child" }
        await store.interrupt(paneID: pane)
        XCTAssertNotNil(store.issue)
        let snapshot = await binding.session.snapshot()
        XCTAssertEqual(snapshot.state, .running)
        try await close(store)
    }

    func testSSHPanesRejectOtherHostsAndRetainOutputAcrossSettledGenerations() async throws {
        let store = try makeStore(), root = try directory(), pane = UUID(), host = UUID()
        addTeardownBlock {
            _ = await store.finishClosedWindow()
            try FileManager.default.removeItem(at: root)
        }

        func versionProbe(_ hostID: UUID, arguments: [String] = ["-V"]) throws -> NativeSSHLaunch {
            let home = try NativeTerminalHome.create(in: root)
            return NativeSSHLaunch(hostID: hostID, arguments: arguments, agentSocket: nil,
                                   lifetime: NativeSSHLaunchLifetime(home: home))
        }

        let started = await store.startSSH(paneID: pane, launch: try versionProbe(host))
        XCTAssertTrue(started)
        let binding = try XCTUnwrap(store.renderers[pane])
        let view = binding.hostView, oldIdentity = binding.identity, oldSession = binding.session
        try await until { store.canStartSSH(paneID: pane) }
        XCTAssertTrue(binding.terminalOutcome?.hasPrefix("Disconnected.") == true)
        XCTAssertGreaterThan(binding.renderedBytes, 0)
        let originalOutputBytes = binding.renderedBytes
        let terminal = (view as! TerminalView).getTerminal()
        func versionLines() -> Int {
            (0..<terminal.rows).filter { row in
                terminal.getLine(row: row)?.translateToString(trimRight: true,
                    skipNullCellsFollowingWide: true, characterProvider: { terminal.getCharacter(for: $0) })
                    .hasPrefix("OpenSSH_") == true
            }.count
        }
        XCTAssertEqual(versionLines(), 1)
        XCTAssertTrue(store.hasSession(paneID: pane))
        XCTAssertNil(store.initialDirectory(paneID: pane))
        XCTAssertFalse(store.canStart(paneID: pane))

        let differentHost = await store.startSSH(paneID: pane, launch: try versionProbe(UUID()))
        XCTAssertFalse(differentHost)
        XCTAssertEqual(binding.identity, oldIdentity)

        let failed = await store.startSSH(paneID: pane, launch: try versionProbe(host, arguments: []))
        XCTAssertFalse(failed)
        XCTAssertTrue(store.canStartSSH(paneID: pane))
        XCTAssertTrue(store.renderers[pane] === binding)
        XCTAssertEqual(versionLines(), 1)

        let restarted = await store.startSSH(paneID: pane, launch: try versionProbe(host))
        XCTAssertTrue(restarted)
        XCTAssertTrue(store.renderers[pane] === binding && binding.hostView === view)
        XCTAssertNotEqual(binding.identity, oldIdentity)
        try await until { store.canStartSSH(paneID: pane) && binding.renderedBytes > originalOutputBytes }
        XCTAssertEqual(versionLines(), 2)
        XCTAssertNil(binding.issue)
        let exited = await oldSession.snapshot()
        XCTAssertEqual(exited.exitStatus, 0)
        XCTAssertEqual(exited.homeDisposition, .removedEmpty)

        let finalFailure = await store.startSSH(paneID: pane, launch: try versionProbe(host, arguments: []))
        XCTAssertFalse(finalFailure)
        XCTAssertFalse(store.capture().requiresStopReview)
        XCTAssertEqual(versionLines(), 2)
        try await close(store)
    }

    private enum TestFailure: Error { case timeout, missingHelper, launch }
    private var helper: URL {
        URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent(".build/debug/FusionTerminalBootstrap")
    }
    private func makeStore(launcher: WorkspaceTerminalRegistry.Launcher? = nil) throws -> WorkspaceTerminalStore {
        let helper = helper
        guard FileManager.default.isExecutableFile(atPath: helper.path) else { throw TestFailure.missingHelper }
        return WorkspaceTerminalStore(resolveHelper: { helper }, launcher: launcher)
    }
    private func directory() throws -> URL {
        let root = URL(fileURLWithPath: "/private/tmp/fusion-terminal-store-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        return root
    }
    private func project(_ root: URL) -> WorkspaceTerminalRegistry.InitialProject {
        .init(project: nil, grantID: nil, directory: root)
    }
    private func until(_ condition: () async throws -> Bool) async throws {
        let deadline = ProcessInfo.processInfo.systemUptime + 8
        while ProcessInfo.processInfo.systemUptime < deadline {
            if try await condition() { return }
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        throw TestFailure.timeout
    }
    private func ready(_ store: WorkspaceTerminalStore, pane: UUID, root: URL) async throws -> NativeTerminalRendererBinding {
        let started = await store.start(paneID: pane, project: project(root))
        XCTAssertTrue(started)
        let renderer = try XCTUnwrap(store.renderers[pane])
        try await until { renderer.state == .running }
        return renderer
    }
    private func type(_ value: String, into renderer: NativeTerminalRendererBinding) {
        (renderer.hostView as! TerminalView).insertText(value, replacementRange: NSRange(location: NSNotFound, length: 0))
    }
    private func close(_ store: WorkspaceTerminalStore) async throws {
        let receipt = store.capture(), id = UUID()
        XCTAssertTrue(store.freeze(receipt, attemptID: id))
        let held = await store.quiesce(receipt, attemptID: id)
        XCTAssertTrue(held)
        let drained = await store.stopAndDrain(receipt, attemptID: id)
        XCTAssertTrue(drained)
        let removed = await store.removeSettled(receipt, attemptID: id)
        XCTAssertTrue(removed)
        await store.release(receipt, attemptID: id)
        XCTAssertTrue(store.thaw(receipt, attemptID: id))
        XCTAssertEqual(store.occupiedCount, 0)
    }

    func testConstructionDoesNotResolveHelperAndForeignOrPrelaunchReceiptsFailClosed() async throws {
        var resolutions = 0
        let helper = helper
        let store = WorkspaceTerminalStore(resolveHelper: { resolutions += 1; return helper })
        let empty = store.capture(), other = try makeStore()
        XCTAssertEqual(resolutions, 0); XCTAssertEqual(store.occupiedCount, 0)
        XCTAssertFalse(store.matches(other.capture()))
        let pane = UUID(), root = try directory()
        _ = try await ready(store, pane: pane, root: root)
        XCTAssertEqual(resolutions, 1)
        XCTAssertFalse(store.matches(empty))
        XCTAssertFalse(store.freeze(empty, attemptID: UUID()))
        try await close(store)
    }

    func testCancelledFreezeRetainsSameRendererQueuedInputAndDirectory() async throws {
        let store = try makeStore(), root = try directory(), pane = UUID()
        let renderer = try await ready(store, pane: pane, root: root)
        let receipt = store.capture(), id = UUID()
        XCTAssertTrue(store.freeze(receipt, attemptID: id))
        let held = await store.quiesce(receipt, attemptID: id)
        XCTAssertTrue(held)
        XCTAssertFalse(store.thaw(receipt, attemptID: id), "Actor release must precede UI thaw")
        type("printf bad > rejected\n", into: renderer)
        XCTAssertEqual(renderer.pendingInputBytes, 0)
        let other = await store.start(paneID: UUID(), project: project(root))
        XCTAssertFalse(other)
        await store.release(receipt, attemptID: UUID())
        XCTAssertTrue(store.isInputFrozen)
        await store.release(receipt, attemptID: id)
        XCTAssertTrue(store.thaw(receipt, attemptID: id))
        XCTAssertTrue(store.renderers[pane] === renderer)
        type("printf 'café 🌱\\n' > kept\n", into: renderer)
        try await until { (try? String(contentsOf: root.appendingPathComponent("kept"), encoding: .utf8)) == "café 🌱\n" }
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("rejected").path))
        let status = await store.status(paneID: pane)
        XCTAssertEqual(status?.binding.initialProject?.directory, root)
        XCTAssertTrue(store.matches(receipt))
        try await close(store)
    }

    func testCancellationBeforeQuiescenceReopensWithoutCreatingActorHold() async throws {
        let store = try makeStore(), root = try directory(), pane = UUID()
        let renderer = try await ready(store, pane: pane, root: root)
        let receipt = store.capture(), id = UUID()
        XCTAssertTrue(store.freeze(receipt, attemptID: id))
        XCTAssertTrue(store.thaw(receipt, attemptID: id))
        let status = await renderer.session.snapshot()
        XCTAssertNil(status.inputHoldAttemptID); XCTAssertFalse(status.inputFrozen)
        XCTAssertFalse(store.isInputFrozen)
        try await close(store)
    }

    func testPendingLaunchIsAdoptedOnceUnderFrozenUIAndCancelledHoldRestoresIt() async throws {
        let gate = Gate()
        let store = try makeStore(launcher: { helper, root, identity, _ in
            let session = try await NativeTerminalSession.launch(helper: helper, directory: root, identity: identity)
            await gate.wait()
            return session
        })
        let root = try directory(), pane = UUID()
        let launching = Task { await store.start(paneID: pane, project: self.project(root)) }
        try await until { gate.entered }
        let duplicate = await store.start(paneID: pane, project: project(root))
        XCTAssertFalse(duplicate)
        XCTAssertTrue(store.launchingPaneIDs.contains(pane))
        let receipt = store.capture(), id = UUID()
        XCTAssertTrue(receipt.hasSessions)
        XCTAssertTrue(store.freeze(receipt, attemptID: id))
        let holding = Task { await store.quiesce(receipt, attemptID: id) }
        gate.release()
        let launched = await launching.value, held = await holding.value
        XCTAssertTrue(launched); XCTAssertTrue(held)
        let renderer = try XCTUnwrap(store.renderers[pane])
        XCTAssertFalse(renderer.renderer.isInputEnabled)
        XCTAssertEqual(store.renderers.count, 1)
        XCTAssertTrue(store.matches(receipt))
        await store.release(receipt, attemptID: id)
        XCTAssertTrue(store.thaw(receipt, attemptID: id))
        XCTAssertTrue(store.renderers[pane] === renderer)
        try await close(store)
    }

    func testMarkedTextRefusesFreezeAndSettledRemovalRetainsOutputUntilCommit() async throws {
        let store = try makeStore(), root = try directory(), pane = UUID()
        let renderer = try await ready(store, pane: pane, root: root)
        let view = renderer.hostView as! TerminalView
        view.setMarkedText("に", selectedRange: NSRange(location: 1, length: 0), replacementRange: NSRange(location: NSNotFound, length: 0))
        let receipt = store.capture(), id = UUID()
        XCTAssertFalse(store.freeze(receipt, attemptID: id))
        XCTAssertFalse(store.isInputFrozen)
        view.unmarkText()
        XCTAssertTrue(store.freeze(receipt, attemptID: id))
        let held = await store.quiesce(receipt, attemptID: id)
        XCTAssertTrue(held)
        let premature = await store.removeSettled(receipt, attemptID: id)
        XCTAssertFalse(premature); XCTAssertFalse(renderer.isDisposed)
        let drained = await store.stopAndDrain(receipt, attemptID: id)
        XCTAssertTrue(drained)
        XCTAssertTrue(store.renderers[pane] === renderer); XCTAssertFalse(renderer.isDisposed)
        XCTAssertTrue(store.matches(receipt))
        // A later workspace rejecting quit retains this stopped terminal's output.
        await store.release(receipt, attemptID: id)
        XCTAssertTrue(store.thaw(receipt, attemptID: id))
        XCTAssertEqual(store.occupiedCount, 1)
        try await close(store)
        XCTAssertTrue(renderer.isDisposed)
    }

    func testFailedBeforeSpawnLaunchHasVisibleFailureAndRequiresExplicitRemoval() async throws {
        let store = try makeStore(launcher: { _, _, _, _ in throw TestFailure.launch })
        let pane = UUID(), root = try directory()
        let started = await store.start(paneID: pane, project: project(root))
        XCTAssertFalse(started); XCTAssertNotNil(store.issue)
        XCTAssertTrue(store.renderers.isEmpty); XCTAssertEqual(store.occupiedCount, 1)
        try await close(store)
    }

    func testAlreadySettledOwnerCannotBeRemovedBeforeCommittedDrainAndRemovalIsIdempotent() async throws {
        let store = try makeStore(), root = try directory(), pane = UUID()
        let renderer = try await ready(store, pane: pane, root: root)
        try await renderer.session.stop(identity: renderer.identity)
        try await until { renderer.state == .exited }
        let receipt = store.capture(), id = UUID()
        XCTAssertTrue(store.freeze(receipt, attemptID: id))
        let premature = await store.removeSettled(receipt, attemptID: id)
        XCTAssertFalse(premature); XCTAssertFalse(renderer.isDisposed)
        let held = await store.quiesce(receipt, attemptID: id)
        let drained = await store.stopAndDrain(receipt, attemptID: id)
        XCTAssertTrue(held); XCTAssertTrue(drained)
        async let first = store.removeSettled(receipt, attemptID: id)
        async let second = store.removeSettled(receipt, attemptID: id)
        let results = await (first, second)
        XCTAssertTrue(results.0); XCTAssertTrue(results.1)
        let retry = await store.removeSettled(receipt, attemptID: id)
        XCTAssertTrue(retry); XCTAssertTrue(renderer.isDisposed)
        await store.release(receipt, attemptID: id)
        XCTAssertTrue(store.thaw(receipt, attemptID: id))
        let stale = await store.removeSettled(receipt, attemptID: id)
        XCTAssertFalse(stale)
    }

    @MainActor private final class Gate {
        var entered = false
        private var continuation: CheckedContinuation<Void, Never>?
        func wait() async { entered = true; await withCheckedContinuation { continuation = $0 } }
        func release() { continuation?.resume(); continuation = nil }
    }
}
