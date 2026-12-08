import Foundation
import FusionCore
import XCTest
@testable import FusionMac

final class NativeChatFolderBranchThroughMessageTests: XCTestCase {
    private struct Fixture {
        let root = URL(fileURLWithPath: "/private/tmp/fusion-folder-branch-\(UUID().uuidString)")
        let owner = LocalProfileID()
        func store(checkpoint: @escaping @Sendable (NativeChatFolderStore.Phase) throws -> Void = { _ in })
            -> NativeChatFolderStore {
            .init(rootURL: root, ownerID: owner, checkpoint: checkpoint)
        }
        func metadata(_ id: UUID = UUID()) -> NativeChatFolderMetadata {
            .init(ownerID: owner, id: id, createdAtMilliseconds: 1_000,
                  updatedAtMilliseconds: 4_000)
        }
        func cleanup() { try? FileManager.default.removeItem(at: root) }
    }

    private func message(_ text: String, role: NativeChatMessageRole, at time: Int64) throws
        -> NativeChatMessageRecord {
        try .init(id: UUID(), role: role, content: text, createdAtMilliseconds: time)
    }

    func testBranchCopiesExactInclusivePrefixWithoutExecutionAuthority() async throws {
        let fixture = Fixture(); defer { fixture.cleanup() }
        let store = fixture.store()
        let messages = try [
            message("first", role: .user, at: 2_000),
            message("answer", role: .assistant, at: 2_001),
            message("next", role: .user, at: 2_002),
            message("latest", role: .assistant, at: 2_003)
        ]
        let execution = try NativeChatExecutionRecord(executionID: UUID().uuidString,
            userMessageID: messages[0].id, assistantMessageID: messages[1].id,
            startedAtMilliseconds: 2_000, completedAtMilliseconds: 2_001,
            providerKind: "fixture", providerID: "fixture", modelID: "fixture", status: .complete)
        let source = fixture.metadata()
        let original = try await store.create(metadata: source, initialRecords: [
            .init(messages: Array(messages[0..<2]), executions: [execution], updatedAtMilliseconds: 2_001),
            .init(messages: Array(messages[2..<4]), updatedAtMilliseconds: 2_003)
        ])
        let branch = fixture.metadata()
        let saved = try await store.clonePrefixThroughMessage(sourceThreadID: source.id,
            target: messages[2], expectedSourceRevision: original.metadata.revision,
            metadata: branch, operationID: branch.id)
        XCTAssertEqual(saved.metadata.messageCount, 3)
        XCTAssertEqual(saved.page.records.reversed().flatMap(\.messages), Array(messages[0..<3]))
        XCTAssertTrue(saved.page.records.allSatisfy { $0.executions.isEmpty && $0.toolRecords.isEmpty && $0.responseStates.isEmpty })
        let unchanged = try await store.metadata(threadID: source.id)
        XCTAssertEqual(unchanged, original.metadata)
        let assistantBranch = fixture.metadata()
        let assistantPrefix = try await store.clonePrefixThroughMessage(sourceThreadID: source.id,
            target: messages[1], expectedSourceRevision: original.metadata.revision,
            metadata: assistantBranch, operationID: assistantBranch.id)
        XCTAssertEqual(assistantPrefix.page.records.reversed().flatMap(\.messages), Array(messages[0..<2]))
        let replay = try await store.clonePrefixThroughMessage(sourceThreadID: source.id,
            target: messages[2], expectedSourceRevision: original.metadata.revision,
            metadata: branch, operationID: branch.id)
        XCTAssertEqual(replay.metadata, saved.metadata)
        let wrong = try NativeChatMessageRecord(id: messages[2].id, role: .user,
            content: "changed", createdAtMilliseconds: messages[2].createdAtMilliseconds)
        do {
            _ = try await store.clonePrefixThroughMessage(sourceThreadID: source.id, target: wrong,
                expectedSourceRevision: original.metadata.revision, metadata: fixture.metadata(),
                operationID: UUID())
            XCTFail("Changed target was copied")
        } catch { XCTAssertEqual(error as? NativeChatLibraryError, .staleThread) }
        let composed = try NativeChatMessageRecord(id: messages[2].id, role: .user,
            content: "n\u{00E9}xt", createdAtMilliseconds: messages[2].createdAtMilliseconds)
        let decomposed = try NativeChatMessageRecord(id: messages[2].id, role: .user,
            content: "ne\u{0301}xt", createdAtMilliseconds: messages[2].createdAtMilliseconds)
        XCTAssertEqual(composed.content, decomposed.content)
        let normalizedSource = fixture.metadata()
        let normalizedHead = try await store.create(metadata: normalizedSource, initialRecords: [
            .init(messages: [composed], updatedAtMilliseconds: 4_000)
        ])
        do {
            _ = try await store.clonePrefixThroughMessage(sourceThreadID: normalizedSource.id,
                target: decomposed, expectedSourceRevision: normalizedHead.metadata.revision,
                metadata: fixture.metadata(), operationID: UUID())
            XCTFail("Different target bytes were copied")
        } catch { XCTAssertEqual(error as? NativeChatLibraryError, .staleThread) }
    }

    func testBranchRetainsOnlyRollingCheckpointInsidePrefix() async throws {
        let fixture = Fixture(); defer { fixture.cleanup() }
        let store = fixture.store()
        let messages = try (0..<4).map { try message("message \($0)", role: .user, at: 2_000 + Int64($0)) }
        let source = fixture.metadata()
        let original = try await store.create(metadata: source, initialRecords: messages.map {
            .init(messages: [$0], updatedAtMilliseconds: 4_000)
        })
        let capture = try await store.captureContext(threadID: source.id,
            expectedRevision: original.metadata.revision, maximumMessages: 2, maximumUTF8Bytes: 16_384)
        _ = try await store.commitContext(capture: capture, summary: "First two",
            createdAtMilliseconds: 4_000)
        let later = fixture.metadata()
        let retained = try await store.clonePrefixThroughMessage(sourceThreadID: source.id,
            target: messages[2], expectedSourceRevision: original.metadata.revision,
            metadata: later, operationID: later.id)
        let copied = try await store.rollingCheckpoint(threadID: later.id)
        XCTAssertEqual(copied?.summary, "First two")
        XCTAssertEqual(copied?.throughMessageID, messages[1].id)
        XCTAssertEqual(copied?.threadID, later.id)
        let next = try await store.captureContext(threadID: later.id,
            expectedRevision: retained.metadata.revision, maximumMessages: 10, maximumUTF8Bytes: 16_384)
        XCTAssertEqual(next.messages, [messages[2]])
        let earlier = fixture.metadata()
        _ = try await store.clonePrefixThroughMessage(sourceThreadID: source.id,
            target: messages[0], expectedSourceRevision: original.metadata.revision,
            metadata: earlier, operationID: earlier.id)
        let absent = try await store.rollingCheckpoint(threadID: earlier.id)
        XCTAssertNil(absent)
    }

    func testPublishedBranchReplaysSameIntentAfterSourceDeletion() async throws {
        enum Injected: Error { case published }
        let fixture = Fixture(); defer { fixture.cleanup() }
        let store = fixture.store()
        let source = fixture.metadata()
        let message = try message("source", role: .user, at: 2_000)
        let original = try await store.create(metadata: source, initialRecords: [
            .init(messages: [message], updatedAtMilliseconds: 2_000)
        ])
        let branch = fixture.metadata()
        let interrupted = fixture.store { if $0 == .chatPublished { throw Injected.published } }
        do {
            _ = try await interrupted.clonePrefixThroughMessage(sourceThreadID: source.id,
                target: message, expectedSourceRevision: original.metadata.revision,
                metadata: branch, operationID: branch.id)
            XCTFail("Publication hook did not fire")
        } catch { XCTAssertTrue(error is Injected) }
        try await store.delete(threadID: source.id, expectedRevision: original.metadata.revision)
        let replay = try await store.clonePrefixThroughMessage(sourceThreadID: source.id,
            target: message, expectedSourceRevision: original.metadata.revision,
            metadata: branch, operationID: branch.id)
        XCTAssertEqual(replay.page.records.flatMap(\.messages), [message])
        XCTAssertEqual(replay.metadata.operationID, branch.id)
    }

    func testCancellationBeforePublicationLeavesNoBranch() async throws {
        let fixture = Fixture(); defer { fixture.cleanup() }
        let store = fixture.store()
        let source = fixture.metadata()
        let message = try message("source", role: .user, at: 2_000)
        let original = try await store.create(metadata: source, initialRecords: [
            .init(messages: [message], updatedAtMilliseconds: 2_000)
        ])
        let branch = fixture.metadata()
        let cancelled = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await store.clonePrefixThroughMessage(sourceThreadID: source.id,
                target: message, expectedSourceRevision: original.metadata.revision,
                metadata: branch, operationID: branch.id)
        }
        do { _ = try await cancelled.value; XCTFail("Cancelled branch published") }
        catch { XCTAssertTrue(error is CancellationError) }
        do { _ = try await store.metadata(threadID: branch.id); XCTFail("Cancelled branch exists") }
        catch { XCTAssertEqual(error as? NativeChatLibraryError, .threadNotFound) }
    }
}
