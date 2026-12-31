import Foundation
import FusionCore
import XCTest
@testable import FusionMac

final class NativeChatSyncReviewedDeleteTests: XCTestCase {
    func testReviewedSingleDeleteDoesNotAuthorizeOtherReviewRowsOrActiveChat() async throws {
        let fixture = try await ReviewedDeleteFixture()
        defer { fixture.remove() }
        let removed = try await fixture.prepareReviews(indices: [0, 1, 2])
        let before = try await fixture.retained(removed[0])

        let status = try await fixture.worker.deleteReviewed([removed[0]], binding: fixture.binding,
                                                           client: fixture.client)

        let sent = await fixture.transport.sentDeletes()
        XCTAssertEqual(sent.map(\.chatId), [fixture.raw(0)])
        XCTAssertFalse(status.conflictReviews.contains { $0.id == removed[0].chatId })
        XCTAssertEqual(Set(status.conflictReviews.map(\.id)), Set(removed.dropFirst().map(\.chatId)))
        try await fixture.assertRetained(removed[0], snapshot: before)
        for index in [1, 2, 3] {
            let remote = await fixture.clouds[index].tombstone
            XCTAssertNil(remote, "Unselected chat \(index) must remain live")
        }
        for item in removed.dropFirst() {
            guard case .removed(let current, _) = try await fixture.storage.inspectChatForSync(threadID: item.chatId) else {
                return XCTFail("An unselected review row changed local state")
            }
            XCTAssertEqual(current, item, "No blanket promotion of requestedByPerson")
        }
    }

    func testReviewedBatchDeletesExactlyCapturedSelection() async throws {
        let fixture = try await ReviewedDeleteFixture()
        defer { fixture.remove() }
        let removed = try await fixture.prepareReviews(indices: [0, 1, 2])

        _ = try await fixture.worker.deleteReviewed([removed[2], removed[0]], binding: fixture.binding,
                                                   client: fixture.client)

        let sent = await fixture.transport.sentDeletes()
        XCTAssertEqual(sent.count, 2)
        XCTAssertEqual(Set(sent.compactMap(\.chatId)), [fixture.raw(0), fixture.raw(2)])
        let unselected = await fixture.clouds[1].tombstone
        let active = await fixture.clouds[3].tombstone
        XCTAssertNil(unselected)
        XCTAssertNil(active)
        let local = try await fixture.storage.inspectChatForSync(threadID: removed[1].chatId)
        guard case .removed(let untouched, _) = local else { return XCTFail("Unselected trash changed") }
        XCTAssertEqual(untouched, removed[1])
    }

    func testReviewedBatchKeepsUnknownMessageEvenWhenChatRevisionAndTimestampAreUnchanged() async throws {
        let fixture = try await ReviewedDeleteFixture()
        defer { fixture.remove() }
        let removed = try await fixture.prepareReviews(indices: [0, 1, 2])
        let revision = await fixture.clouds[1].chat.revision
        let appended = await fixture.clouds[1].appendFromAnotherDevice(text: "Unknown message from second device")
        XCTAssertTrue(appended)
        let afterAppend = await fixture.clouds[1].chat.revision
        XCTAssertEqual(afterAppend, revision, "This must exercise message identity, not metadata revision")

        let status = try await fixture.worker.deleteReviewed([removed[0], removed[1]], binding: fixture.binding,
                                                           client: fixture.client)

        let sent = await fixture.transport.sentDeletes()
        XCTAssertEqual(sent.map(\.chatId), [fixture.raw(0)])
        let kept = await fixture.clouds[1].tombstone
        let texts = await fixture.clouds[1].messageTexts()
        XCTAssertNil(kept)
        XCTAssertEqual(texts, ["Known retained message 1", "Unknown message from second device"])
        XCTAssertEqual(status.conflictReviews.first { $0.id == removed[1].chatId }?.reason, .newerCloudMessages)
        XCTAssertTrue(status.trashed.contains { $0.chatId == removed[1].chatId }, "Undo must remain available")
    }

    func testReviewedDeleteDoesNotEraseDifferentCloudChatWithSameID() async throws {
        let fixture = try await ReviewedDeleteFixture()
        defer { fixture.remove() }
        let removed = try await fixture.prepareReviews(indices: [0])
        await fixture.clouds[0].replaceChatWithDifferentCreationTime()

        _ = try await fixture.worker.deleteReviewed(removed, binding: fixture.binding, client: fixture.client)

        let sent = await fixture.transport.sentDeletes()
        let remote = await fixture.clouds[0].tombstone
        let texts = await fixture.clouds[0].messageTexts()
        XCTAssertTrue(sent.isEmpty)
        XCTAssertNil(remote)
        XCTAssertEqual(texts, ["Independent Cloud text"])
    }

    func testAlreadyRemovedFromCloudFinishesReviewWithoutAnotherDelete() async throws {
        let fixture = try await ReviewedDeleteFixture()
        defer { fixture.remove() }
        let removed = try await fixture.prepareReviews(indices: [0, 1])
        let revision = await fixture.clouds[0].chat.revision
        let otherDeviceDelete = try NativeChatSyncPrepared([
            .init(kind: .delete, chatId: fixture.raw(0), expectedRevision: revision)
        ])
        _ = try await fixture.client.dispatch(otherDeviceDelete)

        let status = try await fixture.worker.deleteReviewed([removed[0]], binding: fixture.binding,
                                                           client: fixture.client)

        let writes = await fixture.transport.sentDeletes()
        XCTAssertEqual(writes.map(\.chatId), [fixture.raw(0)])
        XCTAssertFalse(status.conflictReviews.contains { $0.id == removed[0].chatId })
        XCTAssertEqual(status.conflictReviews.map(\.id), [removed[1].chatId])
        XCTAssertTrue(status.trashed.contains(removed[0]))
    }

    func testReviewedDeletePreservesTrashRetentionAndUndo() async throws {
        let fixture = try await ReviewedDeleteFixture()
        defer { fixture.remove() }
        let deletedAt = Int64(Date.now.timeIntervalSince1970 * 1_000) - 10 * 86_400_000
        let removed = try await fixture.prepareReviews(indices: [0], deletedAt: deletedAt)
        let before = try await fixture.retained(removed[0])

        let status = try await fixture.worker.deleteReviewed(removed, binding: fixture.binding, client: fixture.client)

        let undo = try XCTUnwrap(status.trashed.first { $0.chatId == removed[0].chatId })
        XCTAssertEqual(undo.revision, removed[0].revision)
        XCTAssertEqual(undo.deletedAt, deletedAt)
        try await fixture.assertRetained(undo, snapshot: before)
        try await fixture.worker.undo(undo, binding: fixture.binding, client: fixture.client)
        _ = try await fixture.worker.synchronize(binding: fixture.binding, client: fixture.client)
        let restored = try await fixture.storage.syncSnapshot(threadID: undo.chatId)
        XCTAssertEqual(restored.messages, before.messages)
        let cloud = await fixture.clouds[0].tombstone
        XCTAssertNil(cloud)
    }

    func testRetainedTrashOlderThanThirtyDaysStillOffersUndoUntilPurged() async throws {
        let fixture = try await ReviewedDeleteFixture()
        defer { fixture.remove() }
        let deletedAt = Int64(Date.now.timeIntervalSince1970 * 1_000) - 31 * 86_400_000
        let removed = try await fixture.prepareReviews(indices: [0], deletedAt: deletedAt)

        let status = try await fixture.worker.status(for: fixture.binding)

        let undo = try XCTUnwrap(status.trashed.first { $0.chatId == removed[0].chatId },
                               "The retained chat must remain undoable until actual purge")
        try await fixture.worker.undo(undo, binding: fixture.binding, client: fixture.client)
        let restored = try await fixture.storage.syncSnapshot(threadID: undo.chatId)
        XCTAssertEqual(restored.messages.map(\.text), ["Known retained message 0"])
    }

    func testReviewedDeleteRejectsStaleTombstoneAfterLocalUndo() async throws {
        let fixture = try await ReviewedDeleteFixture()
        defer { fixture.remove() }
        let removed = try await fixture.prepareReviews(indices: [0])
        try await fixture.worker.undo(removed[0], binding: fixture.binding, client: fixture.client)

        do {
            _ = try await fixture.worker.deleteReviewed(removed, binding: fixture.binding, client: fixture.client)
            XCTFail("A stale captured row must not be accepted")
        } catch NativeChatLibraryError.staleThread { }

        let sent = await fixture.transport.sentDeletes()
        XCTAssertTrue(sent.isEmpty)
        let restored = try await fixture.storage.syncSnapshot(threadID: removed[0].chatId)
        XCTAssertEqual(restored.messages.map(\.text), ["Known retained message 0"])
    }
}

private struct ReviewedDeleteFixture {
    let root: URL
    let ids: [UUID]
    let storage: NativeChatFolderThreadStorage
    let worker: NativeChatSyncCoordinator
    let binding: NativeChatSyncCoordinator.Binding
    let client: NativeChatSyncClient
    let clouds: [DeleteSyncCloud]
    let transport: ReviewedDeleteCloud

    init() async throws {
        root = URL(fileURLWithPath: "/private/tmp", isDirectory: true)
            .appendingPathComponent("fusion-reviewed-delete-\(UUID())", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false,
                                               attributes: [.posixPermissions: 0o700])
        ids = (0..<4).map { _ in UUID() }
        clouds = ids.map { DeleteSyncCloud(id: $0, seedChat: true) }
        transport = ReviewedDeleteCloud(ids: ids, clouds: clouds)
        let owner = LocalProfileID()
        let account = try NativeAccount(ownerId: "reviewed-delete-fixture", displayName: "Synthetic user",
                                        email: "reviewed@example.invalid", organizationId: nil)
        let session = try NativeSession(issuer: NativeIssuer("https://sync.example.invalid"), sessionId: UUID(),
                                        account: account, expiresAt: .now + 600,
                                        capabilities: NativeCapability.allCases, consentScopes: [.chatSync])
        binding = .init(key: session.key, profile: owner)
        storage = NativeChatFolderThreadStorage(rootURL: root, owner: owner)
        worker = NativeChatSyncCoordinator(storage: storage)
        client = NativeChatSyncClient(grant: .init(session: session,
            accessToken: try NativeAccessToken("fna1_" + String(repeating: "q", count: 43))),
            transport: transport, authorize: {}, now: { .now })
        for (index, cloud) in clouds.enumerated() {
            let appended = await cloud.appendFromAnotherDevice(text: "Known retained message \(index)")
            XCTAssertTrue(appended)
        }
        _ = try await storage.load(ownerID: owner)
        _ = try await worker.setEnabled(true, binding: binding, authorize: {})
        _ = try await worker.synchronize(binding: binding, client: client)
    }

    func raw(_ index: Int) -> String { ids[index].uuidString.lowercased() }
    func remove() { try? FileManager.default.removeItem(at: root) }

    func prepareReviews(indices: [Int], deletedAt: Int64 = Int64(Date.now.timeIntervalSince1970 * 1_000)) async throws
        -> [NativeChatSyncTombstone] {
        var removed = [NativeChatSyncTombstone]()
        for index in indices {
            let snapshot = try await storage.syncSnapshot(threadID: ids[index])
            removed.append(try await storage.syncTrash(threadID: ids[index], expectedRevision: snapshot.chat.revision,
                                                       deletedAt: deletedAt))
        }
        let path = root.appendingPathComponent("chat-sync-v1.json")
        var journal = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: path)) as? [String: Any])
        var threads = try XCTUnwrap(journal["threads"] as? [String: [String: Any]])
        for index in indices {
            var thread = try XCTUnwrap(threads[raw(index)])
            thread["conflict"] = true
            thread["conflictReason"] = "deletionNeedsReview"
            threads[raw(index)] = thread
        }
        journal["threads"] = threads
        try JSONSerialization.data(withJSONObject: journal).write(to: path, options: .atomic)
        return removed
    }

    func retained(_ intent: NativeChatSyncTombstone) async throws -> NativeChatSyncSnapshot {
        guard case .removed(_, let snapshot) = try await storage.inspectChatForSync(threadID: intent.chatId) else {
            throw NativeChatLibraryError.staleThread
        }
        return snapshot
    }

    func assertRetained(_ intent: NativeChatSyncTombstone, snapshot: NativeChatSyncSnapshot) async throws {
        guard case .removed(let current, let retained) = try await storage.inspectChatForSync(threadID: intent.chatId) else {
            return XCTFail("Successful Cloud deletion must keep local Undo material")
        }
        XCTAssertEqual(current.chatId, intent.chatId)
        XCTAssertEqual(current.revision, intent.revision)
        XCTAssertEqual(current.deletedAt, intent.deletedAt)
        XCTAssertEqual(retained, snapshot)
    }
}

/// Combines the existing single-chat DeleteSyncCloud fixtures into one synthetic owner.
/// Feed requests force a complete snapshot; no real transport or server is used.
private actor ReviewedDeleteCloud: NativeHTTPTransport {
    private struct Batch: Codable {
        let action: String
        let operationId: String
        let changes: [NativeChatSyncWrite]
    }
    private struct Snapshot: Encodable {
        let snapshotId = UUID()
        let capturedAt = 1_000
        let expiresAt = 901_000
        let entries: [NativeChatSyncEntry]
        let hasMore = false
        let cursor = "2c3ec5bf-9236-4576-8205-e75a8850c322:0"
    }
    private let ids: [UUID]
    private let clouds: [DeleteSyncCloud]

    init(ids: [UUID], clouds: [DeleteSyncCloud]) { self.ids = ids; self.clouds = clouds }

    func sentDeletes() async -> [NativeChatSyncWrite] {
        var result = [NativeChatSyncWrite]()
        for cloud in clouds { result += await cloud.deletes }
        return result
    }

    func send(_ request: URLRequest, maximumResponseBytes: Int) async throws -> NativeHTTPResult {
        let url = try XCTUnwrap(request.url)
        let query = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        func response<T: Encodable>(_ value: T) throws -> NativeHTTPResult {
            .init(statusCode: 200, url: url, mimeType: "application/json", data: try JSONEncoder().encode(value))
        }
        if request.httpMethod == "POST" {
            let batch = try JSONDecoder().decode(Batch.self, from: XCTUnwrap(request.httpBody))
            var results = [NativeChatSyncOutcome.Result]()
            for change in batch.changes {
                let raw = try XCTUnwrap(change.entry?.chatID ?? change.chatId)
                let index = try XCTUnwrap(ids.firstIndex { $0.uuidString.lowercased() == raw })
                var child = request
                child.httpBody = try JSONEncoder().encode(Batch(action: batch.action, operationId: batch.operationId,
                                                               changes: [change]))
                let reply = try await clouds[index].send(child, maximumResponseBytes: maximumResponseBytes)
                results += try JSONDecoder().decode(NativeChatSyncOutcome.self, from: reply.data).results
            }
            return try response(NativeChatSyncOutcome(results: results))
        }
        if query.contains(where: { $0.name == "snapshot" }) {
            var entries = [NativeChatSyncEntry]()
            for cloud in clouds {
                let reply = try await cloud.send(request, maximumResponseBytes: maximumResponseBytes)
                entries += try JSONDecoder().decode(NativeChatSyncSnapshotPage.self, from: reply.data).entries
            }
            return try response(Snapshot(entries: entries))
        }
        if query.contains(where: { $0.name == "operationId" }) {
            return try await clouds[0].send(request, maximumResponseBytes: maximumResponseBytes)
        }
        throw NativeChatSyncError.fullResync
    }
}
