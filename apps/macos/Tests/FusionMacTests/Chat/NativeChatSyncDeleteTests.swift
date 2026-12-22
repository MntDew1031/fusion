import Foundation
import FusionCore
import XCTest
@testable import FusionMac

final class NativeChatSyncDeleteTests: XCTestCase {
    func testDeletePublishesAfterAcknowledgedRenameBeforeItsFeedEcho() async throws {
        let fixture = try await Fixture()
        defer { fixture.remove() }
        try await fixture.rename("Renamed on Mac")
        _ = try await fixture.sync()
        try await fixture.trash()

        let result = try await fixture.sync()

        XCTAssertEqual(result.conflicts, 0)
        let sent = await fixture.cloud.deletes
        XCTAssertEqual(sent.count, 1)
        XCTAssertEqual(sent.first?.expectedRevision, DeleteSyncCloud.revision(2))
        let deleted = await fixture.cloud.tombstone
        XCTAssertNotNil(deleted)
    }

    func testSeveralAcknowledgedRenamesDeleteAfterRestartAndPagedEchoes() async throws {
        let fixture = try await Fixture()
        defer { fixture.remove() }
        await fixture.cloud.limitFeed(to: 0)
        for title in ["First rename", "Second rename", "Last rename"] {
            try await fixture.rename(title)
            _ = try await fixture.sync()
        }
        try await fixture.trash()
        await fixture.cloud.limitFeed(to: 1)

        let restarted = NativeChatSyncCoordinator(storage: fixture.storage)
        let result = try await restarted.synchronize(binding: fixture.binding, client: fixture.client)

        XCTAssertEqual(result.conflicts, 0)
        let sent = await fixture.cloud.deletes
        XCTAssertEqual(sent.map(\.expectedRevision), [DeleteSyncCloud.revision(4)])
    }

    func testDeleteAfterOwnMessagesAndRenameAcrossRepeatedRevisionPages() async throws {
        let fixture = try await Fixture()
        defer { fixture.remove() }
        try await fixture.rename("Renamed after two messages", appendingMessages: true)
        _ = try await fixture.sync()
        try await fixture.trash()
        await fixture.cloud.limitFeed(to: 1)

        let restarted = NativeChatSyncCoordinator(storage: fixture.storage)
        let result = try await restarted.synchronize(binding: fixture.binding, client: fixture.client)

        XCTAssertEqual(result.conflicts, 0)
        let sent = await fixture.cloud.deletes
        XCTAssertEqual(sent.map(\.expectedRevision), [DeleteSyncCloud.revision(6)])
    }

    func testFirstUploadCanFinishAfterLocalTrash() async throws {
        let fixture = try await Fixture(seedCloud: false)
        defer { fixture.remove() }
        await fixture.cloud.afterNextWrite {
            _ = try await fixture.trash()
        }

        _ = try await fixture.sync()
        let result = try await fixture.sync()

        XCTAssertEqual(result.conflicts, 0)
        let deleted = await fixture.cloud.tombstone
        XCTAssertNotNil(deleted)
    }

    func testOfflineDeleteUsesKnownRevisionOnReconnect() async throws {
        let fixture = try await Fixture()
        defer { fixture.remove() }
        try await fixture.trash()
        await fixture.cloud.setOffline(true)
        do {
            _ = try await fixture.sync()
            XCTFail("Expected unavailable Cloud")
        } catch let error as NativeChatSyncError {
            XCTAssertEqual(error, .unavailable)
        }
        let beforeReconnect = await fixture.cloud.deletes
        XCTAssertTrue(beforeReconnect.isEmpty)
        await fixture.cloud.setOffline(false)

        let connected = try await fixture.sync()

        XCTAssertEqual(connected.conflicts, 0)
        let sent = await fixture.cloud.deletes
        XCTAssertEqual(sent.map(\.expectedRevision), [DeleteSyncCloud.revision(1)])
    }

    func testLocalRestoreBeforeDispatchDoesNotDeleteCloudChat() async throws {
        let fixture = try await Fixture()
        defer { fixture.remove() }
        try await fixture.rename("Renamed then restored")
        _ = try await fixture.sync()
        let removed = try await fixture.trash()
        try await fixture.coordinator.undo(removed, binding: fixture.binding, client: fixture.client)

        let synced = try await fixture.sync()

        XCTAssertEqual(synced.conflicts, 0)
        let sent = await fixture.cloud.deletes
        XCTAssertTrue(sent.isEmpty)
        let local = try await fixture.storage.syncSnapshot(threadID: fixture.id)
        XCTAssertEqual(local.chat.title, "Renamed then restored")
    }

    func testRestoreAfterPublishedDeleteUsesTombstoneRevision() async throws {
        let fixture = try await Fixture()
        defer { fixture.remove() }
        let removed = try await fixture.trash()
        _ = try await fixture.sync()
        let deleted = await fixture.cloud.tombstone
        try await fixture.coordinator.undo(removed, binding: fixture.binding, client: fixture.client)

        let synced = try await fixture.sync()

        XCTAssertEqual(synced.conflicts, 0)
        let restored = await fixture.cloud.tombstone
        let undos = await fixture.cloud.undos
        XCTAssertNil(restored)
        XCTAssertEqual(undos.map(\.expectedRevision), [try XCTUnwrap(deleted?.revision)])
    }

    func testRemoteRenameBeforeLocalDeleteKeepsCloudChatAndRecordsConflict() async throws {
        let fixture = try await Fixture()
        defer { fixture.remove() }
        try await fixture.rename("Mac's acknowledged rename")
        _ = try await fixture.sync()
        await fixture.cloud.renameFromAnotherDevice("Rename from phone")
        try await fixture.trash()

        try await fixture.assertConflictWithoutDelete()
        let title = await fixture.cloud.chat.title
        XCTAssertEqual(title, "Rename from phone")
    }

    func testRemoteRenameAfterLocalTrashStillConflictsWhenTitleReturnsToSameValue() async throws {
        let fixture = try await Fixture()
        defer { fixture.remove() }
        try await fixture.rename("Acknowledged name")
        _ = try await fixture.sync()
        try await fixture.trash()
        await fixture.cloud.renameFromAnotherDevice("Intermediate phone rename")
        await fixture.cloud.renameFromAnotherDevice("Acknowledged name")

        try await fixture.assertConflictWithoutDelete()
    }

    func testRemoteMessageBeforeLocalDeleteConflictsEvenWithSameChatRevision() async throws {
        let fixture = try await Fixture()
        defer { fixture.remove() }
        let revision = await fixture.cloud.chat.revision
        let appended = await fixture.cloud.appendFromAnotherDevice()
        XCTAssertTrue(appended)
        try await fixture.trash()

        try await fixture.assertConflictWithoutDelete()
        let current = await fixture.cloud.chat.revision
        XCTAssertEqual(current, revision)
    }

    func testRemoteMessageAfterLocalTrashConflictsOnFullSnapshot() async throws {
        let fixture = try await Fixture()
        defer { fixture.remove() }
        try await fixture.rename("Mac rename")
        _ = try await fixture.sync()
        try await fixture.trash()
        let appended = await fixture.cloud.appendFromAnotherDevice()
        XCTAssertTrue(appended)
        await fixture.cloud.requireSnapshot()

        try await fixture.assertConflictWithoutDelete()
    }

    func testRemoteRenameAfterPullIsProtectedByDeleteRevisionCheck() async throws {
        let fixture = try await Fixture()
        defer { fixture.remove() }
        try await fixture.trash()
        await fixture.cloud.renameBeforeNextDelete("Phone edit during dispatch")

        let result = try await fixture.sync()

        XCTAssertEqual(result.conflicts, 1)
        let sent = await fixture.cloud.deletes
        let live = await fixture.cloud.chat
        let tombstone = await fixture.cloud.tombstone
        XCTAssertEqual(sent.map(\.expectedRevision), [DeleteSyncCloud.revision(1)])
        XCTAssertEqual(live.title, "Phone edit during dispatch")
        XCTAssertNil(tombstone)
    }

    func testRemoteAppendAndRenameCannotReplaceAcceptedCloudTombstone() async throws {
        let fixture = try await Fixture()
        defer { fixture.remove() }
        try await fixture.trash()
        _ = try await fixture.sync()
        let appended = await fixture.cloud.appendFromAnotherDevice()
        let renamed = await fixture.cloud.renameFromAnotherDevice("Rename after Cloud delete")
        XCTAssertFalse(appended)
        XCTAssertFalse(renamed)
        let synced = try await fixture.sync()
        XCTAssertEqual(synced.conflicts, 0)
        let sent = await fixture.cloud.deletes
        XCTAssertEqual(sent.count, 1)
    }

    func testExistingConflictStaysVisibleAndRestoreDoesNotOverwriteCloud() async throws {
        let fixture = try await Fixture()
        defer { fixture.remove() }
        let removed = try await fixture.trash()
        await fixture.cloud.renameFromAnotherDevice("Other device kept this")
        try await fixture.assertConflictWithoutDelete()

        // Existing v1 journals have the conflict flag and no acknowledgment history.
        let restarted = NativeChatSyncCoordinator(storage: fixture.storage)
        let reopened = try await restarted.synchronize(binding: fixture.binding, client: fixture.client)
        XCTAssertEqual(reopened.conflicts, 1)
        XCTAssertEqual(reopened.trashed, [removed])
        try await restarted.undo(removed, binding: fixture.binding, client: fixture.client)
        let reviewed = try await restarted.synchronize(binding: fixture.binding, client: fixture.client)

        XCTAssertEqual(reviewed.conflicts, 1)
        let remote = await fixture.cloud.chat
        XCTAssertEqual(remote.title, "Other device kept this")
        let local = try await fixture.storage.syncSnapshot(threadID: fixture.id)
        XCTAssertEqual(local.chat.title, "Original")
        let sent = await fixture.cloud.deletes
        XCTAssertTrue(sent.isEmpty)
    }

    private struct Fixture {
        let root: URL
        let storage: NativeChatFolderThreadStorage
        let binding: NativeChatSyncCoordinator.Binding
        let coordinator: NativeChatSyncCoordinator
        let client: NativeChatSyncClient
        let id = UUID()
        let cloud: DeleteSyncCloud

        init(seedCloud: Bool = true) async throws {
            root = URL(fileURLWithPath: "/private/tmp", isDirectory: true).appendingPathComponent("fusion-delete-\(UUID())", isDirectory: true)
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false,
                                                    attributes: [.posixPermissions: 0o700])
            let account = try NativeAccount(ownerId: "delete-fixture", displayName: "Synthetic user",
                                            email: "delete@example.invalid", organizationId: nil)
            let owner = LocalProfileID()
            let session = try NativeSession(issuer: NativeIssuer("https://sync.example.invalid"), sessionId: UUID(),
                                            account: account, expiresAt: .now + 600,
                                            capabilities: NativeCapability.allCases, consentScopes: [.chatSync])
            binding = .init(key: session.key, profile: owner)
            storage = NativeChatFolderThreadStorage(rootURL: root, owner: owner)
            cloud = DeleteSyncCloud(id: id, seedChat: seedCloud)
            client = NativeChatSyncClient(grant: .init(session: session,
                accessToken: try NativeAccessToken("fna1_" + String(repeating: "q", count: 43))),
                transport: cloud, authorize: {}, now: { .now })
            coordinator = NativeChatSyncCoordinator(storage: storage)
            _ = try await storage.load(ownerID: owner)
            if !seedCloud {
                let chat = NativeChatSyncChat(chatId: id, revision: 1, title: "New local chat",
                    createdAt: 1_000, updatedAt: 1_000, pinned: false, archived: false)
                _ = try await storage.mergeSyncSnapshot(.init(chat: chat, messages: []), expectedLocalRevision: nil)
            }
            _ = try await coordinator.setEnabled(true, binding: binding, authorize: {})
            if seedCloud { _ = try await sync() }
        }

        func sync() async throws -> NativeChatSyncCoordinator.Status {
            try await coordinator.synchronize(binding: binding, client: client)
        }

        func rename(_ title: String, appendingMessages: Bool = false) async throws {
            let old = try await storage.syncSnapshot(threadID: id)
            var messages = old.messages
            if appendingMessages {
                for offset in 1...2 {
                    messages.append(.init(chatId: id, messageId: UUID(), createdAt: old.chat.updatedAt + Int64(offset),
                        role: .user, text: "Mac message \(offset)"))
                }
            }
            let renamed = NativeChatSyncChat(chatId: id, revision: old.chat.revision, title: title,
                createdAt: old.chat.createdAt, updatedAt: messages.last?.createdAt ?? old.chat.updatedAt + 1, pinned: old.chat.pinned,
                archived: old.chat.archived, summary: old.chat.summary)
            _ = try await storage.mergeSyncSnapshot(.init(chat: renamed, messages: messages),
                expectedLocalRevision: old.chat.revision, preferRemoteMetadata: true)
        }

        @discardableResult
        func trash() async throws -> NativeChatSyncTombstone {
            let old = try await storage.syncSnapshot(threadID: id)
            return try await storage.syncTrash(threadID: id, expectedRevision: old.chat.revision,
                deletedAt: Int64(Date.now.timeIntervalSince1970 * 1_000))
        }

        func remove() {
            try? FileManager.default.removeItem(at: root)
        }

        func assertConflictWithoutDelete() async throws {
            let result = try await sync()
            XCTAssertEqual(result.conflicts, 1)
            let deleted = await cloud.tombstone
            let sent = await cloud.deletes
            XCTAssertNil(deleted)
            XCTAssertTrue(sent.isEmpty)
        }
    }
}

/// Gives acknowledgments immediately, but delivers their feed entries on the next pull.
private actor DeleteSyncCloud: NativeHTTPTransport {
    private struct Batch: Decodable { let changes: [NativeChatSyncWrite] }
    private struct Snapshot: Encodable {
        let snapshotId = UUID()
        let capturedAt = 1_000
        let expiresAt = 901_000
        let entries: [NativeChatSyncEntry]
        let hasMore = false
        let cursor: String
    }
    private struct Feed: Encodable {
        struct Change: Encodable { let sequence: Int; let entry: NativeChatSyncEntry }
        let changes: [Change]
        let cursor: String
        let hasMore: Bool
    }
    private let generation = "2c3ec5bf-9236-4576-8205-e75a8850c322"
    private var entries: [NativeChatSyncEntry] = []
    private var messages: [NativeChatSyncEntry] = []
    private(set) var chat: NativeHostedChatSyncChat
    private var chatExists: Bool
    private var feedLimit = 100
    private var offline = false
    private var snapshotRequired = false
    private var nextWriteHook: (@Sendable () async throws -> Void)?
    private var renameAtDelete: String?
    private(set) var tombstone: NativeHostedChatSyncTombstone?
    private(set) var deletes: [NativeChatSyncWrite] = []
    private(set) var undos: [NativeChatSyncWrite] = []

    init(id: UUID, seedChat: Bool) {
        chatExists = seedChat
        chat = .init(chatId: id.uuidString.lowercased(), revision: Self.revision(1), title: "Original",
            createdAt: 1_000, updatedAt: 1_000, pinned: false, archived: false, summary: nil)
    }

    nonisolated static func revision(_ value: Int) -> String {
        String(format: "%064x", value)
    }

    func limitFeed(to size: Int) { feedLimit = size }
    func setOffline(_ value: Bool) { offline = value }
    func requireSnapshot() { snapshotRequired = true }
    func renameBeforeNextDelete(_ title: String) { renameAtDelete = title }
    func afterNextWrite(_ action: @escaping @Sendable () async throws -> Void) { nextWriteHook = action }

    @discardableResult
    func renameFromAnotherDevice(_ title: String) -> Bool {
        guard chatExists, tombstone == nil else { return false }
        chat = .init(chatId: chat.chatId, revision: Self.revision(entries.count + 2), title: title,
            createdAt: chat.createdAt, updatedAt: chat.updatedAt + 1,
            pinned: chat.pinned, archived: chat.archived, summary: chat.summary)
        entries.append(.chat(chat))
        return true
    }

    func appendFromAnotherDevice() -> Bool {
        guard chatExists, tombstone == nil else { return false }
        let entry = NativeChatSyncEntry.message(.init(chatId: chat.chatId, messageId: UUID().uuidString.lowercased(),
            createdAt: chat.updatedAt, role: .user, text: "New synthetic message", reasoningSummary: nil,
            citations: nil, toolSummaries: nil, attachments: nil))
        messages.append(entry)
        entries.append(entry)
        return true
    }

    func send(_ request: URLRequest, maximumResponseBytes: Int) async throws -> NativeHTTPResult {
        guard !offline else { throw NativeChatSyncError.unavailable }
        let url = try XCTUnwrap(request.url)
        let query = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        func response<T: Encodable>(_ value: T) throws -> NativeHTTPResult {
            .init(statusCode: 200, url: url, mimeType: "application/json", data: try JSONEncoder().encode(value))
        }
        if request.httpMethod == "POST" {
            let changes = try JSONDecoder().decode(Batch.self, from: XCTUnwrap(request.httpBody)).changes
            let results = try changes.map(apply)
            if let hook = nextWriteHook {
                nextWriteHook = nil
                try await hook()
            }
            return try response(NativeChatSyncOutcome(results: results))
        }
        if query.contains(where: { $0.name == "snapshot" }) {
            let rows = tombstone.map { [NativeChatSyncEntry.tombstone($0)] } ?? (chatExists ? [.chat(chat)] + messages : [])
            return try response(Snapshot(entries: rows, cursor: "\(generation):\(entries.count)"))
        }
        if snapshotRequired {
            snapshotRequired = false
            throw NativeChatSyncError.fullResync
        }
        let cursor = try XCTUnwrap(query.first(where: { $0.name == "cursor" })?.value)
        let offset = try XCTUnwrap(Int(cursor.split(separator: ":").last ?? ""))
        let feed = entries.enumerated().dropFirst(offset).prefix(feedLimit)
            .map { Feed.Change(sequence: $0.offset + 1, entry: $0.element) }
        return try response(Feed(changes: feed, cursor: "\(generation):\(offset + feed.count)",
                                 hasMore: !feed.isEmpty && offset + feed.count < entries.count))
    }

    private func apply(_ change: NativeChatSyncWrite) throws -> NativeChatSyncOutcome.Result {
        if case .message(let message)? = change.entry {
            guard chatExists, tombstone == nil else { throw NativeChatSyncError.invalidResponse }
            if chat.updatedAt < message.createdAt {
                chat = .init(chatId: chat.chatId, revision: chat.revision, title: chat.title, createdAt: chat.createdAt,
                    updatedAt: message.createdAt, pinned: chat.pinned, archived: chat.archived, summary: chat.summary)
                entries.append(.chat(chat))
            }
            messages.append(.message(message))
            entries.append(.message(message))
            return .init(status: .applied, chatId: chat.chatId, messageId: message.messageId, revision: nil,
                         currentRevision: nil, code: nil)
        }
        if change.kind == .delete {
            deletes.append(change)
            if let title = renameAtDelete {
                renameAtDelete = nil
                renameFromAnotherDevice(title)
            }
        }
        if change.kind == .undo { undos.append(change) }
        let current = tombstone?.revision ?? (chatExists ? chat.revision : nil)
        guard change.expectedRevision == current else {
            return .init(status: .conflict, chatId: chat.chatId, messageId: nil, revision: nil,
                         currentRevision: current, code: "revision_conflict")
        }
        let revision = Self.revision(entries.count + 2)
        switch (change.kind, change.entry) {
        case (.write, .chat(let write)):
            chatExists = true
            chat = .init(chatId: write.chatId, revision: revision, title: write.title, createdAt: write.createdAt,
                updatedAt: write.updatedAt, pinned: write.pinned, archived: write.archived, summary: write.summary)
            entries.append(.chat(chat))
        case (.delete, nil):
            let deleted = NativeHostedChatSyncTombstone(chatId: chat.chatId, revision: revision,
                deletedAt: Int64(Date.now.timeIntervalSince1970 * 1_000))
            tombstone = deleted
            entries.append(.tombstone(deleted))
        case (.undo, nil):
            tombstone = nil
            chat = .init(chatId: chat.chatId, revision: revision, title: chat.title, createdAt: chat.createdAt,
                updatedAt: chat.updatedAt, pinned: chat.pinned, archived: chat.archived, summary: chat.summary)
            entries.append(.chat(chat))
            entries.append(contentsOf: messages)
        default:
            throw NativeChatSyncError.invalidResponse
        }
        return .init(status: .applied, chatId: chat.chatId, messageId: nil, revision: revision,
                     currentRevision: nil, code: nil)
    }
}
