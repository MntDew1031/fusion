import Foundation
import FusionCore
import XCTest
@testable import FusionMac

final class NativeChatFolderRunStorageTests: XCTestCase {
    func testWideContextualResponseCheckpointSurvivesFolderRecovery() async throws {
        let fixture = try Fixture(); defer { fixture.cleanup() }
        let content = String(repeating: "\u{1}", count: 262_144)
        let threadID: UUID
        do {
            let storage = fixture.storage()
            let (document, execution) = try await start(storage, owner: fixture.owner)
            let thread = try XCTUnwrap(document.threads.first)
            threadID = thread.id
            let result = try await storage.mutateRun(owner: fixture.owner, mutationID: .init(sequence: 3),
                draft: .checkpoint(threadID: thread.id, expectedThreadRevision: thread.revision,
                    expectedRunning: execution, snapshot: .init(sequence: 1, content: content, isTruncated: false),
                    updatedAt: Date(timeIntervalSince1970: 2), expectedGeneration: document.generation), fence: nil)
            XCTAssertEqual(result.document.threads.first?.responseStates.first?.content, content)
        }
        let reopened = fixture.storage()
        _ = try await reopened.load(ownerID: fixture.owner)
        let restored = try await reopened.hydrate(threadID)
        XCTAssertEqual(restored.threads.first?.responseStates.first?.content, content)
        XCTAssertEqual(restored.threads.first?.executions.first?.status, .interrupted)
    }

    private struct Fixture {
        let root: URL
        let owner = LocalProfileID()
        init() throws {
            root = URL(fileURLWithPath: "/private/tmp/fusion-folder-run-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false,
                attributes: [.posixPermissions: 0o700])
        }
        func storage() -> NativeChatFolderThreadStorage { .init(rootURL: root, owner: owner) }
        func cleanup() { try? FileManager.default.removeItem(at: root) }
    }

    private func start(_ storage: NativeChatFolderThreadStorage, owner: LocalProfileID) async throws
        -> (NativeChatLibraryDocument, NativeChatExecutionRecord) {
        let loaded = try await storage.load(ownerID: owner)
        let thread = try NativeChatThreadRecord(createdAt: Date(timeIntervalSince1970: 1))
        let created = try await storage.mutate(ownerID: owner, mutationID: .init(sequence: 1),
            mutation: .create(thread: thread, expectedGeneration: loaded.generation))
        let user = try NativeChatMessageRecord(id: UUID(), role: .user, content: "Synthetic prompt",
            createdAtMilliseconds: 2_000)
        let execution = try NativeChatExecutionRecord(executionID: UUID().uuidString, userMessageID: user.id,
            startedAtMilliseconds: 2_000, providerKind: "fixture", providerID: "fixture", modelID: "fixture", status: .running)
        let result = try await storage.mutateRun(owner: owner, mutationID: .init(sequence: 2),
            draft: .ordinary(.beginExecution(threadID: thread.id, expectedThreadRevision: 1,
                userMessage: user, execution: execution, updatedAt: Date(timeIntervalSince1970: 2),
                expectedGeneration: created.document.generation)), fence: nil)
        return (result.document, execution)
    }

    func testLongCheckpointRunReopensWithPartialResponseAndInterruptedReview() async throws {
        let fixture = try Fixture(); defer { fixture.cleanup() }
        let threadID: UUID
        do {
            let storage = fixture.storage()
            var (document, execution) = try await start(storage, owner: fixture.owner)
            threadID = try XCTUnwrap(document.threads.first).id
            let fence = try NativeWorkspacePublicationFence(grantID: UUID().uuidString.lowercased())
            var record = try NativeChatToolRecord(executionID: execution.executionID, callID: "call", sequence: 1,
                toolName: "createDirectory", relativePath: "synthetic", requestedAtMilliseconds: 2_000)
            var thread = try XCTUnwrap(document.threads.first)
            document = try await storage.mutateRun(owner: fixture.owner, mutationID: .init(sequence: 3),
                draft: .tool(threadID: threadID, expectedThreadRevision: thread.revision, record: record,
                    updatedAt: Date(timeIntervalSince1970: 2), expectedGeneration: document.generation), fence: fence).document
            let identity = try await storage.toolReviewLibraryIdentity(threadID: threadID)
            let binding = try NativeChatToolReviewBinding(profileID: fixture.owner, libraryIdentity: identity,
                threadID: threadID, paneID: UUID(), selectionGeneration: 1, windowID: UUID(),
                projectGrantID: ProjectGrantID(), projectGrantRevision: 1, rootIdentitySHA256: Data(repeating: 1, count: 32),
                hostGrantID: fence.grantID, sessionEpoch: UUID())
            let review = try NativeChatToolReview(id: UUID(), executionID: execution.executionID, callID: record.callID,
                binding: binding, action: .init(toolName: "createDirectory", relativePath: "synthetic"),
                approvalMode: "askForApproval", reason: .approvalMode,
                preparedAtMilliseconds: 2_000, expiresAtMilliseconds: 602_000)
            record = try record.recording(review: review)
            thread = try XCTUnwrap(document.threads.first)
            document = try await storage.mutateRun(owner: fixture.owner, mutationID: .init(sequence: 4),
                draft: .tool(threadID: threadID, expectedThreadRevision: thread.revision, record: record,
                    updatedAt: Date(timeIntervalSince1970: 2), expectedGeneration: document.generation), fence: fence).document
            for sequence in 1...40 {
                thread = try XCTUnwrap(document.threads.first)
                document = try await storage.mutateRun(owner: fixture.owner, mutationID: .init(sequence: UInt64(sequence + 4)),
                    draft: .checkpoint(threadID: threadID, expectedThreadRevision: thread.revision,
                        expectedRunning: execution, snapshot: .init(sequence: UInt64(sequence),
                            content: String(repeating: "x", count: sequence), isTruncated: false),
                        updatedAt: Date(timeIntervalSince1970: 2), expectedGeneration: document.generation), fence: nil).document
            }
            XCTAssertEqual(document.threads.first?.messages.count, 1)
            XCTAssertEqual(document.threads.first?.toolHistory?.formatVersion, 2)
            XCTAssertEqual(document.threads.first?.responseStates.first?.sequence, 40)
            let page = try await storage.logicalPage(threadID: threadID, before: nil)
            XCTAssertNil(page.1)
        }
        let reopened = fixture.storage()
        _ = try await reopened.load(ownerID: fixture.owner)
        let restored = try await reopened.hydrate(threadID)
        let thread = try XCTUnwrap(restored.threads.first)
        XCTAssertEqual(thread.executions.first?.status, .interrupted)
        XCTAssertEqual(thread.executions.first?.failureCode, .appRestart)
        XCTAssertEqual(thread.responseStates.first?.content, String(repeating: "x", count: 40))
        XCTAssertEqual(thread.responseStates.first?.lastMutationReceipt?.kind, .interruptExecution)
        let record = try XCTUnwrap(thread.toolHistory?.records.first)
        XCTAssertEqual(record.review?.formatVersion, 2)
        XCTAssertEqual(record.review?.disposition, .interrupted)
        XCTAssertEqual(record.outcome?.status, .unknown)
        XCTAssertEqual(record.delivery, .uncertain)
        XCTAssertEqual(thread.toolHistory?.formatVersion, 2)
    }

    func testExactReplayAndRevokedFenceDoNotDuplicateToolIntent() async throws {
        let fixture = try Fixture(); defer { fixture.cleanup() }
        let storage = fixture.storage()
        let (document, execution) = try await start(storage, owner: fixture.owner)
        let thread = try XCTUnwrap(document.threads.first)
        let record = try NativeChatToolRecord(executionID: execution.executionID, callID: "call", sequence: 1,
            toolName: "readFile", relativePath: "synthetic.txt", requestedAtMilliseconds: 2_000)
        let id = try NativeChatMutationID(sequence: 3)
        let draft = NativeChatRunMutationDraft.tool(threadID: thread.id, expectedThreadRevision: thread.revision,
            record: record, updatedAt: Date(timeIntervalSince1970: 2), expectedGeneration: document.generation)
        let grantID = UUID().uuidString.lowercased()
        let fence = try NativeWorkspacePublicationFence(grantID: grantID)
        fence.revoke()
        do {
            _ = try await storage.mutateRun(owner: fixture.owner, mutationID: id, draft: draft, fence: fence)
            XCTFail("Revoked publication committed")
        } catch { XCTAssertEqual(error as? NativeRuntimeError, .cancelled) }
        let live = try NativeWorkspacePublicationFence(grantID: grantID)
        let saved = try await storage.mutateRun(owner: fixture.owner, mutationID: id, draft: draft, fence: live)
        live.revoke()
        let replayed = try await storage.mutateRun(owner: fixture.owner, mutationID: id, draft: draft, fence: live)
        XCTAssertTrue(replayed.replayed)
        XCTAssertEqual(replayed.receipt, saved.receipt)
        XCTAssertEqual(replayed.document.threads.first?.toolHistory?.records, [record])
        let different = try NativeChatToolRecord(executionID: execution.executionID, callID: "different", sequence: 1,
            toolName: "readFile", relativePath: "synthetic.txt", requestedAtMilliseconds: 2_000)
        do {
            _ = try await storage.mutateRun(owner: fixture.owner, mutationID: id,
                draft: .tool(threadID: thread.id, expectedThreadRevision: thread.revision, record: different,
                    updatedAt: Date(timeIntervalSince1970: 2), expectedGeneration: document.generation), fence: live)
            XCTFail("Reused nonce accepted a different tool")
        } catch { XCTAssertEqual(error as? NativeChatLibraryError, .staleThread) }
    }
}
