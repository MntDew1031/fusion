import Foundation
import FusionCore
import XCTest
@testable import FusionMac

@MainActor
final class NativeSubscriptionProjectTextTests: XCTestCase {
    func testOpenProjectPreservesSubscriptionTextForSendDurableSendAndRetry() async throws {
        for providerKind in [NativeLocalProviderKind.codex, .claude] {
            for durable in [false, true] {
                let owner = LocalProfileID(), profile = SubscriptionTextProfile(owner)
                let library = NativeChatLibraryService(ownerID: owner, profile: profile, storage: NativeChatThreadMemoryStorage())
                await library.load()
                let project = try XCTUnwrap(NativeChatProjectReference.forFolder(
                    URL(fileURLWithPath: "/private/tmp/subscription-text-project"), displayName: "Open project"))
                let thread = try await library.createThread(project: project)
                let provider = NativeLocalModelProvider(kind: providerKind, providerId: providerKind.rawValue,
                    modelId: providerKind == .claude ? "default" : "fixture-model", baseUrl: "")
                let connectionID = UUID().uuidString
                let adapter = SubscriptionTextOnlyAdapter()
                let router = NativeProviderRoutingRuntime(local: SubscriptionTextOnlyAdapter(), resolve: { _, _ in adapter })
                var workspaceCaptureCount = 0
                let pane = NativeChatPaneStore(paneID: UUID(), runtime: router, provider: provider,
                    configuration: { NativeModelConfiguration(provider: provider, subscriptionConnectionID: connectionID) },
                    workspaceBinding: {
                        workspaceCaptureCount += 1
                        throw NativeRuntimeError.projectAccessPreparing
                    }, library: durable ? library : nil)
                if durable { pane.select(threadID: thread.id) }
                pane.draft = "Hello from the selected project"
                XCTAssertTrue(pane.send())
                try await waitForCompletion(pane)
                XCTAssertNil(pane.errorMessage)
                XCTAssertEqual(pane.messages.last?.content, "Subscription response")
                XCTAssertEqual(workspaceCaptureCount, 0, "Text-only subscription must not try to acquire project tools")
                if durable {
                    let confirmation = try XCTUnwrap(pane.makeRetryConfirmation())
                    XCTAssertTrue(pane.confirmBranch(confirmation))
                    try await waitForCompletion(pane)
                    XCTAssertNil(pane.errorMessage)
                    XCTAssertEqual(pane.messages.last?.content, "Subscription response")
                    XCTAssertEqual(workspaceCaptureCount, 0, "Retry must preserve text-only admission")
                }
                let requests = await adapter.requests
                XCTAssertEqual(requests.count, durable ? 2 : 1)
                XCTAssertTrue(requests.allSatisfy { $0.workspace == nil && $0.fileAssistance == nil && $0.subscriptionConnectionID == connectionID })
                for request in requests {
                    if providerKind == .codex { XCTAssertNoThrow(try NativeCodexChatRuntime.transcript(request)) }
                    else { XCTAssertNoThrow(try NativeClaudeTextProtocol.input(request)) }
                }
            }
        }
    }

    private func waitForCompletion(_ pane: NativeChatPaneStore) async throws {
        for _ in 0..<2000 {
            if !pane.isRunning { return }
            try await Task.sleep(for: .milliseconds(2))
        }
        XCTFail("Subscription text did not complete")
    }
}

private actor SubscriptionTextOnlyAdapter: NativeChatRuntime {
    private(set) var requests: [NativeRuntimeGenerateRequest] = []
    // Deliberately implements only the text contract, just like production
    // subscriptions: a supplied workspace binding fails the default overload.
    nonisolated func events(for request: NativeRuntimeGenerateRequest) -> AsyncThrowingStream<NativeRuntimeEvent, Error> {
        AsyncThrowingStream { continuation in
            Task {
                await self.record(request)
                continuation.yield(.accepted)
                continuation.yield(.delta("Subscription response"))
                continuation.yield(.completed(text: "Subscription response", finishReason: "stop", usage: nil))
                continuation.finish()
            }
        }
    }
    private func record(_ request: NativeRuntimeGenerateRequest) { requests.append(request) }
    func cancel(requestID: String) async {}
}

private actor SubscriptionTextProfile: NativeDeviceProfileProviding {
    let owner: LocalProfileID
    private var sequence: UInt64 = 0
    init(_ owner: LocalProfileID) { self.owner = owner }
    func bootstrap() -> LocalProfileID { owner }
    func mintChatMutationID(for ownerID: LocalProfileID) throws -> NativeChatMutationID {
        guard ownerID == owner else { throw NativeDeviceProfileError.ownerConflict }
        sequence += 1
        return try NativeChatMutationID(sequence: sequence)
    }
}
