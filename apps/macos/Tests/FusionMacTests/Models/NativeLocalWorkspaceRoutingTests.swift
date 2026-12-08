import XCTest
@testable import FusionMac

final class NativeLocalWorkspaceRoutingTests: XCTestCase {
    func testRouterPreservesOriginalWorkspaceAuthority() async throws {
        let recorder = LocalBindingRecorder()
        let router = NativeProviderRoutingRuntime(local: recorder, resolve: { _, _ in nil })
        let configuration = try NativeWorkspaceConfiguration(grantID: UUID().uuidString.lowercased(), tools: ["readFile"])
        let binding = try NativeWorkspaceRunBinding(configuration: configuration) { _, _ in .init(success: true, output: "unused") }
        let request = try NativeRuntimeGenerateRequest(prompt: "read", provider: .developerDefault, workspace: configuration)
        for try await _ in router.events(for: request, toolHandler: binding.handler, subscriptionBinding: nil, workspaceBinding: binding) {}
        let received = await recorder.binding
        XCTAssertTrue(received?.publicationFence === binding.publicationFence)
        XCTAssertTrue(received?.cancellationIntent === binding.cancellationIntent)
        XCTAssertEqual(received?.configuration, configuration)
    }

    func testMismatchedOriginalBindingNeverReachesRuntime() async throws {
        let recorder = LocalBindingRecorder()
        let router = NativeProviderRoutingRuntime(local: recorder, resolve: { _, _ in nil })
        let configuration = try NativeWorkspaceConfiguration(grantID: UUID().uuidString.lowercased(), tools: ["readFile"])
        let other = try NativeWorkspaceConfiguration(grantID: UUID().uuidString.lowercased(), tools: ["readFile"])
        let binding = try NativeWorkspaceRunBinding(configuration: other) { _, _ in .init(success: true, output: "unused") }
        let request = try NativeRuntimeGenerateRequest(prompt: "read", provider: .developerDefault, workspace: configuration)
        do {
            for try await _ in router.events(for: request, toolHandler: binding.handler, subscriptionBinding: nil, workspaceBinding: binding) {}
            XCTFail("Mismatched authority admitted")
        } catch { XCTAssertEqual(error as? NativeRuntimeError, .unsafeCapabilities) }
        let received = await recorder.binding
        XCTAssertNil(received)
    }
}

private actor LocalBindingRecorder: NativeChatRuntime {
    private(set) var binding: NativeWorkspaceRunBinding?
    nonisolated func events(for request: NativeRuntimeGenerateRequest) -> AsyncThrowingStream<NativeRuntimeEvent, Error> {
        AsyncThrowingStream { $0.finish(throwing: NativeRuntimeError.unsafeCapabilities) }
    }
    nonisolated func events(for request: NativeRuntimeGenerateRequest, toolHandler: NativeWorkspaceToolHandler?, subscriptionBinding: NativeSubscriptionRunBinding?, workspaceBinding: NativeWorkspaceRunBinding?) -> AsyncThrowingStream<NativeRuntimeEvent, Error> {
        AsyncThrowingStream { continuation in
            Task { await self.record(workspaceBinding); continuation.finish() }
        }
    }
    private func record(_ value: NativeWorkspaceRunBinding?) { binding = value }
    func cancel(requestID: String) async {}
}
