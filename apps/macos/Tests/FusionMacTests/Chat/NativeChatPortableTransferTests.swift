import Foundation
import FusionCore
import XCTest
@testable import FusionMac

@MainActor
final class NativeChatPortableTransferTests: XCTestCase {
    func testReviewedImportIsOwnerBoundAtomicAndCreatesSeparateChatsOnCollision() async throws {
        let fixture = try ChatTransferFolderFixture()
        defer { fixture.remove() }
        let service = fixture.service()
        await service.load()
        let original = try makeTranscript()
        let portable = try NativeChatPortableConversation.export(thread: original,
            selectedMessageIDs: Set(original.messages.map(\.id)))
        let exact = try NativeChatPortableConversation.parse(portable.encodedJSON())
        let reviewed = try ChatPortabilityView.makeImportedThread(exact, now: Date())
        let before = try fixture.rootBytes()

        do {
            _ = try await service.importPortableThread(reviewed, reviewedOwner: LocalProfileID())
            XCTFail("A preview from another account was admitted")
        } catch { XCTAssertEqual(error as? NativeChatLibraryError, .wrongOwner) }
        XCTAssertEqual(try fixture.rootBytes(), before)

        let imported = try await service.importPortableThread(reviewed, reviewedOwner: fixture.owner)
        XCTAssertEqual(imported.id, reviewed.id)
        let after = try fixture.rootBytes()
        let replayed = try await service.importPortableThread(reviewed, reviewedOwner: fixture.owner)
        XCTAssertEqual(replayed, imported)
        XCTAssertEqual(try fixture.rootBytes(), after)

        let copy = try ChatPortabilityView.makeImportedThread(exact, now: Date())
        let collision = try await service.importPortableThread(copy, reviewedOwner: fixture.owner)
        XCTAssertNotEqual(collision.id, imported.id)
        XCTAssertTrue(Set(collision.messages.map(\.id)).isDisjoint(with: imported.messages.map(\.id)))
        XCTAssertEqual(collision.title, imported.title)
        XCTAssertEqual(collision.messages.map(\.content), ["Fixture question", "Fixture answer"])
        XCTAssertTrue(collision.executions.isEmpty)
        XCTAssertNil(collision.project)

        let reopenedImport = try await fixture.persistedThread(imported.id)
        let reopenedCollision = try await fixture.persistedThread(collision.id)
        XCTAssertEqual(reopenedImport, imported)
        XCTAssertEqual(reopenedCollision, collision)
    }

    func testImportRecoversExactTranscriptAfterFolderPublishesBeforeAcknowledgement() async throws {
        let fixture = try ChatTransferFolderFixture()
        defer { fixture.remove() }
        let thread = try makeTranscript()
        let metadata = NativeChatFolderMetadata(ownerID: fixture.owner, thread: thread)
        let records = thread.messages.map { NativeChatFolderTransaction(id: $0.id, messages: [$0],
            updatedAtMilliseconds: thread.updatedAtMilliseconds) }
        let operationID = UUID()
        let interrupted = NativeChatFolderStore(rootURL: fixture.root, ownerID: fixture.owner) {
            if $0 == .chatPublished { throw ImportPublicationInterrupted.stop }
        }
        do {
            _ = try await interrupted.create(metadata: metadata, initialRecords: records, operationID: operationID)
            XCTFail("Expected interrupted publication")
        } catch { XCTAssertTrue(error is ImportPublicationInterrupted) }
        let before = try fixture.rootBytes()
        let reopened = NativeChatFolderStore(rootURL: fixture.root, ownerID: fixture.owner)
        let resolved = try await reopened.create(metadata: metadata, initialRecords: records, operationID: operationID)
        XCTAssertEqual(resolved.metadata.operationID, operationID)
        XCTAssertEqual(resolved.page.records.reversed().flatMap(\.messages), thread.messages)
        XCTAssertEqual(try fixture.rootBytes(), before, "Exact retry must not publish another transcript")
        let reloaded = try await reopened.list()
        XCTAssertEqual(reloaded.map(\.id), [thread.id])
        let persisted = try await fixture.persistedThread(thread.id)
        XCTAssertEqual(persisted.id, thread.id)
        XCTAssertEqual(persisted.revision, resolved.metadata.revision)
        XCTAssertEqual(persisted.messages, thread.messages)
        XCTAssertEqual(persisted.title, thread.title)
        XCTAssertEqual(persisted.titleIsUserDefined, thread.titleIsUserDefined)
        XCTAssertEqual(persisted.createdAtMilliseconds, thread.createdAtMilliseconds)
        XCTAssertEqual(persisted.updatedAtMilliseconds, thread.updatedAtMilliseconds)
        XCTAssertEqual(persisted.executions, thread.executions)
        XCTAssertEqual(persisted.lineage, thread.lineage)
        XCTAssertEqual(persisted.project, thread.project)
        XCTAssertEqual(persisted.responseStates, thread.responseStates)
        XCTAssertEqual(persisted.inheritedResponseContexts, thread.inheritedResponseContexts)
        XCTAssertEqual(persisted.toolHistory, thread.toolHistory)
        let changed = NativeChatFolderTransaction(id: records[0].id,
            messages: [try .init(id: UUID(), role: .user, content: "Changed import", createdAtMilliseconds: thread.createdAtMilliseconds)],
            updatedAtMilliseconds: thread.updatedAtMilliseconds)
        do {
            _ = try await reopened.create(metadata: metadata, initialRecords: [changed] + Array(records.dropFirst()), operationID: operationID)
            XCTFail("Changed transcript reused an acknowledged import")
        } catch { XCTAssertEqual(error as? NativeChatLibraryError, .staleThread) }
        XCTAssertEqual(try fixture.rootBytes(), before)
    }

    func testExportMidStreamUsesDurableSnapshotAndLeavesExecutionUnchanged() async throws {
        let fixture = try ChatTransferFolderFixture()
        defer { fixture.remove() }
        let service = fixture.service()
        await service.load()
        let thread = try await service.createThread()
        let run = NativeChatRunOwner(paneID: UUID(), threadID: thread.id, selectionGeneration: 1,
            requestID: "portable-fixture-turn")
        let pending = try service.makePendingBeginExecution(
            prompt: "Fixture prompt", userMessageID: UUID(), assistantMessageID: UUID(),
            provider: .developerDefault, owner: run
        )
        try service.reserveRun(run)
        let (running, _) = try await service.beginExecution(pending)
        XCTAssertEqual(running.executions.first?.status, .running)
        let before = try fixture.rootBytes()
        let (snapshot, messages) = try await service.portableTranscript(threadID: thread.id)
        let portable = try NativeChatPortableConversation.export(threadID: snapshot.id, title: snapshot.title,
            updatedAt: snapshot.updatedAt, messages: messages, selectedMessageIDs: Set(messages.map(\.id)))
        XCTAssertEqual(portable.messages.map(\.text), ["Fixture prompt"])
        XCTAssertEqual(try fixture.rootBytes(), before)
        XCTAssertEqual(service.thread(id: thread.id)?.executions.first?.status, .running)
        service.cancelRun(run)
    }

    func testExportReadsAllDurableFolderPagesInOrder() async throws {
        let fixture = try ChatTransferFolderFixture()
        defer { fixture.remove() }
        let expected = ["oldest user", "oldest assistant"] + (0..<34).map { "newer message \($0)" } +
            (0..<34).map { "tail message \($0)" }
        let messages = try expected.enumerated().map { index, content in
            try NativeChatMessageRecord(role: index.isMultiple(of: 2) ? .user : .assistant,
                content: content, createdAt: Date(timeIntervalSince1970: Double(index + 2)))
        }
        let store = NativeChatFolderStore(rootURL: fixture.root, ownerID: fixture.owner)
        let seeded = try await store.create(metadata: .init(ownerID: fixture.owner, createdAtMilliseconds: 1_000),
            initialRecords: messages.map { .init(id: $0.id, messages: [$0], updatedAtMilliseconds: $0.createdAtMilliseconds) })
        XCTAssertNotNil(seeded.page.nextBefore, "The export fixture must span actual folder pages")
        let service = fixture.service()
        await service.load()
        let before = try fixture.rootBytes()
        let (thread, exported) = try await service.portableTranscript(threadID: seeded.metadata.id)
        XCTAssertEqual(thread.id, seeded.metadata.id)
        XCTAssertEqual(exported, messages)
        XCTAssertEqual(exported.map(\.content), expected)
        XCTAssertEqual(try fixture.rootBytes(), before)
    }

    private func makeTranscript() throws -> NativeChatThreadRecord {
        let date = Date(timeIntervalSince1970: 1_700_000_000)
        return try NativeChatThreadRecord(title: "Fixture transcript", titleIsUserDefined: true,
            createdAt: date, messages: [
                .init(role: .user, content: "Fixture question", createdAt: date),
                .init(role: .assistant, content: "Fixture answer", createdAt: date),
            ])
    }
}

private enum ImportPublicationInterrupted: Error { case stop }

struct ChatTransferFolderFixture {
    let root: URL
    let owner: LocalProfileID
    let profile: ChatCleanupTestProfile
    let storage: NativeChatFolderThreadStorage

    init() throws {
        root = URL(fileURLWithPath: "/private/tmp", isDirectory: true)
            .appendingPathComponent("fusion-transfer-review-\(UUID().uuidString)")
        owner = LocalProfileID()
        profile = ChatCleanupTestProfile(owner)
        storage = NativeChatFolderThreadStorage(rootURL: root, owner: owner)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false,
            attributes: [.posixPermissions: 0o700])
    }

    @MainActor func service() -> NativeChatLibraryService {
        NativeChatLibraryService(ownerID: owner, profile: profile, storage: storage)
    }

    func persistedThread(_ id: UUID) async throws -> NativeChatThreadRecord {
        let snapshot = try await NativeChatFolderStore(rootURL: root, ownerID: owner).snapshot(threadID: id)
        return try NativeChatFolderThreadStorage.project(snapshot.metadata, snapshot.page.records)
    }

    func rootBytes() throws -> [String: Data] {
        let entries = try XCTUnwrap(FileManager.default.enumerator(at: root,
            includingPropertiesForKeys: [.isRegularFileKey]))
        var bytes: [String: Data] = [:]
        for case let url as URL in entries {
            let path = String(url.path.dropFirst(root.path.count))
            if try url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true {
                bytes[path] = try Data(contentsOf: url)
            } else {
                bytes[path] = Data()
            }
        }
        return bytes
    }

    func remove() { try? FileManager.default.removeItem(at: root) }
}
