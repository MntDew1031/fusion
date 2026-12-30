import Foundation
import FusionCore
import XCTest
@testable import FusionMac

@MainActor
final class NativeClaudeBufferedPaneTests: XCTestCase {
    func testPaneRejectsBufferedClaudeCompletionRevokedBeforeConsumption() async throws {
        try await checkBufferedPane(revoke: true)
    }
    func testPaneAcceptsNormalBufferedClaudeCompletion() async throws {
        try await checkBufferedPane(revoke: false)
    }
    func testDurablePaneRejectsCompletionRevokedInsideStorage() async throws {
        try await checkDurablePane(mode: .beforeCommit)
    }
    func testDurablePanePreservesUncertainCommittedReceiptAfterRevocation() async throws {
        try await checkDurablePane(mode: .afterCommit)
    }
    func testDurablePaneStoresAuthorizedCompletion() async throws {
        try await checkDurablePane(mode: .normal)
    }
    func testCompletedReplyRetainsRevokedPublicationForItsFullCommandOutput() async throws {
        let provider = NativeLocalModelProvider(kind: .claude, providerId: "claude", modelId: "default", baseUrl: "")
        let binding = try NativeWorkspaceRunBinding(configuration: NativeWorkspaceConfiguration(
            grantID: UUID().uuidString.lowercased(), tools: NativeSubscriptionToolCatalog.readNames,
            projectName: "fixture")) { _, _ in .init(success: false, output: "unused") }
        let profileID = LocalProfileID()
        let library = NativeChatLibraryService(ownerID: profileID,
            profile: CompletionPaneProfile(profileID), storage: NativeChatThreadMemoryStorage())
        await library.load()
        let thread = try await library.createThread()
        let pane = NativeChatPaneStore(paneID: UUID(), runtime: BufferedClaudeFixture(revoke: false),
            provider: provider, configuration: {
                .init(provider: provider, subscriptionConnectionID: UUID().uuidString,
                      supportsSubscriptionWorkspaceReads: true)
            }, workspaceBinding: { binding }, library: library)
        pane.select(threadID: thread.id)
        pane.draft = "Synthetic command reply"
        XCTAssertTrue(pane.send())
        await pane.drain().value
        XCTAssertEqual(pane.state, .idle)
        XCTAssertEqual(library.thread(id: thread.id)?.executions.last?.status, .complete)
        XCTAssertFalse(binding.publicationFence.authorize(grantID: binding.configuration.grantId),
            "Retained display provenance must never keep mutation authority alive")
        XCTAssertTrue(pane.displayedWorkspacePublication === binding.publicationFence,
            "Completed command output must retain the exact reply's display provenance")
        let other = try await library.createThread()
        pane.select(threadID: other.id)
        XCTAssertNil(pane.displayedWorkspacePublication, "Output provenance must not follow another thread")
        await pane.retire().value
    }

    func testFullCommandOutputRemainsAnchoredToItsCompletedReplyAcrossAnotherTurn() async throws {
        let provider = NativeLocalModelProvider(kind: .claude, providerId: "claude", modelId: "default", baseUrl: "")
        let profileID = LocalProfileID(), paneID = UUID()
        let connectionID = UUID().uuidString
        let grantID = UUID().uuidString.lowercased()
        let fixture = try ProjectDirectoryFixture()
        defer { try? fixture.remove() }
        let library = NativeChatLibraryService(ownerID: profileID,
            profile: CompletionPaneProfile(profileID),
            storage: NativeChatFolderThreadStorage(rootURL: fixture.root, owner: profileID))
        await library.load()
        let thread = try await library.createThread()
        let fullOutput = String(repeating: "Synthetic command output line.\n", count: 200) + "END-OF-FULL-OUTPUT"
        let capture = CompletedCommandCapture()
        let runtime = RecordedCommandReplyRuntime { request, binding in
            guard request.prompt == "Synthetic command" else { return }
            let displayOwner = try XCTUnwrap(binding.workspace.publicationFence.chatOutputOwner)
            let owner = NativeChatRunOwner(paneID: paneID, threadID: thread.id,
                selectionGeneration: displayOwner.selectionGeneration, requestID: request.requestID)
            let call = try await library.beginToolCall(owner: owner, callID: "synthetic-command", toolName: "runCommand")
            _ = try await library.recordToolOutcome(owner: owner, callID: call.callID,
                outcome: .init(status: .completed, observedAtMilliseconds: call.requestedAtMilliseconds,
                    exitCode: 0, output: .init(observedUTF8: fullOutput)))
            _ = try await library.resolveToolDelivery(owner: owner, callID: call.callID, delivery: .delivered)
            capture.owner = displayOwner
            capture.output = fullOutput
            capture.fence = binding.workspace.publicationFence
        }
        let pane = NativeChatPaneStore(paneID: paneID, runtime: runtime, provider: provider, configuration: {
            .init(provider: provider, subscriptionConnectionID: connectionID,
                  supportsSubscriptionWorkspaceReads: true)
        }, workspaceBinding: {
            try NativeWorkspaceRunBinding(configuration: .init(grantID: grantID,
                tools: NativeSubscriptionToolCatalog.readNames, projectName: "fixture")) { _, _ in
                XCTFail("This synthetic receipt fixture must not launch a command")
                return .init(success: false, output: "unused")
            }
        }, library: library)
        func completedExecution(_ count: Int) async throws -> NativeChatExecutionRecord {
            let deadline = ContinuousClock.now.advanced(by: .seconds(3))
            while ContinuousClock.now < deadline, pane.state != .failed {
                if pane.state == .idle, let executions = library.thread(id: thread.id)?.executions,
                   executions.count == count, let last = executions.last, last.status == .complete {
                    return last
                }
                try await Task.sleep(for: .milliseconds(5))
            }
            return try XCTUnwrap(nil as NativeChatExecutionRecord?,
                pane.errorMessage ?? "The prepared reply did not complete")
        }
        pane.select(threadID: thread.id)
        pane.draft = "Synthetic command"
        let hydrationDeadline = ContinuousClock.now.advanced(by: .seconds(3))
        while !pane.canSend, ContinuousClock.now < hydrationDeadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        guard pane.send() else {
            XCTFail("The disposable folder chat did not finish hydration: \(pane.errorMessage ?? "no error")")
            return
        }
        let first = try await completedExecution(1)
        let firstMessage = try XCTUnwrap(first.assistantMessageID)
        let owner = try XCTUnwrap(capture.owner)
        let fence = try XCTUnwrap(capture.fence)
        XCTAssertFalse(fence.authorize(grantID: fence.grantID))
        XCTAssertEqual(pane.completedCommandOutputMessageID(for: owner), firstMessage)
        let receipt = try XCTUnwrap(library.thread(id: thread.id)?.toolHistory?.records.first?.outcome?.output)
        XCTAssertEqual(receipt.excerpt.utf8.count, NativeChatToolOutput.maximumExcerptBytes)
        XCTAssertFalse(receipt.excerpt.contains("END-OF-FULL-OUTPUT"))
        XCTAssertEqual(receipt.totalByteCount, fullOutput.utf8.count)
        let card = ChatCommandOutputCard(output: capture.output, status: .completed, cleanupPending: false)
        XCTAssertTrue(card.displayedOutput.hasSuffix("END-OF-FULL-OUTPUT"))

        let deadline = ContinuousClock.now.advanced(by: .seconds(3))
        while !(await library.drain(threadID: thread.id)), ContinuousClock.now < deadline { await Task.yield() }
        XCTAssertTrue(library.canStartRun(threadID: thread.id))
        pane.draft = "A later reply without a command"
        XCTAssertTrue(pane.send())
        let second = try await completedExecution(2)
        let secondMessage = try XCTUnwrap(second.assistantMessageID)
        XCTAssertNotEqual(firstMessage, secondMessage)
        XCTAssertEqual(pane.completedCommandOutputMessageID(for: owner), firstMessage,
            "The retained full output must stay below its own reply, not move to the next one")
        XCTAssertEqual(library.thread(id: thread.id)?.toolHistory?.records.first?.outcome?.output, receipt,
            "The durable excerpt must remain unchanged")
        let foreignPane = NativeChatCommandOutputOwner(paneID: UUID(), threadID: owner.threadID,
            selectionGeneration: owner.selectionGeneration, requestID: owner.requestID)
        XCTAssertNil(pane.completedCommandOutputMessageID(for: foreignPane))
        let foreignRequest = NativeChatCommandOutputOwner(paneID: owner.paneID, threadID: owner.threadID,
            selectionGeneration: owner.selectionGeneration, requestID: "another-request")
        XCTAssertNil(pane.completedCommandOutputMessageID(for: foreignRequest))
        let other = try await library.createThread()
        pane.select(threadID: other.id)
        XCTAssertNil(pane.completedCommandOutputMessageID(for: owner))
        pane.select(threadID: thread.id)
        XCTAssertNil(pane.completedCommandOutputMessageID(for: owner), "Reselection must not revive an old display owner")
        await pane.retire().value
    }

    func testReusingPublicationCannotRelabelAnEarlierCommandsDisplayOwner() throws {
        let fence = try NativeWorkspacePublicationFence(grantID: UUID().uuidString.lowercased())
        let first = NativeChatCommandOutputOwner(paneID: UUID(), threadID: UUID(), selectionGeneration: 1, requestID: "first")
        let later = NativeChatCommandOutputOwner(paneID: first.paneID, threadID: first.threadID,
            selectionGeneration: 1, requestID: "later")
        fence.bindChatOutputOwner(first)
        XCTAssertEqual(fence.chatOutputOwner, first)
        fence.bindChatOutputOwner(later)
        XCTAssertNil(fence.chatOutputOwner)
        fence.bindChatOutputOwner(first)
        XCTAssertNil(fence.chatOutputOwner, "Conflicting provenance must stay unavailable")
        fence.revoke()
        XCTAssertFalse(fence.authorize(grantID: fence.grantID))
    }

    private func checkDurablePane(mode: CompletionRevocationStorage.Mode) async throws {
        let provider = NativeLocalModelProvider(kind: .claude, providerId: "claude", modelId: "default", baseUrl: "")
        let workspace = try NativeWorkspaceRunBinding(configuration: NativeWorkspaceConfiguration(
            grantID: UUID().uuidString.lowercased(), tools: NativeSubscriptionToolCatalog.readNames,
            projectName: "fixture")) { _, _ in .init(success: false, output: "unused") }
        let profileID = LocalProfileID()
        let storage = CompletionRevocationStorage(mode: mode, fence: workspace.publicationFence)
        let library = NativeChatLibraryService(ownerID: profileID,
            profile: CompletionPaneProfile(profileID), storage: storage)
        await library.load()
        let thread = try await library.createThread()
        let pane = NativeChatPaneStore(paneID: UUID(), runtime: BufferedClaudeFixture(revoke: false),
            provider: provider, configuration: {
                .init(provider: provider, subscriptionConnectionID: UUID().uuidString,
                      supportsSubscriptionWorkspaceReads: true)
            }, workspaceBinding: { workspace }, library: library)
        let observer = NativeChatPaneStore(paneID: UUID(), runtime: BufferedClaudeFixture(revoke: false),
                                           provider: provider, library: library)
        observer.select(threadID: thread.id)
        pane.select(threadID: thread.id)
        pane.draft = "Inspect project"
        XCTAssertTrue(pane.send())
        let deadline = ContinuousClock.now.advanced(by: .seconds(3))
        while pane.isRunning && ContinuousClock.now < deadline { await Task.yield() }
        XCTAssertFalse(pane.isRunning)
        let stored = try await storage.load(ownerID: profileID)
        let saved = try XCTUnwrap(stored.threads.first)
        XCTAssertEqual(saved.executions.first?.status, mode == .beforeCommit ? .cancelled : .complete)
        XCTAssertEqual(saved.messages.map(\.content), mode == .beforeCommit
            ? ["Inspect project"] : ["Inspect project", "Buffered reply"])
        let attempts = await storage.protectedAttempts
        XCTAssertEqual(attempts, mode == .afterCommit ? 2 : 1)
        XCTAssertTrue(pane.streamingResponse.isEmpty)
        let displayed = mode == .normal ? ["Inspect project", "Buffered reply"] : ["Inspect project"]
        XCTAssertEqual(pane.messages.map(\.content), displayed)
        XCTAssertEqual(observer.messages.map(\.content), displayed)
        // A committed receipt is history, even when its live delivery was revoked.
        pane.select(threadID: nil)
        pane.select(threadID: thread.id)
        XCTAssertEqual(pane.messages.map(\.content), saved.messages.map(\.content))
        observer.retire()
        pane.retire()
    }
    private func checkBufferedPane(revoke: Bool) async throws {
        let provider = NativeLocalModelProvider(kind: .claude, providerId: "claude", modelId: "default", baseUrl: "")
        let workspace = try NativeWorkspaceRunBinding(configuration: NativeWorkspaceConfiguration(
            grantID: UUID().uuidString.lowercased(), tools: NativeSubscriptionToolCatalog.readNames,
            projectName: "fixture")) { _, _ in
                XCTFail("Buffer delivery test must not execute a native tool")
                return .init(success: false, output: "not called")
            }
        let pane = NativeChatPaneStore(paneID: UUID(), runtime: BufferedClaudeFixture(revoke: revoke),
            provider: provider, configuration: {
                .init(provider: provider, subscriptionConnectionID: UUID().uuidString,
                      supportsSubscriptionWorkspaceReads: true)
            }, workspaceBinding: { workspace })
        pane.draft = "Inspect project"
        XCTAssertTrue(pane.send())
        let deadline = ContinuousClock.now.advanced(by: .seconds(3))
        while pane.isRunning && ContinuousClock.now < deadline { await Task.yield() }
        XCTAssertFalse(pane.isRunning)
        XCTAssertEqual(pane.messages.map(\.content), revoke ? ["Inspect project"] : ["Inspect project", "Buffered reply"])
        XCTAssertTrue(pane.streamingResponse.isEmpty)
        pane.retire()
    }
}

private struct BufferedClaudeFixture: NativeChatRuntime {
    let revoke: Bool
    func events(for request: NativeRuntimeGenerateRequest) -> AsyncThrowingStream<NativeRuntimeEvent, Error> {
        AsyncThrowingStream { $0.finish(throwing: NativeRuntimeError.unsafeCapabilities) }
    }
    func events(for request: NativeRuntimeGenerateRequest, toolHandler: NativeWorkspaceToolHandler?,
                subscriptionBinding: NativeSubscriptionRunBinding?) -> AsyncThrowingStream<NativeRuntimeEvent, Error> {
        AsyncThrowingStream { continuation in
            guard toolHandler == nil, let subscriptionBinding else {
                continuation.finish(throwing: NativeRuntimeError.unsafeCapabilities); return
            }
            continuation.yield(.accepted)
            continuation.yield(.delta("Buffered reply"))
            continuation.yield(.completed(text: "Buffered reply", finishReason: "stop", usage: nil))
            continuation.finish()
            // Stream construction is synchronous: this revocation occurs after
            // enqueue, yet before the MainActor pane can consume the first item.
            if revoke { subscriptionBinding.workspace.publicationFence.revoke() }
        }
    }
    func cancel(requestID: String) async {}
}

private actor CompletionPaneProfile: NativeDeviceProfileProviding {
    let owner: LocalProfileID
    var sequence: UInt64 = 0
    init(_ owner: LocalProfileID) { self.owner = owner }
    func bootstrap() -> LocalProfileID { owner }
    func mintChatMutationID(for ownerID: LocalProfileID) throws -> NativeChatMutationID {
        guard ownerID == owner else { throw NativeDeviceProfileError.ownerConflict }
        sequence += 1
        return try NativeChatMutationID(sequence: sequence)
    }
}

private actor CompletionRevocationStorage: NativeChatThreadStoring {
    enum Mode: Sendable { case normal, beforeCommit, afterCommit }
    let mode: Mode
    let fence: NativeWorkspacePublicationFence
    let base = NativeChatThreadMemoryStorage()
    private(set) var protectedAttempts = 0
    init(mode: Mode, fence: NativeWorkspacePublicationFence) { self.mode = mode; self.fence = fence }
    func load(ownerID: LocalProfileID) async throws -> NativeChatLibraryDocument {
        try await base.load(ownerID: ownerID)
    }
    func mutate(ownerID: LocalProfileID, mutationID: NativeChatMutationID,
                mutation: NativeChatStorageMutation) async throws -> NativeChatStorageMutationResult {
        try await mutate(ownerID: ownerID, mutationID: mutationID, mutation: mutation, authorization: nil)
    }
    func mutate(ownerID: LocalProfileID, mutationID: NativeChatMutationID,
                mutation: NativeChatStorageMutation,
                authorization: NativeChatCompletionAuthorization?) async throws -> NativeChatStorageMutationResult {
        if mutation.kind == .completeExecution {
            guard authorization != nil else { throw NativeRuntimeError.unsafeCapabilities }
            protectedAttempts += 1
            if mode == .beforeCommit { fence.revoke() }
        }
        let result = try await base.mutate(ownerID: ownerID, mutationID: mutationID,
                                          mutation: mutation, authorization: authorization)
        if mutation.kind == .completeExecution, mode == .afterCommit, !result.replayed {
            fence.revoke()
            throw NativeChatLibraryError.unavailable
        }
        return result
    }
}

@MainActor
private final class CompletedCommandCapture {
    var owner: NativeChatCommandOutputOwner?
    var output = ""
    var fence: NativeWorkspacePublicationFence?
}

private final class RecordedCommandReplyRuntime: LegacyPreparedTestRuntime {
    let record: @MainActor @Sendable (NativeRuntimeGenerateRequest, NativeSubscriptionRunBinding) async throws -> Void

    init(record: @escaping @MainActor @Sendable (
        NativeRuntimeGenerateRequest, NativeSubscriptionRunBinding
    ) async throws -> Void) {
        self.record = record
    }

    func events(for request: NativeRuntimeGenerateRequest) -> AsyncThrowingStream<NativeRuntimeEvent, Error> {
        AsyncThrowingStream { $0.finish(throwing: NativeRuntimeError.unsafeCapabilities) }
    }
    func events(for request: NativeRuntimeGenerateRequest, toolHandler: NativeWorkspaceToolHandler?,
                subscriptionBinding: NativeSubscriptionRunBinding?) -> AsyncThrowingStream<NativeRuntimeEvent, Error> {
        AsyncThrowingStream { continuation in
            Task {
                do {
                    guard let subscriptionBinding else { throw NativeRuntimeError.unsafeCapabilities }
                    continuation.yield(.accepted)
                    try await record(request, subscriptionBinding)
                    continuation.yield(.toolReceiptDelivered)
                    continuation.yield(.completed(text: "Synthetic completed reply", finishReason: "stop", usage: nil))
                    continuation.finish()
                } catch { continuation.finish(throwing: error) }
            }
        }
    }
    func cancel(requestID: String) async {}
}
