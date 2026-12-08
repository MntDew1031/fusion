import Foundation
import FusionCore
import XCTest
@testable import FusionMac

@MainActor
final class NativeWorkspaceChatIntegrationTests: XCTestCase {
    func testNewChatsResolveFreshSelectedProjectReadGrantAtSendTime() async throws {
        let url = URL(fileURLWithPath: "/private/tmp").appendingPathComponent("FusionSelectedChat-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: url) }
        try Data("selected project contents".utf8).write(to: url.appendingPathComponent("file.txt"))
        let identity = try NativeAgentWorkspaceHost(rootURL: url)
        let selected = ProjectSelectionContext(requestID: UUID(), windowID: UUID(), profileID: LocalProfileID(),
            grantID: ProjectGrantID(), grantRevision: 1, rootIdentity: identity.rootIdentity,
            displayName: "Chosen project", persistence: .sessionOnly)
        await identity.revoke()
        let access = NativeAgentWorkspaceAccessStore()
        // The first pane exists before the user grants the selected project.
        let firstRuntime = WorkspaceChatRuntime()
        let first = NativeChatPaneStore(paneID: UUID(), runtime: firstRuntime, provider: .developerDefault,
            workspaceBinding: { try access.binding(selection: selected, isCurrent: { true }) })
        access.adoptSelectedFolder(url: url, selection: selected, isCurrent: { true })
        try await wait { access.isEnabled(for: selected) }
        let secondRuntime = WorkspaceChatRuntime()
        let second = NativeChatPaneStore(paneID: UUID(), runtime: secondRuntime, provider: .developerDefault,
            workspaceBinding: { try access.binding(selection: selected, isCurrent: { true }) })
        for (pane, runtime) in [(first, firstRuntime), (second, secondRuntime)] {
            pane.draft = "What is in my project?"; XCTAssertTrue(pane.send())
            let request = try await runtime.request()
            let config = try XCTUnwrap(request.workspace)
            XCTAssertEqual(config.projectName, "Chosen project")
            XCTAssertEqual(config.tools, NativeAgentWorkspaceHost.advertisedToolNames)
            let result = try await runtime.call(.init(callID: UUID().uuidString.lowercased(), grantID: config.grantId,
                toolName: "readFile", arguments: .init(path: "file.txt")))
            XCTAssertTrue(result.success); XCTAssertTrue(result.output.contains("selected project contents"))
            await runtime.complete("Read the selected project."); await pane.drain().value
        }
        access.disconnect()
    }

    func testGrantedToolsAreBoundOnceAndHostResultContinuesChat() async throws {
        let runtime = WorkspaceChatRuntime()
        let calls = WorkspaceInvocationCounter()
        let configuration = try NativeWorkspaceConfiguration(grantID: UUID().uuidString.lowercased(), tools: ["readFile"])
        var count = 0
        let pane = NativeChatPaneStore(paneID: UUID(), runtime: runtime, provider: .developerDefault,
            workspaceBinding: {
                count += 1
                return try .init(configuration: configuration, handler: { _, _ in await calls.record(); return .init(success: true, output: "file content") })
            })
        pane.draft = "Read test.yaml"
        XCTAssertTrue(pane.send())
        let request = try await runtime.request()
        XCTAssertEqual(request.workspace, configuration)
        XCTAssertEqual(request.timeout, .seconds(600))
        XCTAssertEqual(request.maximumOutputTokens, 8192)
        XCTAssertNil(request.fileAssistance)
        XCTAssertEqual(count, 1)
        let result = try await runtime.call(.init(callID: UUID().uuidString.lowercased(), grantID: configuration.grantId,
            toolName: "readFile", arguments: .init(path: "test.yaml")))
        XCTAssertEqual(result.output, "file content")
        await runtime.complete("The file contains file content.")
        try await wait { !pane.isRunning }
        XCTAssertEqual(pane.messages.last?.content, "The file contains file content.")
        let total = await calls.count
        XCTAssertEqual(total, 1)
        // A retained handler cannot disclose a fresh result once the turn ended.
        let stale = try await runtime.call(.init(callID: UUID().uuidString.lowercased(), grantID: configuration.grantId,
            toolName: "readFile", arguments: .init(path: "test.yaml")))
        XCTAssertFalse(stale.success)
        let after = await calls.count
        XCTAssertEqual(after, 1)
    }

    func testCancellationDeniesRetainedHandlerBeforeHostRead() async throws {
        let runtime = WorkspaceChatRuntime(), calls = WorkspaceInvocationCounter()
        let configuration = try NativeWorkspaceConfiguration(grantID: UUID().uuidString.lowercased(), tools: ["readFile"])
        let pane = NativeChatPaneStore(paneID: UUID(), runtime: runtime, provider: .developerDefault,
            workspaceBinding: { try .init(configuration: configuration, handler: { _, _ in
                await calls.record(); return .init(success: true, output: "must not escape")
            }) })
        pane.draft = "Read file"; XCTAssertTrue(pane.send())
        _ = try await runtime.request()
        pane.cancel()
        let result = try await runtime.call(.init(callID: UUID().uuidString.lowercased(), grantID: configuration.grantId,
            toolName: "readFile", arguments: .init(path: "test.yaml")))
        XCTAssertFalse(result.success)
        let total = await calls.count
        XCTAssertEqual(total, 0)
        await pane.drain().value
    }

    func testNoGrantLeavesOrdinaryChatWithoutHostCapability() async throws {
        let runtime = WorkspaceChatRuntime()
        let pane = NativeChatPaneStore(paneID: UUID(), runtime: runtime, provider: .developerDefault)
        pane.draft = "hello"; XCTAssertTrue(pane.send())
        let request = try await runtime.request()
        XCTAssertNil(request.workspace)
        XCTAssertNotNil(request.contextPolicy)
        XCTAssertEqual(request.timeout, .seconds(600))
        let handler = await runtime.hasHandler
        XCTAssertFalse(handler)
        await runtime.complete("hello"); await pane.drain().value
    }

    func testThreadSwitchSynchronouslyRevokesAlreadyProducedResult() async throws {
        let runtime = WorkspaceChatRuntime()
        let configuration = try NativeWorkspaceConfiguration(grantID: UUID().uuidString.lowercased(), tools: ["readFile"])
        let pane = NativeChatPaneStore(paneID: UUID(), runtime: runtime, provider: .developerDefault,
            workspaceBinding: { try .init(configuration: configuration, handler: { _, _ in
                .init(success: true, output: "old thread content")
            }) })
        pane.draft = "Read file"; XCTAssertTrue(pane.send())
        _ = try await runtime.request()
        let call = NativeWorkspaceToolCall(callID: UUID().uuidString.lowercased(), grantID: configuration.grantId,
            toolName: "readFile", arguments: .init(path: "test.yaml"))
        let result = try await runtime.call(call)
        let fence = try XCTUnwrap(result.publicationFence)
        XCTAssertTrue(fence.authorize(grantID: configuration.grantId))
        pane.select(threadID: UUID())
        XCTAssertFalse(fence.authorize(grantID: configuration.grantId))
        let stale = try await runtime.call(call)
        XCTAssertFalse(stale.success)
        await pane.drain().value
    }

    func testCancellationDuringHostReadSuppressesCompletedContent() async throws {
        let runtime = WorkspaceChatRuntime(), read = SuspendedWorkspaceRead()
        let configuration = try NativeWorkspaceConfiguration(grantID: UUID().uuidString.lowercased(), tools: ["readFile"])
        let pane = NativeChatPaneStore(paneID: UUID(), runtime: runtime, provider: .developerDefault,
            workspaceBinding: { try .init(configuration: configuration, handler: { _, _ in await read.perform() }) })
        pane.draft = "Read file"; XCTAssertTrue(pane.send())
        _ = try await runtime.request()
        let operation = Task { try await runtime.call(.init(callID: UUID().uuidString.lowercased(),
            grantID: configuration.grantId, toolName: "readFile", arguments: .init(path: "test.yaml"))) }
        try await read.waitUntilStarted()
        pane.cancel()
        await read.finish()
        let result = try await operation.value
        XCTAssertFalse(result.success)
        XCTAssertFalse(result.output.contains("sensitive completed content"))
        await pane.drain().value
    }

    private func wait(_ condition: @escaping @MainActor () -> Bool) async throws {
        for _ in 0..<500 { if condition() { return }; try await Task.sleep(for: .milliseconds(10)) }
        XCTFail("Chat did not reach the expected state.")
    }
}

private actor WorkspaceInvocationCounter {
    private(set) var count = 0
    func record() { count += 1 }
}

private actor SuspendedWorkspaceRead {
    private var continuation: CheckedContinuation<NativeWorkspaceToolResult, Never>?
    func perform() async -> NativeWorkspaceToolResult {
        await withCheckedContinuation { continuation = $0 }
    }
    func waitUntilStarted() async throws {
        for _ in 0..<500 { if continuation != nil { return }; try await Task.sleep(for: .milliseconds(10)) }
        throw NativeRuntimeError.timedOut
    }
    func finish() {
        continuation?.resume(returning: .init(success: true, output: "sensitive completed content"))
        continuation = nil
    }
}

private actor WorkspaceChatRuntime: LegacyPreparedTestRuntime {
    private var captured: NativeRuntimeGenerateRequest?
    private var handler: NativeWorkspaceToolHandler?
    private var continuation: AsyncThrowingStream<NativeRuntimeEvent, Error>.Continuation?
    var hasHandler: Bool { handler != nil }
    nonisolated func events(for request: NativeRuntimeGenerateRequest) -> AsyncThrowingStream<NativeRuntimeEvent, Error> {
        events(for: request, toolHandler: nil)
    }
    nonisolated func events(for request: NativeRuntimeGenerateRequest, toolHandler: NativeWorkspaceToolHandler?) -> AsyncThrowingStream<NativeRuntimeEvent, Error> {
        AsyncThrowingStream { continuation in
            Task { await self.capture(request, handler: toolHandler, continuation: continuation) }
        }
    }
    nonisolated func events(for request: NativeRuntimeGenerateRequest,
                            toolHandler: NativeWorkspaceToolHandler?,
                            subscriptionBinding: NativeSubscriptionRunBinding?,
                            workspaceBinding: NativeWorkspaceRunBinding?) -> AsyncThrowingStream<NativeRuntimeEvent, Error> {
        guard !request.provider.kind.isSubscription, subscriptionBinding == nil,
              request.workspace == workspaceBinding?.configuration,
              workspaceBinding != nil || toolHandler == nil else {
            return AsyncThrowingStream { $0.finish(throwing: NativeRuntimeError.unsafeCapabilities) }
        }
        return AsyncThrowingStream { continuation in
            Task { await self.capture(request, handler: toolHandler ?? workspaceBinding?.handler, continuation: continuation) }
        }
    }
    private func capture(_ request: NativeRuntimeGenerateRequest, handler: NativeWorkspaceToolHandler?, continuation: AsyncThrowingStream<NativeRuntimeEvent, Error>.Continuation) {
        captured = request; self.handler = handler; self.continuation = continuation
        continuation.yield(.accepted)
    }
    func request() async throws -> NativeRuntimeGenerateRequest {
        for _ in 0..<500 { if let captured { return captured }; try await Task.sleep(for: .milliseconds(10)) }
        throw NativeRuntimeError.timedOut
    }
    func call(_ call: NativeWorkspaceToolCall) async throws -> NativeWorkspaceToolResult {
        guard let handler else { throw NativeRuntimeError.unsafeCapabilities }
        return await handler(call, .unmanaged)
    }
    func complete(_ text: String) { continuation?.yield(.completed(text: text, finishReason: "stop", usage: nil)); continuation?.finish() }
    func cancel(requestID: String) { continuation?.finish(throwing: NativeRuntimeError.cancelled) }
}
