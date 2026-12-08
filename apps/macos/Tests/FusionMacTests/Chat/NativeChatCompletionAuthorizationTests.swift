import Foundation
import FusionCore
import XCTest
@testable import FusionMac

final class NativeChatCompletionAuthorizationTests: XCTestCase {
    func testMemoryCommitRejectsRevokedAuthorityButRetainsCommittedReceipt() async throws {
        let store = NativeChatThreadMemoryStorage()
        let seed = try await CompletionSeed.make(store: store)
        let fence = try NativeWorkspacePublicationFence(grantID: UUID().uuidString.lowercased())
        fence.revoke()
        do {
            _ = try await store.mutate(ownerID: seed.profile, mutationID: seed.id,
                mutation: seed.mutation, authorization: seed.authorization(fence))
            XCTFail("Revoked memory completion committed")
        } catch { XCTAssertEqual(error as? NativeRuntimeError, .cancelled) }
        let unchanged = try await store.load(ownerID: seed.profile)
        XCTAssertEqual(unchanged, seed.document)
        let active = try NativeWorkspacePublicationFence(grantID: UUID().uuidString.lowercased())
        let authorization = try seed.authorization(active)
        let committed = try await store.mutate(ownerID: seed.profile, mutationID: seed.id,
                                              mutation: seed.mutation, authorization: authorization)
        active.revoke()
        let replay = try await store.mutate(ownerID: seed.profile, mutationID: seed.id,
                                           mutation: seed.mutation, authorization: authorization)
        XCTAssertTrue(replay.replayed)
        XCTAssertEqual(replay.document, committed.document)
    }

    func testAuthorizationBindsProfileMutationPayloadAndExecutionOwner() async throws {
        let seed = try await CompletionSeed.make(store: NativeChatThreadMemoryStorage())
        let fence = try NativeWorkspacePublicationFence(grantID: UUID().uuidString.lowercased())
        let authorization = try seed.authorization(fence)
        for (profile, id, mutation) in [
            (LocalProfileID(), seed.id, try seed.mutation),
            (seed.profile, try NativeChatMutationID(sequence: 4), try seed.mutation),
            (seed.profile, seed.id, NativeChatStorageMutation.delete(threadID: seed.owner.threadID,
                expectedThreadRevision: 2, updatedAt: Date(), expectedGeneration: 2)),
            (seed.profile, seed.id, try seed.completion(text: "Altered"))
        ] {
            XCTAssertThrowsError(try authorization.validate(profileID: profile, mutationID: id, mutation: mutation)) {
                XCTAssertEqual($0 as? NativeRuntimeError, .unsafeCapabilities)
            }
        }
        let wrongOwner = NativeChatRunOwner(paneID: UUID(), threadID: seed.owner.threadID,
                                           selectionGeneration: 0, requestID: "other-run")
        XCTAssertThrowsError(try NativeChatCompletionAuthorization(profileID: seed.profile,
            owner: wrongOwner, mutationID: seed.id, mutation: seed.mutation, fence: fence))
    }

    func testLegacyBackendCannotSilentlyDiscardAuthorization() async throws {
        let backend = LegacyCompletionStorage()
        let seed = try await CompletionSeed.make(store: backend)
        let before = await backend.calls
        let fence = try NativeWorkspacePublicationFence(grantID: UUID().uuidString.lowercased())
        do {
            _ = try await backend.mutate(ownerID: seed.profile, mutationID: seed.id,
                mutation: seed.mutation, authorization: seed.authorization(fence))
            XCTFail("Legacy backend discarded authorization")
        } catch { XCTAssertEqual(error as? NativeRuntimeError, .unsafeCapabilities) }
        let after = await backend.calls
        XCTAssertEqual(after, before)
        let result = try await backend.mutate(ownerID: seed.profile, mutationID: seed.id,
                                             mutation: seed.mutation, authorization: nil)
        XCTAssertEqual(result.document.threads[0].executions[0].status, .complete)
    }
}

private struct CompletionSeed {
    let profile: LocalProfileID
    let owner: NativeChatRunOwner
    let id: NativeChatMutationID
    let document: NativeChatLibraryDocument
    let running: NativeChatExecutionRecord
    var mutation: NativeChatStorageMutation { get throws { try completion(text: "Done") } }

    static func make(store: any NativeChatThreadStoring) async throws -> Self {
        let profile = LocalProfileID()
        let thread = try NativeChatThreadRecord(id: UUID(), title: "Test", createdAt: Date(timeIntervalSince1970: 1_900_000_000))
        let created = try await store.mutate(ownerID: profile, mutationID: NativeChatMutationID(sequence: 1),
                                            mutation: .create(thread: thread, expectedGeneration: 0))
        let date = Date(timeIntervalSince1970: 1_900_000_001)
        let user = try NativeChatMessageRecord(role: .user, content: "Inspect", createdAt: date)
        let running = try NativeChatExecutionRecord(executionID: "protected-run", userMessageID: user.id,
            startedAtMilliseconds: NativeChatMessageRecord.milliseconds(date), providerKind: "claude",
            providerID: "claude", modelID: "default", status: .running)
        let begun = try await store.mutate(ownerID: profile, mutationID: NativeChatMutationID(sequence: 2),
            mutation: .beginExecution(threadID: thread.id, expectedThreadRevision: thread.revision,
                userMessage: user, execution: running, updatedAt: date, expectedGeneration: created.document.generation))
        return try Self(profile: profile, owner: NativeChatRunOwner(paneID: UUID(), threadID: thread.id,
            selectionGeneration: 0, requestID: running.executionID), id: NativeChatMutationID(sequence: 3),
            document: begun.document, running: running)
    }
    func completion(text: String) throws -> NativeChatStorageMutation {
        let date = Date(timeIntervalSince1970: 1_900_000_002)
        let assistant = try NativeChatMessageRecord(id: UUID(uuidString: "10000000-0000-0000-0000-000000000001")!,
                                                    role: .assistant, content: text, createdAt: date)
        let completed = try running.transitioning(status: .complete, assistantMessageID: assistant.id,
            completedAtMilliseconds: NativeChatMessageRecord.milliseconds(date), finishReason: "stop")
        return .completeExecution(threadID: owner.threadID, expectedThreadRevision: document.threads[0].revision,
            expectedRunning: running, assistantMessage: assistant, completedExecution: completed,
            updatedAt: date, expectedGeneration: document.generation)
    }
    func authorization(_ fence: NativeWorkspacePublicationFence) throws -> NativeChatCompletionAuthorization {
        try NativeChatCompletionAuthorization(profileID: profile, owner: owner, mutationID: id,
                                              mutation: mutation, fence: fence)
    }
}

private actor LegacyCompletionStorage: NativeChatThreadStoring {
    let storage = NativeChatThreadMemoryStorage()
    private(set) var calls = 0
    func load(ownerID: LocalProfileID) async throws -> NativeChatLibraryDocument { try await storage.load(ownerID: ownerID) }
    func mutate(ownerID: LocalProfileID, mutationID: NativeChatMutationID,
                mutation: NativeChatStorageMutation) async throws -> NativeChatStorageMutationResult {
        calls += 1
        return try await storage.mutate(ownerID: ownerID, mutationID: mutationID, mutation: mutation)
    }
}
