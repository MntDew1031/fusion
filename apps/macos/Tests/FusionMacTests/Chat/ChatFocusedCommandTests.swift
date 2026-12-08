import Foundation
import FusionCore
import XCTest
@testable import FusionMac

@MainActor
final class ChatFocusedCommandTests: XCTestCase {
    func testStopFocusedChatCancelsOnlyFocusedVisiblePaneAndIsIdempotent() async throws {
        let owner = LocalProfileID(), profile = FocusedCommandProfile(owner)
        let library = NativeChatLibraryService(
            ownerID: owner, profile: profile, storage: NativeChatThreadMemoryStorage()
        )
        await library.load()
        let firstThread = try await library.createThread()
        let secondThread = try await library.createThread()
        let firstRuntime = FocusedCommandRuntime(), secondRuntime = FocusedCommandRuntime()
        let factory = FocusedCommandRuntimeFactory([firstRuntime, secondRuntime])
        let workspace = WorkspaceStore(makeChatRuntime: { factory.make() })
        workspace.bindChatLibrary(library)

        let firstPaneID = try XCTUnwrap(workspace.layout.panes.first(where: { $0.kind == .chat })?.id)
        workspace.selectChat(threadID: firstThread.id)
        let firstPane = try XCTUnwrap(workspace.chatStore(for: firstPaneID))
        firstPane.draft = "First response"
        workspace.sendFocusedChat()
        let firstRequest = try await firstRuntime.nextRequest()

        workspace.add(.chat)
        let secondPaneID = try XCTUnwrap(workspace.layout.panes.last?.id)
        workspace.selectChat(threadID: secondThread.id)
        let secondPane = try XCTUnwrap(workspace.chatStore(for: secondPaneID))
        secondPane.draft = "Second response"
        workspace.sendFocusedChat()
        let secondRequest = try await secondRuntime.nextRequest()

        workspace.focus(firstPaneID)
        workspace.nativeCompositionIsClear = { false }
        XCTAssertTrue(workspace.canStopFocusedChat, "Stop does not require a clear composer composition")
        workspace.stopFocusedChat()
        workspace.stopFocusedChat()

        try await eventually { await firstRuntime.cancelledIDs() == [firstRequest.requestID] }
        let secondCancellations = await secondRuntime.cancelledIDs()
        XCTAssertEqual(secondCancellations, [])
        XCTAssertTrue(secondPane.isRunning)
        XCTAssertEqual(secondPane.state, .running(requestID: secondRequest.requestID))

        await firstPane.drain().value
        secondPane.cancel()
        await secondPane.drain().value
    }

    func testStopFocusedChatDoesNothingWhileCodePaneIsFocused() async throws {
        let owner = LocalProfileID(), profile = FocusedCommandProfile(owner)
        let library = NativeChatLibraryService(
            ownerID: owner, profile: profile, storage: NativeChatThreadMemoryStorage()
        )
        await library.load()
        let thread = try await library.createThread()
        let runtime = FocusedCommandRuntime()
        let workspace = WorkspaceStore(makeChatRuntime: { runtime })
        workspace.bindChatLibrary(library)

        let chatPaneID = try XCTUnwrap(workspace.layout.panes.first(where: { $0.kind == .chat })?.id)
        workspace.selectChat(threadID: thread.id)
        let chat = try XCTUnwrap(workspace.chatStore(for: chatPaneID))
        chat.draft = "Keep running"
        workspace.sendFocusedChat()
        let request = try await runtime.nextRequest()

        workspace.add(.code)
        XCTAssertFalse(workspace.canStopFocusedChat)
        workspace.stopFocusedChat()

        let cancellations = await runtime.cancelledIDs()
        XCTAssertEqual(cancellations, [])
        XCTAssertEqual(chat.state, .running(requestID: request.requestID))

        chat.cancel()
        await chat.drain().value
    }

    func testRetryFocusedChatFromEmptyComposerReplacesVisibleTurnInSameChat() async throws {
        let owner = LocalProfileID(), profile = FocusedCommandProfile(owner)
        let library = NativeChatLibraryService(
            ownerID: owner, profile: profile, storage: NativeChatThreadMemoryStorage()
        )
        await library.load()
        let source = try await library.createThread()
        let runtime = FocusedCommandRuntime()
        let workspace = WorkspaceStore(makeChatRuntime: { runtime })
        workspace.bindChatLibrary(library)
        let paneID = try XCTUnwrap(workspace.layout.panes.first(where: { $0.kind == .chat })?.id)
        workspace.selectChat(threadID: source.id)
        let pane = try XCTUnwrap(workspace.chatStore(for: paneID))

        let originalRequest = try await completeInitialTurn(
            workspace: workspace, pane: pane, runtime: runtime, prompt: "Original question", answer: "Original answer"
        )
        let sourceBefore = try XCTUnwrap(library.thread(id: source.id))
        XCTAssertEqual(pane.draft, "")
        XCTAssertTrue(workspace.canRetryFocusedChat)

        workspace.retryFocusedChat()
        workspace.retryFocusedChat()
        let retryRequest = try await runtime.nextRequest(after: originalRequest.requestID)
        await runtime.emit(.completed(text: "Retried answer", finishReason: "stop", usage: nil),
            requestID: retryRequest.requestID)
        try await eventually { pane.state == .idle && library.thread(id: source.id)?.executions.count == 2 }
        XCTAssertEqual(pane.selectedThreadID, source.id)
        XCTAssertEqual(library.threads.map(\.id), [source.id])
        let saved = try XCTUnwrap(library.thread(id: source.id))
        XCTAssertEqual(saved.executions.first, sourceBefore.executions.first)
        XCTAssertEqual(saved.executions.last?.executionID, retryRequest.requestID)
        XCTAssertEqual(saved.messages.last?.content, "Retried answer")
        try await eventually {
            pane.transcriptItems.contains {
                if case .previousAttempts(_, let attempts) = $0 {
                    return attempts.contains(where: { $0.text == "Original answer" })
                }
                return false
            }
        }

        await pane.drain().value
    }

    func testRetryFocusedChatRefusesActiveCompositionWithoutSending() async throws {
        let owner = LocalProfileID(), profile = FocusedCommandProfile(owner)
        let library = NativeChatLibraryService(
            ownerID: owner, profile: profile, storage: NativeChatThreadMemoryStorage()
        )
        await library.load()
        let source = try await library.createThread()
        let runtime = FocusedCommandRuntime()
        let workspace = WorkspaceStore(makeChatRuntime: { runtime })
        workspace.bindChatLibrary(library)
        let paneID = try XCTUnwrap(workspace.layout.panes.first(where: { $0.kind == .chat })?.id)
        workspace.selectChat(threadID: source.id)
        let pane = try XCTUnwrap(workspace.chatStore(for: paneID))

        _ = try await completeInitialTurn(
            workspace: workspace, pane: pane, runtime: runtime, prompt: "Retry later", answer: "Completed"
        )
        workspace.nativeCompositionIsClear = { false }

        XCTAssertFalse(workspace.canRetryFocusedChat)
        workspace.retryFocusedChat()

        XCTAssertEqual(library.threads.map(\.id), [source.id])
        let requestCount = await runtime.requestCount()
        XCTAssertEqual(requestCount, 1)
        XCTAssertEqual(pane.selectedThreadID, source.id)
    }

    private func completeInitialTurn(
        workspace: WorkspaceStore,
        pane: NativeChatPaneStore,
        runtime: FocusedCommandRuntime,
        prompt: String,
        answer: String
    ) async throws -> NativeRuntimeGenerateRequest {
        pane.draft = prompt
        workspace.sendFocusedChat()
        let request = try await runtime.nextRequest()
        await runtime.emit(.completed(text: answer, finishReason: "stop", usage: nil), requestID: request.requestID)
        try await eventually { pane.state == .idle }
        return request
    }

    private func eventually(
        timeout: Duration = .seconds(2),
        _ condition: @escaping @MainActor () async -> Bool
    ) async throws {
        let clock = ContinuousClock(), deadline = clock.now.advanced(by: timeout)
        while !(await condition()) {
            guard clock.now < deadline else { throw FocusedCommandTestError.timedOut }
            try await Task.sleep(for: .milliseconds(10))
        }
    }
}

private enum FocusedCommandTestError: Error { case timedOut }

private actor FocusedCommandProfile: NativeDeviceProfileProviding {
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

@MainActor
private final class FocusedCommandRuntimeFactory {
    private var runtimes: [any NativeChatRuntime]

    init(_ runtimes: [any NativeChatRuntime]) { self.runtimes = runtimes }

    func make() -> any NativeChatRuntime {
        precondition(!runtimes.isEmpty, "The focused-command fixture unexpectedly requested another runtime")
        return runtimes.removeFirst()
    }
}

private actor FocusedCommandRuntime: LegacyPreparedTestRuntime {
    private var requests: [NativeRuntimeGenerateRequest] = []
    private var streams: [String: AsyncThrowingStream<NativeRuntimeEvent, Error>.Continuation] = [:]
    private var cancellations: [String] = []

    nonisolated func events(
        for request: NativeRuntimeGenerateRequest
    ) -> AsyncThrowingStream<NativeRuntimeEvent, Error> {
        AsyncThrowingStream { continuation in
            Task { await self.register(request, continuation: continuation) }
        }
    }

    func cancel(requestID: String) async {
        if !cancellations.contains(requestID) { cancellations.append(requestID) }
        streams.removeValue(forKey: requestID)?.finish(throwing: NativeRuntimeError.cancelled)
    }

    func emit(_ event: NativeRuntimeEvent, requestID: String) {
        streams[requestID]?.yield(event)
        if case .completed = event { streams.removeValue(forKey: requestID)?.finish() }
    }

    func nextRequest(after requestID: String? = nil) async throws -> NativeRuntimeGenerateRequest {
        let clock = ContinuousClock(), deadline = clock.now.advanced(by: .seconds(2))
        while true {
            if let request = requests.first(where: { requestID == nil || $0.requestID != requestID }) {
                return request
            }
            guard clock.now < deadline else { throw FocusedCommandTestError.timedOut }
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    func cancelledIDs() -> [String] { cancellations }
    func requestCount() -> Int { requests.count }

    private func register(
        _ request: NativeRuntimeGenerateRequest,
        continuation: AsyncThrowingStream<NativeRuntimeEvent, Error>.Continuation
    ) {
        requests.append(request)
        streams[request.requestID] = continuation
    }
}
