import CryptoKit
import Foundation
import FusionCore
import XCTest
@testable import FusionMac

@MainActor
final class WorkspaceDurableReviewTests: XCTestCase {
    func testCoveredReviewFallbackSourceWiringKeepsDetachedPaneException() throws {
        let mac = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let root = try String(contentsOf: mac.appendingPathComponent("Sources/FusionMac/Views/WorkspaceRootView.swift"),
                              encoding: .utf8)
        let store = try String(contentsOf: mac.appendingPathComponent("Sources/FusionMac/Stores/WorkspaceStore.swift"),
                               encoding: .utf8)
        XCTAssertTrue(root.contains("mainCanvasCovered: showsHomeBrief || showsHiddenRavenLink"),
            "Home and the hidden-Raven overlay must expose the exact review fallback")
        XCTAssertTrue(store.contains("if mainCanvasCovered {"))
        XCTAssertTrue(store.contains("layout.poppedPanes.keys.contains"),
            "A detached owning chat must keep its inline decision")
    }

    func testDetachedReviewRemainsReachableWhileMainCanvasIsRaven() async throws {
        let profile = LocalProfileID()
        let library = NativeChatLibraryService(ownerID: profile, profile: ChatCleanupTestProfile(profile),
            storage: NativeChatThreadMemoryStorage())
        await library.load()
        let thread = try await library.createThread()
        let workspace = WorkspaceStore()
        workspace.nativeCompositionIsClear = { true }
        workspace.bindChatLibrary(library)
        let paneID = try XCTUnwrap(workspace.layout.panes.first { $0.kind == .chat }?.id)
        let chat = try XCTUnwrap(workspace.chatStore(for: paneID))
        chat.select(threadID: thread.id)
        let access = workspace.chatAccess.session(for: .init(ownerID: profile, threadID: thread.id))
        let f = try await fixture(store: access)
        defer { f.store.disconnect(); try? FileManager.default.removeItem(at: f.url) }
        workspace.togglePanePopOut(paneID)
        XCTAssertNotNil(workspace.layout.poppedPanes[paneID])
        workspace.selectRaven()

        let audit = DurableReviewAudit()
        let task = Task { await f.binding.handler(f.createCall, context(audit)) }
        defer { task.cancel(); f.store.resolveReview(approved: false) }
        let id = try await pendingID(f.store)
        XCTAssertTrue(workspace.inlineAgentMutationReviewOwner(for: paneID) === access)
        XCTAssertTrue(workspace.hasReachableInlineMutationReview(for: access, mainCanvasCovered: true))
        XCTAssertEqual(access.pendingReview?.id, id)
        XCTAssertFalse(exists(f))
        f.store.resolveReview(id: id, approved: false)
        let result = await task.value
        XCTAssertFalse(result.success)
        XCTAssertFalse(exists(f))
        if let drain = workspace.finishNativeClose() { _ = await drain.value }
    }

    func testRavenUsesFallbackForAnEditReviewInTheHiddenChatAndKeepsItsOwner() async throws {
        let profile = LocalProfileID()
        let library = NativeChatLibraryService(ownerID: profile, profile: ChatCleanupTestProfile(profile),
            storage: NativeChatThreadMemoryStorage())
        await library.load()
        let thread = try await library.createThread()
        let workspace = WorkspaceStore()
        workspace.bindChatLibrary(library)
        let paneID = try XCTUnwrap(workspace.layout.panes.first { $0.kind == .chat }?.id)
        let chat = try XCTUnwrap(workspace.chatStore(for: paneID))
        chat.select(threadID: thread.id)
        let access = workspace.chatAccess.session(for: .init(ownerID: profile, threadID: thread.id))
        let f = try await fixture(store: access)
        defer {
            f.store.disconnect()
            try? FileManager.default.removeItem(at: f.url)
        }
        XCTAssertTrue(workspace.agentAccess(for: paneID) === access)

        workspace.selectRaven()
        let audit = DurableReviewAudit()
        let task = Task { await f.binding.handler(f.createCall, context(audit)) }
        defer { task.cancel(); f.store.resolveReview(approved: false) }
        let id = try await pendingID(f.store)
        XCTAssertNil(workspace.inlineAgentMutationReviewOwner(for: paneID))
        XCTAssertFalse(workspace.hasReachableInlineMutationReview(for: access),
            "The sheet must be reachable above Raven when the owning chat is hidden")
        XCTAssertTrue(workspace.agentAccess === access)
        XCTAssertEqual(access.pendingReview?.id, id)
        XCTAssertEqual(chat.selectedThreadID, thread.id)

        workspace.select(.chat)
        XCTAssertTrue(workspace.inlineAgentMutationReviewOwner(for: paneID) === access)
        workspace.pinInlineAgentMutationReview(id: id, paneID: paneID)
        XCTAssertFalse(workspace.hasReachableInlineMutationReview(for: access, mainCanvasCovered: true),
            "A covered main chat requires the exact fallback even while its card is pinned")
        workspace.selectRaven()
        XCTAssertFalse(workspace.hasReachableInlineMutationReview(for: access),
            "A pinned review in the covered canvas cannot suppress the fallback")
        XCTAssertEqual(access.pendingReview?.id, id)
        f.store.resolveReview(id: id, approved: false)
        let result = await task.value
        XCTAssertFalse(result.success)
        XCTAssertFalse(exists(f))
        if let drain = workspace.finishNativeClose() { _ = await drain.value }
    }

    func testOneInlineApplyOfSelectedPartsPersistsExactDurableApprovalBeforeWrite() async throws {
        let f = try await fixture()
        defer { f.store.disconnect(); try? FileManager.default.removeItem(at: f.url) }
        let target = f.url.appendingPathComponent("result.txt")
        let middle = String(repeating: "keep\n", count: 3_000)
        let original = "first\n" + middle + "last\n"
        let partial = "FIRST\n" + middle + "last\n"
        let proposed = "FIRST\n" + middle + "LAST\n"
        try Data(original.utf8).write(to: target)
        let audit = DurableReviewAudit()
        let hash = SHA256.hash(data: Data(original.utf8)).map { String(format: "%02x", $0) }.joined()
        let call = NativeWorkspaceToolCall(callID: UUID().uuidString.lowercased(), grantID: f.host.grantID,
            toolName: "replaceFile", arguments: .init(path: "result.txt", text: proposed, expectedHash: hash))
        let task = Task { await f.binding.handler(call, context(audit)) }
        defer { task.cancel(); f.store.resolveReview(approved: false) }
        let id = try await pendingID(f.store)
        XCTAssertEqual(f.store.pendingHunkPlan?.hunks.count, 2)
        let before = await audit.lastID()
        XCTAssertNil(before)
        XCTAssertEqual(try Data(contentsOf: target), Data(original.utf8))
        f.store.approveHunkReview(id: id, hunkIDs: [0])
        let result = await task.value
        XCTAssertTrue(result.success, result.output)
        XCTAssertEqual(try Data(contentsOf: target), Data(partial.utf8))
        XCTAssertNil(f.store.pendingReview)
        let decisions = await audit.decisionCount()
        let disposition = await audit.lastDisposition()
        let action = await audit.lastAction()
        XCTAssertEqual(decisions, 1)
        XCTAssertEqual(disposition, .acceptedForThisAttempt)
        XCTAssertEqual(action?.proposedContent,
            try NativeChatToolContentFingerprint(observedUTF8: partial))
    }

    func testSelectedHunksGetNewDurableApprovalBeforeOnlyThoseBytesAreWritten() async throws {
        let f = try await fixture()
        defer { f.store.disconnect(); try? FileManager.default.removeItem(at: f.url) }
        let target = f.url.appendingPathComponent("result.txt")
        let middle = String(repeating: "keep\n", count: 3_000)
        let original = "first\n" + middle + "last\n"
        let partial = "FIRST\n" + middle + "last\n"
        let proposed = "FIRST\n" + middle + "LAST\n"
        try Data(original.utf8).write(to: target)
        let audit = DurableReviewAudit()
        let hash = SHA256.hash(data: Data(original.utf8)).map { String(format: "%02x", $0) }.joined()
        let call = NativeWorkspaceToolCall(callID: UUID().uuidString.lowercased(), grantID: f.host.grantID,
            toolName: "replaceFile", arguments: .init(path: "result.txt", text: proposed, expectedHash: hash))
        let task = Task { await f.binding.handler(call, context(audit)) }
        defer { task.cancel(); f.store.resolveReview(approved: false) }
        let chooserID = try await pendingID(f.store)
        XCTAssertEqual(f.store.pendingHunkPlan?.hunks.count, 2)
        let before = await audit.lastID()
        XCTAssertNil(before)
        XCTAssertEqual(try Data(contentsOf: target), Data(original.utf8))
        f.store.resolveHunkReview(id: chooserID, hunkIDs: [0])
        let exactID = try await pendingID(f.store)
        XCTAssertNotEqual(chooserID, exactID)
        let action = await audit.lastAction()
        XCTAssertEqual(action?.proposedContent, try NativeChatToolContentFingerprint(observedUTF8: partial))
        XCTAssertEqual(try Data(contentsOf: target), Data(original.utf8))
        f.store.resolveReview(id: chooserID, approved: true)
        XCTAssertEqual(try Data(contentsOf: target), Data(original.utf8))
        f.store.resolveReview(id: exactID, approved: true)
        let result = await task.value
        XCTAssertTrue(result.success, result.output)
        XCTAssertEqual(try Data(contentsOf: target), Data(partial.utf8))
    }

    func testMutationAdmissionAndAcceptedDecisionMustBothSettleBeforeEffect() async throws {
        let f = try await fixture(); defer { f.store.disconnect(); try? FileManager.default.removeItem(at: f.url) }
        let prepareGate = DurableReviewGate(), decisionGate = DurableReviewGate()
        let audit = DurableReviewAudit(prepareGate: prepareGate, decisionGate: decisionGate)
        let task = Task { await f.binding.handler(f.createCall, context(audit)) }
        try await wait { await prepareGate.entered }
        XCTAssertNil(f.store.pendingReview)
        XCTAssertFalse(exists(f))
        await prepareGate.release()
        let id = try await pendingID(f.store)
        let savedID = await audit.lastID()
        XCTAssertEqual(id, savedID)
        f.store.resolveReview(id: id, approved: true)
        try await wait { await decisionGate.entered }
        XCTAssertTrue(f.store.isSavingReviewDecision)
        XCTAssertNotNil(f.store.pendingReview)
        XCTAssertFalse(exists(f))
        f.store.resolveReview(id: id, approved: true)
        let reservedCount = await audit.decisionCount()
        XCTAssertEqual(reservedCount, 1)
        await decisionGate.release()
        let result = await task.value
        XCTAssertTrue(result.success, result.output)
        XCTAssertEqual(try String(contentsOf: f.url.appendingPathComponent("result.txt"), encoding: .utf8), "reviewed bytes")
        XCTAssertNil(f.store.pendingReview)
        XCTAssertFalse(f.store.isSavingReviewDecision)
        let disposition = await audit.lastDisposition()
        XCTAssertEqual(disposition, .acceptedForThisAttempt)
        f.store.resolveReview(id: id, approved: true)
        let finalCount = await audit.decisionCount()
        XCTAssertEqual(finalCount, 1)
    }

    func testFailedPrepareDecisionAndForeignPreparedIdentityNeverWrite() async throws {
        for mode in [0, 1, 2] {
            let f = try await fixture(); defer { f.store.disconnect(); try? FileManager.default.removeItem(at: f.url) }
            let audit = DurableReviewAudit(failPrepare: mode == 0, failDecision: mode == 1, replaceID: mode == 2)
            let task = Task { await f.binding.handler(f.createCall, context(audit)) }
            if mode == 1 {
                let id = try await pendingID(f.store)
                f.store.resolveReview(id: id, approved: true)
            }
            let result = await task.value
            XCTAssertFalse(result.success)
            XCTAssertEqual(result.output, "The review is unavailable. No write was performed.")
            XCTAssertNil(f.store.pendingReview)
            XCTAssertFalse(f.store.isSavingReviewDecision)
            XCTAssertFalse(exists(f))
        }
    }

    func testStopWhileAcceptedAuditIsSuspendedCannotReviveMutation() async throws {
        let f = try await fixture(); defer { f.store.disconnect(); try? FileManager.default.removeItem(at: f.url) }
        let gate = DurableReviewGate(), audit = DurableReviewAudit(decisionGate: nil)
        await audit.setDecisionGate(gate)
        let task = Task { await f.binding.handler(f.createCall, context(audit)) }
        let id = try await pendingID(f.store)
        f.store.resolveReview(id: id, approved: true)
        try await wait { await gate.entered }
        XCTAssertTrue(f.store.stopReview(id: id) { fence in
            XCTAssertTrue(fence === f.binding.publicationFence)
            fence.revoke(); return true
        })
        XCTAssertNil(f.store.pendingReview)
        XCTAssertFalse(f.store.isSavingReviewDecision)
        let result = await task.value
        XCTAssertFalse(result.success)
        XCTAssertFalse(exists(f))
        await gate.release()
        try await wait { await audit.didFinishDecision() }
        XCTAssertFalse(exists(f))
        XCTAssertFalse(f.store.stopReview(id: id) { _ in XCTFail("Old review reached Stop"); return true })
    }

    func testCancellationDuringPendingSaveNeverShowsLateReview() async throws {
        for disconnect in [false, true] {
            let f = try await fixture(); defer { f.store.disconnect(); try? FileManager.default.removeItem(at: f.url) }
            let gate = DurableReviewGate(), audit = DurableReviewAudit(prepareGate: nil)
            await audit.setPrepareGate(gate)
            let task = Task { await f.binding.handler(f.createCall, context(audit)) }
            try await wait { await gate.entered }
            if disconnect { f.store.disconnect() } else { task.cancel() }
            await gate.release()
            let result = await task.value
            XCTAssertFalse(result.success)
            XCTAssertNil(f.store.pendingReview)
            XCTAssertFalse(exists(f))
            let count = await audit.decisionCount()
            XCTAssertEqual(count, 0)
        }
    }

    func testModeDisconnectDismissAndTaskCancellationDuringDecisionNeverLaunchCommand() async throws {
        for mode in 0..<4 {
            let f = try await fixture(); defer { f.store.disconnect(); try? FileManager.default.removeItem(at: f.url) }
            let gate = DurableReviewGate(), audit = DurableReviewAudit(decisionGate: nil)
            await audit.setDecisionGate(gate)
            let call = NativeWorkspaceToolCall(callID: UUID().uuidString.lowercased(), grantID: f.host.grantID,
                toolName: "runCommand", arguments: .init(path: ".", command: "sh -c 'touch result.txt'"))
            let task = Task { await f.binding.handler(call, context(audit)) }
            let id = try await pendingID(f.store)
            f.store.resolveReview(id: id, approved: true)
            try await wait { await gate.entered }
            switch mode {
            case 0: f.store.approvalSettings.setMode(.fullAccess)
            case 1: f.store.disconnect()
            case 2: f.store.resolveReview(id: id, approved: false)
            default: task.cancel()
            }
            let result = await task.value
            XCTAssertFalse(result.success)
            XCTAssertNil(f.store.pendingCommandReview)
            XCTAssertFalse(exists(f))
            await gate.release()
            try await wait { await audit.didFinishDecision() }
            XCTAssertFalse(exists(f))
        }
    }

    func testForeignDecisionIsIgnoredAndDeclineIsSavedWithoutEffect() async throws {
        let f = try await fixture(); defer { f.store.disconnect(); try? FileManager.default.removeItem(at: f.url) }
        let audit = DurableReviewAudit()
        let task = Task { await f.binding.handler(f.createCall, context(audit)) }
        let id = try await pendingID(f.store)
        f.store.resolveReview(id: UUID(), approved: true)
        f.store.resolveReview(approved: true)
        XCTAssertNotNil(f.store.pendingReview)
        let count = await audit.decisionCount()
        XCTAssertEqual(count, 0)
        f.store.resolveReview(id: id, approved: false)
        let result = await task.value
        XCTAssertFalse(result.success)
        let disposition = await audit.lastDisposition()
        XCTAssertEqual(disposition, .declined)
        XCTAssertEqual(result.output, "The project change was declined. No write was performed.")
        XCTAssertFalse(exists(f))
    }

    func testExpiredAdmissionAndDecisionNeverWrite() async throws {
        for expired in [true, false] {
            let f = try await fixture(); defer { f.store.disconnect(); try? FileManager.default.removeItem(at: f.url) }
            let gate = DurableReviewGate()
            let audit = DurableReviewAudit(decisionGate: expired ? nil : gate, expired: expired, waitMilliseconds: expired ? 600_000 : 100)
            let task = Task { await f.binding.handler(f.createCall, context(audit)) }
            if !expired {
                let id = try await pendingID(f.store)
                f.store.resolveReview(id: id, approved: true)
                try await wait { await gate.entered }
                try await wait { f.store.pendingReview == nil }
                await gate.release()
            }
            let result = await task.value
            XCTAssertFalse(result.success)
            XCTAssertEqual(result.output, "The review expired. No write was performed.")
            XCTAssertNil(f.store.pendingReview)
            XCTAssertFalse(exists(f))
        }
    }

    func testChangedTargetAfterSavedReviewIsRefusedByNativeCommit() async throws {
        let f = try await fixture(); defer { f.store.disconnect(); try? FileManager.default.removeItem(at: f.url) }
        let target = f.url.appendingPathComponent("result.txt")
        try Data("original".utf8).write(to: target)
        let audit = DurableReviewAudit()
        let hash = SHA256.hash(data: Data("original".utf8)).map { String(format: "%02x", $0) }.joined()
        let call = NativeWorkspaceToolCall(callID: UUID().uuidString.lowercased(), grantID: f.host.grantID, toolName: "replaceFile",
            arguments: .init(path: "result.txt", text: "replacement", expectedHash: hash))
        let task = Task { await f.binding.handler(call, context(audit)) }
        let id = try await pendingID(f.store)
        try Data("changed independently".utf8).write(to: target)
        f.store.resolveReview(id: id, approved: true)
        let result = await task.value
        XCTAssertFalse(result.success)
        XCTAssertTrue(result.output.contains("No destination file was written by this attempt."), result.output)
        XCTAssertTrue(result.output.contains("Current destination bytes and hash were not verified; earlier reads may be stale."), result.output)
        XCTAssertEqual(try String(contentsOf: target, encoding: .utf8), "changed independently")
        let savedAction = await audit.lastAction()
        let action = try XCTUnwrap(savedAction)
        XCTAssertEqual(action.oldContent, try NativeChatToolContentFingerprint(observedUTF8: "original"))
        XCTAssertEqual(action.proposedContent, try NativeChatToolContentFingerprint(observedUTF8: "replacement"))
    }

    func testCommandReviewFailuresAndExpiryAreNotRecordedAsUserDeclines() async throws {
        for mode in 0..<4 {
            let f = try await fixture(); defer { f.store.disconnect(); try? FileManager.default.removeItem(at: f.url) }
            let audit = DurableReviewAudit(failPrepare: mode == 0, failDecision: mode == 1, expired: mode == 2)
            let call = NativeWorkspaceToolCall(callID: UUID().uuidString.lowercased(), grantID: f.host.grantID,
                toolName: "runCommand", arguments: .init(path: ".", command: "sh -c 'touch result.txt'"))
            let task = Task { await f.binding.handler(call, context(audit)) }
            if mode == 1 || mode == 3 {
                let id = try await pendingID(f.store)
                f.store.resolveReview(id: id, approved: mode == 1)
            }
            let result = await task.value
            XCTAssertFalse(result.success)
            XCTAssertFalse(exists(f))
            let outcome = try NativeChatToolHistoryCapture.validatedOutcome(call: call, result: result,
                commandExecuted: false, observedAtMilliseconds: 1)
            if mode == 3 {
                XCTAssertEqual(result.output, "Write access was declined. The read-only check changed no project files.")
                XCTAssertEqual(outcome.status, .denied)
                let disposition = await audit.lastDisposition()
                XCTAssertEqual(disposition, .declined)
            } else {
                let receipt = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(result.output.utf8)) as? [String: Any])
                XCTAssertEqual(receipt["status"] as? String, "notLaunched")
                XCTAssertEqual(receipt["launched"] as? Bool, false)
                XCTAssertEqual(receipt["message"] as? String,
                    (mode == 2 ? "The review expired." : "The review is unavailable.") +
                        " The read-only check changed no project files. No writable command was launched.")
                XCTAssertEqual(outcome.status, .failed)
            }
        }
    }

    func testScopeChangeAfterDecisionPersistenceBeforeDispatchIsRefused() async throws {
        let f = try await fixture(); defer { f.store.disconnect(); try? FileManager.default.removeItem(at: f.url) }
        let audit = DurableReviewAudit()
        let context = NativeWorkspaceToolExecutionContext(beginApproval: {}, endApproval: { await f.store.disconnect() }, reviewBridge: audit.bridge)
        let task = Task { await f.binding.handler(f.createCall, context) }
        let id = try await pendingID(f.store)
        f.store.resolveReview(id: id, approved: true)
        let result = await task.value
        XCTAssertFalse(result.success)
        let disposition = await audit.lastDisposition()
        XCTAssertEqual(disposition, .acceptedForThisAttempt)
        XCTAssertFalse(exists(f))
    }

    private struct Fixture {
        let url: URL
        let host: NativeAgentWorkspaceHost
        let store: NativeAgentWorkspaceAccessStore
        let binding: NativeWorkspaceRunBinding
        var createCall: NativeWorkspaceToolCall {
            .init(callID: UUID().uuidString.lowercased(), grantID: host.grantID, toolName: "createFile", arguments: .init(path: "result.txt", text: "reviewed bytes"))
        }
    }

    private func fixture(store suppliedStore: NativeAgentWorkspaceAccessStore? = nil) async throws -> Fixture {
        let url = URL(fileURLWithPath: "/private/tmp/FusionDurableReview-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
        let host = try NativeAgentWorkspaceHost(rootURL: url, allowsEditing: true)
        let commands = try NativeAgentCommandHost(rootURL: url, grantID: host.grantID)
        let selection = ProjectSelectionContext(requestID: UUID(), windowID: UUID(), profileID: LocalProfileID(),
            grantID: ProjectGrantID(), grantRevision: 1, rootIdentity: host.rootIdentity, displayName: host.displayName, persistence: .sessionOnly)
        let store = suppliedStore ?? NativeAgentWorkspaceAccessStore()
        store.acquireMutationLease = { _, _ in NativeAgentEditorMutationLease {} }
        store.acquireCommandLease = { _ in XCTFail("Refused command reached native launch lease"); return NativeAgentEditorMutationLease {} }
        await store.replaceHost(host, selection: selection, commands: commands)
        store.requireApprovalForSession()
        return try Fixture(url: url, host: host, store: store, binding: XCTUnwrap(store.binding(selection: selection, isCurrent: { true })))
    }

    private func context(_ audit: DurableReviewAudit) -> NativeWorkspaceToolExecutionContext {
        .init(beginApproval: {}, endApproval: {}, reviewBridge: audit.bridge)
    }
    private func exists(_ fixture: Fixture) -> Bool { FileManager.default.fileExists(atPath: fixture.url.appendingPathComponent("result.txt").path) }
    private func pendingID(_ store: NativeAgentWorkspaceAccessStore) async throws -> UUID {
        try await wait { store.pendingReview != nil || store.pendingCommandReview != nil }
        return try XCTUnwrap(store.pendingReview?.id ?? store.pendingCommandReview?.id)
    }
    private func wait(_ predicate: () async -> Bool) async throws {
        for _ in 0..<300 {
            if await predicate() { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTFail("Expected durable review boundary was not reached")
        throw NativeRuntimeError.cancelled
    }
}

private actor DurableReviewGate {
    private var continuation: CheckedContinuation<Void, Never>?
    private(set) var entered = false
    func wait() async {
        await withCheckedContinuation { continuation in self.continuation = continuation; entered = true }
    }
    func release() { let pending = continuation; continuation = nil; pending?.resume() }
}

private actor DurableReviewAudit {
    private var prepareGate: DurableReviewGate?
    private var decisionGate: DurableReviewGate?
    private let failPrepare: Bool
    private let failDecision: Bool
    private let replaceID: Bool
    private let expired: Bool
    private let waitMilliseconds: Int64
    private var saved: NativeChatToolReview?
    private var decisions = 0
    private var finishedDecision = false

    init(prepareGate: DurableReviewGate? = nil, decisionGate: DurableReviewGate? = nil,
         failPrepare: Bool = false, failDecision: Bool = false, replaceID: Bool = false,
         expired: Bool = false, waitMilliseconds: Int64 = 600_000) {
        self.prepareGate = prepareGate; self.decisionGate = decisionGate; self.failPrepare = failPrepare
        self.failDecision = failDecision; self.replaceID = replaceID; self.expired = expired; self.waitMilliseconds = waitMilliseconds
    }
    func setPrepareGate(_ gate: DurableReviewGate) { prepareGate = gate }
    func setDecisionGate(_ gate: DurableReviewGate) { decisionGate = gate }
    func lastID() -> UUID? { saved?.id }
    func lastAction() -> NativeChatToolReviewAction? { saved?.action }
    func lastDisposition() -> NativeChatToolReviewDisposition? { saved?.disposition }
    func decisionCount() -> Int { decisions }
    func didFinishDecision() -> Bool { finishedDecision }
    nonisolated var bridge: NativeChatToolReviewBridge {
        .init(prepare: { call, request in try await self.prepare(call, request) },
              decide: { review, decision in try await self.decide(review, decision) })
    }
    private func prepare(_ call: NativeWorkspaceToolCall, _ request: NativeChatToolReviewRequest) async throws -> NativeChatToolReview {
        await prepareGate?.wait()
        if failPrepare { throw NativeRuntimeError.cancelled }
        let selected = request.selection
        let now = Int64(Date().timeIntervalSince1970 * 1_000) - (expired ? 600_001 : 0)
        let value = try NativeChatToolReview(id: replaceID ? UUID() : request.id, executionID: "review-fixture", callID: call.callID,
            binding: .init(profileID: selected.profileID, libraryIncarnation: UUID(), threadID: UUID(), paneID: UUID(),
                selectionGeneration: 1, windowID: selected.windowID, projectGrantID: selected.grantID, projectGrantRevision: selected.grantRevision,
                rootIdentitySHA256: Data(SHA256.hash(data: selected.rootIdentity.bytes)), hostGrantID: call.grantID, sessionEpoch: request.sessionEpoch),
            action: request.action, approvalMode: request.approvalMode.rawValue, reason: request.reason,
            preparedAtMilliseconds: now, expiresAtMilliseconds: now + waitMilliseconds)
        saved = value
        return value
    }
    private func decide(_ review: NativeChatToolReview, _ decision: NativeChatToolReviewDisposition) async throws {
        decisions += 1
        defer { finishedDecision = true }
        guard saved == review else { throw NativeRuntimeError.cancelled }
        await decisionGate?.wait()
        if failDecision { throw NativeRuntimeError.cancelled }
        saved = try review.resolving(disposition: decision, atMilliseconds: Int64(Date().timeIntervalSince1970 * 1_000))
    }
}
