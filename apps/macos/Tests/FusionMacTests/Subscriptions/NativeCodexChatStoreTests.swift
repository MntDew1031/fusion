import Foundation
import XCTest
@testable import FusionMac

@MainActor
final class NativeCodexChatStoreTests: XCTestCase {
    func test75FAccountChangeRotatesPendingSendReadinessGeneration() async throws {
        let client = ChatAccountFixture()
        let store = NativeCodexSubscriptionStore(factory: { client }, openBrowser: { _ in false })
        store.reconnectSavedAccount()
        try await wait { store.isConnected && store.hasLoadedModels && !store.loadingModels }
        let prior = store.readinessGeneration
        await client.accountChanged()
        try await wait { store.readinessGeneration != prior }
        XCTAssertNotEqual(store.readinessGeneration, prior)
        await store.disconnect()
    }

    func testRuntimeCreatedBeforeSavedAccountRestorationUsesExactCatalogSlugAndHistory() async throws {
        let client = ChatAccountFixture()
        let store = NativeCodexSubscriptionStore(factory: { client }, openBrowser: { _ in XCTFail("No browser"); return false })
        let runtime = store.makeChatRuntime()
        store.reconnectSavedAccount()
        try await wait { store.isConnected }
        var events: [NativeRuntimeEvent] = []
        for try await event in runtime.events(for: try request(stamp: store.chatAdmissionID, history: [.init(role: .assistant, content: "previous answer")])) { events.append(event) }
        XCTAssertEqual(events, [.accepted, .delta("Hello"), .completed(text: "Hello", finishReason: "stop", usage: nil)])
        let snapshot = await client.snapshot()
        XCTAssertEqual(snapshot.models, ["wire-model"])
        XCTAssertTrue(snapshot.transcripts.first?.contains("previous answer") == true)
        XCTAssertFalse(snapshot.calls.contains("login"))
        await store.disconnect()
    }
    func testMissingCurrentModelDoesNotSilentlySubstituteDisplayNameOrDefault() async throws {
        let client = ChatAccountFixture()
        let store = NativeCodexSubscriptionStore(factory: { client }, openBrowser: { _ in false })
        store.reconnectSavedAccount(); try await wait { store.isConnected }
        do { for try await _ in store.makeChatRuntime().events(for: try request(stamp: store.chatAdmissionID, id: "Old model")) {} ; XCTFail() }
        catch { XCTAssertTrue((error as? NativeRuntimeError) != nil) }
        let snapshot = await client.snapshot(); XCTAssertTrue(snapshot.models.isEmpty)
        XCTAssertEqual(store.models.map(\.id), ["choice-id"])
        await store.disconnect()
    }
    func testAccountUpdateRevokesEarlierSendTicketEvenWhenSamePlanReturns() async throws {
        let client = ChatAccountFixture()
        let store = NativeCodexSubscriptionStore(factory: { client }, openBrowser: { _ in false })
        store.reconnectSavedAccount(); try await wait { store.isConnected }
        let old = store.chatAdmissionID
        let stale = try request(stamp: old)
        await client.accountChanged()
        try await wait { store.isConnected && store.chatAdmissionID != old }
        do { for try await _ in store.makeChatRuntime().events(for: stale) {} ; XCTFail() }
        catch { XCTAssertTrue(error is NativeRuntimeError) }
        let snapshot = await client.snapshot(); XCTAssertTrue(snapshot.models.isEmpty)
        await store.disconnect()
    }
    func testSavedAccountRestoreDoesNotInitiateLoginAndCannotOverlapConnect() async throws {
        let client = ChatAccountFixture(signedIn: false)
        let store = NativeCodexSubscriptionStore(factory: { client }, openBrowser: { _ in XCTFail(); return false })
        store.reconnectSavedAccount(); store.connect()
        try await wait { store.state == .disconnected }
        let snapshot = await client.snapshot()
        XCTAssertEqual(snapshot.calls.filter { $0 == "prepare" }.count, 1)
        XCTAssertFalse(snapshot.calls.contains("login"))
    }
    func testDisconnectRevokesHeldTextAndRejectsLateOutput() async throws {
        let client = ChatAccountFixture(held: true)
        let store = NativeCodexSubscriptionStore(factory: { client }, openBrowser: { _ in false })
        store.reconnectSavedAccount(); try await wait { store.isConnected }
        let task = Task { () throws -> [NativeRuntimeEvent] in
            var events: [NativeRuntimeEvent] = []
            for try await event in store.makeChatRuntime().events(for: try request(stamp: store.chatAdmissionID)) { events.append(event) }
            return events
        }
        try await wait { store.activeChatRequestID != nil }
        for _ in 0..<100 { if await client.isStreaming { break }; try await Task.sleep(for: .milliseconds(5)) }
        await store.disconnect()
        await client.emitLate()
        do { _ = try await task.value; XCTFail() } catch { XCTAssertEqual(error as? NativeRuntimeError, .cancelled) }
        XCTAssertEqual(store.state, .disconnected)
        XCTAssertNil(store.activeChatRequestID)
    }
    func testUnconsumedOuterStreamBackpressureExplicitlyDrainsVendor() async throws {
        let client = ChatAccountFixture(flood: true)
        let store = NativeCodexSubscriptionStore(factory: { client }, openBrowser: { _ in false })
        store.reconnectSavedAccount(); try await wait { store.isConnected }
        let stream = store.makeChatRuntime().events(for: try request(stamp: store.chatAdmissionID))
        try await wait { if case .failed = store.state { return true }; return false }
        let snapshot = await client.snapshot()
        XCTAssertTrue(snapshot.calls.contains("disconnect"))
        XCTAssertNil(store.activeChatRequestID)
        var iterator = stream.makeAsyncIterator()
        let first = try await iterator.next(); XCTAssertEqual(first, .accepted)
    }
    func testConcurrentChatAndModelRefreshAreNotAdmittedDuringHeldRun() async throws {
        let client = ChatAccountFixture(held: true)
        let store = NativeCodexSubscriptionStore(factory: { client }, openBrowser: { _ in false })
        store.reconnectSavedAccount(); try await wait { store.isConnected }
        let task = Task { for try await _ in store.makeChatRuntime().events(for: try request(stamp: store.chatAdmissionID)) {} }
        try await wait { store.activeChatRequestID != nil }
        do { for try await _ in store.makeChatRuntime().events(for: try request(stamp: store.chatAdmissionID, requestID: "other")) {} ; XCTFail() }
        catch { XCTAssertEqual(error as? NativeRuntimeError, .busy) }
        store.loadModels(); XCTAssertFalse(store.loadingModels)
        await store.disconnect(); _ = try? await task.value
    }
    func testFreshCatalogRejectsStaleEffortAndPassesExplicitEffortWithoutFallback() async throws {
        let client = ChatAccountFixture()
        let store = NativeCodexSubscriptionStore(factory: { client }, openBrowser: { _ in false })
        store.reconnectSavedAccount(); try await wait { store.isConnected && store.hasLoadedModels && !store.loadingModels }
        let captured = try request(stamp: store.chatAdmissionID, reasoningEffort: "custom")
        await client.setEfforts([.init(effort: "custom", description: "")])
        for try await _ in store.makeChatRuntime().events(for: captured) {}
        try await wait { store.preparedRuns.permits(nil) }
        var snapshot = await client.snapshot()
        XCTAssertEqual(snapshot.efforts, ["custom"])
        await client.setEfforts([.init(effort: "low", description: "")])
        do { for try await _ in store.makeChatRuntime().events(for: captured) {}; XCTFail("Fresh catalog must reject the old effort") }
        catch { XCTAssertEqual(error as? NativeRuntimeError, .invalidRequest("This Codex model no longer reports the selected reasoning effort. Choose an available effort or the provider default.")) }
        try await wait { store.preparedRuns.permits(nil) }
        snapshot = await client.snapshot(); XCTAssertEqual(snapshot.efforts, ["custom"])
        await client.setEfforts(nil)
        do { for try await _ in store.makeChatRuntime().events(for: captured) {}; XCTFail("Unknown metadata cannot authorize an explicit effort") }
        catch { XCTAssertEqual(error as? NativeRuntimeError, .invalidRequest("This Codex model no longer reports the selected reasoning effort. Choose an available effort or the provider default.")) }
        try await wait { store.preparedRuns.permits(nil) }
        for try await _ in store.makeChatRuntime().events(for: try request(stamp: store.chatAdmissionID)) {}
        snapshot = await client.snapshot(); XCTAssertEqual(snapshot.efforts, ["custom", nil])
        await store.disconnect()
    }
    private func request(stamp: String?, id: String = "choice-id", requestID: String = "fixture-run", history: [NativeChatHistoryMessage] = [], reasoningEffort: String? = nil) throws -> NativeRuntimeGenerateRequest {
        try .init(requestID: requestID, prompt: "Hi", history: history, provider: .init(kind: .codex, providerId: "codex", modelId: id, baseUrl: ""), timeout: .seconds(2), subscriptionConnectionID: stamp, reasoningEffort: reasoningEffort)
    }
    private func wait(_ predicate: () -> Bool) async throws {
        for _ in 0..<200 { if predicate() { return }; try await Task.sleep(for: .milliseconds(5)) }
        XCTFail("Store transition did not settle")
    }
}

private actor ChatAccountFixture: NativeCodexAccountConnecting {
    let signedIn: Bool
    let held: Bool
    let flood: Bool
    var calls: [String] = []
    var chosen: [String] = []
    var transcripts: [String] = []
    var efforts: [String?] = []
    var reportedEfforts: [NativeModelReasoningEffort]?
    func setEfforts(_ value: [NativeModelReasoningEffort]?) { reportedEfforts = value }
    let pair = AsyncStream<NativeCodexAccountEvent>.makeStream()
    var text: AsyncThrowingStream<NativeCodexTextEvent, Error>.Continuation?
    var cleanup: NativeRuntimeCleanupState = .pending
    var isStreaming: Bool { text != nil }
    init(signedIn: Bool = true, held: Bool = false, flood: Bool = false) { self.signedIn = signedIn; self.held = held; self.flood = flood }
    func prepare() { calls.append("prepare") }
    func events() -> AsyncStream<NativeCodexAccountEvent> { pair.stream }
    func readAccount() -> NativeCodexAccountSummary? { calls.append("read"); return signedIn ? .init(plan: "pro") : nil }
    func login() throws -> NativeCodexLoginChallenge { calls.append("login"); throw NativeCodexTransportError.invalidRequest }
    func cancelLogin(id: String) {}
    func models() -> [NativeCodexModel] { calls.append("catalog"); return [.init(id: "choice-id", displayName: "Friendly", model: "wire-model", reasoningEfforts: reportedEfforts)] }
    func textEvents(model: String, reasoningEffort: String? = nil, transcript: String, timeout: Duration) -> AsyncThrowingStream<NativeCodexTextEvent, Error> {
        chosen.append(model); transcripts.append(transcript); efforts.append(reasoningEffort)
        let pair = AsyncThrowingStream<NativeCodexTextEvent, Error>.makeStream(); text = pair.continuation
        pair.continuation.yield(.accepted)
        if flood { for _ in 0..<5000 { pair.continuation.yield(.delta("x")) }; return pair.stream }
        if !held { pair.continuation.yield(.delta("Hello")); pair.continuation.yield(.completed("Hello")); pair.continuation.finish() }
        return pair.stream
    }
    func accountChanged() { pair.continuation.yield(.accountChanged) }
    func emitLate() { text?.yield(.delta("stale")); text?.yield(.completed("stale")); text?.finish() }
    func disconnect() -> Bool {
        calls.append("disconnect")
        text?.finish(throwing: NativeCodexTransportError.cancelled)
        cleanup = .settled
        return true
    }
    var cleanupState: NativeRuntimeCleanupState { cleanup }
    func disconnectState() -> NativeRuntimeCleanupState {
        _ = disconnect()
        return cleanup
    }
    func observeDisconnectCleanup() -> NativeRuntimeCleanupState {
        _ = disconnect()
        return cleanup
    }
    func snapshot() -> (calls: [String], models: [String], transcripts: [String], efforts: [String?]) { (calls, chosen, transcripts, efforts) }
}
