import Foundation
import FusionCore
import XCTest
@testable import FusionMac

@MainActor
final class NativeChatSyncStorageTests: XCTestCase {
    func testLegacyMarkerSurvivesEnrollmentSnapshotApplyTrashRestoreAndPurge() async throws {
        let fixture = try Fixture()
        defer { try? FileManager.default.trashItem(at: fixture.root, resultingItemURL: nil) }
        try await fixture.store.prepare()
        let marker = try NativeChatSyncLegacyFixture.write(in: fixture.root, owner: fixture.owner)
        let store = fixture.store
        try await store.prepare()
        try await store.setSyncEnrollmentMarker()
        let enrolled = try await store.usesRecoverableSyncTrash()
        XCTAssertTrue(enrolled)

        let sample = fixture.snapshot()
        let thread = sample.chat.chatId
        _ = try await store.mergeSyncSnapshot(sample, expectedLocalRevision: nil)
        let listed = try await store.list()
        XCTAssertEqual(listed.map(\.id), [thread])
        let before = try await store.syncSnapshot(threadID: thread)
        let removed = try await store.syncTrash(threadID: thread, expectedRevision: before.chat.revision,
                                               deletedAt: 3_000)
        let tombstones = try await store.syncTombstones()
        XCTAssertEqual(tombstones, [removed])
        try await store.syncRestore(threadID: thread, expectedTombstoneRevision: removed.revision)
        let restored = try await store.syncSnapshot(threadID: thread)
        XCTAssertEqual(restored.messages, before.messages)
        _ = try await store.syncTrash(threadID: thread, expectedRevision: restored.chat.revision, deletedAt: 4_000)
        let purged = try await store.purgeExpiredSyncTrash(now: 4_000 + 30 * 24 * 60 * 60 * 1_000)
        XCTAssertEqual(purged, [thread])
        let path = fixture.root.appendingPathComponent("chats-v2").appendingPathComponent(NativeChatSyncLegacyFixture.name)
        XCTAssertEqual(try Data(contentsOf: path), marker)
    }

    func testRejectsUnsafeOrMisplacedLegacyMarkerDuringBackup() async throws {
        let fixture = try Fixture()
        defer { try? FileManager.default.trashItem(at: fixture.root, resultingItemURL: nil) }
        let store = fixture.store
        let sample = fixture.snapshot()
        _ = try await store.mergeSyncSnapshot(sample, expectedLocalRevision: nil)
        let chats = fixture.root.appendingPathComponent("chats-v2")
        let marker = NativeChatSyncLegacyFixture.name
        let original = chats.appendingPathComponent(marker)
        let owner = chats.appendingPathComponent(".owner.json")
        let ownerBytes = try Data(contentsOf: owner)
        let backup = fixture.root.appendingPathComponent("before-opt-in")
        try FileManager.default.createSymbolicLink(at: original, withDestinationURL: owner)
        do {
            try await store.createPreOptInSyncBackup(destination: backup)
            XCTFail("A symlink must never become a backup file.")
        } catch NativeChatLibraryError.unsafeStorage {}
        XCTAssertFalse(FileManager.default.fileExists(atPath: backup.path))
        XCTAssertEqual(try Data(contentsOf: owner), ownerBytes)

        let misplaced = chats.appendingPathComponent(sample.chat.chatId.uuidString).appendingPathComponent(marker)
        try FileManager.default.moveItem(at: original, to: misplaced)
        do {
            try await store.createPreOptInSyncBackup(destination: backup)
            XCTFail("The root marker name is never allowed inside a chat.")
        } catch let error as NativeChatSyncUnexpectedItem { XCTAssertEqual(error.displayName, marker) }
        XCTAssertFalse(FileManager.default.fileExists(atPath: backup.path))
    }

    func testUnsafeBasenamesAreWithheldFromSyncNotices() {
        XCTAssertEqual(NativeChatSyncUnexpectedItem(".DS_Store").displayName, ".DS_Store")
        XCTAssertNil(NativeChatSyncUnexpectedItem("fixture-private-identifier").displayName)
        XCTAssertNil(NativeChatSyncUnexpectedItem("folder/fixture").displayName)
        XCTAssertNil(NativeChatSyncUnexpectedItem("bad\nname").displayName)
        XCTAssertNil(NativeChatSyncUnexpectedItem("fixture@example.invalid").displayName)
        XCTAssertNil(NativeChatSyncUnexpectedItem("fna1_" + String(repeating: "q", count: 43)).displayName)
        XCTAssertNil(NativeChatSyncUnexpectedItem(String(repeating: "q", count: 81)).displayName)
    }

    func testRevocationBetweenAdmissionAndPublicationLeavesOriginalChat() async throws {
        let fixture = try Fixture(); defer { fixture.remove() }
        let store = fixture.store
        let initial = fixture.snapshot()
        _ = try await store.mergeSyncSnapshot(initial, expectedLocalRevision: nil)
        let saved = try await store.syncSnapshot(threadID: initial.chat.chatId)
        let incoming = fixture.snapshot(id: initial.chat.chatId, title: "Remote rename", texts: ["additional fixture"])
        let lease = NativeMemoryVault.Lease()
        let publication = NativeMemoryVault.ImportPublication(lease: lease, deadline: .now + 600, now: { .now })
        do {
            _ = try await store.mergeSyncSnapshot(incoming, expectedLocalRevision: saved.chat.revision,
                preferRemoteMetadata: true, authorize: { lease.revoke() }, publication: publication)
            XCTFail("Revoked sync must not publish")
        } catch is CancellationError {}
        let after = try await store.syncSnapshot(threadID: initial.chat.chatId)
        XCTAssertEqual(after, saved)
    }

    func testWideHostedReplyPreservesTheExactTextInAReopenedPage() async throws {
        let fixture = try Fixture(); defer { fixture.remove() }
        let store = fixture.store
        let original = fixture.snapshot()
        _ = try await store.mergeSyncSnapshot(original, expectedLocalRevision: nil)
        let saved = try await store.syncSnapshot(threadID: original.chat.chatId)
        let large = NativeChatSyncMessage(chatId: original.chat.chatId, messageId: UUID(),
            createdAt: 2_000, role: .assistant, text: String(repeating: "a", count: 17 * 1_024))
        let incoming = NativeChatSyncSnapshot(chat: saved.chat, messages: saved.messages + [large])
        _ = try await store.mergeSyncSnapshot(incoming, expectedLocalRevision: saved.chat.revision)
        let reopened = fixture.store
        let after = try await reopened.syncSnapshot(threadID: original.chat.chatId)
        XCTAssertEqual(after.messages, saved.messages + [large])
        let page = try await reopened.page(threadID: original.chat.chatId)
        XCTAssertEqual(page.records.flatMap(\.messages).first { $0.id == large.messageId }?.content, large.text)
    }

    func testProduces400CompatibleChatLogWithWideTitleAndReply() async throws {
        let export = ProcessInfo.processInfo.environment["M114B_400_FIXTURE"]
        let root = export.map { URL(fileURLWithPath: $0, isDirectory: true) } ??
            URL(fileURLWithPath: "/private/tmp", isDirectory: true)
                .appendingPathComponent("fusion-400-reader-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false,
                                               attributes: [.posixPermissions: 0o700])
        defer { if export == nil { try? FileManager.default.trashItem(at: root, resultingItemURL: nil) } }
        let owner = LocalProfileID(try XCTUnwrap(UUID(uuidString: "95000000-0000-4000-8000-000000000001")))
        let store = NativeChatFolderStore(rootURL: root, ownerID: owner)
        let rows = [
            ("Normal 400 fixture", "Short fixture"),
            (String(repeating: "t", count: 1_024), String(repeating: "w", count: 17 * 1_024))
        ]
        for (title, text) in rows {
            let id = UUID()
            let messageID = UUID()
            let chat = NativeChatSyncChat(chatId: id, revision: 1, title: title,
                createdAt: 1_000, updatedAt: 2_000, pinned: false, archived: false)
            _ = try await store.mergeSyncSnapshot(.init(chat: chat, messages: [
                .init(chatId: id, messageId: messageID, createdAt: 2_000, role: .assistant, text: text)
            ]), expectedLocalRevision: nil)
            let readback = try await store.syncSnapshot(threadID: id)
            XCTAssertEqual(readback.chat.title, title)
            XCTAssertEqual(readback.messages.map(\.text), [text])
        }
    }

    func testPortableUserOptionalFieldsSurviveImport() async throws {
        let fixture = try Fixture(); defer { fixture.remove() }
        let id = UUID()
        let message = NativeChatSyncMessage(chatId: id, messageId: UUID(), createdAt: 1_000,
            role: .user, text: "Synthetic message", reasoningSummary: "Portable summary",
            citations: [.init(label: "Fixture source", url: "HTTPS:example.test")],
            toolSummaries: ["Fixture tool: completed"])
        let wire = NativeChatSyncEntry.message(.init(chatId: id.uuidString, messageId: message.messageId.uuidString,
            createdAt: message.createdAt, role: .user, text: message.text, reasoningSummary: message.reasoningSummary,
            citations: message.citations, toolSummaries: message.toolSummaries, attachments: nil))
        let wireBytes = try NativeChatSyncLimits.encoder().encode(wire)
        XCTAssertEqual(try JSONDecoder().decode(NativeChatSyncEntry.self, from: wireBytes), wire)
        let chat = NativeChatSyncChat(chatId: id, revision: 1, title: "Portable fields",
            createdAt: 1_000, updatedAt: 1_000, pinned: false, archived: false)
        let store = fixture.store
        _ = try await store.mergeSyncSnapshot(.init(chat: chat, messages: [message]), expectedLocalRevision: nil)
        let saved = try await store.syncSnapshot(threadID: id)
        XCTAssertEqual(saved.messages, [message])
    }

    func testUnanchoredHostedSummarySurvivesWithoutChangingNativeHistory() async throws {
        let fixture = try Fixture(); defer { fixture.remove() }
        let original = fixture.snapshot()
        let summary = NativeChatSyncSummary(text: "", throughMessageId: UUID(), createdAt: 2_000)
        let chat = NativeChatSyncChat(chatId: original.chat.chatId, revision: 1, title: original.chat.title,
            createdAt: 1_000, updatedAt: 2_000, pinned: false, archived: false, summary: summary)
        let store = fixture.store
        _ = try await store.mergeSyncSnapshot(.init(chat: chat, messages: original.messages), expectedLocalRevision: nil)
        let saved = try await store.syncSnapshot(threadID: chat.chatId)
        XCTAssertEqual(saved.chat.summary, summary)
        XCTAssertEqual(saved.messages, original.messages)
    }

    private struct Fixture {
        let root: URL
        let owner = LocalProfileID()
        var store: NativeChatFolderStore { .init(rootURL: root, ownerID: owner) }

        init() throws {
            root = URL(fileURLWithPath: "/private/tmp", isDirectory: true)
                .appendingPathComponent("fusion-sync-\(UUID().uuidString)")
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false,
                attributes: [.posixPermissions: 0o700])
        }

        func remove() { try? FileManager.default.removeItem(at: root) }

        func snapshot(id: UUID = UUID(), title: String = "Synced", texts: [String] = ["one", "two"])
            -> NativeChatSyncSnapshot {
            .init(chat: .init(chatId: id, revision: 1, title: title,
                createdAt: 1_000, updatedAt: 2_000, pinned: false, archived: false),
                messages: texts.enumerated().map { index, text in
                    .init(chatId: id, messageId: UUID(), createdAt: 1_000 + Int64(index),
                          role: index.isMultiple(of: 2) ? .user : .assistant, text: text)
                })
        }
    }

    func testAtomicMergeRetainsNativeHistoryAndPortablePlaceholders() async throws {
        let fixture = try Fixture(); defer { fixture.remove() }
        let store = fixture.store
        let first = fixture.snapshot()
        let created = try await store.mergeSyncSnapshot(first, expectedLocalRevision: nil)
        XCTAssertEqual(created, .applied(first.chat.chatId))
        let local = try await store.syncSnapshot(threadID: first.chat.chatId)
        let extra = NativeChatSyncMessage(chatId: first.chat.chatId, messageId: UUID(),
            createdAt: 3_000, role: .assistant, text: "third", reasoningSummary: "reason",
            citations: [.init(label: "Source", url: "https://example.com")],
            toolSummaries: ["search: completed"],
            attachments: [.init(fileName: "notes.txt", size: 42)])
        let incoming = NativeChatSyncSnapshot(chat: .init(chatId: first.chat.chatId,
            revision: 5, title: "Renamed", createdAt: 1_000, updatedAt: 3_000,
            pinned: true, archived: true,
            summary: .init(text: "Summary", throughMessageId: extra.messageId, createdAt: 3_000)),
            messages: first.messages + [extra])
        let applied = try await store.mergeSyncSnapshot(incoming,
            expectedLocalRevision: local.chat.revision, preferRemoteMetadata: true)
        XCTAssertEqual(applied, .applied(first.chat.chatId))
        let merged = try await store.syncSnapshot(threadID: first.chat.chatId)
        XCTAssertEqual(merged.chat.title, "Renamed")
        XCTAssertTrue(merged.chat.pinned && merged.chat.archived)
        XCTAssertEqual(merged.chat.summary?.text, "Summary")
        XCTAssertEqual(merged.messages.map(\.text), ["one", "two", "third"])
        XCTAssertEqual(merged.messages.last?.citations, extra.citations)
        XCTAssertEqual(merged.messages.last?.attachments, extra.attachments)
        XCTAssertEqual(merged.messages.last?.toolSummaries, extra.toolSummaries)
        let replay = try await store.mergeSyncSnapshot(incoming,
            expectedLocalRevision: merged.chat.revision)
        XCTAssertEqual(replay, .unchanged)
        do {
            _ = try await store.mergeSyncSnapshot(incoming,
                expectedLocalRevision: local.chat.revision)
            XCTFail("Stale local revision admitted")
        } catch { XCTAssertEqual(error as? NativeChatLibraryError, .staleThread) }
    }

    func testConflictingMessageKeepsOriginalAndCreatesNamedCopy() async throws {
        let fixture = try Fixture(); defer { fixture.remove() }
        let store = fixture.store
        let original = fixture.snapshot(title: "Original")
        _ = try await store.mergeSyncSnapshot(original, expectedLocalRevision: nil)
        let head = try await store.syncSnapshot(threadID: original.chat.chatId)
        let changed = NativeChatSyncMessage(chatId: original.chat.chatId,
            messageId: original.messages[0].messageId, createdAt: 1_000,
            role: .user, text: "different")
        let remote = NativeChatSyncSnapshot(chat: original.chat,
            messages: [changed, original.messages[1]])
        let result = try await store.mergeSyncSnapshot(remote,
            expectedLocalRevision: head.chat.revision)
        guard case .conflictedCopy(let copyID) = result else { return XCTFail("No conflict copy") }
        let replay = try await store.mergeSyncSnapshot(remote,
            expectedLocalRevision: head.chat.revision)
        XCTAssertEqual(replay, .conflictedCopy(copyID))
        let reopened = fixture.store
        let afterRestart = try await reopened.mergeSyncSnapshot(remote,
            expectedLocalRevision: head.chat.revision)
        XCTAssertEqual(afterRestart, .conflictedCopy(copyID))
        let stillOriginal = try await store.syncSnapshot(threadID: original.chat.chatId)
        XCTAssertEqual(stillOriginal, head)
        let copy = try await store.syncSnapshot(threadID: copyID)
        XCTAssertEqual(copy.chat.title, "Conflicted copy of Original")
        XCTAssertEqual(copy.messages.map(\.text), ["different", "two"])
    }

    func testAttachmentOnlyMessageKeepsPortableEmptyText() async throws {
        let fixture = try Fixture(); defer { fixture.remove() }
        let id = UUID()
        let message = NativeChatSyncMessage(chatId: id, messageId: UUID(), createdAt: 1_000,
            role: .user, text: "", attachments: [.init(fileName: "image.png", size: 128)])
        let snapshot = NativeChatSyncSnapshot(chat: .init(chatId: id, revision: 1,
            title: "Attachment", createdAt: 1_000, updatedAt: 1_000,
            pinned: false, archived: false), messages: [message])
        _ = try await fixture.store.mergeSyncSnapshot(snapshot, expectedLocalRevision: nil)
        let reloaded = try await fixture.store.syncSnapshot(threadID: id)
        XCTAssertEqual(reloaded.messages, [message])
    }

    func testSyncedDeleteIsRecoverableAndAuthorizationPreventsPublication() async throws {
        let fixture = try Fixture(); defer { fixture.remove() }
        let store = fixture.store
        let original = fixture.snapshot()
        _ = try await store.mergeSyncSnapshot(original, expectedLocalRevision: nil)
        let head = try await store.syncSnapshot(threadID: original.chat.chatId)
        do {
            _ = try await store.syncTrash(threadID: original.chat.chatId,
                expectedRevision: head.chat.revision, deletedAt: 3_000) {
                throw NativeChatLibraryError.staleThread
            }
            XCTFail("Revoked publication admitted")
        } catch { XCTAssertEqual(error as? NativeChatLibraryError, .staleThread) }
        let afterRejection = try await store.syncSnapshot(threadID: original.chat.chatId)
        XCTAssertEqual(afterRejection, head)
        let backup = fixture.root.appendingPathComponent("before-opt-in")
        try await store.createPreOptInSyncBackup(destination: backup)
        XCTAssertTrue(FileManager.default.fileExists(atPath: backup.appendingPathComponent("chats-v2/.owner.json").path))
        try await store.setSyncEnrollmentMarker()
        try await store.delete(threadID: original.chat.chatId,
            expectedRevision: head.chat.revision, operationID: UUID())
        let tombstones = try await store.syncTombstones()
        let tombstone = try XCTUnwrap(tombstones.first)
        XCTAssertEqual(tombstone.chatId, original.chat.chatId)
        let visible = try await store.list()
        XCTAssertTrue(visible.isEmpty)
        let earlyPurge = try await store.purgeExpiredSyncTrash(
            now: tombstone.deletedAt + 30 * 24 * 60 * 60 * 1_000 - 1)
        XCTAssertTrue(earlyPurge.isEmpty)
        try await store.syncRestore(threadID: original.chat.chatId,
            expectedTombstoneRevision: tombstone.revision)
        let afterRestore = try await store.syncTombstones()
        XCTAssertTrue(afterRestore.isEmpty)
        let restored = try await store.syncSnapshot(threadID: original.chat.chatId)
        XCTAssertEqual(restored.messages, head.messages)
    }
}
