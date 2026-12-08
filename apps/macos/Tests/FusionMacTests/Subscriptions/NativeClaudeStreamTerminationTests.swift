import Foundation
import FusionCore
import XCTest
@testable import FusionMac

@MainActor
final class NativeClaudeStreamTerminationTests: XCTestCase {
    func testTextSuccessReleasesAdmissionBeforeStreamTermination() async throws {
        try await checkSuccessor(workspace: false)
    }

    func testTextFailureReleasesAdmissionBeforeStreamTermination() async throws {
        try await checkSuccessor(workspace: false, failure: .malformedResponse)
    }

    func testTextCancellationReleasesAdmissionBeforeStreamTermination() async throws {
        try await checkSuccessor(workspace: false, failure: .cancelled)
    }

    func testWorkspaceSuccessReleasesAdmissionBeforeStreamTermination() async throws {
        try await checkSuccessor(workspace: true)
    }

    func testWorkspaceFailureReleasesAdmissionBeforeStreamTermination() async throws {
        try await checkSuccessor(workspace: true, failure: .malformedResponse)
    }

    func testWorkspaceCancellationReleasesAdmissionBeforeStreamTermination() async throws {
        try await checkSuccessor(workspace: true, failure: .cancelled)
    }

    func testIncompleteWorkspaceCleanupKeepsAdmissionAtStreamTermination() async throws {
        for state in [NativeRuntimeCleanupState.pending, .ownershipUnknown] {
            try await checkSuccessor(workspace: true, cleanup: state)
        }
    }

    private func checkSuccessor(workspace: Bool, failure: NativeRuntimeError? = nil,
        cleanup: NativeRuntimeCleanupState = .settled) async throws {
        let registry = ClaudeTextCancellationRegistry()
        let client = ClaudeTerminationClient(firstFailure: failure, cleanup: cleanup)
        let runtime = NativeClaudeTextRuntime(cancellations: registry) { _ in
            .init(client: client, isCurrent: { true }, admitWorkspace: { _ in })
        }
        let (request, binding) = try input()
        let (nextRequest, nextBinding) = try input()
        let next = AsyncStream<AsyncThrowingStream<NativeRuntimeEvent, Error>>.makeStream()
        let stream = runtime.events(for: request, toolHandler: nil,
            subscriptionBinding: workspace ? binding : nil, onTermination: { reason in
                guard case .finished = reason else { XCTFail("Expected producer termination"); return }
                XCTAssertEqual(registry.isBusy, cleanup != .settled,
                    "Settled admission must be released before the caller sees termination")
                // finish invokes this synchronously: successor admission cannot be
                // rescued by the producer's later defer or another executor turn.
                next.continuation.yield(runtime.events(for: nextRequest, toolHandler: nil,
                    subscriptionBinding: workspace ? nextBinding : nil))
                next.continuation.finish()
            })
        do {
            for try await _ in stream {}
            XCTAssertNil(failure)
            XCTAssertEqual(cleanup, .settled)
        } catch {
            if cleanup != .settled { XCTAssertEqual(error as? NativeClaudeAccountError, .cleanupIncomplete) }
            else { XCTAssertEqual(error as? NativeRuntimeError, failure) }
        }
        var nextIterator = next.stream.makeAsyncIterator()
        let nextStream = await nextIterator.next()
        let successor = try XCTUnwrap(nextStream)
        do {
            var result: NativeRuntimeEvent?
            for try await event in successor { result = event }
            XCTAssertEqual(cleanup, .settled)
            XCTAssertEqual(result, .completed(text: "reply", finishReason: "stop", usage: nil))
        } catch {
            if cleanup == .settled { XCTFail("Immediate successor was rejected: \(error)") }
            else { XCTAssertEqual(error as? NativeRuntimeError, .busy) }
        }
        let calls = await client.calls
        XCTAssertEqual(calls, cleanup == .settled ? 2 : 1, "No automatic retry or quarantined successor")
    }

    private func input() throws -> (NativeRuntimeGenerateRequest, NativeSubscriptionRunBinding) {
        let account = UUID().uuidString.lowercased()
        let request = try NativeRuntimeGenerateRequest(prompt: "fixture", provider:
            .init(kind: .claude, providerId: "claude", modelId: "default", baseUrl: ""), subscriptionConnectionID: account)
        let workspace = try NativeWorkspaceRunBinding(configuration: .init(grantID: UUID().uuidString.lowercased(),
            tools: NativeSubscriptionToolCatalog.readNames, projectName: "fixture")) { _, _ in .init(success: true, output: "read") }
        return (request, .init(requestID: request.requestID, subscriptionConnectionID: account,
            workspace: workspace, isCurrent: { true }))
    }
}

private actor ClaudeTerminationClient: NativeClaudeAccountConnecting {
    nonisolated let supportsWorkspaceReads = true
    let firstFailure: NativeRuntimeError?
    let cleanup: NativeRuntimeCleanupState
    private(set) var calls = 0
    init(firstFailure: NativeRuntimeError?, cleanup: NativeRuntimeCleanupState) {
        self.firstFailure = firstFailure; self.cleanup = cleanup
    }
    private func begin() throws {
        calls += 1
        if calls == 1, let firstFailure { throw firstFailure }
    }
    func generateText(_ request: NativeRuntimeGenerateRequest,
        onEvent: @escaping @Sendable (NativeRuntimeEvent) async throws -> Void) async throws {
        try begin()
        try await onEvent(.completed(text: "reply", finishReason: "stop", usage: nil))
    }
    func reserveWorkspace(_ request: NativeRuntimeGenerateRequest,
        binding: NativeSubscriptionRunBinding) async throws -> NativeClaudeWorkspaceReservation {
        let cleanup = cleanup
        return .init(run: { [self] sink in
            try await begin()
            try sink(.completed(text: "reply", finishReason: "stop", usage: nil))
        }, cleanup: { _ in cleanup }, acknowledge: { cleanup == .settled })
    }
    func readAccount() async throws -> NativeClaudeAccountSummary? { nil }
    func login(subscription: Bool, onChallenge: @escaping @Sendable (NativeClaudeLoginChallenge) async -> Void) async throws {
        throw NativeClaudeAccountError.invalidRequest
    }
    func disconnect() async -> Bool { true }
    var cleanupState: NativeRuntimeCleanupState { .settled }
    func disconnectState() async -> NativeRuntimeCleanupState { .settled }
    func observeDisconnectCleanup() async -> NativeRuntimeCleanupState { .settled }
}
