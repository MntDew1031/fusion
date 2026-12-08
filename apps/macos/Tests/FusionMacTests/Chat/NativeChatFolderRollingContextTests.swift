import CryptoKit
import Foundation
import FusionCore
import XCTest
@testable import FusionMac

final class NativeChatFolderRollingContextTests: XCTestCase {
    private struct Fixture {
        let root: URL
        let owner = LocalProfileID()
        init() throws {
            root = URL(fileURLWithPath: "/private/tmp/fusion-folder-context-\(UUID().uuidString)")
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false,
                attributes: [.posixPermissions: 0o700])
        }
        func store(checkpoint: @escaping @Sendable (NativeChatFolderStore.Phase) throws -> Void = { _ in }) -> NativeChatFolderStore {
            .init(rootURL: root, ownerID: owner, checkpoint: checkpoint)
        }
        func metadata() -> NativeChatFolderMetadata { .init(ownerID: owner, createdAtMilliseconds: 1_000) }
        func chat(_ id: UUID) -> URL { root.appendingPathComponent("chats-v2/\(id.uuidString)") }
        func quarantined(_ id: UUID) throws -> [Data] {
            try FileManager.default.contentsOfDirectory(at: chat(id), includingPropertiesForKeys: nil)
                .filter { $0.lastPathComponent.hasPrefix(".meta-context-corrupt-") }
                .map { try Data(contentsOf: $0) }
        }
        func cleanup() { try? FileManager.default.removeItem(at: root) }
    }
    private enum Injected: Error { case stop }
    private func message(_ text: String) throws -> NativeChatMessageRecord {
        try .init(id: UUID(), role: .user, content: text, createdAtMilliseconds: 2_000)
    }
    private func record(_ messages: [NativeChatMessageRecord]) -> NativeChatFolderTransaction {
        .init(messages: messages, updatedAtMilliseconds: 2_000)
    }
    private func capture(_ store: NativeChatFolderStore, _ head: NativeChatFolderMetadata,
                         count: Int = 1, bytes: Int = 16_384) async throws -> NativeChatFolderContextCapture {
        try await store.captureContext(threadID: head.id, expectedRevision: head.revision,
            maximumMessages: count, maximumUTF8Bytes: bytes)
    }

    func testForwardCoverageSplitsTransactionsAndSkipsInterleavedToolAndResponseRecords() async throws {
        let fixture = try Fixture(); defer { fixture.cleanup() }
        let messages = try (0..<6).map { try message("message \($0)") }
        let execution = try NativeChatExecutionRecord(executionID: UUID().uuidString,
            userMessageID: messages[0].id, startedAtMilliseconds: 2_000,
            providerKind: "fixture", providerID: "fixture", modelID: "fixture", status: .running)
        let tool = try NativeChatToolRecord(executionID: execution.executionID, callID: "call", sequence: 1,
            toolName: "readFile", relativePath: "fixture.txt", requestedAtMilliseconds: 2_000)
        let response = try NativeChatResponseState(executionID: execution.executionID,
            sequence: 0, content: "", isTruncated: false)
        let records: [NativeChatFolderTransaction] = [
            .init(messages: Array(messages[0..<2]), executions: [execution], updatedAtMilliseconds: 2_000),
            .init(responseStates: [response], updatedAtMilliseconds: 2_000),
            .init(toolRecords: [tool], updatedAtMilliseconds: 2_000),
            record(Array(messages[2..<4])), .init(updatedAtMilliseconds: 2_000),
            record(Array(messages[4..<6]))
        ]
        let original = fixture.store()
        let head = try await original.create(metadata: fixture.metadata(), initialRecords: records).metadata
        var covered: [UUID] = []
        for index in messages.indices {
            let store = fixture.store() // Exercise only the durable cursor, never an in-memory index.
            let captured = try await capture(store, head)
            XCTAssertEqual(captured.messages, [messages[index]])
            XCTAssertEqual(captured.uncoveredMessageCount, messages.count - index)
            XCTAssertEqual(captured.remainingMessageCount, messages.count - index - 1)
            XCTAssertEqual(captured.endCursor.messageCount, index + 1)
            let saved = try await store.commitContext(capture: captured, summary: "Summary \(index)", createdAtMilliseconds: 3_000)
            XCTAssertEqual(saved.throughMessageID, messages[index].id)
            XCTAssertEqual(saved.throughMessageCreatedAtMilliseconds, 2_000)
            covered.append(contentsOf: captured.messages.map(\.id))
        }
        XCTAssertEqual(covered, messages.map(\.id))
        let final = try await capture(fixture.store(), head)
        XCTAssertTrue(final.messages.isEmpty)
        XCTAssertFalse(final.hasMore)
        XCTAssertEqual(final.uncoveredMessageCount, 0)
        let unchanged = try await original.page(threadID: head.id)
        XCTAssertTrue(unchanged.records.flatMap(\.toolRecords).contains(tool))
    }

    func testByteBudgetNeverTruncatesAndDoesNotReadCoveredPrefix() async throws {
        let fixture = try Fixture(); defer { fixture.cleanup() }
        let store = fixture.store()
        let messages = try [message("old"), message("boundary"), message("éé"), message("tail")]
        let head = try await store.create(metadata: fixture.metadata(), initialRecords: messages.map { record([$0]) }).metadata
        let first = try await capture(store, head, count: 2)
        _ = try await store.commitContext(capture: first, summary: "First two", createdAtMilliseconds: 3_000)
        // An unreadable old row proves the next bounded read does not decode the covered prefix.
        let handle = try FileHandle(forWritingTo: fixture.chat(head.id).appendingPathComponent("messages.jsonl"))
        try handle.write(contentsOf: Data([0x21])); try handle.close()
        let reopened = fixture.store()
        let next = try await capture(reopened, head, count: 10, bytes: 4)
        XCTAssertEqual(next.messages, [messages[2]])
        XCTAssertEqual(next.remainingMessageCount, 1)
        do {
            _ = try await capture(reopened, head, count: 10, bytes: 3)
            XCTFail("Oversized whole message was truncated")
        } catch { XCTAssertEqual(error as? NativeChatContextPlanningError, .contextTooLarge) }
        _ = try await reopened.commitContext(capture: next, summary: "First three", createdAtMilliseconds: 3_001)
        let tail = try await capture(fixture.store(), head)
        XCTAssertEqual(tail.messages, [messages[3]])
    }

    func testColdCaptureKeepsInterruptedAnswerAndToolEvidenceAcrossABoundary() async throws {
        let fixture = try Fixture(); defer { fixture.cleanup() }
        let cancelledPrompt = try message("Cancelled prompt")
        let toolPrompt = try message("Tool prompt")
        let answer = try NativeChatMessageRecord(id: UUID(), role: .assistant, content: "Recorded answer",
            createdAtMilliseconds: 2_000)
        let cancelled = try NativeChatExecutionRecord(executionID: UUID().uuidString,
            userMessageID: cancelledPrompt.id, startedAtMilliseconds: 2_000, completedAtMilliseconds: 2_000,
            providerKind: "fixture", providerID: "fixture", modelID: "fixture", status: .cancelled)
        let complete = try NativeChatExecutionRecord(executionID: UUID().uuidString,
            userMessageID: toolPrompt.id, assistantMessageID: answer.id, startedAtMilliseconds: 2_000,
            completedAtMilliseconds: 2_000, providerKind: "fixture", providerID: "fixture", modelID: "fixture",
            status: .complete)
        let metadata = fixture.metadata()
        let receipt = try NativeChatMutationReceipt(mutationID: NativeChatMutationID(sequence: 3),
            kind: .terminalExecution, threadID: metadata.id, resultingThreadRevision: 3, messageID: nil,
            executionID: cancelled.executionID, payloadDigest: Data(repeating: 7, count: 32),
            committedGeneration: 3, digestSchemaVersion: .currentV4)
        let partial = try NativeChatResponseState(executionID: cancelled.executionID, sequence: 1,
            content: "Cold partial fixture", isTruncated: false, lastMutationReceipt: receipt)
        let tool = try NativeChatToolRecord(executionID: complete.executionID, callID: "fixture", sequence: 1,
            toolName: "readFile", relativePath: "bounded-fixture.txt", requestedAtMilliseconds: 2_000)
        let records: [NativeChatFolderTransaction] = [
            .init(messages: [cancelledPrompt], executions: [cancelled], updatedAtMilliseconds: 2_000),
            .init(responseStates: [partial], updatedAtMilliseconds: 2_000),
            record([toolPrompt]), .init(executions: [complete], toolRecords: [tool], updatedAtMilliseconds: 2_000),
            record([answer])
        ]
        let head = try await fixture.store().create(metadata: metadata, initialRecords: records).metadata
        let cold = try await capture(fixture.store(), head, count: 2)
        XCTAssertEqual(cold.messages.map(\.id), [cancelledPrompt.id, toolPrompt.id])
        let history = try NativeChatRequestHistoryProjector.history(from: cold.contextThread,
            excludingPromptMessageID: nil, prompt: "Fixture", requireComplete: true,
            includingMessageIDs: Set(cold.messages.map(\.id)))
        XCTAssertEqual(history.map(\.role), [.user, .assistant, .user])
        guard history.count == 3 else { return }
        XCTAssertTrue(history[1].content.contains("Cold partial fixture"))
        XCTAssertTrue(history[2].content.contains("bounded-fixture.txt"))
        XCTAssertFalse(history.contains { $0.content.contains("Recorded answer") })

        let maximumPrompt = try NativeChatMessageRecord(id: cancelledPrompt.id, role: .user,
            content: String(repeating: "x", count: NativeChatLibraryLimits.maximumUserMessageBytes),
            createdAtMilliseconds: 2_000)
        let maximumThread = try NativeChatFolderThreadStorage.project(head, [
            .init(messages: [maximumPrompt], executions: [cancelled], responseStates: [partial],
                  updatedAtMilliseconds: 2_000)
        ])
        let unit = try NativeChatRequestHistoryProjector.scalarSource(from: maximumThread, messageID: maximumPrompt.id)
        XCTAssertEqual(unit.count, 2)
        XCTAssertTrue(unit.first?.content == maximumPrompt.content)
        XCTAssertTrue(unit.last?.content.contains("Cold partial fixture") == true)
    }

    func testCommitCASRejectsAdvancedThreadAndConcurrentSummary() async throws {
        let fixture = try Fixture(); defer { fixture.cleanup() }
        let store = fixture.store()
        let head = try await store.create(metadata: fixture.metadata(), initialRecords: [record([message("first")])]).metadata
        let stale = try await capture(store, head)
        let newer = try await store.append(threadID: head.id, transaction: record([message("second")]),
            expectedRevision: head.revision).metadata
        do {
            _ = try await store.commitContext(capture: stale, summary: "Stale", createdAtMilliseconds: 3_000)
            XCTFail("Advanced thread accepted stale summary")
        } catch { XCTAssertEqual(error as? NativeChatLibraryError, .staleThread) }
        let current = try await capture(store, newer)
        let saved = try await store.commitContext(capture: current, summary: "Current", createdAtMilliseconds: 3_000)
        do {
            _ = try await fixture.store().commitContext(capture: current, summary: "Racing", createdAtMilliseconds: 3_000)
            XCTFail("Concurrent summary overwrote the winner")
        } catch { XCTAssertEqual(error as? NativeChatLibraryError, .staleThread) }
        let restored = try await fixture.store().rollingCheckpoint(threadID: head.id)
        XCTAssertEqual(restored, saved)
        let wrongOwner = NativeChatFolderStore(rootURL: fixture.root, ownerID: LocalProfileID())
        do {
            _ = try await wrongOwner.commitContext(capture: current, summary: "Wrong owner", createdAtMilliseconds: 3_000)
            XCTFail("Wrong owner accepted")
        } catch { XCTAssertEqual(error as? NativeChatLibraryError, .wrongOwner) }
    }

    func testCancellationAndCrashDoNotCreateCoverageGaps() async throws {
        let fixture = try Fixture(); defer { fixture.cleanup() }
        let store = fixture.store()
        let messages = try [message("one"), message("two")]
        let head = try await store.create(metadata: fixture.metadata(), initialRecords: [record(messages)]).metadata
        let captured = try await capture(store, head)
        let cancelled = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await store.commitContext(capture: captured, summary: "Cancelled", createdAtMilliseconds: 3_000)
        }
        do { _ = try await cancelled.value; XCTFail("Cancellation committed") }
        catch { XCTAssertTrue(error is CancellationError) }
        let absent = try await fixture.store().rollingCheckpoint(threadID: head.id)
        XCTAssertNil(absent)
        let crashing = fixture.store { if $0 == .contextPublished { throw Injected.stop } }
        do {
            _ = try await crashing.commitContext(capture: captured, summary: "Durable", createdAtMilliseconds: 3_000)
            XCTFail("Crash injection did not run")
        } catch { XCTAssertTrue(error is Injected) }
        let next = try await capture(fixture.store(), head)
        XCTAssertEqual(next.priorCheckpoint?.summary, "Durable")
        XCTAssertEqual(next.messages, [messages[1]])
        XCTAssertEqual(next.startCursor.messageIndex, 1)
    }

    func testBranchStartsUncoveredAndDeletionRemovesCheckpoint() async throws {
        let fixture = try Fixture(); defer { fixture.cleanup() }
        let store = fixture.store()
        let messages = try [message("first"), message("target")]
        let head = try await store.create(metadata: fixture.metadata(), initialRecords: [record(messages)]).metadata
        let captured = try await capture(store, head)
        _ = try await store.commitContext(capture: captured, summary: "Parent only", createdAtMilliseconds: 3_000)
        let branchMetadata = NativeChatFolderMetadata(ownerID: fixture.owner, createdAtMilliseconds: 2_000)
        let branch = try await store.clonePrefix(sourceThreadID: head.id, target: messages[1],
            expectedSourceRevision: head.revision, metadata: branchMetadata, submitted: message("edited")).metadata
        let branchCapture = try await capture(store, branch, count: 10)
        XCTAssertNil(branchCapture.priorCheckpoint)
        XCTAssertEqual(branchCapture.messages.map(\.content), ["first", "edited"])
        XCTAssertEqual(branchCapture.uncoveredMessageCount, 2)
        try await store.delete(threadID: head.id, expectedRevision: head.revision)
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.chat(head.id).path))
        do {
            _ = try await store.commitContext(capture: captured, summary: "Deleted", createdAtMilliseconds: 3_000)
            XCTFail("Deleted chat accepted summary")
        } catch { XCTAssertEqual(error as? NativeChatLibraryError, .threadNotFound) }
    }
    func testLegacyCheckpointWritesPreserveRollingStateAndReplacementLogRejectsCapture() async throws {
        let fixture = try Fixture(); defer { fixture.cleanup() }
        let store = fixture.store()
        let message = try message("one")
        let head = try await store.create(metadata: fixture.metadata(), initialRecords: [record([message])]).metadata
        let capture = try await capture(store, head)
        let log = fixture.chat(head.id).appendingPathComponent("messages.jsonl")
        let original = try Data(contentsOf: log)
        let replacement = fixture.chat(head.id).appendingPathComponent("replacement")
        try original.write(to: replacement)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: replacement.path)
        try FileManager.default.removeItem(at: log)
        try FileManager.default.moveItem(at: replacement, to: log)
        do {
            _ = try await store.commitContext(capture: capture, summary: "Old inode", createdAtMilliseconds: 3_000)
            XCTFail("Replacement log accepted the original capture")
        } catch { XCTAssertEqual(error as? NativeChatLibraryError, .staleThread) }
        let refreshed = try await self.capture(store, head)
        let rolling = try await store.commitContext(capture: refreshed, summary: "Rolling", createdAtMilliseconds: 3_000)
        let legacy = try NativeChatContextCheckpoint(threadID: head.id, sourceThreadRevision: head.revision,
            throughMessageID: message.id, sourceDigest: Data(repeating: 1, count: 32),
            summary: "Legacy", createdAtMilliseconds: 3_000)
        try await store.writeContextCheckpoints(threadID: head.id, checkpoints: [legacy], expectedRevision: head.revision)
        let retained = try await fixture.store().rollingCheckpoint(threadID: head.id)
        let oldCheckpoints = try await fixture.store().readContextCheckpoints(threadID: head.id)
        XCTAssertEqual(retained, rolling)
        XCTAssertEqual(oldCheckpoints, [legacy])

        let url = fixture.chat(head.id).appendingPathComponent("context.json")
        var envelope = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
        envelope["rolling"] = "invalid rolling payload"
        let corrupt = try JSONSerialization.data(withJSONObject: envelope)
        try corrupt.write(to: url)
        let retainedLegacy = try await fixture.store().readContextCheckpoints(threadID: head.id)
        XCTAssertEqual(retainedLegacy, [legacy])
        XCTAssertEqual(try fixture.quarantined(head.id), [corrupt])
        let restarted = try await self.capture(fixture.store(), head)
        XCTAssertNil(restarted.priorCheckpoint)
        XCTAssertEqual(restarted.messages, [message])
    }

    func testAlteredCoverageCountQuarantinesAndCannotHideUnreadSuffix() async throws {
        let fixture = try Fixture(); defer { fixture.cleanup() }
        let store = fixture.store()
        let messages = try [message("one"), message("two"), message("three")]
        let head = try await store.create(metadata: fixture.metadata(),
            initialRecords: messages.map { record([$0]) }).metadata
        let captured = try await capture(store, head)
        _ = try await store.commitContext(capture: captured, summary: "One", createdAtMilliseconds: 3_000)
        let url = fixture.chat(head.id).appendingPathComponent("context.json")
        var envelope = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
        var rolling = try XCTUnwrap(envelope["rolling"] as? [String: Any])
        var cursor = try XCTUnwrap(rolling["cursor"] as? [String: Any])
        cursor["messageCount"] = messages.count
        rolling["cursor"] = cursor
        envelope["rolling"] = rolling
        let unsealed = try JSONSerialization.data(withJSONObject: envelope)
        try unsealed.write(to: url)
        let missing = try await fixture.store().rollingCheckpoint(threadID: head.id)
        XCTAssertNil(missing)
        XCTAssertEqual(try fixture.quarantined(head.id), [unsealed])

        // Even an internally consistent bad count cannot replace physical suffix inspection.
        rolling["integritySHA256"] = ""
        let decoded = try JSONDecoder().decode(NativeChatFolderRollingCheckpoint.self,
            from: JSONSerialization.data(withJSONObject: rolling))
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        rolling["integritySHA256"] = Data(SHA256.hash(data: try encoder.encode(decoded))).base64EncodedString()
        envelope["rolling"] = rolling
        let sealed = try JSONSerialization.data(withJSONObject: envelope)
        try sealed.write(to: url)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        let restarted = try await capture(fixture.store(), head)
        XCTAssertNil(restarted.priorCheckpoint)
        XCTAssertEqual(restarted.startCursor, .beginning)
        XCTAssertEqual(restarted.messages, [messages[0]])
        XCTAssertEqual(Set(try fixture.quarantined(head.id)), [unsealed, sealed])
        let rebuilt = try await store.commitContext(capture: restarted, summary: "Rebuilt first step",
            createdAtMilliseconds: 3_001)
        let next = try await capture(fixture.store(), head)
        XCTAssertEqual(next.priorCheckpoint, rebuilt)
        XCTAssertEqual(next.messages, [messages[1]])
    }

    func testMalformedCheckpointRemainsQuarantinedAfterInterruptedRecoveryAndIsRemovedWithChat() async throws {
        let fixture = try Fixture(); defer { fixture.cleanup() }
        let store = fixture.store()
        let messages = try [message("one"), message("two")]
        let head = try await store.create(metadata: fixture.metadata(),
            initialRecords: messages.map { record([$0]) }).metadata
        let captured = try await capture(store, head)
        _ = try await store.commitContext(capture: captured, summary: "Original", createdAtMilliseconds: 3_000)
        let url = fixture.chat(head.id).appendingPathComponent("context.json")
        let corrupt = Data("{\"rolling\":".utf8)
        try corrupt.write(to: url)
        let crashing = fixture.store { if $0 == .contextQuarantined { throw Injected.stop } }
        do {
            _ = try await capture(crashing, head)
            XCTFail("Quarantine interruption did not run")
        } catch { XCTAssertTrue(error is Injected) }
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
        XCTAssertEqual(try fixture.quarantined(head.id), [corrupt])
        let reopened = try await capture(fixture.store(), head, count: 2)
        XCTAssertNil(reopened.priorCheckpoint)
        XCTAssertEqual(reopened.messages, messages)
        try await store.delete(threadID: head.id, expectedRevision: head.revision)
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.chat(head.id).path))
        let trash = fixture.root.appendingPathComponent("chats-v2/.trash")
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: trash.path).isEmpty)
    }

    func testCorruptEmbeddedContextIsQuarantinedBeforeRebuilding() async throws {
        let fixture = try Fixture(); defer { fixture.cleanup() }
        let store = fixture.store()
        let messages = try [message("one"), message("two")]
        let head = try await store.create(metadata: fixture.metadata(),
            initialRecords: messages.map { record([$0]) }).metadata
        let captured = try await capture(store, head)
        _ = try await store.commitContext(capture: captured, summary: "Original", createdAtMilliseconds: 3_000)
        let url = fixture.chat(head.id).appendingPathComponent("context.json")
        let bytes = try Data(contentsOf: url)
        var envelope = try XCTUnwrap(JSONSerialization.jsonObject(with: bytes) as? [String: Any])
        envelope["data"] = Data("broken document".utf8).base64EncodedString()
        let corrupt = try JSONSerialization.data(withJSONObject: envelope, options: .sortedKeys)
        try corrupt.write(to: url)
        let rebuilt = try await capture(fixture.store(), head, count: 2)
        XCTAssertNil(rebuilt.priorCheckpoint)
        XCTAssertEqual(rebuilt.messages, messages)
        XCTAssertEqual(try fixture.quarantined(head.id), [corrupt])
    }

    func testDamagedLogPreventsQuarantineEvenWhenCheckpointAlsoCorrupt() async throws {
        let fixture = try Fixture(); defer { fixture.cleanup() }
        let store = fixture.store()
        let messages = try [message("one"), message("two"), message("three")]
        let head = try await store.create(metadata: fixture.metadata(),
            initialRecords: messages.map { record([$0]) }).metadata
        let first = try await capture(store, head)
        _ = try await store.commitContext(capture: first, summary: "Original", createdAtMilliseconds: 3_000)
        let log = fixture.chat(head.id).appendingPathComponent("messages.jsonl")
        let bytes = try Data(contentsOf: log)
        let lastRow = try XCTUnwrap(bytes.dropLast().lastIndex(of: 10)) + 1
        let handle = try FileHandle(forWritingTo: log)
        try handle.seek(toOffset: UInt64(lastRow))
        try handle.write(contentsOf: Data([0x21])); try handle.close()
        let context = fixture.chat(head.id).appendingPathComponent("context.json")
        let corrupt = Data("invalid context".utf8)
        try corrupt.write(to: context)
        do {
            _ = try await capture(fixture.store(), head)
            XCTFail("A valid first step masked a corrupt later log row")
        } catch { XCTAssertTrue(error is DecodingError) }
        XCTAssertEqual(try Data(contentsOf: context), corrupt)
        XCTAssertTrue(try fixture.quarantined(head.id).isEmpty)
    }

    func testIntactCheckpointDetectsChangedAnchorBytes() async throws {
        let fixture = try Fixture(); defer { fixture.cleanup() }
        let store = fixture.store()
        let messages = try [message("first fixture"), message("second fixture")]
        let head = try await store.create(metadata: fixture.metadata(),
            initialRecords: messages.map { record([$0]) }).metadata
        let first = try await capture(store, head)
        _ = try await store.commitContext(capture: first, summary: "Original", createdAtMilliseconds: 3_000)
        let chat = fixture.chat(head.id)
        let context = chat.appendingPathComponent("context.json")
        let originalContext = try Data(contentsOf: context)
        let log = chat.appendingPathComponent("messages.jsonl")
        let originalLog = try String(contentsOf: log, encoding: .utf8)
        let alteredLog = originalLog.replacingOccurrences(of: "first fixture", with: "other fixture")
        XCTAssertNotEqual(alteredLog, originalLog)
        try Data(alteredLog.utf8).write(to: log)

        do {
            _ = try await capture(fixture.store(), head)
            XCTFail("Rebuilding would have accepted altered source under the same log identity")
        } catch { XCTAssertEqual(error as? NativeChatLibraryError, .corrupt) }
        XCTAssertEqual(try Data(contentsOf: context), originalContext)
        XCTAssertTrue(try fixture.quarantined(head.id).isEmpty)
    }

    func testLegacyV1DocumentRemainsByteExact() throws {
        let threadID = try XCTUnwrap(UUID(uuidString: "11111111-1111-1111-1111-111111111111"))
        let checkpoint = try NativeChatContextCheckpoint(
            id: try XCTUnwrap(UUID(uuidString: "22222222-2222-2222-2222-222222222222")),
            threadID: threadID, sourceThreadRevision: 3,
            throughMessageID: try XCTUnwrap(UUID(uuidString: "33333333-3333-3333-3333-333333333333")),
            sourceDigest: Data(repeating: 0, count: SHA256.byteCount),
            summary: "Legacy summary", createdAtMilliseconds: 11)
        let document = NativeChatFolderCheckpointCodec.Document(threads: [threadID: [checkpoint]])
        let expected = Data((
            #"{"domain":"fusion.native-chat-context-checkpoints","threads":[{"checkpoints":[{"createdAtMilliseconds":11,"id":"22222222-2222-2222-2222-222222222222","sourceDigest":"0000000000000000000000000000000000000000000000000000000000000000","sourceThreadRevision":3,"summary":"Legacy summary","threadID":"11111111-1111-1111-1111-111111111111","throughMessageID":"33333333-3333-3333-3333-333333333333"}],"threadID":"11111111-1111-1111-1111-111111111111"}],"version":1}"#
                + "\n"
        ).utf8)
        XCTAssertEqual(try NativeChatFolderCheckpointCodec.encode(document), expected)
        XCTAssertEqual(try NativeChatFolderCheckpointCodec.decode(expected), document)
    }

    func testCompletionInspectsTrailingReceiptOnlyRecords() async throws {
        let fixture = try Fixture(); defer { fixture.cleanup() }
        let store = fixture.store()
        let head = try await store.create(metadata: fixture.metadata(), initialRecords: [
            record([message("one")]), .init(updatedAtMilliseconds: 2_000)
        ]).metadata
        let log = fixture.chat(head.id).appendingPathComponent("messages.jsonl")
        let bytes = try Data(contentsOf: log)
        let tailStart = try XCTUnwrap(bytes.dropLast().lastIndex(of: 10)) + 1
        let handle = try FileHandle(forWritingTo: log)
        try handle.seek(toOffset: UInt64(tailStart))
        try handle.write(contentsOf: Data([0x21])); try handle.close()
        do {
            _ = try await capture(fixture.store(), head)
            XCTFail("Completion ignored a trailing malformed receipt-only row")
        } catch { XCTAssertFalse(error is CancellationError) }
    }

}
