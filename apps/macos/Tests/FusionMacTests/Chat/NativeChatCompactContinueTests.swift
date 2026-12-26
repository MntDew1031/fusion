import Foundation
import FusionCore
import XCTest
@testable import FusionMac

@MainActor
final class NativeChatCompactContinueTests: XCTestCase {
    func test77FInvalidToolFailureKeepsTypedRecoveryAndOneSendCompactsThenContinues() async throws {
        let fixture = try await Fixture.make(messageCount: 0)
        defer { fixture.remove() }
        let failure = AutomaticMemoryRunProbe(events: [], holdEvents: true)
        let summary = AutomaticMemoryRunProbe(events: [.completed(text: "Retained synthetic inspection.",
            finishReason: "stop", usage: nil)], holdEvents: true)
        let answer = AutomaticMemoryRunProbe(events: [.completed(text: "Continued exactly once.",
            finishReason: "stop", usage: nil)])
        let runtime = AutomaticMemoryRuntime(probes: [failure, summary, answer])
        let pane = fixture.pane(runtime)
        pane.draft = "Inspect the synthetic history"
        try await eventually { pane.canSend }
        XCTAssertTrue(pane.send())
        await fulfillment(of: [failure.started], timeout: 3)
        let partial = String(repeating: "Synthetic inspection evidence. ", count: 900)
        failure.emit(.delta(partial))
        try await eventually { pane.streamingResponse == partial }
        failure.releaseFailure(NativeRuntimeError.runtimeFailure(code: "tool-call-invalid",
            message: "Synthetic invalid tool request"))
        try await eventually { !pane.isRunning && fixture.library.canStartRun(threadID: fixture.threadID) }
        let original = try XCTUnwrap(fixture.library.thread(id: fixture.threadID))
        XCTAssertEqual(original.executions.last?.failureCode, .toolArgumentsInvalid,
            "The exact invalid-tool runtime code must retain its typed recovery signal")
        XCTAssertEqual(original.responseStates.last?.content, partial)

        let draft = "  Continue this exact synthetic review.\n"
        let attachments = try NativeComposerAttachment.admittingProjectText(name: "fixture.txt",
            bytes: Data("Exact synthetic attachment".utf8), existing: [])
        pane.draft = draft
        pane.restoreComposerAttachments(attachments)
        XCTAssertTrue(pane.send(), "One ordinary Send owns preparation and continuation")
        await fulfillment(of: [summary.started], timeout: 3)
        XCTAssertEqual(pane.draft, draft)
        XCTAssertEqual(pane.composerAttachments, attachments)
        XCTAssertFalse(pane.send(), "A second Send cannot queue a duplicate while compacting")
        XCTAssertEqual(fixture.library.thread(id: fixture.threadID), original)
        summary.releaseEvents()
        try await eventually { !pane.isRunning && fixture.library.canStartRun(threadID: fixture.threadID) }
        XCTAssertNil(pane.errorMessage)
        let requests = runtime.preparations.map(\.request)
        XCTAssertEqual(requests.filter { $0.inferenceProfile == .contextSummary }.count, 1)
        let continued = requests.filter { $0.inferenceProfile != .contextSummary }.dropFirst()
        XCTAssertEqual(continued.count, 1)
        let request = try XCTUnwrap(continued.first)
        XCTAssertEqual(request.prompt, draft.trimmingCharacters(in: .whitespacesAndNewlines))
        XCTAssertEqual(request.attachments.map(\.bytes), [Data("Exact synthetic attachment".utf8)])
        XCTAssertEqual(pane.selectedThreadID, fixture.threadID)
        XCTAssertEqual(pane.messages.last?.content, "Continued exactly once.")
        let saved = try XCTUnwrap(fixture.library.thread(id: fixture.threadID))
        XCTAssertEqual(saved.responseStates.first?.content, partial)
        XCTAssertEqual(saved.executions.first, original.executions.first)
        XCTAssertEqual(saved.messages.filter { $0.content == request.prompt }.count, 1)
        XCTAssertNotNil(fixture.library.folderRollingCheckpoints[fixture.threadID])
        await pane.retire().value
    }

    func test77FTypedToolFailureMappingDoesNotBroadenUnrelatedProviderErrors() async throws {
        let cases: [(String, NativeChatExecutionFailureCode)] = [
            ("tool-call-invalid", .toolArgumentsInvalid),
            ("tool-call-arguments-invalid", .toolArgumentsInvalid),
            ("provider-tool-invalid-streak", .toolInvalidStreak),
            ("provider-unavailable", .providerFailure),
            ("tool-call-identity-invalid", .providerFailure)
        ]
        for (code, expected) in cases {
            let fixture = try await Fixture.make(messageCount: 0)
            defer { fixture.remove() }
            let failure = AutomaticMemoryRunProbe(events: [], holdEvents: true)
            let pane = fixture.pane(AutomaticMemoryRuntime(probes: [failure]))
            pane.draft = "Synthetic failure classification"
            try await eventually { pane.canSend }
            XCTAssertTrue(pane.send())
            await fulfillment(of: [failure.started], timeout: 3)
            failure.releaseFailure(NativeRuntimeError.runtimeFailure(code: code, message: "Synthetic failure"))
            try await eventually { !pane.isRunning && fixture.library.canStartRun(threadID: fixture.threadID) }
            XCTAssertEqual(fixture.library.thread(id: fixture.threadID)?.executions.last?.failureCode, expected, code)
            await pane.retire().value
        }
    }

    func test75MSubscriptionsNeverCompactOnManualSendOrRetry() async throws {
        for kind: NativeLocalProviderKind in [.codex, .claude] {
          for messageCount in [20, 600] {
            let fixture = try await Fixture.make(messageCount: messageCount)
            defer { fixture.remove() }
            let runtime = AutomaticMemoryRuntime { request in
                AutomaticMemoryRunProbe(events: [.completed(text: "Synthetic answer", finishReason: "stop", usage: nil)])
            }
            let model = NativeModelConfiguration(provider: .init(kind: kind, providerId: kind.rawValue,
                modelId: kind == .claude ? "sonnet" : "synthetic", baseUrl: ""), subscriptionConnectionID: UUID().uuidString)
            let pane = NativeChatPaneStore(paneID: UUID(), runtime: runtime, provider: model.provider,
                configuration: { model }, library: fixture.library, initialSelection: .restored(fixture.threadID))
            pane.draft = "Continue the full history"
            try await eventually { pane.canSend }
            XCTAssertFalse(pane.compactNow())
            XCTAssertFalse(pane.compactAndContinue { XCTFail("Subscription compaction cannot submit") })
            XCTAssertTrue(runtime.preparations.isEmpty)
            XCTAssertTrue(pane.send())
            try await eventually { !pane.isRunning && fixture.library.canStartRun(threadID: fixture.threadID) }
            if messageCount > NativeRuntimeProtocolV1.maximumHistoryMessages {
                XCTAssertTrue(runtime.preparations.isEmpty)
                XCTAssertNotNil(pane.errorMessage)
                XCTAssertNil(fixture.library.folderRollingCheckpoints[fixture.threadID])
                XCTAssertEqual(pane.draft, "Continue the full history")
                pane.draft = ""
                // Archived history requires explicit edit review before a branch.
                // Exercise that real admission path instead of bypassing it with
                // the legacy test-only Retry confirmation.
                let source = try XCTUnwrap(fixture.library.thread(id: fixture.threadID))
                let target = try XCTUnwrap(source.messages.last { $0.role == .user })
                let branch = try XCTUnwrap(pane.makeEditConfirmation(messageID: target.id))
                XCTAssertTrue(pane.confirmReviewedEdit(branch, editedPrompt: target.content))
                await pane.drain().value
                XCTAssertTrue(runtime.preparations.isEmpty)
                XCTAssertTrue(fixture.library.folderRollingCheckpoints.isEmpty)
                await pane.retire().value
                continue
            }
            XCTAssertNil(pane.errorMessage)
            XCTAssertEqual(runtime.preparations.count, 1)
            XCTAssertTrue(runtime.preparations.allSatisfy { !$0.request.isSubscriptionSummary })
            XCTAssertNil(fixture.library.folderRollingCheckpoints[fixture.threadID])
            pane.requestRetry()
            try await eventually { !pane.isRunning && fixture.library.canStartRun(threadID: fixture.threadID) }
            XCTAssertEqual(runtime.preparations.count, 2)
            let branch = try XCTUnwrap(pane.makeRetryConfirmation())
            XCTAssertTrue(pane.confirmBranch(branch))
            await pane.drain().value
            XCTAssertEqual(runtime.preparations.count, 3)
            XCTAssertTrue(runtime.preparations.allSatisfy { !$0.request.isSubscriptionSummary })
            XCTAssertTrue(fixture.library.folderRollingCheckpoints.isEmpty)
            await pane.retire().value
          }
        }
    }

    func test75GAutomaticCompactionContinuesAfterSwitchingChats() async throws {
        try await checkBackgroundCompaction(useProductionModelBinding: false)
    }

    func test75GBoundModelCompactionIgnoresAnotherChatsLibraryUpdate() async throws {
        try await checkBackgroundCompaction(useProductionModelBinding: true)
    }

    private func checkBackgroundCompaction(useProductionModelBinding: Bool) async throws {
        let fixture = try await Fixture.make(padding: 280)
        defer { fixture.remove() }
        let other = try await fixture.library.createThread()
        let summary = AutomaticMemoryRunProbe(events: [.completed(text: "Synthetic conversation memory.",
            finishReason: "stop", usage: nil)], holdEvents: true)
        let answer = AutomaticMemoryRunProbe(events: [.completed(text: "Continued once.", finishReason: "stop", usage: nil)])
        let runtime = AutomaticMemoryRuntime(probes: [summary, answer])
        let model = NativeModelConfiguration(provider: .init(kind: .litellm, providerId: "litellm",
            modelId: "synthetic", baseUrl: "http://127.0.0.1:1/v1"),
            contextCapacity: .init(limit: 16_384, provenance: .manual), maximumTurnOutputTokens: 4096)
        let workspace = WorkspaceStore(makeChatRuntime: { runtime }, chatProvider: model.provider,
            chatConfiguration: { model })
        workspace.nativeCompositionIsClear = { true }
        if useProductionModelBinding {
            let local = NativeModelConnectionStore(preferences: PerChatMemoryPreferences(), vault: PerChatEmptyVault())
            await local.load()
            try await local.save(kind: .litellm, baseURL: model.provider.baseUrl, modelID: model.provider.modelId,
                customContextLimit: 16_384, apiKeyUpdate: .unchanged)
            let choices = NativeChatModelSelectionStore(defaults: UserDefaults(suiteName: "Fusion75G-\(UUID())")!)
            choices.load(local: local)
            try choices.initializeLibrary(fixture.library)
            try choices.selectProvider(.litellm, for: .init(ownerID: fixture.owner, threadID: fixture.threadID))
            let codex = NativeCodexSubscriptionStore(factory: { throw NativeModelConnectionError.notConfigured }, openBrowser: { _ in false })
            let claude = NativeClaudeSubscriptionStore(factory: { throw NativeModelConnectionError.notConfigured }, openBrowser: { _ in false })
            workspace.bindChatModels(choices, local: local, codex: codex, claude: claude)
        }
        workspace.bindChatLibrary(fixture.library)
        workspace.selectChat(threadID: fixture.threadID)
        let paneID = workspace.layout.focusedPaneID
        let chat = try XCTUnwrap(workspace.chatStore(for: paneID))
        chat.draft = "Continue the original conversation."
        try await eventually { workspace.canSubmitChat(from: paneID) }
        workspace.sendFocusedChat()
        await fulfillment(of: [summary.started], timeout: 3)
        XCTAssertEqual(runtime.preparations.first?.request.inferenceProfile, .contextSummary)
        workspace.selectChat(threadID: other.id)
        XCTAssertEqual(workspace.focusedChatThreadID, other.id)
        if useProductionModelBinding {
            _ = try await fixture.library.rename(threadID: other.id, expectedRevision: other.revision, title: "Synthetic chat B")
        }
        summary.releaseEvents()
        try await eventually {
            fixture.library.thread(id: fixture.threadID)?.messages.last?.content == "Continued once."
        }
        let replies = runtime.preparations.filter { $0.request.inferenceProfile != .contextSummary }
        XCTAssertEqual(replies.map { $0.request.prompt }, ["Continue the original conversation."])
        XCTAssertEqual(fixture.library.thread(id: other.id)?.messages.count, 0)
        XCTAssertEqual(workspace.focusedChatThreadID, other.id)
        _ = await workspace.finishNativeClose()?.value
    }

    func testCompactAndContinuePublishesDurableCountThenSubmitsTheExactQueuedDraftOnce() async throws {
        let root = URL(fileURLWithPath: "/private/tmp/fusion-compact-continue-\(UUID())", isDirectory: true)
        let owner = LocalProfileID()
        defer { try? FileManager.default.trashItem(at: root, resultingItemURL: nil) }
        let originalDraft = "  Continue with the exact queued draft.\n"
        var threadID: UUID?
        weak var previousLibrary: NativeChatLibraryService?
        do {
            let fixture = try await Fixture.make(root: root, owner: owner)
            previousLibrary = fixture.library
            threadID = fixture.threadID
            let summary = AutomaticMemoryRunProbe(events: [.completed(text: "The earlier synthetic observations are retained.",
                finishReason: "stop", usage: nil)], holdEvents: true)
            let answer = AutomaticMemoryRunProbe(events: [.completed(text: "Continued once.", finishReason: "stop", usage: nil)])
            let runtime = AutomaticMemoryRuntime(probes: [summary, answer])
            let pane = fixture.pane(runtime)
            pane.draft = originalDraft
            try await eventually { pane.canSend }
            var continuations = 0
            let started = pane.compactAndContinue {
                continuations += 1
                XCTAssertEqual(pane.draft, originalDraft)
                XCTAssertEqual(pane.compactionStatus, .compacted(messageCount: 12))
                XCTAssertNotNil(fixture.library.folderRollingCheckpoints[fixture.threadID])
                XCTAssertTrue(pane.send(), "Continuation re-enters ordinary reviewed send admission")
            }
            XCTAssertTrue(started)
            guard started else { return }
            await fulfillment(of: [summary.started], timeout: 3)
            XCTAssertEqual(pane.compactionStatus, .compacting)
            XCTAssertEqual(pane.draft, originalDraft)
            XCTAssertEqual(continuations, 0)
            XCTAssertNil(fixture.library.folderRollingCheckpoints[fixture.threadID])
            XCTAssertFalse(pane.compactAndContinue { XCTFail("A duplicate action must not queue a second send") })
            summary.releaseEvents()
            try await eventually { !pane.isRunning && continuations == 1 }
            await pane.drain().value
            XCTAssertNil(pane.errorMessage)
            XCTAssertEqual(pane.compactionStatus, .compacted(messageCount: 12))
            XCTAssertEqual(runtime.preparations.filter { $0.request.inferenceProfile != .contextSummary }.count, 1)
            XCTAssertEqual(runtime.preparations.last?.request.prompt, originalDraft.trimmingCharacters(in: .whitespacesAndNewlines))
            XCTAssertTrue(runtime.preparations.filter { $0.request.inferenceProfile == .contextSummary }
                .allSatisfy { !$0.hadToolHandler && !$0.hadWorkspaceBinding && !$0.hadSubscriptionBinding })
            pane.select(threadID: nil)
            XCTAssertNil(pane.compactionStatus, "A different selection cannot inherit the success notice")
            await pane.retire().value
            let settled = await fixture.library.drain()
            XCTAssertTrue(settled)
        }
        // The folder session is deliberately exclusive. A restart fixture must
        // release the first library, not open a competing app-lifetime writer.
        try await eventually { previousLibrary == nil }
        let persistedThreadID = try XCTUnwrap(threadID)
        let reopened = NativeChatLibraryService(ownerID: owner, profile: Profile(owner),
            storage: NativeChatFolderThreadStorage(rootURL: root, owner: owner))
        await reopened.load()
        XCTAssertTrue(reopened.isReady)
        try await reopened.hydrateFolderThread(persistedThreadID)
        XCTAssertEqual(reopened.folderRollingCheckpoints[persistedThreadID]?.cursor.messageCount, 12)
        XCTAssertEqual(reopened.thread(id: persistedThreadID)?.messages.suffix(2).map(\.content),
            [originalDraft.trimmingCharacters(in: .whitespacesAndNewlines), "Continued once."])
    }

    func testCompactWithoutDraftNeverInvokesSendAndKeepsHistory() async throws {
        let fixture = try await Fixture.make()
        defer { fixture.remove() }
        let runtime = AutomaticMemoryRuntime { _ in
            AutomaticMemoryRunProbe(events: [.completed(text: "Synthetic memory.", finishReason: "stop", usage: nil)])
        }
        let pane = fixture.pane(runtime)
        try await eventually { pane.folderThreadIsHydrated }
        let started = pane.compactAndContinue { XCTFail("An empty composer compacts without dispatch") }
        XCTAssertTrue(started)
        guard started else { return }
        await pane.drain().value
        XCTAssertNil(pane.errorMessage)
        XCTAssertEqual(pane.compactionStatus, .compacted(messageCount: 12))
        XCTAssertTrue(runtime.preparations.allSatisfy { $0.request.inferenceProfile == .contextSummary })
        XCTAssertEqual(fixture.library.folderMessageCount(threadID: fixture.threadID), 20)
        XCTAssertEqual(pane.draft, "")
        await pane.retire().value
    }

    func testIncompleteSummaryKeepsDraftAndNeverClaimsSuccessOrContinues() async throws {
        let fixture = try await Fixture.make()
        defer { fixture.remove() }
        let runtime = AutomaticMemoryRuntime(probes: [AutomaticMemoryRunProbe(events: [
            .completed(text: "", finishReason: "length", usage: nil)])])
        let pane = fixture.pane(runtime)
        pane.draft = "Keep this prompt after summary failure"
        try await eventually { pane.canSend }
        let started = pane.compactAndContinue { XCTFail("A failed summary cannot send") }
        XCTAssertTrue(started)
        guard started else { return }
        await pane.drain().value
        XCTAssertNotNil(pane.errorMessage)
        XCTAssertNil(pane.compactionStatus)
        XCTAssertEqual(pane.draft, "Keep this prompt after summary failure")
        XCTAssertNil(fixture.library.folderRollingCheckpoints[fixture.threadID])
        XCTAssertEqual(runtime.preparations.count, 1)
        await pane.retire().value
    }

    func testChangedDraftOrSelectionCancelsTheQueuedContinuation() async throws {
        for changeSelection in [false, true] {
            let fixture = try await Fixture.make()
            defer { fixture.remove() }
            let summary = AutomaticMemoryRunProbe(events: [.completed(text: "Old memory.", finishReason: "stop", usage: nil)], holdEvents: true)
            let runtime = AutomaticMemoryRuntime(probes: [summary])
            let pane = fixture.pane(runtime)
            pane.draft = "Original queued prompt"
            try await eventually { pane.canSend }
            let started = pane.compactAndContinue { XCTFail("A stale continuation cannot send") }
            XCTAssertTrue(started)
            guard started else { continue }
            await fulfillment(of: [summary.started], timeout: 3)
            if changeSelection { pane.select(threadID: nil) }
            else { pane.draft = "Newly edited prompt" }
            summary.releaseEvents()
            await pane.drain().value
            XCTAssertNil(pane.compactionStatus)
            XCTAssertNil(fixture.library.folderRollingCheckpoints[fixture.threadID])
            XCTAssertEqual(runtime.preparations.count, 1)
            if !changeSelection { XCTAssertEqual(pane.draft, "Newly edited prompt") }
            await pane.retire().value
        }
    }

    func testRestoredDraftRevisionDoesNotReuseAQueuedSendEvenWithIdenticalText() async throws {
        let fixture = try await Fixture.make()
        defer { fixture.remove() }
        let summary = AutomaticMemoryRunProbe(events: [.completed(text: "Synthetic memory.", finishReason: "stop", usage: nil)], holdEvents: true)
        let runtime = AutomaticMemoryRuntime(probes: [summary])
        let pane = fixture.pane(runtime)
        pane.draft = "Same text with a newer owner revision"
        try await eventually { pane.canSend }
        let started = pane.compactAndContinue { XCTFail("A newly restored draft needs its own send admission") }
        XCTAssertTrue(started)
        guard started else { return }
        await fulfillment(of: [summary.started], timeout: 3)
        pane.restoreComposerDraft(pane.draft, revision: UUID())
        summary.releaseEvents()
        await pane.drain().value
        XCTAssertEqual(runtime.preparations.count, 1)
        XCTAssertEqual(pane.draft, "Same text with a newer owner revision")
        await pane.retire().value
    }

    private func eventually(_ condition: @escaping @MainActor () -> Bool) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while !condition() {
            guard ContinuousClock.now < deadline else { throw NativeRuntimeError.timedOut }
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    @MainActor private struct Fixture {
        let root: URL
        let owner: LocalProfileID
        let threadID: UUID
        let library: NativeChatLibraryService

        static func make(root: URL = URL(fileURLWithPath: "/private/tmp/fusion-compact-continue-\(UUID())", isDirectory: true),
                         owner: LocalProfileID = LocalProfileID(), padding: Int = 0, messageCount: Int = 20) async throws -> Fixture {
            let writer = NativeChatFolderStore(rootURL: root, ownerID: owner)
            var rows: [NativeChatFolderTransaction] = []
            for index in stride(from: 0, to: messageCount, by: 2) {
                let suffix = String(repeating: " synthetic", count: padding)
                let timestamp = Int64(index + 2)
                let user = try NativeChatMessageRecord(id: UUID(), role: .user,
                    content: "Synthetic observation \(index)" + suffix, createdAtMilliseconds: timestamp)
                let assistant = try NativeChatMessageRecord(id: UUID(), role: .assistant,
                    content: "Synthetic observation \(index + 1)" + suffix, createdAtMilliseconds: timestamp)
                rows.append(.init(messages: [user, assistant], updatedAtMilliseconds: timestamp))
            }
            let thread = try await writer.create(metadata: .init(ownerID: owner, createdAtMilliseconds: 1), initialRecords: rows)
            let library = NativeChatLibraryService(ownerID: owner, profile: Profile(owner),
                storage: NativeChatFolderThreadStorage(rootURL: root, owner: owner))
            await library.load()
            return Fixture(root: root, owner: owner, threadID: thread.metadata.id, library: library)
        }
        func pane(_ runtime: AutomaticMemoryRuntime) -> NativeChatPaneStore {
            let model = NativeModelConfiguration(provider: .init(kind: .litellm, providerId: "litellm",
                modelId: "example-legacy-qwen4:35b", baseUrl: "http://127.0.0.1:1/v1"),
                contextCapacity: .init(limit: 16_384, provenance: .manual))
            return NativeChatPaneStore(paneID: UUID(), runtime: runtime, provider: model.provider,
                configuration: { model }, library: library, initialSelection: .restored(threadID))
        }
        func remove() { try? FileManager.default.trashItem(at: root, resultingItemURL: nil) }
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
