import Foundation
import FusionCore
import XCTest
@testable import FusionMac

@MainActor
final class NativeChatReasoningPaneTests: XCTestCase {
    func testReasoningStreamsSeparatelyPersistsAndDoesNotEnterNextRequest() async throws {
        let owner = LocalProfileID()
        let fixture = try ProjectDirectoryFixture()
        defer { try? fixture.remove() }
        let storage = NativeChatFolderThreadStorage(rootURL: fixture.root, owner: owner)
        let library = NativeChatLibraryService(ownerID: owner, profile: ChatCleanupTestProfile(owner), storage: storage)
        await library.load()
        let thread = try await library.createThread()
        let runtime = ReasoningPaneRuntime()
        let pane = NativeChatPaneStore(paneID: UUID(), runtime: runtime, provider: .developerDefault, library: library)
        pane.select(threadID: thread.id)
        pane.draft = "Fixture prompt"
        try await settle { pane.canSend }
        XCTAssertTrue(pane.send())
        let request = try await runtime.nextRequest()
        await runtime.emit(.accepted, requestID: request.requestID)
        await runtime.emit(.reasoningDelta("Separate thought. "), requestID: request.requestID)
        try await settle { pane.streamingMessage.reasoning == "Separate thought. " }
        XCTAssertEqual(pane.streamingMessage.text, "")
        let streamingStartedAt = try XCTUnwrap(pane.streamingMessage.startedAt)
        await runtime.emit(.delta("<think>Tagged thought.</think>Answer."), requestID: request.requestID)
        try await settle { pane.streamingMessage.text == "Answer." }
        XCTAssertEqual(pane.streamingMessage.reasoning, "Separate thought. Tagged thought.")
        XCTAssertEqual(pane.streamingMessage.startedAt, streamingStartedAt)
        await runtime.emit(.completed(text: "<think>Tagged thought.</think>Answer.", finishReason: "stop", usage: nil), requestID: request.requestID)
        try await settle { pane.state == .idle }
        XCTAssertNil(pane.streamingMessage.startedAt)
        try await settle { await library.drain(threadID: thread.id) }
        let saved = try XCTUnwrap(library.thread(id: thread.id)?.messages.last)
        XCTAssertEqual(saved.content, "Answer.")
        XCTAssertEqual(saved.reasoning, "Separate thought. Tagged thought.")
        let freshStore = NativeChatFolderStore(rootURL: fixture.root, ownerID: owner)
        let reloaded = try await freshStore.page(threadID: thread.id)
        let metadata = try await freshStore.metadata(threadID: thread.id)
        let restored = try NativeChatFolderThreadStorage.project(metadata, reloaded.records)
        XCTAssertEqual(restored.messages.last, saved)
        pane.draft = "Next prompt"
        XCTAssertTrue(pane.send())
        let next = try await runtime.nextRequest(after: request.requestID)
        XCTAssertEqual(next.history.last?.content, "Answer.")
        XCTAssertFalse(next.history.contains { $0.content.contains("thought") || $0.content.contains("think>") })
        pane.cancel()
        await pane.drain().value
        await pane.retire().value
    }

    func testStoppedTaggedReasoningRetainsExactCheckpointWithoutHistoryLeakAfterReload() async throws {
        let owner = LocalProfileID()
        let fixture = try ProjectDirectoryFixture()
        defer { try? fixture.remove() }
        let storage = NativeChatFolderThreadStorage(rootURL: fixture.root, owner: owner)
        let library = NativeChatLibraryService(ownerID: owner, profile: ChatCleanupTestProfile(owner), storage: storage)
        await library.load()
        let thread = try await library.createThread()
        let runtime = ReasoningPaneRuntime()
        let pane = NativeChatPaneStore(paneID: UUID(), runtime: runtime, provider: .developerDefault, library: library)
        pane.select(threadID: thread.id)
        pane.draft = "Fixture prompt"
        try await settle { pane.canSend }
        XCTAssertTrue(pane.send())
        let request = try await runtime.nextRequest()
        let raw = "<think>Private stopped thought.</think>Partial answer."
        await runtime.emit(.delta(raw), requestID: request.requestID)
        try await settle { pane.streamingMessage.text == "Partial answer." }
        pane.cancel()
        await pane.drain().value
        try await settle { await library.drain(threadID: thread.id) }
        let saved = try XCTUnwrap(library.thread(id: thread.id))
        XCTAssertEqual(saved.responseStates.last?.content, raw)
        let freshStore = NativeChatFolderStore(rootURL: fixture.root, ownerID: owner)
        let reloaded = try await freshStore.page(threadID: thread.id)
        let metadata = try await freshStore.metadata(threadID: thread.id)
        let restored = try NativeChatFolderThreadStorage.project(metadata, reloaded.records)
        let history = try NativeChatRequestHistoryProjector.history(from: restored, excludingPromptMessageID: nil, prompt: "Continue")
        XCTAssertFalse(history.contains { $0.content.contains("Private stopped") || $0.content.contains("think>") })
        XCTAssertTrue(history.last?.content.contains("Partial answer.") == true)
        await pane.retire().value
    }

    func testPartialOpeningDelimiterWaitsWhileStreamingButFinalMalformedTextIsRetained() async throws {
        for prefix in ["<", "<t", "<th", "<thi", "<thin", "<think", " \n<thi"] {
            let runtime = ReasoningPaneRuntime()
            let pane = NativeChatPaneStore(paneID: UUID(), runtime: runtime, provider: .developerDefault)
            pane.draft = "Fixture prompt"
        try await settle { pane.canSend }
            XCTAssertTrue(pane.send())
            let request = try await runtime.nextRequest()
            await runtime.emit(.delta(prefix), requestID: request.requestID)
            try await settle { pane.streamingResponse == prefix }
            XCTAssertEqual(pane.streamingMessage.text, "", "Do not flash an incomplete opening delimiter")
            XCTAssertNil(pane.streamingMessage.reasoning)
            XCTAssertFalse(pane.hasDisplayedStreamingResponse)
            await runtime.emit(.completed(text: prefix, finishReason: "stop", usage: nil), requestID: request.requestID)
            try await settle { pane.state == .idle }
            XCTAssertEqual(pane.messages.last?.content, prefix, "Final malformed text must remain exact")
            await pane.retire().value
        }
    }

    func testKnownQwenLoneClosingTagNeverFlashesReasoningAsAnswer() async throws {
        let runtime = ReasoningPaneRuntime()
        let provider = NativeLocalModelProvider(kind: .litellm, providerId: "litellm",
            modelId: "example-legacy-qwen3.8:27b", baseUrl: "http://127.0.0.1:4000/v1")
        let pane = NativeChatPaneStore(paneID: UUID(), runtime: runtime, provider: provider)
        pane.draft = "Fixture prompt"
        try await settle { pane.canSend }
        XCTAssertTrue(pane.send())
        let request = try await runtime.nextRequest()
        await runtime.emit(.delta("Check carefully."), requestID: request.requestID)
        try await settle { pane.streamingResponse == "Check carefully." }
        XCTAssertEqual(pane.streamingMessage.text, "")
        await runtime.emit(.delta("</think>Answer."), requestID: request.requestID)
        try await settle { pane.streamingMessage.text == "Answer." }
        XCTAssertEqual(pane.streamingMessage.reasoning, "Check carefully.")
        await runtime.emit(.completed(text: "Check carefully.</think>Answer.", finishReason: "stop", usage: nil),
            requestID: request.requestID)
        try await settle { pane.state == .idle }
        XCTAssertEqual(pane.messages.last?.content, "Answer.")
        XCTAssertEqual(pane.messages.last?.reasoning, "Check carefully.")
        await pane.retire().value
    }

    private func settle(_ condition: @escaping @MainActor () async -> Bool) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(3))
        while !(await condition()) {
            guard ContinuousClock.now < deadline else { throw ReasoningFixtureError.timeout }
            try await Task.sleep(for: .milliseconds(10))
        }
    }
}

private enum ReasoningFixtureError: Error { case timeout }
private actor ReasoningPaneRuntime: LegacyPreparedTestRuntime {
    private var requests: [NativeRuntimeGenerateRequest] = []
    private var streams: [String: AsyncThrowingStream<NativeRuntimeEvent, Error>.Continuation] = [:]
    nonisolated func events(for request: NativeRuntimeGenerateRequest) -> AsyncThrowingStream<NativeRuntimeEvent, Error> {
        AsyncThrowingStream { continuation in Task { await self.register(request, continuation) } }
    }
    private func register(_ request: NativeRuntimeGenerateRequest, _ continuation: AsyncThrowingStream<NativeRuntimeEvent, Error>.Continuation) {
        requests.append(request); streams[request.requestID] = continuation
    }
    func emit(_ event: NativeRuntimeEvent, requestID: String) {
        streams[requestID]?.yield(event)
        if case .completed = event { streams.removeValue(forKey: requestID)?.finish() }
    }
    func cancel(requestID: String) { streams.removeValue(forKey: requestID)?.finish(throwing: NativeRuntimeError.cancelled) }
    func nextRequest(after requestID: String? = nil) async throws -> NativeRuntimeGenerateRequest {
        let deadline = ContinuousClock.now.advanced(by: .seconds(3))
        while true {
            if let request = requests.first(where: { $0.requestID != requestID }) { return request }
            guard ContinuousClock.now < deadline else { throw ReasoningFixtureError.timeout }
            try await Task.sleep(for: .milliseconds(10))
        }
    }
}
