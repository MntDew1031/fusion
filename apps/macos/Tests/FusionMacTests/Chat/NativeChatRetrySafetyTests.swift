import Foundation
import FusionCore
import XCTest
@testable import FusionMac

@MainActor
final class NativeChatRetrySafetyTests: XCTestCase {
    func testSameChatRetryNeedsExactProofWithoutAttachmentsOrSubscriptionOrigin() throws {
        let cases: [(NativeChatExecutionFailureCode, String, Bool)] =
            [NativeChatExecutionFailureCode.providerConnectionFailedBeforeRequest, .providerFailedWithoutOutput, .providerFailure, .providerStreamDisconnected,
             .timeout, .writeFailure, .launchFailure].map { ($0, "custom", false) } +
            [(.providerConnectionFailedBeforeRequest, "claude", false),
             (.providerConnectionFailedBeforeRequest, "custom", true)]
        for (code, provider, attachments) in cases {
            let user = try NativeChatMessageRecord(id: UUID(), role: .user, content: "Synthetic retry", createdAtMilliseconds: 1,
                composerAttachmentsIncluded: attachments)
            let execution = try NativeChatExecutionRecord(executionID: "fixture-unsent", userMessageID: user.id,
                startedAtMilliseconds: 2, completedAtMilliseconds: 3, providerKind: provider, providerID: "fixture",
                modelID: "fixture", status: .error, failureCode: code)
            let saved = try NativeChatThreadRecord(id: UUID(), revision: 1,
                title: "Fixture", titleIsUserDefined: true, createdAtMilliseconds: 0, updatedAtMilliseconds: 3,
                messages: [user], executions: [execution])
            XCTAssertEqual(NativeChatRetrySafety.unsentPrompt(in: saved) != nil,
                (code == .providerConnectionFailedBeforeRequest || code == .providerFailedWithoutOutput) && provider == "custom" && !attachments)
        }
    }

    func test74WExplicitRetryRelationProjectsOneTurnButManualIdenticalSendStaysDistinct() throws {
        let firstID = UUID(), nextID = UUID()
        func fixture(link: UUID?) throws -> NativeChatThreadRecord {
            let first = try NativeChatMessageRecord(id: firstID, role: .user, content: "Same prompt", createdAtMilliseconds: 1)
            let second = try NativeChatMessageRecord(id: nextID, role: .user, content: "Same prompt", createdAtMilliseconds: 4,
                retrySourceMessageID: link)
            let failed = try NativeChatExecutionRecord(executionID: "failed", userMessageID: firstID,
                startedAtMilliseconds: 2, completedAtMilliseconds: 3, providerKind: "custom", providerID: "fixture",
                modelID: "fixture", status: .error, failureCode: .providerFailedWithoutOutput)
            let running = try NativeChatExecutionRecord(executionID: "retry", userMessageID: nextID,
                startedAtMilliseconds: 5, providerKind: "custom", providerID: "fixture", modelID: "fixture", status: .running)
            return try NativeChatThreadRecord(id: UUID(), revision: 1, title: "Fixture", titleIsUserDefined: true,
                createdAtMilliseconds: 0, updatedAtMilliseconds: 5, messages: [first, second], executions: [failed, running])
        }
        let manual = try fixture(link: nil)
        XCTAssertTrue(manual.replacedRetryPromptIDs.isEmpty)
        XCTAssertEqual(try NativeChatRequestHistoryProjector.history(from: manual, excludingPromptMessageID: nil,
            prompt: "Next").count, 2, "Typing the same text is a distinct Send")
        let retry = try fixture(link: firstID)
        XCTAssertEqual(retry.replacedRetryPromptIDs, [firstID])
        XCTAssertEqual(try NativeChatRequestHistoryProjector.history(from: retry, excludingPromptMessageID: nil,
            prompt: "Next").count, 1)
        XCTAssertTrue(try NativeChatRequestHistoryProjector.history(from: retry, excludingPromptMessageID: nextID,
            prompt: "Same prompt").isEmpty)
        XCTAssertThrowsError(try fixture(link: UUID()), "An unrelated source cannot suppress a turn")
        let restored = try JSONDecoder().decode(NativeChatThreadRecord.self, from: JSONEncoder().encode(retry))
        XCTAssertEqual(restored, retry)
        XCTAssertEqual(restored.replacedRetryPromptIDs, [firstID])
        let old = try JSONDecoder().decode(NativeChatThreadRecord.self, from: JSONEncoder().encode(manual))
        XCTAssertTrue(old.replacedRetryPromptIDs.isEmpty)
        XCTAssertFalse(String(decoding: try JSONEncoder().encode(manual), as: UTF8.self).contains("retrySourceMessageID"))
    }

    func testExactUnsentCodeCannotBypassAnyRecordedToolOutcome() throws {
        for tool in ["readFile", "runCommand", "createFile"] {
            for outcome in [nil, NativeChatToolOutcomeStatus.denied, .completed, .unknown] {
                let thread = try fixture(tool: tool, outcome: outcome, failureCode: .providerConnectionFailedBeforeRequest)
                XCTAssertNil(NativeChatRetrySafety.unsentPrompt(in: thread), "\(tool) \(String(describing: outcome))")
            }
        }
    }

    func testSideEffectsRequireReviewRegardlessOfDeliveryOrParentFailure() throws {
        for tool in ["createFile", "replaceFile", "editFile", "createDirectory", "movePath", "trashPath", "runCommand"] {
            for outcome in [nil, NativeChatToolOutcomeStatus.completed, .failed, .cancelled, .unknown] {
                let thread = try fixture(tool: tool, outcome: outcome)
                XCTAssertTrue(NativeChatRetrySafety.requiresReview(thread: thread, targetMessageID: thread.messages[0].id), "\(tool) \(String(describing: outcome))")
                XCTAssertFalse(NativeChatRetrySafety.requiresReview(thread: thread, targetMessageID: UUID()))
            }
        }
    }

    func testReadsAndProvenDenialsDoNotAddReview() throws {
        for tool in ["listDirectory", "readFile", "readFileRange", "searchFiles"] {
            let thread = try fixture(tool: tool, outcome: nil)
            XCTAssertFalse(NativeChatRetrySafety.requiresReview(thread: thread, targetMessageID: thread.messages[0].id))
        }
        let denied = try fixture(tool: "runCommand", outcome: .denied)
        XCTAssertFalse(NativeChatRetrySafety.requiresReview(thread: denied, targetMessageID: denied.messages[0].id))
    }

    func testKeyboardRetryDispatchesOnceInSameChatAndKeepsPreviousToolReceipt() async throws {
        let (library, workspace, pane, runtime, original) = try await setup()
        XCTAssertTrue(workspace.canRetryFocusedChat)
        workspace.retryFocusedChat()
        workspace.retryFocusedChat()
        try await eventually { await runtime.count == 1 && !pane.isRunning }
        await pane.drain().value
        XCTAssertEqual(pane.selectedThreadID, original.id)
        XCTAssertEqual(library.threads.map(\.id), [original.id])
        let saved = try XCTUnwrap(library.thread(id: original.id))
        XCTAssertEqual(saved.executions.first, original.executions.first)
        XCTAssertEqual(saved.executions.count, 2)
        XCTAssertEqual(saved.toolHistory?.records, original.toolHistory?.records)
        XCTAssertTrue(pane.transcriptItems.contains {
            if case .previousAttempts(_, let attempts) = $0 {
                return attempts.contains(where: { $0.tools.first?.record.id == original.toolHistory?.records.first?.id })
            }
            return false
        })
        let count = await runtime.count
        XCTAssertEqual(count, 1)
    }

    func testRetryRefusesDraftAndChangedSelectionWithoutDispatch() async throws {
        let (library, workspace, pane, runtime, original) = try await setup()
        defer { withExtendedLifetime(workspace) {} }
        pane.draft = "Different unsent question"
        pane.requestRetry()
        XCTAssertEqual(pane.draft, "Different unsent question")
        XCTAssertTrue(pane.errorMessage?.contains("are kept") == true)
        pane.draft = ""
        let other = try await library.createThread()
        pane.select(threadID: other.id)
        pane.requestRetry()
        XCTAssertFalse(pane.hasPendingBranchConfirmation)
        XCTAssertEqual(library.thread(id: original.id), original)
        XCTAssertEqual(pane.selectedThreadID, other.id)
        let count = await runtime.count
        XCTAssertEqual(count, 0)
    }

    func testLibraryRebindRetriesOnlyThroughCurrentLibrary() async throws {
        let (library, workspace, pane, runtime, original) = try await setup()
        defer { withExtendedLifetime(workspace) {} }
        let replacement = try await makeFolderLibrary(owner: library.ownerID, keeping: original,
            preservingRevision: true)
        pane.bind(library: replacement)
        try await eventually { pane.canRetryLastResponse }
        pane.requestRetry()
        try await eventually { await runtime.count == 1 && !pane.isRunning }
        await pane.drain().value
        XCTAssertEqual(replacement.threads.count, 1)
        XCTAssertEqual(replacement.thread(id: original.id)?.executions.count, 2)
        XCTAssertEqual(library.thread(id: original.id), original)
        let count = await runtime.count
        XCTAssertEqual(count, 1)
    }

    func testSourceRevisionChangeKeepsSameChatRetryAvailable() async throws {
        let (library, workspace, pane, runtime, original) = try await setup()
        defer { withExtendedLifetime(workspace) {} }
        _ = try await library.rename(threadID: original.id, expectedRevision: original.revision, title: "Changed")
        pane.requestRetry()
        try await eventually { await runtime.count == 1 && !pane.isRunning }
        await pane.drain().value
        XCTAssertEqual(library.threads.count, 1)
        XCTAssertEqual(pane.selectedThreadID, original.id)
        XCTAssertEqual(library.thread(id: original.id)?.title, "Changed")
        XCTAssertEqual(library.thread(id: original.id)?.executions.count, 2)
        let count = await runtime.count
        XCTAssertEqual(count, 1)
    }

    func test74WEmptyFailureWithUnreplayableFilesOrChangedRouteStaysInSameChatWithoutSending() async throws {
        for attachments in [false, true] {
            let owner = LocalProfileID()
            let user = try NativeChatMessageRecord(id: UUID(), role: .user, content: "Original question",
                createdAtMilliseconds: 1, composerAttachmentsIncluded: attachments)
            let failed = try NativeChatExecutionRecord(executionID: "empty-failure", userMessageID: user.id,
                startedAtMilliseconds: 2, completedAtMilliseconds: 3, providerKind: "custom", providerID: "fixture",
                modelID: "fixture", status: .error, failureCode: .providerFailedWithoutOutput)
            let source = try NativeChatThreadRecord(id: UUID(), revision: 1, title: "Empty failure", titleIsUserDefined: true,
                createdAtMilliseconds: 0, updatedAtMilliseconds: 3, messages: [user], executions: [failed])
            let library = try await makeFolderLibrary(owner: owner, keeping: source)
            let runtime = RetrySafetyRuntime()
            let route = attachments ? NativeLocalModelProvider.developerDefault
                : NativeLocalModelProvider(kind: .codex, providerId: "fixture", modelId: "fixture", baseUrl: "")
            let workspace = WorkspaceStore(makeChatRuntime: { runtime }, chatConfiguration: { NativeModelConfiguration(provider: route) })
            workspace.bindChatLibrary(library)
            workspace.selectChat(threadID: source.id)
            let id = try XCTUnwrap(workspace.layout.panes.first(where: { $0.kind == .chat })?.id)
            let pane = try XCTUnwrap(workspace.chatStore(for: id))
            try await eventually { pane.folderThreadIsHydrated }
            let original = try XCTUnwrap(library.thread(id: source.id))
            XCTAssertTrue(pane.canRetryLastResponse)
            workspace.retryFocusedChat()
            await pane.drain().value
            XCTAssertEqual(pane.selectedThreadID, source.id)
            XCTAssertEqual(library.threads.count, 1)
            XCTAssertEqual(library.thread(id: source.id), original)
            let calls = await runtime.count
            XCTAssertEqual(calls, 0)
            XCTAssertTrue(pane.errorMessage?.contains(attachments ? "attach the original files" : "local model") == true)
            _ = await workspace.finishNativeClose()?.value
        }
    }

    private func setup() async throws -> (NativeChatLibraryService, WorkspaceStore, NativeChatPaneStore, RetrySafetyRuntime, NativeChatThreadRecord) {
        let owner = LocalProfileID(), thread = try fixture(tool: "runCommand", outcome: nil)
        let service = try await makeFolderLibrary(owner: owner, keeping: thread)
        let runtime = RetrySafetyRuntime()
        let workspace = WorkspaceStore(makeChatRuntime: { runtime })
        workspace.bindChatLibrary(service)
        workspace.selectChat(threadID: thread.id)
        let id = try XCTUnwrap(workspace.layout.panes.first(where: { $0.kind == .chat })?.id)
        let pane = try XCTUnwrap(workspace.chatStore(for: id))
        try await eventually { pane.canRetryLastResponse }
        return (service, workspace, pane, runtime, try XCTUnwrap(service.thread(id: thread.id)))
    }

    private func makeFolderLibrary(owner: LocalProfileID, keeping thread: NativeChatThreadRecord,
        preservingRevision: Bool = false) async throws -> NativeChatLibraryService {
        let root = URL(fileURLWithPath: "/private/tmp/fusion-retry-safety-\(UUID())", isDirectory: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let disk = NativeChatFolderStore(rootURL: root, ownerID: owner)
        var metadata = NativeChatFolderMetadata(ownerID: owner, thread: thread)
        if preservingRevision {
            guard thread.revision > 1 else { throw NativeChatLibraryError.staleThread }
            metadata.revision -= 1 // Publishing the one fixture transaction advances it back to the source revision.
        }
        _ = try await disk.create(metadata: metadata,
            initialRecords: [.init(messages: thread.messages, executions: thread.executions,
                toolRecords: thread.toolHistory?.records ?? [], updatedAtMilliseconds: thread.updatedAtMilliseconds)])
        let service = NativeChatLibraryService(ownerID: owner, profile: ChatCleanupTestProfile(owner),
            storage: NativeChatFolderThreadStorage(rootURL: root, owner: owner))
        await service.load()
        try await service.hydrateFolderThread(thread.id)
        return service
    }

    private func fixture(tool: String, outcome status: NativeChatToolOutcomeStatus?,
                         failureCode: NativeChatExecutionFailureCode = .providerFailure) throws -> NativeChatThreadRecord {
        let user = try NativeChatMessageRecord(id: UUID(), role: .user, content: "Fix the sample and run tests", createdAtMilliseconds: 1)
        let execution = try NativeChatExecutionRecord(executionID: "prior-run", userMessageID: user.id, startedAtMilliseconds: 2,
            completedAtMilliseconds: 5, providerKind: "custom", providerID: "fixture", modelID: "fixture", status: .error, failureCode: failureCode)
        let outcome = try status.map { try NativeChatToolOutcome(status: $0, observedAtMilliseconds: 4, output: NativeChatToolOutput(observedUTF8: "fixture")) }
        let record = try NativeChatToolRecord(executionID: execution.executionID, callID: "prior-call", sequence: 1, toolName: tool,
            relativePath: ".", requestedAtMilliseconds: 3, outcome: outcome, delivery: .pending)
        return try NativeChatThreadRecord(id: UUID(), revision: 1, title: "Interrupted coding", titleIsUserDefined: true,
            createdAtMilliseconds: 0, updatedAtMilliseconds: 5, messages: [user], executions: [execution], toolHistory: NativeChatToolHistory(records: [record]))
    }

    private func eventually(_ condition: @MainActor () async -> Bool) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(3))
        while !(await condition()) {
            guard ContinuousClock.now < deadline else { throw RetrySafetyTimeout.expired }
            try await Task.sleep(for: .milliseconds(10))
        }
    }
}
private enum RetrySafetyTimeout: Error { case expired }
private actor RetrySafetyRuntime: LegacyPreparedTestRuntime {
    private(set) var count = 0
    nonisolated func events(for request: NativeRuntimeGenerateRequest) -> AsyncThrowingStream<NativeRuntimeEvent, Error> {
        AsyncThrowingStream { continuation in
            Task {
                await self.started()
                continuation.yield(.completed(text: "Fixture retry", finishReason: "stop", usage: nil))
                continuation.finish()
            }
        }
    }
    private func started() { count += 1 }
    func cancel(requestID: String) async { }
}
