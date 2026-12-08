import AppKit
import Foundation
import FusionCore
import WebKit
import XCTest
@testable import FusionMac

/// Synthetic recovery-matrix probes. A fresh store models a process relaunch;
/// the loopback page below is a disposable fixture, never a user server.
@MainActor
final class NativeRecoveryMatrixWorkspaceTests: XCTestCase {
    private enum FixtureFailure: Error { case timedOut }

    private func waitUntil(_ condition: () async -> Bool) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while !(await condition()) {
            guard ContinuousClock.now < deadline else { throw FixtureFailure.timedOut }
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    // Matrix row 5: the persisted review is evidence of a request, not a
    // transferable approval or a second executable attempt after a crash.
    func testPendingApprovalBecomesInterruptedOnFreshLibraryLoadWithoutAnEffect() async throws {
        let root = URL(fileURLWithPath: "/private/tmp/fusion-72z-review-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false,
            attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: root) }
        let profile = LocalProfileID()
        var seeded: (threadID: UUID, owner: NativeChatRunOwner, review: NativeChatToolReview)?
        weak var retiredStorage: NativeChatFolderThreadStorage?
        do {
            let storage = NativeChatFolderThreadStorage(rootURL: root, owner: profile)
            retiredStorage = storage
            let original = NativeChatLibraryService(ownerID: profile,
                profile: ChatCleanupTestProfile(profile), storage: storage)
            await original.load()
            let thread = try await original.createThread()
            let owner = NativeChatRunOwner(paneID: UUID(), threadID: thread.id,
                selectionGeneration: 1, requestID: "pending-\(UUID().uuidString)")
            try original.reserveRun(owner)
            _ = try await original.beginExecution(prompt: "Synthetic approval", userMessageID: UUID(),
                assistantMessageID: UUID(), provider: .developerDefault, owner: owner)
            let call = NativeWorkspaceToolCall(callID: "one-call", grantID: UUID().uuidString.lowercased(),
                toolName: "createFile", arguments: .init(path: "unwritten.txt", text: "never dispatched"))
            let bridge = NativeChatToolHistoryCapture.bridge(library: original, owner: owner)
            try await bridge.begin(call)
            let review = try await XCTUnwrap(bridge.review).prepare(call, .init(id: UUID(),
                selection: .init(requestID: UUID(), windowID: UUID(), profileID: profile,
                    grantID: ProjectGrantID(), grantRevision: 1,
                    rootIdentity: try ProjectFileIdentity(bytes: Data("synthetic root".utf8)),
                    displayName: "Synthetic", persistence: .sessionOnly), sessionEpoch: UUID(),
                action: try .init(toolName: "createFile", relativePath: "unwritten.txt",
                    proposedContent: .init(observedUTF8: "never dispatched")),
                approvalMode: .askForApproval, reason: .approvalMode))
            XCTAssertEqual(review.disposition, .awaitingDecision)
            let disk = try await NativeChatFolderStore(rootURL: root, ownerID: profile).snapshot(threadID: thread.id)
            let persisted = try NativeChatFolderThreadStorage.project(disk.metadata, disk.page.records)
            XCTAssertNil(try XCTUnwrap(persisted.toolHistory?.records.first).outcome)
            seeded = (thread.id, owner, review)
        }
        // The first session lock belongs to the storage actor. A process crash
        // releases it; require that release before constructing the successor.
        try await waitUntil { retiredStorage == nil }
        let (threadID, owner, review) = try XCTUnwrap(seeded)
        let relaunched = NativeChatLibraryService(ownerID: profile,
            profile: ChatCleanupTestProfile(profile),
            storage: NativeChatFolderThreadStorage(rootURL: root, owner: profile))
        await relaunched.load()
        try await relaunched.hydrateFolderThread(threadID)
        let recovered = try XCTUnwrap(relaunched.thread(id: threadID))
        XCTAssertEqual(recovered.executions.last?.status, .interrupted)
        let record = try XCTUnwrap(recovered.toolHistory?.records.first)
        XCTAssertEqual(record.callID, "one-call")
        XCTAssertEqual(record.review?.disposition, .interrupted)
        XCTAssertNotEqual(record.review?.disposition, .acceptedForThisAttempt)
        XCTAssertEqual(record.outcome?.status, .unknown)
        XCTAssertEqual(record.delivery, .uncertain)
        XCTAssertEqual(recovered.toolHistory?.records.count, 1)
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("unwritten.txt").path))
        do {
            try await relaunched.resolveToolReview(owner: owner, review: review,
                disposition: .acceptedForThisAttempt)
            XCTFail("A pre-crash approval callback became current authority")
        } catch { }
        let disk = try await NativeChatFolderStore(rootURL: root, ownerID: profile).snapshot(threadID: threadID)
        let afterReplay = try NativeChatFolderThreadStorage.project(disk.metadata, disk.page.records)
        XCTAssertEqual(afterReplay.toolHistory?.records.count, 1)
        XCTAssertEqual(afterReplay.toolHistory?.records.first?.review?.disposition, .interrupted)
    }

    // Matrix row 7: the production browser wake notification retires the old
    // page authority, then a failed readiness check gives a manual restart path.
    func testLocalPreviewWakeShowsManualReloadWhenFixturePageCannotResume() async throws {
        let script = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("Fixtures/browser287/server.py")
        let server = Process()
        server.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        server.arguments = [script.path, "--port", "0"]
        let output = Pipe()
        server.standardOutput = output
        server.standardError = FileHandle.nullDevice
        try server.run()
        defer { server.terminate(); server.waitUntilExit() }
        let address = String(decoding: output.fileHandleForReading.availableData, as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let page = try XCTUnwrap(URL(string: address)?.appendingPathComponent("permission"))
        let session = LocalPreviewSession(paneID: UUID())
        defer { session.tearDown() }
        session.navigate(to: page.absoluteString)
        try await waitUntil { !session.webView.isLoading && session.webView.url == page &&
            session.browserAuthority.documentID != nil }
        let priorDocument = session.browserAuthority.documentID
        var readiness: ((Bool) -> Void)?
        session.performWakeReadyCheck = { readiness = $0 }
        NSWorkspace.shared.notificationCenter.post(name: NSWorkspace.didWakeNotification, object: nil)
        try await waitUntil { readiness != nil }
        XCTAssertNil(session.browserAuthority.documentID)
        XCTAssertNotEqual(session.browserAuthority.documentID, priorDocument)
        readiness?(false)
        XCTAssertEqual(session.navigationIssue,
            "The browser page did not resume after wake. Reload to continue.")
        XCTAssertNil(session.browserAuthority.documentID)
    }

    func testUnstartedManualTerminalDoesNotAttachToShellOnWakeOrExposeAgentAttachment() throws {
        var helperLookups = 0
        let terminals = WorkspaceTerminalStore(resolveHelper: {
            helperLookups += 1
            throw FixtureFailure.timedOut
        })
        let pane = UUID()
        NSWorkspace.shared.notificationCenter.post(name: NSWorkspace.didWakeNotification, object: nil)
        XCTAssertEqual(helperLookups, 0)
        XCTAssertFalse(terminals.hasSession(paneID: pane))
        XCTAssertTrue(terminals.canStart(paneID: pane), "Only an explicit manual start can open this pane")
        let grant = UUID().uuidString.lowercased()
        let configuration = try NativeWorkspaceConfiguration(grantID: grant,
            tools: NativeWorkspaceToolLimits.toolNames)
        for name in ["listTerminals", "attachTerminal", "readTerminal", "writeTerminal"] {
            let call = NativeWorkspaceToolCall(callID: UUID().uuidString.lowercased(),
                grantID: grant, toolName: name, arguments: .init(path: "."))
            XCTAssertThrowsError(try call.validate(configuration: configuration))
        }
    }

    func testRemoteTerminalWakeReattachesFakeFramedPeerBeforeLongBackoff() async throws {
        let fixture = try NativeSSHPTYSessionTests.Fixture(lostCloseAcknowledgment: false)
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let failures = fixture.root.appendingPathComponent("fail-attach-count")
        try Data("4".utf8).write(to: failures)
        let identity = TerminalSessionIdentity()
        let session = try await fixture.launch(identity)
        let binding = NativeTerminalRendererBinding(session: session)
        do {
            try await waitUntil {
                let snapshot = await session.snapshot()
                return binding.remoteStatus == .reconnecting && snapshot.pendingOutputBytes == 0
            }
            for remaining in [3, 2, 1, 0] {
                // Advance only the synthetic failed transports; each failure
                // extends the production retry budget, ending at 15 seconds.
                try await waitUntil {
                    await session.reconnect(immediate: true)
                    return (try? String(contentsOf: failures, encoding: .utf8)) == String(remaining)
                }
            }
            try await Task.sleep(for: .milliseconds(100)) // Let the fourth fake peer exit settle.
            NSWorkspace.shared.notificationCenter.post(name: NSWorkspace.didWakeNotification, object: nil)
            try await waitUntil { binding.remoteStatus == .attached }
            XCTAssertEqual(session.sshHostID, fixture.hostID)
            XCTAssertFalse(binding.isDisposed)
        } catch {
            try? await session.stop(identity: identity)
            _ = await binding.disposeIfExited()
            throw error
        }
        try await session.stop(identity: identity)
        try await waitUntil { await session.snapshot().state == .exited }
        let disposed = await binding.disposeIfExited()
        XCTAssertTrue(disposed)
    }

    // Matrix row 8: use one real source-backed editor and the production Quit
    // coordinator for each choice. The synthetic source starts at exact byte A.
    func testUnsavedEditorQuitChoicesSaveDiscardAndCancelDistinctly() async throws {
        for decision in [NativeQuitDecision.cancel, .dontSave, .save] {
            let workspace = WorkspaceStore()
            workspace.add(.code)
            let pane = try XCTUnwrap(workspace.layout.panes.first { $0.kind == .code }?.id)
            let fixture = try await NativeSourceSaveUIFixture(paneID: pane)
            defer { fixture.files.remove() }
            workspace.projects = fixture.owner
            workspace.nativeCloseIsProtected = { true }
            workspace.focus(pane)
            try fixture.buffer.session.replaceText("B")
            XCTAssertEqual(try Data(contentsOf: fixture.files.source), Data("A".utf8))
            var prompt: (@MainActor (NativeQuitDecision) -> Void)?
            var replies: [Bool] = []
            let quit = NativeQuitCoordinator { _, answer in prompt = answer }
            quit.register(id: UUID(), owner: workspace, prepare: workspace.prepareForNativeQuit)
            XCTAssertEqual(quit.requestTermination { replies.append($0) }, .terminateLater)
            try await waitUntil { prompt != nil }
            prompt?(decision)
            try await waitUntil { !replies.isEmpty }
            XCTAssertEqual(replies, [decision != .cancel])
            XCTAssertEqual(try Data(contentsOf: fixture.files.source),
                Data((decision == .save ? "B" : "A").utf8))
            if decision == .cancel {
                XCTAssertFalse(fixture.buffer.session.isClosed)
                XCTAssertEqual(fixture.buffer.document.text, "B")
                XCTAssertTrue(fixture.buffer.isModified)
                XCTAssertFalse(workspace.isClosed)
            } else {
                quit.applicationWillTerminate()
                try await waitUntil { workspace.isClosed && fixture.buffer.session.isClosed }
            }
            _ = await workspace.finishNativeClose()?.value
            _ = await fixture.owner.close()
        }
    }
}
