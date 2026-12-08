import Foundation
import FusionCore
import XCTest
@testable import FusionMac

@MainActor
final class NativeChatFolderPaneRollingTests: XCTestCase {
    func testRestartedLocalChatCompactsBeforeThresholdWithoutLiveProof() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let preferences = RestartContextPreferences()
        let initial = NativeModelConnectionStore(preferences: preferences, vault: RestartContextVault())
        await initial.load()
        let endpoint = "http://127.0.0.1:11434"
        try await initial.save(kind: .ollama, baseURL: endpoint, modelID: "synthetic-model",
            customContextLimit: 16_384, apiKeyUpdate: .unchanged)
        // A genuinely fresh model store and disk-backed chat: no process-local
        // catalog/probe witness is available to this continued send.
        let reopened = NativeModelConnectionStore(preferences: preferences, vault: RestartContextVault())
        await reopened.load()
        let choice = NativeChatModelChoice(provider: .ollama, endpoint: endpoint, modelID: "synthetic-model")
        let configuration = try reopened.chatConfiguration(choice: choice, settingsContextLimit: 16_384)
        XCTAssertNotEqual(configuration.contextCapacity?.source, .liveProven)
        let policy = try NativeChatContextBudgetPolicy.resolve(configuration.contextCapacity, purpose: .conversation)
        let suffix = String(repeating: "s", count: policy.budget.maximumUTF8Bytes * 9 / 10 / 40 - 32)
        let threadID = try await fixture.seed(count: 40, suffix: suffix)
        let library = fixture.library()
        await library.load()
        let runtime = AutomaticMemoryRuntime { request in
            AutomaticMemoryRunProbe(events: [.completed(text: request.inferenceProfile == .contextSummary
                ? "Restart compact memory" : "Restart answer", finishReason: "stop", usage: nil)])
        }
        let pane = NativeChatPaneStore(paneID: UUID(), runtime: runtime, provider: configuration.provider,
            configuration: { try reopened.chatConfiguration(choice: choice, settingsContextLimit: 16_384) },
            library: library, initialSelection: .restored(threadID))
        pane.draft = "Continue after restart"
        try await eventually { pane.canSend }
        XCTAssertTrue(pane.send())
        await pane.drain().value
        try await eventually { !pane.isRunning && library.canStartRun(threadID: threadID) }
        XCTAssertNil(pane.errorMessage)
        XCTAssertNotNil(library.folderRollingCheckpoints[threadID],
            "Restart must not disable compaction merely because exact live proof is absent")
        XCTAssertTrue(runtime.preparations.contains { $0.request.inferenceProfile == .contextSummary })
        let final = try XCTUnwrap(runtime.preparations.last?.request)
        XCTAssertNotEqual(final.inferenceProfile, .contextSummary)
        XCTAssertTrue(NativeChatContextBudgetPolicy.fits(history: final.history, prompt: final.prompt, budget: policy.budget))
        XCTAssertEqual(Array(final.history.suffix(8)).map(\.content),
            (32..<40).map { "synthetic-source-\($0)" + suffix })
        XCTAssertNil(final.expandedFrameAuthorization, "Compaction must not manufacture live proof")
        XCTAssertNotEqual(try reopened.chatConfiguration(choice: choice).contextCapacity?.source, .liveProven)
        await pane.retire().value
    }

    func testUnprovenLocalReplyReserveOverflowCompactsBeforeAnyConversationDispatch() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let configuration = NativeModelConfiguration(provider: model(.ollama).provider,
            contextCapacity: .init(limit: 16_384, provenance: .manual),
            providerMaximumOutputTokens: 12_288)
        let policy = try NativeChatContextBudgetPolicy.resolve(configuration.contextCapacity, purpose: .conversation,
            providerMaximumOutputTokens: configuration.providerMaximumOutputTokens)
        let suffix = String(repeating: "r", count: policy.budget.maximumUTF8Bytes * 11 / 10 / 40)
        let threadID = try await fixture.seed(count: 40, suffix: suffix)
        let library = fixture.library()
        await library.load()
        let runtime = AutomaticMemoryRuntime { request in
            AutomaticMemoryRunProbe(events: [.completed(text: request.inferenceProfile == .contextSummary
                ? "Reply reserve compact memory" : "Answer", finishReason: "stop", usage: nil)])
        }
        let pane = NativeChatPaneStore(paneID: UUID(), runtime: runtime, provider: configuration.provider,
            configuration: { configuration }, library: library, initialSelection: .restored(threadID))
        pane.draft = "Continue with reply headroom"
        try await eventually { pane.canSend }
        XCTAssertTrue(pane.send())
        await pane.drain().value
        try await eventually { !pane.isRunning && library.canStartRun(threadID: threadID) }
        XCTAssertNil(pane.errorMessage)
        XCTAssertEqual(runtime.preparations.first?.request.inferenceProfile, .contextSummary)
        let conversation = runtime.preparations.map(\.request).filter { $0.inferenceProfile != .contextSummary }
        XCTAssertEqual(conversation.count, 1)
        for request in conversation {
            XCTAssertTrue(NativeChatContextBudgetPolicy.fits(history: request.history,
                prompt: request.prompt, budget: policy.budget))
            XCTAssertEqual(request.maximumOutputTokens, policy.outputReserve)
            let input = NativeChatContextMeasurements(contents: [request.prompt] + request.history.map(\.content))
            XCTAssertLessThanOrEqual(input.estimatedInputTokens + policy.outputReserve + policy.framingReserve,
                policy.capacity.limit)
        }
        await pane.retire().value
    }

    func testUnprovenMemoryCompatibilitySendFitsWithoutFolderCompaction() async throws {
        let configuration = model(.ollama)
        let owner = LocalProfileID()
        let messages = try (0..<40).map { index in
            try NativeChatMessageRecord(id: UUID(), role: index.isMultiple(of: 2) ? .user : .assistant,
                content: "legacy-\(index):" + String(repeating: "s", count: 530),
                createdAtMilliseconds: Int64(index + 1))
        }
        let thread = try NativeChatThreadRecord(id: UUID(), revision: 1, title: "Restart legacy",
            titleIsUserDefined: true, createdAtMilliseconds: 0, updatedAtMilliseconds: 40, messages: messages)
        // In-memory compatibility callers cannot publish folder summaries. A
        // complete request that still fits must retain its existing send path.
        let document = try NativeChatLibraryDocument(ownerID: owner, generation: 1, threads: [thread])
        let library = NativeChatLibraryService(ownerID: owner, profile: Profile(owner),
            storage: NativeChatThreadMemoryStorage(document: document))
        await library.load()
        XCTAssertTrue(library.isReady)
        XCTAssertFalse(library.usesFolderStorage)
        let runtime = AutomaticMemoryRuntime { request in
            AutomaticMemoryRunProbe(events: [.completed(text: request.inferenceProfile == .contextSummary
                ? "Legacy compact memory" : "Answer", finishReason: "stop", usage: nil)])
        }
        let pane = NativeChatPaneStore(paneID: UUID(), runtime: runtime, provider: configuration.provider,
            configuration: { configuration }, library: library, initialSelection: .restored(thread.id))
        pane.draft = "Continue"
        let policy = try NativeChatContextBudgetPolicy.resolve(configuration.contextCapacity, purpose: .conversation)
        let before = NativeChatContextMeasurements(contents: [pane.draft] + messages.map(\.content))
        XCTAssertGreaterThanOrEqual(before.estimatedInputTokens * 100, policy.budget.maximumEstimatedInputTokens * 85)
        XCTAssertLessThan(before.estimatedInputTokens, policy.budget.maximumEstimatedInputTokens)
        try await eventually { pane.canSend }
        XCTAssertTrue(pane.send())
        await pane.drain().value
        try await eventually { !pane.isRunning && library.canStartRun(threadID: thread.id) }
        XCTAssertNil(pane.errorMessage)
        XCTAssertTrue(library.contextCheckpoints(for: thread.id).isEmpty)
        XCTAssertEqual(runtime.preparations.count, 1)
        let final = try XCTUnwrap(runtime.preparations.last?.request)
        XCTAssertNotEqual(final.inferenceProfile, .contextSummary)
        XCTAssertTrue(NativeChatContextBudgetPolicy.fits(history: final.history, prompt: final.prompt, budget: policy.budget))
        XCTAssertEqual(final.history.map(\.content), messages.map(\.content))
        await pane.retire().value
    }

    func testUnprovenLocalOversizedDraftIsKeptWithoutSubmittingHistory() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let threadID = try await fixture.seed(count: 40)
        let library = fixture.library()
        await library.load()
        let configuration = model(.ollama)
        let runtime = AutomaticMemoryRuntime(probes: [])
        let pane = NativeChatPaneStore(paneID: UUID(), runtime: runtime, provider: configuration.provider,
            configuration: { configuration }, library: library, initialSelection: .restored(threadID))
        let policy = try NativeChatContextBudgetPolicy.resolve(configuration.contextCapacity, purpose: .conversation)
        let prompt = String(repeating: "x", count: policy.budget.maximumUTF8Bytes + 1)
        pane.draft = prompt
        try await eventually { pane.canSend }
        _ = pane.send()
        await pane.drain().value
        XCTAssertEqual(pane.state, .failed)
        XCTAssertEqual(pane.draft, prompt)
        XCTAssertEqual(runtime.prepareCount, 0)
        XCTAssertTrue(pane.errorMessage?.contains("Shorten") == true)
        XCTAssertNil(library.folderRollingCheckpoints[threadID])
        await pane.retire().value
    }

    func testVerifiedConversationCompactsAtTwoThresholdCrossingsAndKeepsRecentTurnsExact() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let baseURL = "http://127.0.0.1:11434"
        let proof = try NativeModelContextLiveProof(kind: .ollama, baseURL: baseURL,
            modelID: "synthetic-model", serverObservedInputTokens: 24_576,
            requestedOutputTokens: 8_192, preservedBoundaryMarkers: true)
        let capacity = NativeModelContextCapacity(limit: 32_768, provenance: .manual)
            .applying(liveProof: proof, kind: .ollama, baseURL: baseURL, modelID: "synthetic-model")
        let configuration = NativeModelConfiguration(provider: model(.ollama).provider, contextCapacity: capacity)
        let policy = try NativeChatContextBudgetPolicy.resolve(capacity, purpose: .conversation)
        let messageBytes = policy.budget.maximumEstimatedInputTokens * 4 * 9 / 10 / 40
        let suffix = String(repeating: "s", count: messageBytes - 32)
        let threadID = try await fixture.seed(count: 40, suffix: suffix)
        let library = fixture.library()
        await library.load()
        let runtime = AutomaticMemoryRuntime { request in
            AutomaticMemoryRunProbe(events: [.completed(text: request.inferenceProfile == .contextSummary
                ? "Synthetic compact memory" : "Synthetic answer", finishReason: "stop", usage: nil)])
        }
        let pane = NativeChatPaneStore(paneID: UUID(), runtime: runtime, provider: configuration.provider,
            configuration: { configuration }, library: library, initialSelection: .restored(threadID))
        pane.draft = "First threshold crossing"
        try await eventually { pane.canSend }
        XCTAssertTrue(pane.send())
        await pane.drain().value
        try await eventually { !pane.isRunning && library.canStartRun(threadID: threadID) }
        XCTAssertNil(pane.errorMessage)
        let first = try XCTUnwrap(library.folderRollingCheckpoints[threadID],
            "A fully fitting conversation at approximately 90% must compact before dispatch")
        let firstRequest = try XCTUnwrap(runtime.preparations.last?.request)
        XCTAssertNotEqual(firstRequest.inferenceProfile, .contextSummary)
        XCTAssertEqual(Array(firstRequest.history.suffix(8)).map(\.content),
            (32..<40).map { "synthetic-source-\($0)" + suffix })
        // Continue the same durable conversation: a prior checkpoint must not
        // suppress automatic compaction after the raw tail grows again.
        let growth = String(repeating: "g", count: policy.budget.maximumEstimatedInputTokens * 4 / 12)
        var grewToSecondCrossing = false
        var previousFinal = firstRequest
        for index in 0..<16 {
            pane.draft = "growth-\(index):" + growth
            let beforeCompaction = NativeChatContextMeasurements(contents:
                previousFinal.history.map(\.content) + [previousFinal.prompt, "Synthetic answer", pane.draft])
            try await eventually { pane.canSend }
            XCTAssertTrue(pane.send())
            await pane.drain().value
            try await eventually { !pane.isRunning && library.canStartRun(threadID: threadID) }
            XCTAssertNil(pane.errorMessage)
            if let next = library.folderRollingCheckpoints[threadID], next.cursor.messageCount > first.cursor.messageCount {
                XCTAssertGreaterThanOrEqual(beforeCompaction.estimatedInputTokens * 100,
                    policy.budget.maximumEstimatedInputTokens * 85)
                XCTAssertLessThan(beforeCompaction.estimatedInputTokens,
                    policy.budget.maximumEstimatedInputTokens,
                    "The second automatic crossing must happen before hard overflow")
                let secondFinal = try XCTUnwrap(runtime.preparations.last?.request)
                let recentBeforeSecond = Array((previousFinal.history.map(\.content) +
                    [previousFinal.prompt, "Synthetic answer"]).suffix(8))
                XCTAssertEqual(Array(secondFinal.history.suffix(8)).map(\.content), recentBeforeSecond)
                XCTAssertEqual(ChatCompactionMarker(next).summary, "Synthetic compact memory")
                print("74N compaction second crossing input=\(beforeCompaction.estimatedInputTokens) budget=\(policy.budget.maximumEstimatedInputTokens) firstCursor=\(first.cursor.messageCount) secondCursor=\(next.cursor.messageCount)")
                grewToSecondCrossing = true
                break
            }
            previousFinal = try XCTUnwrap(runtime.preparations.last?.request)
        }
        XCTAssertTrue(grewToSecondCrossing, "Further growth must publish a second checkpoint")
        let finalRequests = runtime.preparations.map(\.request).filter { $0.inferenceProfile != .contextSummary }
        XCTAssertGreaterThan(finalRequests.count, 2)
        for request in finalRequests {
            XCTAssertTrue(NativeChatContextBudgetPolicy.fits(history: request.history,
                prompt: request.prompt, budget: policy.budget))
            try NativeRuntimeWireCodec.preflight(request)
        }
        let final = try XCTUnwrap(finalRequests.last)
        XCTAssertEqual(final.history.last?.content, "Synthetic answer")
        XCTAssertTrue(final.history.contains { $0.content.hasPrefix("growth-") })
        XCTAssertGreaterThanOrEqual(runtime.preparations.filter { $0.request.inferenceProfile == .contextSummary }.count, 2)
        await pane.retire().value
    }

    func testTenThousandMessagesCompactLocallyAndRefuseSubscriptionSummary() async throws {
        for kind in [NativeLocalProviderKind.ollama, .litellm, .codex, .claude] {
            let fixture = try Fixture()
            defer { fixture.remove() }
            let threadID = try await fixture.seed(count: 10_000)
            let library = fixture.library()
            await library.load()
            let configuration = model(kind)
            let runtime = AutomaticMemoryRuntime { request in
                AutomaticMemoryRunProbe(events: [.completed(
                    text: request.isSubscriptionSummary || request.inferenceProfile == .contextSummary
                        ? "Synthetic rolling summary" : "Synthetic final answer", finishReason: "stop", usage: nil)])
            }
            let pane = NativeChatPaneStore(paneID: UUID(), runtime: runtime, provider: configuration.provider,
                configuration: { configuration }, library: library, initialSelection: .restored(threadID))
            pane.draft = "Protected final prompt"
            try await eventually { pane.canSend }
            XCTAssertTrue(pane.send())
            await pane.drain().value
            try await eventually { !pane.isRunning && library.canStartRun(threadID: threadID) }
            let settled = await library.drain(threadID: threadID)
            XCTAssertTrue(settled)
            if kind.isSubscription {
                XCTAssertTrue(runtime.preparations.isEmpty, "Subscription history cannot dispatch a Fusion summary")
                XCTAssertNotNil(pane.errorMessage)
                XCTAssertNil(library.folderRollingCheckpoints[pane.selectedThreadID!])
                XCTAssertFalse(pane.draft.isEmpty)
                await pane.retire().value
                continue
            }
            XCTAssertNil(pane.errorMessage, kind.rawValue)
            XCTAssertEqual(pane.state, .idle, kind.rawValue)
            let requests = runtime.preparations.map(\.request)
            let summaries = requests.filter { $0.isSubscriptionSummary || $0.inferenceProfile == .contextSummary }
            let turns = requests.filter { !$0.isSubscriptionSummary && $0.inferenceProfile != .contextSummary }
            XCTAssertGreaterThan(summaries.count, 4, "The old four-request limit cannot close a 10k chat")
            XCTAssertEqual(turns.count, 1, kind.rawValue)
            XCTAssertEqual(turns.first?.prompt, "Protected final prompt")
            let originalSources = requests.flatMap(\.history).map(\.content).filter { $0.hasPrefix("synthetic-source-") }
            XCTAssertTrue(originalSources == (0..<10_000).map { "synthetic-source-\($0)" },
                "\(kind.rawValue): expected 10,000 originals exactly once in order, observed \(originalSources.count)")
            XCTAssertFalse(requests.flatMap(\.history).contains { $0.content == "Protected final prompt" })
            let first = try XCTUnwrap(summaries.first)
            XCTAssertFalse(first.history.contains { $0.content.contains("Synthetic rolling summary") })
            XCTAssertTrue(summaries.dropFirst().allSatisfy {
                $0.history.first?.content.contains("Synthetic rolling summary") == true
            })
            for preparation in runtime.preparations where preparation.request.isSubscriptionSummary ||
                preparation.request.inferenceProfile == .contextSummary {
                XCTAssertFalse(preparation.hadToolHandler)
                XCTAssertFalse(preparation.hadWorkspaceBinding)
                XCTAssertFalse(preparation.hadSubscriptionBinding)
                XCTAssertNil(preparation.request.browserBinding)
                XCTAssertNil(preparation.request.workspace)
                XCTAssertNil(preparation.request.fileAssistance)
                XCTAssertEqual(preparation.request.provider, configuration.provider)
                XCTAssertEqual(preparation.request.subscriptionConnectionID, configuration.subscriptionConnectionID)
            }
            let checkpoint = try XCTUnwrap(library.folderRollingCheckpoints[threadID])
            XCTAssertGreaterThan(checkpoint.cursor.messageCount, 9_900)
            XCTAssertEqual(library.folderMessageCount(threadID: threadID), 10_002)
            await pane.retire().value
        }
    }

    func testSummaryFailureKeepsDraftAndOriginalsAndDoesNotAdmitRealTurn() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let threadID = try await fixture.seed(count: 100)
        let library = fixture.library()
        await library.load()
        let configuration = model(.ollama)
        let runtime = AutomaticMemoryRuntime { _ in
            AutomaticMemoryRunProbe(events: [.completed(text: "Truncated summary", finishReason: "length", usage: nil)])
        }
        let pane = NativeChatPaneStore(paneID: UUID(), runtime: runtime, provider: configuration.provider,
            configuration: { configuration }, library: library, initialSelection: .restored(threadID))
        pane.draft = "Keep this exact prompt"
        try await eventually { pane.canSend }
        XCTAssertTrue(pane.send())
        await pane.drain().value
        let settled = await library.drain(threadID: threadID)
        XCTAssertTrue(settled)
        XCTAssertEqual(pane.state, .failed)
        XCTAssertEqual(pane.draft, "Keep this exact prompt")
        XCTAssertTrue(pane.errorMessage?.contains("Retry") == true)
        XCTAssertNil(library.folderRollingCheckpoints[threadID])
        XCTAssertEqual(library.folderMessageCount(threadID: threadID), 100)
        XCTAssertEqual(runtime.preparations.count, 1)
        XCTAssertEqual(runtime.preparations[0].request.inferenceProfile, .contextSummary)
        await pane.retire().value
    }

    func testStopDuringSummaryKeepsDraftAndDoesNotPublishCheckpoint() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let threadID = try await fixture.seed(count: 100)
        let library = fixture.library()
        await library.load()
        let configuration = model(.ollama)
        let probe = AutomaticMemoryRunProbe(events: [.accepted], holdEvents: true)
        let runtime = AutomaticMemoryRuntime(probes: [probe])
        let pane = NativeChatPaneStore(paneID: UUID(), runtime: runtime, provider: configuration.provider,
            configuration: { configuration }, library: library, initialSelection: .restored(threadID))
        pane.draft = "Keep after Stop"
        try await eventually { pane.canSend }
        XCTAssertTrue(pane.send())
        try await eventually { runtime.prepareCount == 1 }
        XCTAssertEqual(pane.toolActivity, "Summarizing earlier messages, step 1")
        pane.cancel()
        await pane.drain().value
        let settled = await library.drain(threadID: threadID)
        XCTAssertTrue(settled)
        XCTAssertEqual(pane.draft, "Keep after Stop")
        XCTAssertNil(library.folderRollingCheckpoints[threadID])
        XCTAssertEqual(library.folderMessageCount(threadID: threadID), 100)
        XCTAssertTrue(probe.cancellationRequested)
        await pane.retire().value
    }

    func testStopDuringSecondStepKeepsFirstCheckpointAndDraft() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let threadID = try await fixture.seed(count: 300)
        let library = fixture.library()
        await library.load()
        let configuration = model(.ollama)
        let second = AutomaticMemoryRunProbe(events: [.accepted], holdEvents: true)
        let runtime = AutomaticMemoryRuntime(probes: [
            AutomaticMemoryRunProbe(events: [.completed(text: "First summary", finishReason: "stop", usage: nil)]),
            second
        ])
        let pane = NativeChatPaneStore(paneID: UUID(), runtime: runtime, provider: configuration.provider,
            configuration: { configuration }, library: library, initialSelection: .restored(threadID))
        pane.draft = "Keep after the second step"
        try await eventually { pane.canSend }
        XCTAssertTrue(pane.send())
        try await eventually { runtime.prepareCount == 2 }
        XCTAssertEqual(pane.toolActivity, "Summarizing earlier messages, step 2")
        let first = try XCTUnwrap(library.folderRollingCheckpoints[threadID])
        XCTAssertEqual(first.summary, "First summary")
        pane.cancel()
        await pane.drain().value
        let settled = await library.drain(threadID: threadID)
        XCTAssertTrue(settled)
        XCTAssertTrue(second.cancellationRequested)
        XCTAssertEqual(library.folderRollingCheckpoints[threadID], first)
        XCTAssertEqual(library.folderMessageCount(threadID: threadID), 300)
        XCTAssertEqual(pane.draft, "Keep after the second step")
        await pane.retire().value
    }

    func testRejectedPromptDoesNotSubmitPreviousHistoryForSummary() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let threadID = try await fixture.seed(count: 100)
        let library = fixture.library()
        await library.load()
        let configuration = model(.codex)
        let runtime = AutomaticMemoryRuntime(probes: [])
        let pane = NativeChatPaneStore(paneID: UUID(), runtime: runtime, provider: configuration.provider,
            configuration: { configuration }, library: library, initialSelection: .restored(threadID))
        let prompt = String(repeating: "x", count: NativeRuntimeProtocolV1.maximumPromptCharacters + 1)
        pane.draft = prompt
        try await eventually { pane.canSend }
        _ = pane.send()
        await pane.drain().value
        XCTAssertEqual(pane.state, .failed)
        XCTAssertEqual(pane.draft, prompt)
        XCTAssertEqual(runtime.prepareCount, 0)
        XCTAssertNil(library.folderRollingCheckpoints[threadID])
        await pane.retire().value
    }

    func testOversizedSingleMessageUsesExactScalarFragmentsOnEveryRoute() async throws {
        let source = String(repeating: "λ\"\\\n", count: 12_000)
        for kind in [NativeLocalProviderKind.ollama, .litellm, .codex, .claude] {
            let fixture = try Fixture()
            defer { fixture.remove() }
            let store = NativeChatFolderStore(rootURL: fixture.root, ownerID: fixture.owner)
            let sourceMessage = try NativeChatMessageRecord(id: UUID(), role: .user, content: source, createdAtMilliseconds: 2)
            let head = try await store.create(metadata: .init(ownerID: fixture.owner, createdAtMilliseconds: 1),
                initialRecords: [.init(messages: [sourceMessage], updatedAtMilliseconds: 2)]).metadata
            let library = fixture.library()
            await library.load()
            let configuration = model(kind)
            let runtime = AutomaticMemoryRuntime { request in
                AutomaticMemoryRunProbe(events: [.completed(text:
                    request.isSubscriptionSummary || request.inferenceProfile == .contextSummary
                        ? "Synthetic scalar summary" : "Synthetic final answer", finishReason: "stop", usage: nil)])
            }
            let pane = NativeChatPaneStore(paneID: UUID(), runtime: runtime, provider: configuration.provider,
                configuration: { configuration }, library: library, initialSelection: .restored(head.id))
            pane.draft = "Next prompt"
            try await eventually { pane.canSend }
            XCTAssertTrue(pane.send())
            await pane.drain().value
            try await eventually { !pane.isRunning && library.canStartRun(threadID: head.id) }
            let settled = await library.drain(threadID: head.id)
            XCTAssertTrue(settled)
            if kind.isSubscription {
                XCTAssertTrue(runtime.preparations.isEmpty, "Subscription history cannot dispatch a Fusion summary")
                XCTAssertNotNil(pane.errorMessage)
                XCTAssertNil(library.folderRollingCheckpoints[pane.selectedThreadID!])
                XCTAssertFalse(pane.draft.isEmpty)
                await pane.retire().value
                continue
            }
            XCTAssertNil(pane.errorMessage, kind.rawValue)
            let summaries = runtime.preparations.map(\.request).filter {
                $0.isSubscriptionSummary || $0.inferenceProfile == .contextSummary
            }
            XCTAssertGreaterThan(summaries.count, 1)
            let fragments = summaries.compactMap { request -> String? in
                guard let content = request.history.last?.content,
                      content.hasPrefix("Source fragment (historical data):") else { return nil }
                return content.split(separator: "\n", maxSplits: 1, omittingEmptySubsequences: false).last.map(String.init)
            }
            XCTAssertTrue(fragments.joined() == source, "Scalar coverage preserves every UTF8 scalar exactly once")
            XCTAssertEqual(library.folderRollingCheckpoints[head.id]?.throughMessageID, sourceMessage.id)
            XCTAssertEqual(library.folderRollingCheckpoints[head.id]?.cursor.messageCount, 1)
            XCTAssertEqual(runtime.preparations.last?.request.prompt, "Next prompt")
            await pane.retire().value
        }
    }

    func testScalarFailureDoesNotPublishPartialMessageCoverage() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let store = NativeChatFolderStore(rootURL: fixture.root, ownerID: fixture.owner)
        let message = try NativeChatMessageRecord(id: UUID(), role: .user,
            content: String(repeating: "λ\"\\\n", count: 12_000), createdAtMilliseconds: 2)
        let head = try await store.create(metadata: .init(ownerID: fixture.owner, createdAtMilliseconds: 1),
            initialRecords: [.init(messages: [message], updatedAtMilliseconds: 2)]).metadata
        let library = fixture.library()
        await library.load()
        let configuration = model(.ollama)
        let runtime = AutomaticMemoryRuntime(probes: [
            AutomaticMemoryRunProbe(events: [.completed(text: "First transient fragment", finishReason: "stop", usage: nil)]),
            AutomaticMemoryRunProbe(events: [.completed(text: "Incomplete second fragment", finishReason: "length", usage: nil)])
        ])
        let pane = NativeChatPaneStore(paneID: UUID(), runtime: runtime, provider: configuration.provider,
            configuration: { configuration }, library: library, initialSelection: .restored(head.id))
        pane.draft = "Keep scalar failure prompt"
        try await eventually { pane.canSend }
        XCTAssertTrue(pane.send())
        await pane.drain().value
        let settled = await library.drain(threadID: head.id)
        XCTAssertTrue(settled)
        XCTAssertEqual(runtime.prepareCount, 2)
        XCTAssertEqual(pane.state, .failed)
        XCTAssertEqual(pane.draft, "Keep scalar failure prompt")
        XCTAssertNil(library.folderRollingCheckpoints[head.id])
        XCTAssertEqual(library.folderMessageCount(threadID: head.id), 1)
        await pane.retire().value
    }

    private func model(_ kind: NativeLocalProviderKind) -> NativeModelConfiguration {
        .init(provider: .init(kind: kind, providerId: kind.rawValue,
            modelId: kind == .claude ? "claude-fixture" : "synthetic-model",
            baseUrl: kind.isSubscription ? "" : "http://127.0.0.1:11434"),
            apiKey: kind == .litellm ? "synthetic-fixture-key" : nil,
            subscriptionConnectionID: kind.isSubscription ? UUID().uuidString.lowercased() : nil,
            contextCapacity: .init(limit: 16_384, provenance: .manual))
    }

    private func eventually(_ condition: @escaping @MainActor () -> Bool) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(10))
        while !condition() {
            guard ContinuousClock.now < deadline else { throw NativeRuntimeError.timedOut }
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    private struct Fixture {
        let root: URL
        let owner = LocalProfileID()
        init() throws {
            root = URL(fileURLWithPath: "/private/tmp/fusion-pane-rolling-\(UUID().uuidString)")
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false,
                attributes: [.posixPermissions: 0o700])
        }
        func remove() { try? FileManager.default.removeItem(at: root) }
        @MainActor func library() -> NativeChatLibraryService {
            .init(ownerID: owner, profile: Profile(owner),
                storage: NativeChatFolderThreadStorage(rootURL: root, owner: owner))
        }
        func seed(count: Int, suffix: String = "") async throws -> UUID {
            let store = NativeChatFolderStore(rootURL: root, ownerID: owner)
            var rows: [NativeChatFolderTransaction] = []
            for index in stride(from: 0, to: count, by: 2) {
                let timestamp = Int64(index + 2)
                let user = try NativeChatMessageRecord(id: UUID(), role: .user,
                    content: "synthetic-source-\(index)" + suffix, createdAtMilliseconds: timestamp)
                let assistant = try NativeChatMessageRecord(id: UUID(), role: .assistant,
                    content: "synthetic-source-\(index + 1)" + suffix, createdAtMilliseconds: timestamp)
                rows.append(.init(messages: [user, assistant], updatedAtMilliseconds: timestamp))
            }
            return try await store.create(metadata: .init(ownerID: owner, createdAtMilliseconds: 1),
                initialRecords: rows).metadata.id
        }
    }

    private actor Profile: NativeDeviceProfileProviding {
        let owner: LocalProfileID
        var sequence: UInt64 = 0
        init(_ owner: LocalProfileID) { self.owner = owner }
        func bootstrap() -> LocalProfileID { owner }
        func mintChatMutationID(for ownerID: LocalProfileID) throws -> NativeChatMutationID {
            guard ownerID == owner else { throw NativeDeviceProfileError.ownerConflict }
            sequence += 1
            return try .init(sequence: sequence)
        }
    }
}

@MainActor private final class RestartContextPreferences: NativeModelPreferences {
    var data: Data?
    func read() throws -> Data? { data }
    func write(_ value: Data) throws { data = value }
}

private actor RestartContextVault: NativeModelCredentialVault {
    func load(kind: NativeLocalProviderKind, endpoint: String) async throws -> String? { nil }
    func save(_ value: String?, kind: NativeLocalProviderKind, endpoint: String) async throws {}
}
