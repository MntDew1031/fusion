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
