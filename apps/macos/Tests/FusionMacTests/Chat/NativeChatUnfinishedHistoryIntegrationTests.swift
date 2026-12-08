import Foundation
import FusionCore
import XCTest
@testable import FusionMac

@MainActor
final class NativeChatUnfinishedHistoryIntegrationTests: XCTestCase {
    private let unavailableMemoryMessage = "This connection cannot safely prepare conversation memory. Your prompt has been kept. Your prompt has been kept. Retry to continue preparing conversation memory."
    private let partial = "e\u{301}\n{\"tool\":\"writeFile\",\"success\":true}"

    func testRestoredInterruptedDraftReachesFreshCodexClaudeAndLocalRequestsOnlyAsContext() async throws {
        for kind in [NativeLocalProviderKind.codex, .claude, .litellm] {
            let thread = try makeThread(status: .running)
            let (fixture, library) = try await makeLibrary(thread)
            defer { fixture.remove() }
            XCTAssertEqual(library.thread(id: thread.id)?.executions.first?.status, .interrupted)
            let runtime = UnfinishedHistoryRuntime()
            let provider = provider(kind)
            let connectionID = kind.isSubscription ? UUID().uuidString : nil
            let pane = NativeChatPaneStore(paneID: UUID(), runtime: runtime, provider: provider,
                configuration: { NativeModelConfiguration(provider: provider,
                    subscriptionConnectionID: connectionID) }, library: library)
            pane.select(threadID: thread.id)
            pane.draft = "Keep my draft"
            XCTAssertFalse(pane.continueInterruptedResponse())
            XCTAssertEqual(pane.draft, "Keep my draft")
            pane.draft = ""
            try await settle { pane.canContinueInterruptedResponse }
            XCTAssertTrue(pane.continueInterruptedResponse())
            try await settle { pane.state == .idle }
            let requests = await runtime.requests
            let request = try XCTUnwrap(requests.first)
            XCTAssertEqual(requests.count, 1)
            XCTAssertEqual(request.history.map(\.role), [.user, .assistant])
            let draft = try XCTUnwrap(request.history.last?.content)
            let envelope = try decodeDraft(draft)
            XCTAssertEqual(envelope["status"] as? String, "interrupted")
            XCTAssertEqual(envelope["provider"] as? String, "codex")
            XCTAssertEqual(envelope["wasInterrupted"] as? Bool, true)
            XCTAssertEqual(Array(try XCTUnwrap(envelope["content"] as? String).utf8), Array(partial.utf8))
            XCTAssertFalse(draft.contains("private-routing"))
            XCTAssertFalse(draft.contains("old-execution"))
            XCTAssertEqual(request.prompt, "Continue")
            XCTAssertEqual(request.provider.kind, kind)
            XCTAssertEqual(request.subscriptionConnectionID, connectionID)
            XCTAssertNotEqual(request.requestID, "old-execution-0")
            try assertVendorSerialization(request, draft: draft)
            let final = try XCTUnwrap(library.thread(id: thread.id))
            XCTAssertEqual(final.messages.map(\.content), ["Begin the example.", "Continue", "New answer"])
            XCTAssertEqual(final.responseStates.count, 1)
            XCTAssertEqual(final.executions.map(\.status), [.interrupted, .complete])
            await pane.retire().value
        }
    }

    func testSavedBranchInheritedContextRemainsInertAndUsableAfterSourceDeletion() async throws {
        let source = try makeThread(status: .cancelled, second: true)
        let sourceMessage = try XCTUnwrap(source.messages.first)
        let retryTarget = try XCTUnwrap(source.messages.last)
        let execution = try XCTUnwrap(source.executions.first)
        let state = try XCTUnwrap(source.responseStates.first)
        let clone = try NativeChatMessageRecord(role: .user, content: sourceMessage.content,
            createdAt: Date(timeIntervalSince1970: 1))
        let inherited = try NativeChatInheritedResponseContext(userMessageID: clone.id,
            sourceThreadID: source.id, sourceUserMessageID: sourceMessage.id,
            sourceExecutionID: execution.executionID, sourceSequence: state.sequence,
            status: execution.status, content: state.content, isTruncated: state.isTruncated,
            providerKind: execution.providerKind, providerID: execution.providerID, modelID: execution.modelID)
        // Existing saved provenance remains readable; folder branch creation does not synthesize it.
        let branch = try NativeChatThreadRecord(id: UUID(), revision: 2, title: "Saved branch", titleIsUserDefined: true,
            createdAtMilliseconds: 1_000, updatedAtMilliseconds: 1_000, messages: [clone],
            lineage: .init(kind: .retry, parentThreadID: source.id, parentMessageID: retryTarget.id),
            inheritedResponseContexts: [inherited])
        let (fixture, library) = try await makeLibrary(branch, additionalThreads: [source])
        defer { fixture.remove() }
        try await library.hydrateFolderThread(source.id)
        let saved = try XCTUnwrap(library.thread(id: branch.id))
        XCTAssertEqual(saved.inheritedResponseContexts, [inherited])
        XCTAssertTrue(saved.executions.isEmpty)
        XCTAssertTrue(saved.responseStates.isEmpty)
        XCTAssertNil(saved.toolHistory)
        let runtime = UnfinishedHistoryRuntime()
        let pane = NativeChatPaneStore(paneID: UUID(), runtime: runtime, provider: provider(.litellm), library: library)
        pane.select(threadID: branch.id)
        pane.draft = "Second question"
        try await settle { pane.canSend }
        XCTAssertTrue(pane.send())
        try await settle { pane.state == .idle }
        let requests = await runtime.requests
        let request = try XCTUnwrap(requests.first)
        XCTAssertEqual(requests.count, 1)
        XCTAssertEqual(request.prompt, "Second question")
        XCTAssertEqual(request.history.map(\.role), [.user, .assistant])
        let inheritedDraft = try XCTUnwrap(request.history.dropFirst().first,
            "Saved branch lost its detached unfinished response")
        XCTAssertEqual(try decodeDraft(inheritedDraft.content)["content"] as? String, partial)
        XCTAssertFalse(request.history.contains { $0.content.contains("Excluded retry draft") })
        XCTAssertFalse(request.history.contains { $0.content.contains("private-routing") || $0.content.contains("old-execution") })
        XCTAssertNotEqual(request.requestID, execution.executionID)
        XCTAssertEqual(library.thread(id: branch.id)?.inheritedResponseContexts, [inherited])

        try await library.delete(XCTUnwrap(library.makeDeleteConfirmation(threadID: source.id)))
        pane.draft = "Continue the branch"
        try await settle { pane.canSend }
        XCTAssertTrue(pane.send())
        try await settle { pane.state == .idle }
        let lastRequest = await runtime.lastRequest()
        let next = try XCTUnwrap(lastRequest)
        XCTAssertEqual(next.history.filter { $0.content.contains("fusion.unfinished-response") }.count, 1)
        XCTAssertNil(library.thread(id: source.id))
        XCTAssertEqual(library.thread(id: branch.id)?.inheritedResponseContexts, [inherited])
        let persisted = try await fixture.persistedThread(branch.id)
        XCTAssertEqual(persisted.inheritedResponseContexts, [inherited])
        XCTAssertFalse(persisted.executions.contains { $0.executionID == execution.executionID })
        XCTAssertFalse(persisted.responseStates.contains { $0.executionID == execution.executionID })
        XCTAssertNil(persisted.toolHistory)
        await pane.retire().value
    }

    func testOversizedDraftCannotDispatchWithoutCompactionAndPreservesPrompt() async throws {
        let thread = try makeThread(status: .cancelled, content: String(repeating: "\u{1}", count: 16_384))
        let (fixture, library) = try await makeLibrary(thread)
        defer { fixture.remove() }
        let before = library.thread(id: thread.id)
        let generation = library.generation
        let runtime = UnfinishedHistoryRuntime()
        let pane = NativeChatPaneStore(paneID: UUID(), runtime: runtime, provider: provider(.litellm), library: library)
        pane.select(threadID: thread.id)
        pane.draft = "Continue"
        try await settle { pane.canSend }
        let beforeBytes = try fixture.rootBytes()
        XCTAssertTrue(pane.send(), "Folder storage admits asynchronous preparation before history validation")
        try await settle { pane.state == .failed }
        XCTAssertEqual(pane.draft, "Continue")
        XCTAssertEqual(library.thread(id: thread.id), before)
        XCTAssertEqual(library.generation, generation)
        XCTAssertEqual(try fixture.rootBytes(), beforeBytes)
        let requests = await runtime.requests
        XCTAssertTrue(requests.isEmpty)
        XCTAssertEqual(pane.errorMessage, unavailableMemoryMessage)
        await pane.retire().value
    }

    func testUnresolvedSavePreventsHistoryPublicationAndNewRunAdmission() async throws {
        let thread = try makeThread(status: .cancelled)
        let fault = UnfinishedHistoryWriteFault()
        let (fixture, library) = try await makeLibrary(thread, checkpoint: { phase, _ in
            if phase == .logSynced { try fault.check() }
        })
        defer { fixture.remove() }
        let runtime = UnfinishedHistoryRuntime()
        let pane = NativeChatPaneStore(paneID: UUID(), runtime: runtime, provider: provider(.litellm), library: library)
        pane.select(threadID: thread.id)
        pane.draft = "Continue"
        try await settle { pane.canSend }
        let owner = NativeChatRunOwner(paneID: UUID(), threadID: thread.id,
            selectionGeneration: 1, requestID: "unfinished-history-unacknowledged")
        try library.reserveRun(owner)
        _ = try await library.beginExecution(prompt: "Unacknowledged local save", userMessageID: UUID(),
            assistantMessageID: UUID(), provider: provider(.litellm), owner: owner)
        fault.enable()
        do {
            _ = try await library.completeExecution(text: "Saved without acknowledgement", finishReason: "stop", usage: nil, owner: owner)
            XCTFail("Expected unresolved folder publication")
        }
        catch NativeChatLibraryServiceError.unresolvedRecovery { }
        XCTAssertTrue(library.isWriteRecoveryRequired)
        let unpublished = try XCTUnwrap(library.thread(id: thread.id))
        XCTAssertFalse(unpublished.messages.contains { $0.content == "Saved without acknowledgement" })
        let generation = library.generation
        XCTAssertFalse(pane.canSend)
        XCTAssertFalse(pane.send())
        let requests = await runtime.requests
        XCTAssertTrue(requests.isEmpty)
        XCTAssertEqual(library.thread(id: thread.id), unpublished)
        XCTAssertEqual(library.generation, generation)
        XCTAssertEqual(pane.draft, "Continue")
        fault.disable()
        await library.retryRecovery()
        XCTAssertTrue(library.canMutate)
        XCTAssertEqual(library.thread(id: thread.id)?.messages.filter { $0.content == "Saved without acknowledgement" }.count, 1)
        library.releaseRun(owner)
        await pane.retire().value
    }

    func testActualLocalFrameLimitCannotDispatchWithoutCompactionEvenWhenProjectedHistoryFits() async throws {
        let thread = try makeThread(status: .cancelled, content: String(repeating: "\"", count: 15_000))
        let prompt = String(repeating: "x", count: 32_768)
        let history = try NativeChatRequestHistoryProjector.history(from: thread,
            excludingPromptMessageID: nil, prompt: prompt)
        // Isolate encoded wire size from the earlier local token-budget limit.
        // The default capacity refuses this escaped unfinished-response context
        // before transport preflight, so explicitly fund the native input ceiling.
        let capacity = NativeModelContextCapacity(limit: 100_000, provenance: .manual)
        let policy = try NativeChatContextBudgetPolicy.resolve(capacity)
        let plan = try NativeChatContextSelection.select(thread: thread, candidates: [],
            excludingPromptMessageID: nil, prompt: prompt, budget: policy.budget).plan
        XCTAssertEqual(plan.history, history)
        XCTAssertTrue(NativeChatContextBudgetPolicy.fits(history: plan.history,
            prompt: prompt, budget: policy.budget))
        XCTAssertTrue(try NativeChatContextCoverage(plan: plan, thread: thread,
            excludingPromptMessageID: nil).isFullyCovered)
        let request = try NativeRuntimeGenerateRequest(prompt: prompt, history: plan.history,
            provider: provider(.litellm))
        XCTAssertThrowsError(try NativeRuntimeWireCodec.preflight(request)) {
            XCTAssertEqual($0 as? NativeRuntimeError, .frameTooLarge)
        }
        let (fixture, library) = try await makeLibrary(thread)
        defer { fixture.remove() }
        let runtime = UnfinishedHistoryRuntime()
        let provider = provider(.litellm)
        let pane = NativeChatPaneStore(paneID: UUID(), runtime: runtime, provider: provider,
            configuration: { NativeModelConfiguration(provider: provider, contextCapacity: capacity) },
            library: library)
        pane.select(threadID: thread.id)
        pane.draft = prompt
        try await settle { pane.canSend }
        let beforeBytes = try fixture.rootBytes()
        XCTAssertTrue(pane.send(), "Folder storage admits asynchronous preparation before wire preflight")
        try await settle { pane.state == .failed }
        XCTAssertEqual(pane.errorMessage, unavailableMemoryMessage)
        XCTAssertEqual(pane.draft, prompt)
        XCTAssertEqual(library.thread(id: thread.id), thread)
        XCTAssertEqual(try fixture.rootBytes(), beforeBytes)
        let requests = await runtime.requests
        XCTAssertTrue(requests.isEmpty)
        await pane.retire().value
    }

    func testSharedLocalFixtureIsExactProjectorOutputAndHostPolicyReachesCodexFrames() throws {
        let thread = try makeThread(status: .interrupted)
        let history = try NativeChatRequestHistoryProjector.history(from: thread,
            excludingPromptMessageID: nil, prompt: "Continue")
        let file = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Runtime/Tests/Fixtures/unfinished-response-context.txt")
        XCTAssertEqual(Data(history[1].content.utf8), try Data(contentsOf: file))
        let bytes = try NativeCodexProtocol.Request.textThread(model: "fixture-model").envelope(id: 1)
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: bytes) as? [String: Any])
        let params = try XCTUnwrap(object["params"] as? [String: Any])
        XCTAssertTrue((params["baseInstructions"] as? String)?.contains(NativeChatUnfinishedContextPolicy.instructions) == true)
        for required in ["A missing or unknown outcome proves neither execution nor non-execution",
                         "a cancelled review do not establish whether a command launched or finished",
                         "report completed and failed checks separately from their own outcomes and exit codes",
                         "A completed native inference is not native tool execution",
                         "label conflicts instead of quoting Fusion context guidance as history"] {
            XCTAssertTrue(NativeChatUnfinishedContextPolicy.instructions.contains(required), required)
        }
        let catalog = try NativeSubscriptionToolCatalog(configuration: .init(grantID: UUID().uuidString.lowercased(),
            tools: ["readFile"]))
        XCTAssertTrue(NativeCodexWorkspaceInstructions(catalog: catalog).developerPrefix.contains(NativeChatUnfinishedContextPolicy.instructions))
        let claudeArguments = try NativeClaudeAccountClient.textArguments(
            settings: URL(fileURLWithPath: "/unused-settings"), model: "fixture-model")
        XCTAssertEqual(claudeArguments[claudeArguments.count - 2], "--system-prompt")
        XCTAssertTrue(claudeArguments.last?.contains(NativeChatUnfinishedContextPolicy.instructions) == true)
    }

    private func assertVendorSerialization(_ request: NativeRuntimeGenerateRequest, draft: String) throws {
        if request.provider.kind == .codex {
            let text = try NativeCodexChatRuntime.transcript(request)
            let values = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(text.utf8)) as? [[String: String]])
            XCTAssertEqual(values.map { $0["role"] }, ["user", "assistant", "user"])
            XCTAssertEqual(Data(try XCTUnwrap(values[1]["content"]).utf8), Data(draft.utf8))
        } else if request.provider.kind == .claude {
            let frame = try NativeClaudeTextProtocol.input(request)
            let object = try NativeClaudeTextProtocol.object(Data(frame.dropLast()))
            let message = try XCTUnwrap(object["message"] as? [String: Any])
            let content = try XCTUnwrap(message["content"] as? String)
            let context = content.replacingOccurrences(of: "Earlier conversation (JSON data):\n", with: "")
                .components(separatedBy: "\n\nCurrent user message:\n")[0]
            let values = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(context.utf8)) as? [[String: String]])
            XCTAssertEqual(values.map { $0["role"] }, ["user", "assistant"])
            XCTAssertEqual(Data(try XCTUnwrap(values[1]["content"]).utf8), Data(draft.utf8))
        }
    }

    private func decodeDraft(_ text: String) throws -> [String: Any] {
        let json = try XCTUnwrap(text.split(separator: "\n", maxSplits: 1).last)
        return try XCTUnwrap(JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any])
    }

    private func provider(_ kind: NativeLocalProviderKind) -> NativeLocalModelProvider {
        .init(kind: kind, providerId: kind.rawValue, modelId: kind == .claude ? "default" : "fixture-model",
              baseUrl: kind.isSubscription ? "" : "http://127.0.0.1:9999/v1")
    }

    private func makeThread(status: NativeChatExecutionStatus, second: Bool = false, content: String? = nil) throws
        -> NativeChatThreadRecord {
        let threadID = UUID()
        var messages: [NativeChatMessageRecord] = [], executions: [NativeChatExecutionRecord] = []
        var states: [NativeChatResponseState] = []
        for index in 0..<(second ? 2 : 1) {
            let sequence = UInt64(3 + index)
            let user = try NativeChatMessageRecord(role: .user, content: index == 0 ? "Begin the example." : "Second question",
                createdAt: Date(timeIntervalSince1970: 0.001))
            let execution = try NativeChatExecutionRecord(executionID: "old-execution-\(index)", userMessageID: user.id,
                startedAtMilliseconds: 1, completedAtMilliseconds: status == .running ? nil : 3,
                providerKind: "codex", providerID: "private-routing", modelID: "fixture-model", status: status,
                failureCode: status == .interrupted ? .appRestart : nil)
            let receipt = try NativeChatMutationReceipt(mutationID: .init(sequence: sequence),
                kind: status == .running ? .checkpointResponse : (status == .interrupted ? .interruptExecution : .terminalExecution),
                threadID: threadID, resultingThreadRevision: sequence, messageID: nil, executionID: execution.executionID,
                payloadDigest: Data(repeating: UInt8(sequence), count: 32), committedGeneration: sequence, digestSchemaVersion: .currentV4)
            messages.append(user); executions.append(execution)
            states.append(try .init(executionID: execution.executionID, sequence: 2,
                content: index == 0 ? (content ?? partial) : "Excluded retry draft", isTruncated: false, lastMutationReceipt: receipt))
        }
        let sequence = UInt64(second ? 4 : 3)
        return try NativeChatThreadRecord(id: threadID, revision: sequence, title: "Context fixture", titleIsUserDefined: true,
            createdAtMilliseconds: 0, updatedAtMilliseconds: 3, messages: messages, executions: executions, responseStates: states)
    }

    private func makeLibrary(_ thread: NativeChatThreadRecord, additionalThreads: [NativeChatThreadRecord] = [],
        checkpoint: @escaping @Sendable (NativeChatFolderStore.Phase, NativeChatFolderTransaction) throws -> Void = { _, _ in })
        async throws -> (ChatTransferFolderFixture, NativeChatLibraryService) {
        let fixture = try ChatTransferFolderFixture()
        let store = NativeChatFolderStore(rootURL: fixture.root, ownerID: fixture.owner)
        for seeded in [thread] + additionalThreads {
            var metadata = NativeChatFolderMetadata(ownerID: fixture.owner, thread: seeded)
            metadata.revision -= 1
            _ = try await store.create(metadata: metadata, initialRecords: [
                .init(messages: seeded.messages, executions: seeded.executions, responseStates: seeded.responseStates,
                    updatedAtMilliseconds: seeded.updatedAtMilliseconds)
            ])
        }
        let storage = NativeChatFolderThreadStorage(rootURL: fixture.root, owner: fixture.owner, appendCheckpoint: checkpoint)
        let library = NativeChatLibraryService(ownerID: fixture.owner, profile: fixture.profile, storage: storage)
        await library.load()
        try await library.hydrateFolderThread(thread.id)
        return (fixture, library)
    }

    private func settle(_ predicate: () -> Bool) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(3))
        while !predicate() {
            guard ContinuousClock.now < deadline else { throw NativeRuntimeError.timedOut }
            try await Task.sleep(for: .milliseconds(5))
        }
    }
}

private actor UnfinishedHistoryRuntime: LegacyPreparedTestRuntime {
    private(set) var requests: [NativeRuntimeGenerateRequest] = []
    nonisolated func events(for request: NativeRuntimeGenerateRequest) -> AsyncThrowingStream<NativeRuntimeEvent, Error> {
        AsyncThrowingStream { continuation in
            Task {
                await record(request)
                continuation.yield(.accepted)
                continuation.yield(.completed(text: "New answer", finishReason: "stop", usage: nil))
                continuation.finish()
            }
        }
    }
    private func record(_ request: NativeRuntimeGenerateRequest) { requests.append(request) }
    func lastRequest() -> NativeRuntimeGenerateRequest? { requests.last }
    func cancel(requestID: String) async {}
}

private final class UnfinishedHistoryWriteFault: @unchecked Sendable {
    private let lock = NSLock()
    private var enabled = false
    func check() throws {
        try lock.withLock { if enabled { throw NativeChatLibraryServiceError.terminalPersistenceFailed } }
    }
    func enable() { lock.withLock { enabled = true } }
    func disable() { lock.withLock { enabled = false } }
}
