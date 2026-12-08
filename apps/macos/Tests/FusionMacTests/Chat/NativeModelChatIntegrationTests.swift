import Foundation
import FusionCore
import XCTest
@testable import FusionMac

@MainActor
final class NativeModelChatIntegrationTests: XCTestCase {
    private func configuration(_ kind: NativeLocalProviderKind, _ model: String, key: String? = nil) -> NativeModelConfiguration {
        .init(provider: .init(kind: kind, providerId: kind.rawValue, modelId: model,
            baseUrl: kind == .ollama ? "http://127.0.0.1:11434" : "http://10.168.1.146:31031/v1"), apiKey: key)
    }

    func testVolatileTurnFreezesConfigurationOnceAndNextTurnSwitches() async throws {
        let runtime = ModelIntegrationRuntime()
        let a = configuration(.litellm, "model-a", key: "synthetic-key-a")
        let b = configuration(.llamacpp, "model-b", key: "synthetic-key-b")
        var selected = a, calls = 0
        let pane = NativeChatPaneStore(paneID: UUID(), runtime: runtime, provider: .developerDefault,
            configuration: { calls += 1; return selected })
        pane.draft = "first"; XCTAssertTrue(pane.send())
        selected = b
        let first = try await runtime.request(at: 0)
        XCTAssertEqual(first.provider, a.provider); XCTAssertEqual(first.apiKey, a.apiKey)
        XCTAssertEqual(pane.activeProvider, a.provider); XCTAssertEqual(calls, 1)
        await runtime.complete(first)
        try await wait { !pane.isRunning && pane.runtimeCleanupMessage == nil }
        pane.draft = "second"; XCTAssertTrue(pane.send())
        let second = try await runtime.request(at: 1)
        XCTAssertEqual(second.provider, b.provider); XCTAssertEqual(second.apiKey, b.apiKey)
        XCTAssertEqual(calls, 2)
        await runtime.complete(second)
        try await wait { !pane.isRunning && pane.runtimeCleanupMessage == nil }
    }

    func testDurableMetadataUsesFrozenRequestAndContainsNoCredentialOrEndpoint() async throws {
        let fixture = try await ModelIntegrationLibrary()
        let runtime = ModelIntegrationRuntime()
        let a = configuration(.litellm, "durable-a", key: "synthetic-sensitive-key-a")
        let b = configuration(.custom, "durable-b", key: "synthetic-sensitive-key-b")
        var selected = a, calls = 0
        let pane = NativeChatPaneStore(paneID: UUID(), runtime: runtime, provider: .developerDefault,
            configuration: { calls += 1; return selected }, library: fixture.library)
        pane.select(threadID: fixture.thread.id)
        await fixture.storage.hold(.beginExecution)
        pane.draft = "durable first"; XCTAssertTrue(pane.send())
        try await wait { await fixture.storage.isHeld }
        selected = b
        XCTAssertEqual(calls, 1)
        await fixture.storage.release()
        let request = try await runtime.request(at: 0)
        XCTAssertEqual(request.provider, a.provider); XCTAssertEqual(request.apiKey, a.apiKey)
        await runtime.complete(request)
        try await wait { !pane.isRunning && fixture.library.canStartRun(threadID: fixture.thread.id) }
        let record = try XCTUnwrap(fixture.library.thread(id: fixture.thread.id))
        XCTAssertEqual(record.executions.last?.modelID, a.provider.modelId)
        XCTAssertEqual(record.executions.last?.providerID, a.provider.providerId)
        let json = String(decoding: try JSONEncoder().encode(record), as: UTF8.self)
        XCTAssertFalse(json.contains("synthetic-sensitive")); XCTAssertFalse(json.contains("10.168.1.146"))
        pane.draft = "durable second"; XCTAssertTrue(pane.send())
        let next = try await runtime.request(at: 1)
        XCTAssertEqual(next.provider, b.provider); XCTAssertEqual(calls, 2)
        await runtime.complete(next)
        try await wait { !pane.isRunning && fixture.library.canStartRun(threadID: fixture.thread.id) }
        XCTAssertEqual(fixture.library.thread(id: fixture.thread.id)?.executions.last?.modelID, b.provider.modelId)
    }

    func testRetryAndEditBranchCaptureBeforeDurableBranchInsertion() async throws {
        for edit in [false, true] {
            let fixture = try await ModelIntegrationLibrary(), runtime = ModelIntegrationRuntime()
            let a = configuration(.litellm, "branch-a", key: "synthetic-branch-key")
            let b = configuration(.llamacpp, "branch-b")
            var selected = a, calls = 0
            let pane = NativeChatPaneStore(paneID: UUID(), runtime: runtime, provider: .developerDefault,
                configuration: { calls += 1; return selected }, library: fixture.library)
            pane.select(threadID: fixture.thread.id); pane.draft = "original"; XCTAssertTrue(pane.send())
            let initial = try await runtime.request(at: 0)
            await runtime.complete(initial)
            try await wait { !pane.isRunning && fixture.library.canStartRun(threadID: fixture.thread.id) }
            let confirmation = try XCTUnwrap(edit
                ? pane.makeEditConfirmation(messageID: try XCTUnwrap(pane.messages.first?.id))
                : pane.makeRetryConfirmation())
            await fixture.storage.hold(.branchThread)
            XCTAssertTrue(pane.confirmBranch(confirmation, editedPrompt: edit ? "edited" : nil))
            try await wait { await fixture.storage.isHeld }
            XCTAssertEqual(calls, 2)
            selected = b
            await fixture.storage.release()
            let branch = try await runtime.request(at: 1)
            XCTAssertEqual(branch.provider, a.provider); XCTAssertEqual(branch.apiKey, a.apiKey)
            XCTAssertEqual(calls, 2)
            await runtime.complete(branch)
            let branchThreadID = try XCTUnwrap(pane.selectedThreadID)
            try await wait { !pane.isRunning && fixture.library.canStartRun(threadID: branchThreadID) }
            let record = try XCTUnwrap(pane.selectedThreadID.flatMap(fixture.library.thread(id:)))
            XCTAssertEqual(record.executions.last?.modelID, a.provider.modelId)
        }
    }

    func testConfigurationRefusalKeepsDraftAndDurableLibraryUntouched() async throws {
        for durable in [false, true] {
            let fixture = try await ModelIntegrationLibrary(), runtime = ModelIntegrationRuntime()
            var calls = 0
            let pane = NativeChatPaneStore(paneID: UUID(), runtime: runtime, provider: .developerDefault,
                configuration: { calls += 1; throw ModelIntegrationFailure.secretBearing },
                library: durable ? fixture.library : nil)
            if durable { pane.select(threadID: fixture.thread.id) }
            let generation = fixture.library.generation
            pane.draft = "keep draft"; XCTAssertFalse(pane.send())
            XCTAssertEqual(calls, 1); XCTAssertEqual(pane.draft, "keep draft")
            XCTAssertEqual(fixture.library.generation, generation)
            XCTAssertTrue(try XCTUnwrap(fixture.library.thread(id: fixture.thread.id)).messages.isEmpty)
            XCTAssertEqual(pane.errorMessage, "The model connection is unavailable. Check Models in Settings.")
            let count = await runtime.count; XCTAssertEqual(count, 0)
        }
    }

    func testBranchConfigurationRefusalCreatesNoBranch() async throws {
        let fixture = try await ModelIntegrationLibrary(), runtime = ModelIntegrationRuntime()
        var refuses = false
        let a = configuration(.litellm, "branch-model")
        let pane = NativeChatPaneStore(paneID: UUID(), runtime: runtime, provider: .developerDefault,
            configuration: { if refuses { throw ModelIntegrationFailure.secretBearing }; return a }, library: fixture.library)
        pane.select(threadID: fixture.thread.id); pane.draft = "original"; XCTAssertTrue(pane.send())
        let first = try await runtime.request(at: 0)
        await runtime.complete(first)
        try await wait { !pane.isRunning && fixture.library.canStartRun(threadID: fixture.thread.id) }
        let confirmation = try XCTUnwrap(pane.makeRetryConfirmation())
        let generation = fixture.library.generation, count = fixture.library.recentThreads.count
        refuses = true
        XCTAssertFalse(pane.confirmBranch(confirmation))
        XCTAssertEqual(fixture.library.generation, generation)
        XCTAssertEqual(fixture.library.recentThreads.count, count)
        XCTAssertEqual(pane.selectedThreadID, fixture.thread.id)
        XCTAssertFalse(pane.confirmBranch(confirmation))
    }

    func testWorkspaceExistingAndNewChatPanesUseCurrentConfiguration() async throws {
        let fixture = try await ModelIntegrationLibrary(), runtime = ModelIntegrationRuntime()
        let a = configuration(.litellm, "workspace-a"), b = configuration(.custom, "workspace-b")
        var selected = a, calls = 0
        let workspace = WorkspaceStore(makeChatRuntime: { runtime }, chatConfiguration: { calls += 1; return selected })
        workspace.bindChatLibrary(fixture.library)
        let originalID = try XCTUnwrap(workspace.layout.panes.first { $0.kind == .chat }?.id)
        let first = try XCTUnwrap(workspace.chatStore(for: originalID))
        first.select(threadID: fixture.thread.id); first.draft = "first"; XCTAssertTrue(first.send())
        let request = try await runtime.request(at: 0); await runtime.complete(request)
        try await wait { !first.isRunning && fixture.library.canStartRun(threadID: fixture.thread.id) }
        selected = b
        workspace.add(.chat)
        let newID = try XCTUnwrap(workspace.layout.panes.first { $0.kind == .chat && $0.id != originalID }?.id)
        let next = try XCTUnwrap(workspace.chatStore(for: newID))
        next.select(threadID: fixture.thread.id); next.draft = "next"; XCTAssertTrue(next.send())
        let nextRequest = try await runtime.request(at: 1)
        XCTAssertEqual(nextRequest.provider, b.provider); XCTAssertEqual(calls, 2)
        await runtime.complete(nextRequest)
        try await wait { !next.isRunning && fixture.library.canStartRun(threadID: fixture.thread.id) }
        first.draft = "existing again"; XCTAssertTrue(first.send())
        let again = try await runtime.request(at: 2)
        XCTAssertEqual(again.provider, b.provider); XCTAssertEqual(calls, 3)
        await runtime.complete(again)
        try await wait { !first.isRunning && fixture.library.canStartRun(threadID: fixture.thread.id) }
    }

    func testCompatibleConfigurationForwardsOnlyExplicitFileContextAndPublishesReview() async throws {
        let runtime = ModelIntegrationRuntime()
        let config = configuration(.litellm, "tool-capable-model", key: "synthetic-tool-key")
        let budget = ProjectResourceBudget(), windowID = UUID(), paneID = UUID(), editorID = UUID()
        let window = EditorWindowStore(windowID: windowID, budget: budget)
        let editor = try window.ensurePane(paneID: editorID), buffer = try editor.createUntitledDraft()
        try buffer.session.replaceText("selected text")
        let assistance = NativeFileAssistanceStore(windowID: windowID, paneID: paneID, budget: budget)
        var calls = 0
        let pane = NativeChatPaneStore(paneID: paneID, runtime: runtime, provider: .developerDefault,
            configuration: { calls += 1; return config }, fileAssistance: assistance)
        try assistance.capture(scope: pane.assistanceScope, editorWindow: window, editorPaneID: editorID,
            mode: .replace, ownerIsCurrent: { true })
        pane.draft = "propose an edit"; XCTAssertTrue(pane.send())
        let request = try await runtime.request(at: 0)
        let context = try XCTUnwrap(request.fileAssistance)
        XCTAssertEqual(request.provider, config.provider); XCTAssertEqual(request.apiKey, config.apiKey)
        XCTAssertEqual(context.text, "selected text"); XCTAssertEqual(calls, 1)
        try await runtime.propose(request, contextID: context.contextID)
        try await wait {
            !pane.isRunning && pane.runtimeCleanupMessage == nil && assistance.reviewPresentation != nil
        }
        XCTAssertNotNil(assistance.reviewPresentation)
        XCTAssertEqual(buffer.document.text, "selected text", "The proposal does not silently edit or save")
        assistance.invalidate()
        XCTAssertEqual(budget.snapshot().count(.retainedFileAssistanceByte), 0)
    }

    func testModelOnlyEditPreservesTypedKeyButEndpointAndKindChangesClearIt() throws {
        var draft = NativeModelSettingsDraft()
        draft.load(kind: .litellm, connections: [])
        XCTAssertEqual(draft.baseURL, "http://127.0.0.1:4000/v1")
        XCTAssertTrue(draft.modelID.isEmpty)
        draft.apiKey = "synthetic-key"
        draft.modelID = "chosen-model"
        guard case .replace("synthetic-key") = draft.apiKeyUpdate else { return XCTFail("Model selection lost the key") }
        draft.changeEndpoint("http://10.168.1.147:8080/v1")
        XCTAssertTrue(draft.apiKey.isEmpty)
        guard case .unchanged = draft.apiKeyUpdate else { return XCTFail("Endpoint editing reused the typed key") }
        draft.removeSavedKey = true
        guard case .remove = draft.apiKeyUpdate else { return XCTFail("Explicit removal was lost") }
        draft.load(kind: .llamacpp, connections: [])
        XCTAssertTrue(draft.baseURL.isEmpty); XCTAssertTrue(draft.modelID.isEmpty)
        XCTAssertFalse(draft.removeSavedKey)
    }

    private func wait(_ condition: @MainActor () async -> Bool) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(3))
        while !(await condition()) {
            guard ContinuousClock.now < deadline else { throw ModelIntegrationFailure.timeout }
            try await Task.sleep(for: .milliseconds(5))
        }
    }
}

private enum ModelIntegrationFailure: Error, LocalizedError {
    case timeout, secretBearing
    var errorDescription: String? { "synthetic-sensitive-error-never-show" }
}
private actor ModelIntegrationProfile: NativeDeviceProfileProviding {
    let owner: LocalProfileID
    var sequence: UInt64 = 0
    init(_ owner: LocalProfileID) { self.owner = owner }
    func bootstrap() -> LocalProfileID { owner }
    func mintChatMutationID(for ownerID: LocalProfileID) throws -> NativeChatMutationID {
        guard owner == ownerID else { throw NativeDeviceProfileError.ownerConflict }
        sequence += 1; return try NativeChatMutationID(sequence: sequence)
    }
}
private actor ModelIntegrationStorage: NativeChatThreadStoring {
    private let base = NativeChatThreadMemoryStorage()
    private var heldKind: NativeChatMutationKind?
    private var continuation: CheckedContinuation<Void, Never>?
    private(set) var isHeld = false
    func load(ownerID: LocalProfileID) async throws -> NativeChatLibraryDocument { try await base.load(ownerID: ownerID) }
    func mutate(ownerID: LocalProfileID, mutationID: NativeChatMutationID, mutation: NativeChatStorageMutation) async throws -> NativeChatStorageMutationResult {
        if mutation.kind == heldKind {
            heldKind = nil; isHeld = true
            await withCheckedContinuation { continuation = $0 }
            isHeld = false
        }
        return try await base.mutate(ownerID: ownerID, mutationID: mutationID, mutation: mutation)
    }
    func hold(_ kind: NativeChatMutationKind) { heldKind = kind }
    func release() { continuation?.resume(); continuation = nil }
}
@MainActor
private struct ModelIntegrationLibrary {
    let library: NativeChatLibraryService
    let storage = ModelIntegrationStorage()
    let thread: NativeChatThreadRecord
    init() async throws {
        let owner = LocalProfileID()
        library = NativeChatLibraryService(ownerID: owner, profile: ModelIntegrationProfile(owner), storage: storage)
        await library.load(); thread = try await library.createThread()
    }
}
private actor ModelIntegrationRuntime: LegacyPreparedTestRuntime {
    private var requests: [NativeRuntimeGenerateRequest] = []
    private var streams: [String: AsyncThrowingStream<NativeRuntimeEvent, Error>.Continuation] = [:]
    var count: Int { requests.count }
    nonisolated func events(for request: NativeRuntimeGenerateRequest) -> AsyncThrowingStream<NativeRuntimeEvent, Error> {
        AsyncThrowingStream { continuation in Task { await self.register(request, continuation) } }
    }
    func cancel(requestID: String) { streams.removeValue(forKey: requestID)?.finish(throwing: NativeRuntimeError.cancelled) }
    private func register(_ request: NativeRuntimeGenerateRequest, _ continuation: AsyncThrowingStream<NativeRuntimeEvent, Error>.Continuation) {
        requests.append(request); streams[request.requestID] = continuation
    }
    func request(at index: Int) async throws -> NativeRuntimeGenerateRequest {
        let deadline = ContinuousClock.now.advanced(by: .seconds(3))
        while requests.count <= index {
            guard ContinuousClock.now < deadline else { throw ModelIntegrationFailure.timeout }
            try await Task.sleep(for: .milliseconds(5))
        }
        return requests[index]
    }
    func propose(_ request: NativeRuntimeGenerateRequest, contextID: String) throws {
        let continuation = streams.removeValue(forKey: request.requestID)
        continuation?.yield(.fileProposal(text: "", finishReason: "tool-calls", usage: nil,
            proposal: try .init(contextID: contextID, mode: .replace, text: "proposed text")))
        continuation?.finish()
    }
    func complete(_ request: NativeRuntimeGenerateRequest) {
        let continuation = streams.removeValue(forKey: request.requestID)
        continuation?.yield(.completed(text: "response", finishReason: "stop", usage: nil))
        continuation?.finish()
    }
}
