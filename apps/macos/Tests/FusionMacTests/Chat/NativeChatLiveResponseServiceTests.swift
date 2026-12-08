import Foundation
import FusionCore
@testable import FusionMac
import XCTest

@MainActor
final class NativeChatLiveResponseServiceTests: XCTestCase {
    func test74WCapturedFailureDetailsSurviveRepeatedTerminalPreparationAndFolderReload() async throws {
        let original = try NativeChatFailureDiagnostic(category: .serverUnavailable, httpStatus: 503, errorBodyType: .json)
        // End the original writer's lifetime before opening another session lock.
        func seed() async throws -> (URL, LocalProfileID, UUID) {
            let fixture = try await startedFixture(requestID: "safe-failure-details")
            let first = try fixture.service.prepareTerminalExecution(owner: fixture.owner, status: .error,
                failureCode: .providerFailure, failureDiagnostic: original)
            let repeated = try fixture.service.prepareTerminalExecution(owner: fixture.owner, status: .error,
                failureCode: .providerFailure, failureDiagnostic: .init(category: .authentication, httpStatus: 401))
            let ended = try await first.value
            let replayed = try await repeated.value
            XCTAssertEqual(ended.executions.last?.failureDiagnostic, original)
            XCTAssertEqual(replayed.executions.last?.failureDiagnostic, original)
            fixture.service.releaseRun(fixture.owner)
            return (fixture.root, fixture.ownerID, fixture.threadID)
        }
        let (root, ownerID, threadID) = try await seed()
        let reopened = NativeChatLibraryService(ownerID: ownerID, profile: ChatCleanupTestProfile(ownerID),
            storage: NativeChatFolderThreadStorage(rootURL: root, owner: ownerID))
        await reopened.load()
        XCTAssertTrue(reopened.isReady, String(describing: reopened.state))
        try await reopened.hydrateFolderThread(threadID)
        let saved = try XCTUnwrap(reopened.thread(id: threadID)?.executions.last)
        XCTAssertEqual(saved.failureDiagnostic, original)
        XCTAssertEqual(ChatTerminalExecutionPresentation(execution: saved, isRetryEligible: true)?.failureDetails,
            "Server unavailable. HTTP 503. Error body type: JSON.")
    }

    func testToolHistoryPersistsDistinctOutcomeDeliveryAndIdempotentReplay() async throws {
        let fixture = try await startedFixture(requestID: "tool-history")
        let intent = try await fixture.service.beginToolCall(owner: fixture.owner, callID: "call:one",
            toolName: "runCommand", relativePath: ".")
        XCTAssertNil(intent.outcome)
        let first = try await fixture.readback()
        let duplicate = try await fixture.service.beginToolCall(owner: fixture.owner, callID: "call:one",
            toolName: "runCommand", relativePath: ".")
        XCTAssertEqual(duplicate, intent)
        let afterReplay = try await fixture.readback()
        XCTAssertEqual(afterReplay.metadata.revision, first.metadata.revision)
        let outcome = try NativeChatToolOutcome(status: .failed, observedAtMilliseconds: 1_000, exitCode: 0,
            output: NativeChatToolOutput(observedUTF8: "fixture output", sourceTruncated: true), detail: "timedOut")
        _ = try await fixture.service.recordToolOutcome(owner: fixture.owner, callID: "call:one", outcome: outcome)
        let delivered = try await fixture.service.resolveToolDelivery(owner: fixture.owner, callID: "call:one", delivery: .uncertain)
        XCTAssertEqual(delivered.outcome, outcome)
        XCTAssertEqual(delivered.delivery, .uncertain)
        let completed = try await fixture.service.completeExecution(text: "fixture answer", finishReason: "stop", usage: nil,
            owner: fixture.owner)
        XCTAssertEqual(completed.toolHistory?.records, [delivered])
        let durable = try await fixture.readback()
        XCTAssertEqual(try fixture.rawTransactions().flatMap(\.toolRecords), [intent,
            try intent.recording(outcome: outcome), delivered])
        XCTAssertEqual(durable.page.records.flatMap(\.toolRecords), [delivered],
            "The current folder page projects only the newest tool upsert")
        do {
            _ = try await fixture.service.recordToolOutcome(owner: fixture.owner, callID: "call:one", outcome: outcome)
            XCTFail("Terminal execution accepted a late tool result")
        } catch { }
        fixture.service.releaseRun(fixture.owner)
    }

    func testPendingToolAndPartialResponseRecoverAsUnknownAfterFreshFolderLoad() async throws {
        let root = URL(fileURLWithPath: "/private/tmp/fusion-response-restart-\(UUID())", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let profile = LocalProfileID()
        let (threadID, intent) = try await seedInterruptedTool(root: root, profile: profile)
        let restarted = NativeChatLibraryService(ownerID: profile, profile: ChatCleanupTestProfile(profile),
            storage: NativeChatFolderThreadStorage(rootURL: root, owner: profile))
        await restarted.load()
        try await restarted.hydrateFolderThread(threadID)
        let durable = try XCTUnwrap(restarted.thread(id: threadID))
        XCTAssertEqual(durable.executions.last?.status, .interrupted)
        XCTAssertEqual(durable.responseStates.last?.content, "partial before restart")
        let tool = try XCTUnwrap(durable.toolHistory?.records.last)
        XCTAssertEqual(tool.callID, intent.callID)
        XCTAssertEqual(tool.delivery, .uncertain)
        XCTAssertEqual(tool.outcome?.status, .unknown)
        let readback = try await NativeChatFolderStore(rootURL: root, ownerID: profile).snapshot(threadID: threadID)
        XCTAssertEqual(readback.page.records.first { !$0.responseStates.isEmpty }?.responseStates.last?.content,
            "partial before restart")
    }

    func testToolHistoryWaitsForResponseCheckpointAndRejectsConflictingIdentity() async throws {
        let fixture = try await startedFixture(requestID: "tool-checkpoint")
        _ = try fixture.service.admitResponseDelta("before tool", owner: fixture.owner)
        _ = try await fixture.service.beginToolCall(owner: fixture.owner, callID: "call", toolName: "runCommand")
        do {
            _ = try await fixture.service.beginToolCall(owner: fixture.owner, callID: "call", toolName: "writeFile")
            XCTFail("Conflicting identity was accepted")
        } catch { }
        let stopped = try await fixture.service.terminalizeExecution(owner: fixture.owner, status: .cancelled)
        XCTAssertEqual(stopped.responseStates.first?.content, "before tool")
        XCTAssertEqual(stopped.toolHistory?.records.count, 1)
        XCTAssertNil(stopped.toolHistory?.records.first?.outcome)
        fixture.service.releaseRun(fixture.owner)
    }

    func testFirstDeltaCheckpointsPromptlyAndLaterDeltasCoalesceIntoNewestSnapshot() async throws {
        let fixture = try await startedFixture(requestID: "coalesced-response")
        XCTAssertTrue(fixture.service.supportsResponseCheckpoints)
        XCTAssertEqual(try fixture.service.admitResponseDelta("First", owner: fixture.owner),
            NativeChatResponseDeltaAdmission(content: "First", isTruncated: false))
        var durable = try await waitForSnapshot(fixture) { fixture.responseState(in: $0)?.content == "First" }
        XCTAssertEqual(fixture.responseState(in: durable)?.sequence, 1)
        XCTAssertEqual(try fixture.rawReceiptCount(kind: .checkpointResponse), 1)
        XCTAssertEqual(try fixture.service.admitResponseDelta(" response", owner: fixture.owner).content, "First response")
        let third = try fixture.service.admitResponseDelta(" tail", owner: fixture.owner)
        XCTAssertEqual(third.content, "First response tail")
        XCTAssertFalse(third.isTruncated)
        durable = try await waitForSnapshot(fixture) { fixture.responseState(in: $0)?.content == third.content }
        XCTAssertEqual(fixture.responseState(in: durable)?.sequence, 3)
        XCTAssertEqual(try fixture.rawReceiptCount(kind: .checkpointResponse), 2)
        _ = try await fixture.service.terminalizeExecution(owner: fixture.owner, status: .cancelled)
        fixture.service.releaseRun(fixture.owner)
    }

    func testFreezeThenStopPersistsNewestVisibleTailAndRejectsLateDelta() async throws {
        let fixture = try await startedFixture(requestID: "stopped-response")
        _ = try fixture.service.admitResponseDelta("durable", owner: fixture.owner)
        _ = try await waitForSnapshot(fixture) { fixture.responseState(in: $0)?.content == "durable" }
        XCTAssertEqual(try fixture.service.admitResponseDelta(" visible tail", owner: fixture.owner).content,
            "durable visible tail")
        fixture.service.freezeResponse(owner: fixture.owner)
        fixture.service.freezeResponse(owner: fixture.owner)
        await assertDeltaRejected(service: fixture.service, owner: fixture.owner)
        let stopped = try await fixture.service.terminalizeExecution(owner: fixture.owner, status: .cancelled)
        XCTAssertEqual(stopped.responseStates.first?.sequence, 2)
        XCTAssertEqual(stopped.responseStates.first?.content, "durable visible tail")
        XCTAssertEqual(stopped.executions.last?.status, .cancelled)
        let durable = try await fixture.readback()
        XCTAssertEqual(fixture.responseState(in: durable)?.content, "durable visible tail")
        XCTAssertEqual(fixture.receiptCount(in: durable, kind: .terminalExecution), 1)
        fixture.service.releaseRun(fixture.owner)
    }

    func testCompletionUsesExactVisibleContentRemovesSnapshotAndClosesAdmission() async throws {
        let fixture = try await startedFixture(requestID: "completed-response")
        _ = try fixture.service.admitResponseDelta("exact", owner: fixture.owner)
        _ = try await waitForSnapshot(fixture) { fixture.responseState(in: $0)?.content == "exact" }
        let final = try fixture.service.admitResponseDelta(" answer", owner: fixture.owner)
        let completed = try await fixture.service.completeExecution(text: final.content, finishReason: "stop", usage: nil,
            owner: fixture.owner)
        XCTAssertEqual(completed.executions.last?.status, .complete)
        XCTAssertEqual(completed.messages.filter { $0.role == .assistant }.map(\.content), ["exact answer"])
        XCTAssertTrue(completed.responseStates.isEmpty)
        await assertDeltaRejected(service: fixture.service, owner: fixture.owner)
        let durable = try await fixture.readback()
        XCTAssertEqual(durable.page.records.flatMap(\.messages).filter { $0.role == .assistant }.map(\.content),
            ["exact answer"])
        XCTAssertEqual(fixture.receiptCount(in: durable, kind: .completeExecution), 1)
        fixture.service.releaseRun(fixture.owner)
    }

    func testWrongOwnerAndLogSyncedCheckpointFaultRequireSingleRecovery() async throws {
        let fault = LiveResponseFolderFault()
        let fixture = try await startedFixture(requestID: "faulted-response", fault: fault)
        let wrongOwner = NativeChatRunOwner(paneID: liveResponseUUID(90), threadID: fixture.threadID,
            selectionGeneration: fixture.owner.selectionGeneration + 1, requestID: fixture.owner.requestID)
        await assertDeltaRejected(service: fixture.service, owner: wrongOwner)
        fault.enable()
        XCTAssertEqual(try fixture.service.admitResponseDelta("must be recovered", owner: fixture.owner).content,
            "must be recovered")
        try await waitUntil { fixture.service.isWriteRecoveryRequired }
        let log = fixture.logURL
        XCTAssertEqual(try Data(contentsOf: log).last, 10,
            "A log-synced fault must retain a complete transaction")
        await assertDeltaRejected(service: fixture.service, owner: fixture.owner)
        fault.disable()
        let recoveredPending = await fixture.service.recoverPendingWrites()
        XCTAssertTrue(recoveredPending)
        let recovered = try await fixture.readback()
        XCTAssertEqual(fixture.responseState(in: recovered)?.content, "must be recovered")
        XCTAssertEqual(try fixture.rawReceiptCount(kind: .checkpointResponse), 1)
        let stopped = try await fixture.service.terminalizeExecution(owner: fixture.owner, status: .cancelled)
        XCTAssertEqual(stopped.responseStates.first?.content, "must be recovered")
        let afterStop = try await fixture.readback()
        XCTAssertEqual(fixture.responseState(in: afterStop)?.content, "must be recovered")
        XCTAssertEqual(try fixture.rawReceiptCount(kind: .terminalExecution), 1)
        fixture.service.releaseRun(fixture.owner)
    }

    func testDeleteConfirmationAcceptsTwoOwnedCheckpointsWhileOpen() async throws {
        let fixture = try await startedFixture(requestID: "delete-response")
        let confirmation = try XCTUnwrap(fixture.service.makeDeleteConfirmation(threadID: fixture.threadID))
        _ = try fixture.service.admitResponseDelta("one", owner: fixture.owner)
        _ = try await waitForSnapshot(fixture) { fixture.responseState(in: $0)?.content == "one" }
        _ = try fixture.service.admitResponseDelta(" two", owner: fixture.owner)
        let checkpointed = try await waitForSnapshot(fixture) { fixture.responseState(in: $0)?.content == "one two" }
        XCTAssertEqual(fixture.responseState(in: checkpointed)?.sequence, 2)
        XCTAssertEqual(try fixture.rawReceiptCount(kind: .checkpointResponse), 2)
        try await fixture.service.delete(confirmation)
        XCTAssertNil(fixture.service.thread(id: fixture.threadID))
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.logURL.path))
    }

    func testQueuedCompletionAfterStopCannotPublishAssistant() async throws {
        let fixture = try await startedFixture(requestID: "queued-stop")
        let visible = try fixture.service.admitResponseDelta("frozen partial", owner: fixture.owner)
        let stop = try fixture.service.prepareTerminalExecution(owner: fixture.owner, status: .cancelled)
        let completion = Task { @MainActor in
            try await fixture.service.completeExecution(text: visible.content, finishReason: "stop", usage: nil,
                owner: fixture.owner)
        }
        do {
            _ = try await completion.value
            XCTFail("Completion admitted after Stop froze the run")
        } catch { }
        let stopped = try await stop.value
        XCTAssertEqual(stopped.executions.last?.status, .cancelled)
        XCTAssertEqual(stopped.responseStates.first?.content, "frozen partial")
        XCTAssertTrue(stopped.messages.filter { $0.role == .assistant }.isEmpty)
        let durable = try await fixture.readback()
        XCTAssertTrue(durable.page.records.flatMap(\.messages).allSatisfy { $0.role != .assistant })
        fixture.service.releaseRun(fixture.owner)
    }

    private func startedFixture(requestID: String, fault: LiveResponseFolderFault? = nil,
        now: @escaping @Sendable () -> Date = { Date(timeIntervalSince1970: 1) }) async throws -> LiveResponseServiceFixture {
        let root = URL(fileURLWithPath: "/private/tmp/fusion-live-response-service-\(UUID())", isDirectory: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let ownerID = LocalProfileID()
        let storage = NativeChatFolderThreadStorage(rootURL: root, owner: ownerID,
            appendCheckpoint: { phase, transaction in try fault?.check(phase: phase, transaction: transaction) })
        let service = NativeChatLibraryService(ownerID: ownerID, profile: ChatCleanupTestProfile(ownerID),
            storage: storage, now: now, uuid: { UUID() })
        await service.load()
        let thread = try await service.createThread()
        let owner = NativeChatRunOwner(paneID: liveResponseUUID(1), threadID: thread.id,
            selectionGeneration: 1, requestID: requestID)
        try service.reserveRun(owner)
        _ = try await service.beginExecution(prompt: "Question", userMessageID: liveResponseUUID(2),
            assistantMessageID: liveResponseUUID(3),
            provider: NativeLocalModelProvider(kind: .codex, providerId: "subscription", modelId: "gpt-test", baseUrl: ""),
            owner: owner)
        return .init(root: root, ownerID: ownerID, service: service, threadID: thread.id, owner: owner)
    }

    private func seedInterruptedTool(root: URL, profile: LocalProfileID) async throws -> (UUID, NativeChatToolRecord) {
        let service = NativeChatLibraryService(ownerID: profile, profile: ChatCleanupTestProfile(profile),
            storage: NativeChatFolderThreadStorage(rootURL: root, owner: profile))
        await service.load()
        let thread = try await service.createThread()
        let owner = NativeChatRunOwner(paneID: UUID(), threadID: thread.id,
            selectionGeneration: 1, requestID: "interrupted-tool")
        try service.reserveRun(owner)
        _ = try await service.beginExecution(prompt: "Question", userMessageID: UUID(), assistantMessageID: UUID(),
            provider: .developerDefault, owner: owner)
        _ = try service.admitResponseDelta("partial before restart", owner: owner)
        let deadline = ContinuousClock.now.advanced(by: .seconds(3))
        while service.thread(id: thread.id)?.responseStates.last?.content != "partial before restart" {
            guard ContinuousClock.now < deadline else { throw NativeRuntimeError.timedOut }
            try await Task.sleep(for: .milliseconds(5))
        }
        let intent = try await service.beginToolCall(owner: owner, callID: "call", toolName: "runCommand")
        return (thread.id, intent)
    }

    private func waitForSnapshot(_ fixture: LiveResponseServiceFixture, timeout: Duration = .seconds(3),
        condition: (NativeChatFolderSnapshot) -> Bool) async throws -> NativeChatFolderSnapshot {
        let deadline = ContinuousClock.now.advanced(by: timeout)
        while true {
            let snapshot = try await fixture.readback()
            if condition(snapshot) { return snapshot }
            guard ContinuousClock.now < deadline else { throw NativeRuntimeError.timedOut }
            try await Task.sleep(for: .milliseconds(5))
        }
    }

    private func waitUntil(timeout: Duration = .seconds(3), condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now.advanced(by: timeout)
        while !condition() {
            guard ContinuousClock.now < deadline else { throw NativeRuntimeError.timedOut }
            try await Task.sleep(for: .milliseconds(5))
        }
    }

    private func assertDeltaRejected(service: NativeChatLibraryService, owner: NativeChatRunOwner,
        file: StaticString = #filePath, line: UInt = #line) async {
        do {
            _ = try service.admitResponseDelta("late", owner: owner)
            XCTFail("Expected response delta rejection", file: file, line: line)
        } catch let error as NativeChatLibraryServiceError {
            XCTAssertTrue(error == .staleSelection || error == .blockedBeforeAdmission,
                "Unexpected response delta rejection: \(error)", file: file, line: line)
        } catch {
            XCTFail("Unexpected response delta rejection: \(error)", file: file, line: line)
        }
    }

    private func liveResponseUUID(_ byte: UInt8) -> UUID {
        UUID(uuid: (0xD0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, byte))
    }
}

private struct LiveResponseServiceFixture {
    let root: URL
    let ownerID: LocalProfileID
    let service: NativeChatLibraryService
    let threadID: UUID
    let owner: NativeChatRunOwner

    var logURL: URL {
        root.appendingPathComponent("chats-v2", isDirectory: true)
            .appendingPathComponent(threadID.uuidString, isDirectory: true)
            .appendingPathComponent("messages.jsonl")
    }

    func readback() async throws -> NativeChatFolderSnapshot {
        try await NativeChatFolderStore(rootURL: root, ownerID: ownerID).snapshot(threadID: threadID)
    }
    func responseState(in snapshot: NativeChatFolderSnapshot) -> NativeChatResponseState? {
        snapshot.page.records.lazy.flatMap(\.responseStates).first { $0.executionID == owner.requestID }
    }
    func receiptCount(in snapshot: NativeChatFolderSnapshot, kind: NativeChatMutationKind) -> Int {
        snapshot.page.records.filter { $0.runReceipt?.kind == kind }.count
    }

    func rawReceiptCount(kind: NativeChatMutationKind) throws -> Int {
        try rawTransactions().filter { $0.runReceipt?.kind == kind }.count
    }

    func rawTransactions() throws -> [NativeChatFolderTransaction] {
        try Data(contentsOf: logURL).split(separator: 10).map { line in
            let envelope = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(line)) as? [String: Any])
            let transaction = try XCTUnwrap(envelope["transaction"] as? [String: Any])
            return try JSONDecoder().decode(NativeChatFolderTransaction.self,
                from: JSONSerialization.data(withJSONObject: transaction))
        }
    }
}

private final class LiveResponseFolderFault: @unchecked Sendable {
    private let lock = NSLock()
    private var enabled = false
    func enable() { lock.withLock { enabled = true } }
    func disable() { lock.withLock { enabled = false } }
    func check(phase: NativeChatFolderStore.Phase, transaction: NativeChatFolderTransaction) throws {
        if phase == .logSynced, transaction.runReceipt?.kind == .checkpointResponse,
           lock.withLock({ enabled }) { throw NativeChatLibraryError.unavailable }
    }
}
