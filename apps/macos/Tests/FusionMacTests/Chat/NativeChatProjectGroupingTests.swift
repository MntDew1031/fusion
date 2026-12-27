import Foundation
import FusionCore
import XCTest
@testable import FusionMac

final class NativeChatProjectGroupingTests: XCTestCase {
    func testSameNamedFoldersRemainDistinctAndUnassignedChatsStayOutsideGroups() throws {
        let first = try XCTUnwrap(NativeChatProjectReference.forFolder(URL(fileURLWithPath: "/tmp/a/test"), displayName: "test"))
        let second = try XCTUnwrap(NativeChatProjectReference.forFolder(URL(fileURLWithPath: "/tmp/b/test"), displayName: "test"))
        XCTAssertNotEqual(first.key, second.key)
        let a = try NativeChatThreadRecord(project: first)
        let b = try NativeChatThreadRecord(project: second)
        let loose = try NativeChatThreadRecord()
        let groups = NativeChatProjectGroup.groups(threads: [b, loose, a], selected: first)
        XCTAssertEqual(groups.map(\.id), [second.key, first.key], "The selected project stays where it is")
        XCTAssertEqual(groups.map { $0.threads.map(\.id) }, [[b.id], [a.id]])
    }

    func testEmptySelectedProjectHasAGroupAndPathNormalizationIsStable() throws {
        let a = try XCTUnwrap(NativeChatProjectReference.forFolder(URL(fileURLWithPath: "/tmp/a/../project"), displayName: "project"))
        let b = try XCTUnwrap(NativeChatProjectReference.forFolder(URL(fileURLWithPath: "/tmp/project"), displayName: "renamed display"))
        XCTAssertEqual(a.key, b.key)
        XCTAssertEqual(NativeChatProjectGroup.groups(threads: [], selected: a).map(\.id), [a.key])
    }

    func testCreatePayloadDigestIncludesProjectIdentity() throws {
        let date = Date(timeIntervalSince1970: 100)
        let id = UUID()
        let a = try NativeChatThreadRecord(id: id, createdAt: date, project: .init(key: String(repeating: "a", count: 64), displayName: "test"))
        let b = try NativeChatThreadRecord(id: id, createdAt: date, project: .init(key: String(repeating: "b", count: 64), displayName: "test"))
        for version: NativeChatDigestSchemaVersion in [.legacyV1, .currentV2] {
            XCTAssertThrowsError(try NativeChatStorageMutation.create(thread: a, expectedGeneration: 0)
                .payloadDigest(digestSchemaVersion: version))
        }
        XCTAssertNotEqual(try NativeChatStorageMutation.create(thread: a, expectedGeneration: 0).payloadDigest(digestSchemaVersion: .currentV3),
                          try NativeChatStorageMutation.create(thread: b, expectedGeneration: 0).payloadDigest(digestSchemaVersion: .currentV3))
    }

    func testProjectSurvivesStoredAppendRenameAndTerminalExecution() async throws {
        let fixture = try ProjectDirectoryFixture(); defer { try? fixture.remove() }
        let root = fixture.root.appendingPathComponent("project-chats")
        let owner = LocalProfileID()
        let store = NativeChatFolderThreadStorage(rootURL: root, owner: owner)
        let project = try NativeChatProjectReference(key: String(repeating: "a", count: 64), displayName: "Workspace")
        let thread = try NativeChatThreadRecord(createdAt: Date(timeIntervalSince1970: 100), project: project)
        _ = try await store.mutate(ownerID: owner, mutationID: projectMutationID(1),
                                  mutation: .create(thread: thread, expectedGeneration: 0))
        let prompt = try NativeChatMessageRecord(role: .user, content: "Keep this association",
                                                createdAt: Date(timeIntervalSince1970: 101))
        let appended = try await store.mutate(ownerID: owner, mutationID: projectMutationID(2),
            mutation: .append(threadID: thread.id, expectedThreadRevision: 1, message: prompt,
                              updatedAt: prompt.createdAt, expectedGeneration: 1))
        XCTAssertEqual(appended.document.threads.first?.project, project)
        let renamed = try await store.mutate(ownerID: owner, mutationID: projectMutationID(3),
            mutation: .rename(threadID: thread.id, expectedThreadRevision: 2, title: "Associated task",
                              updatedAt: Date(timeIntervalSince1970: 102), expectedGeneration: 2))
        XCTAssertEqual(renamed.document.threads.first?.project, project)
        let running = try NativeChatExecutionRecord(executionID: "project-lifecycle", userMessageID: prompt.id,
            startedAtMilliseconds: 103_000, providerKind: "local", providerID: "fixture", modelID: "fixture",
            status: .running)
        let started = try await store.mutate(ownerID: owner, mutationID: projectMutationID(4),
            mutation: .startExecution(threadID: thread.id, expectedThreadRevision: 3, execution: running,
                                      updatedAt: Date(timeIntervalSince1970: 103), expectedGeneration: 3))
        XCTAssertEqual(started.document.threads.first?.project, project)
        let terminal = try running.transitioning(status: .cancelled, completedAtMilliseconds: 104_000)
        let ended = try await store.mutate(ownerID: owner, mutationID: projectMutationID(5),
            mutation: .terminalExecution(threadID: thread.id, expectedThreadRevision: 4, expectedRunning: running,
                terminalExecution: terminal, updatedAt: Date(timeIntervalSince1970: 104), expectedGeneration: 4))
        let fresh = NativeChatFolderThreadStorage(rootURL: root, owner: owner)
        _ = try await fresh.load(ownerID: owner)
        let reloaded = try await fresh.hydrate(thread.id)
        XCTAssertEqual(reloaded.threads, ended.document.threads)
        XCTAssertEqual(reloaded.threads.first?.project, project)
        XCTAssertEqual(reloaded.threads.first?.executions, [terminal])
        XCTAssertEqual(reloaded.threads.first?.messages, [prompt])
    }

    func testAssociatedBranchInheritsProjectAndRefusesForgedOrMissingAssociation() async throws {
        let owner = LocalProfileID()
        let project = try NativeChatProjectReference(key: String(repeating: "a", count: 64), displayName: "Workspace")
        let other = try NativeChatProjectReference(key: String(repeating: "b", count: 64), displayName: "Workspace")
        let target = try NativeChatMessageRecord(role: .user, content: "Retry this", createdAt: Date(timeIntervalSince1970: 101))
        let source = try NativeChatThreadRecord(revision: 2, createdAt: Date(timeIntervalSince1970: 100),
            updatedAt: target.createdAt, messages: [target], project: project)
        let document = try NativeChatLibraryDocument(ownerID: owner, threads: [source])
        let store = NativeChatThreadMemoryStorage(document: document)
        let mutationID = try projectMutationID(1)
        let branchID = UUID(), submittedID = UUID()
        func intent(_ association: NativeChatProjectReference?) throws -> NativeChatBranchIntent {
            try NativeChatBranchIntent(mutationID: mutationID, expectedGeneration: 0, branchID: branchID,
                kind: .retry, sourceThreadID: source.id, sourceThreadRevision: source.revision,
                targetMessageID: target.id, targetMessageContent: target.content,
                targetMessageCreatedAtMilliseconds: target.createdAtMilliseconds, clonedMessages: [],
                submittedMessageID: submittedID, submittedContent: target.content,
                branchCreatedAtMilliseconds: 102_000, submittedMessageCreatedAtMilliseconds: 102_000,
                project: association)
        }
        for invalid in [other, nil] {
            do {
                _ = try await store.mutate(ownerID: owner, mutationID: mutationID,
                                           mutation: .branch(intent: intent(invalid)))
                XCTFail("Branch accepted a project different from its frozen source")
            } catch { XCTAssertEqual(error as? NativeChatLibraryError, .staleThread) }
            let unchanged = try await store.load(ownerID: owner)
            XCTAssertEqual(unchanged, document)
        }
        let valid = try intent(project)
        let branched = try await store.mutate(ownerID: owner, mutationID: mutationID, mutation: .branch(intent: valid))
        XCTAssertEqual(branched.document.threads.first(where: { $0.id == branchID })?.project, project)
        XCTAssertEqual(branched.document.threads.first(where: { $0.id == source.id }), source)
        let replay = try await store.mutate(ownerID: owner, mutationID: mutationID, mutation: .branch(intent: valid))
        XCTAssertTrue(replay.replayed)
        XCTAssertEqual(replay.document, branched.document)
        do {
            _ = try await store.mutate(ownerID: owner, mutationID: mutationID, mutation: .branch(intent: intent(other)))
            XCTFail("Retained branch receipt accepted altered project metadata")
        } catch { XCTAssertEqual(error as? NativeChatLibraryError, .staleThread) }
    }

    func testNilProjectPreservesLegacyCreateDigestAndOldReceiptCannotClaimAssociation() async throws {
        let owner = LocalProfileID()
        let id = UUID(uuidString: "10000000-0000-0000-0000-000000000001")!
        let created = Date(timeIntervalSince1970: 1_900_000_000)
        let thread = try NativeChatThreadRecord(id: id, title: "New Chat", createdAt: created)
        let mutation = NativeChatStorageMutation.create(thread: thread, expectedGeneration: 0)
        XCTAssertEqual(try mutation.payloadDigest(digestSchemaVersion: .legacyV1).map { String(format: "%02x", $0) }.joined(),
                       "10badb7e37f8bf21b2451d742d056d06f8ee1bf41a5cf2989b65cb053509d4a2")
        let project = try NativeChatProjectReference(key: String(repeating: "a", count: 64), displayName: "Workspace")
        let changed = try NativeChatThreadRecord(id: id, title: "New Chat", createdAt: created, project: project)
        for version: NativeChatDigestSchemaVersion in [.legacyV1, .currentV2] {
            let mutationID = try projectMutationID(1)
            let receipt = try NativeChatMutationReceipt(mutationID: mutationID, kind: .createThread,
                threadID: id, resultingThreadRevision: 1, messageID: nil,
                payloadDigest: mutation.payloadDigest(digestSchemaVersion: version), committedGeneration: 1,
                digestSchemaVersion: version)
            let document = try NativeChatLibraryDocument(ownerID: owner, generation: 1,
                                                        mutationReceipts: [receipt], threads: [thread])
            let store = NativeChatThreadMemoryStorage(document: document)
            let replay = try await store.mutate(ownerID: owner, mutationID: mutationID, mutation: mutation)
            XCTAssertTrue(replay.replayed)
            do {
                _ = try await store.mutate(ownerID: owner, mutationID: mutationID,
                    mutation: .create(thread: changed, expectedGeneration: 0))
                XCTFail("Legacy receipt silently discarded a new project association")
            } catch { XCTAssertEqual(error as? NativeChatLibraryError, .corrupt) }
            let unchanged = try await store.load(ownerID: owner)
            XCTAssertEqual(unchanged, document)
        }
    }

    private func projectMutationID(_ sequence: UInt64) throws -> NativeChatMutationID {
        try NativeChatMutationID(sequence: sequence, nonce: UUID())
    }

}
