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

    func testStaleRevisionConflictOnOwnMetadataSticksThreadAndBlocksLaterMessagesAndDelete() async throws {
        let fixture = try await Fixture()
        defer { fixture.remove() }
        // Turn 1: 2 messages synced cleanly.
        try await fixture.rename("Turn 1 title", appendingMessages: true)
        let turn1 = try await fixture.sync()
        XCTAssertEqual(turn1.conflicts, 0)
        let syncedAfterTurn1 = await fixture.cloud.messageCount()
        XCTAssertEqual(syncedAfterTurn1, 2)

        // Advance server revision with the SAME content (no other Mac edited it) so our next metadata write hits revision_conflict.
        await fixture.cloud.bumpRevisionKeepingSameContent()
        try await fixture.rename("Turn 1 refined title")
        let afterRename = try await fixture.sync()

        // Turn 2: add 2 more messages locally and sync.
        try await fixture.rename("Turn 1 refined title", appendingMessages: true)
        _ = try await fixture.sync()
        let syncedAfterTurn2 = await fixture.cloud.messageCount()

        // User moves the chat to Trash and syncs.
        try await fixture.trash()
        _ = try await fixture.sync()
        let serverTombstone = await fixture.cloud.tombstone

        print("SYNC_CONFLICT_REPRO conflicts=\(afterRename.conflicts) messages=\(syncedAfterTurn2) tombstone=\(serverTombstone != nil)")
        XCTAssertEqual(afterRename.conflicts, 0, "A chat edited only on this Mac must not stick in conflict on stale revision")
        XCTAssertEqual(syncedAfterTurn2, 4, "Later messages must still sync instead of stopping at 2")
        XCTAssertNotNil(serverTombstone, "User Trash deletion must reach the server")
    }

    func testDeletionReachesServerForConflictedThreadWithNoNewerRemoteMessages() async throws {
        let fixture = try await Fixture()
        defer { fixture.remove() }
        try await fixture.rename("Turn 1 title", appendingMessages: true)
        _ = try await fixture.sync()
        // Persist the conflict the way the older app did, before metadata recovery existed.
        await fixture.cloud.bumpRevisionKeepingSameContent()
        try fixture.markLegacyConflict()
        let conflicted = try await fixture.coordinator.status(for: fixture.binding)
        XCTAssertEqual(conflicted.conflicts, 1, "Precondition: legacy journal marks this chat in conflict")

        // This is a new Trash request in the product's local deletion path.
        try await fixture.requestDelete()
        _ = try await fixture.sync()
        let serverTombstone = await fixture.cloud.tombstone
        XCTAssertNotNil(serverTombstone, "User deletion must reach server even for a thread marked in conflict when remote has no newer messages")
    }

    func testAnOldConflictedTrashEntryRemainsHeldAfterRestart() async throws {
        let fixture = try await Fixture()
        defer { fixture.remove() }
        try fixture.markLegacyConflict()
        try await fixture.trash()
        let reopened = NativeChatSyncCoordinator(storage: fixture.storage)

        let status = try await reopened.synchronize(binding: fixture.binding, client: fixture.client)

        XCTAssertEqual(status.conflicts, 1)
        let sent = await fixture.cloud.deletes
        XCTAssertTrue(sent.isEmpty)
        let intact = await fixture.cloud.tombstone
        XCTAssertNil(intact)
    }

    func testExplicitTrashKeepsCloudChatWhenASecondDeviceWroteAnotherMessage() async throws {
        let fixture = try await Fixture()
        defer { fixture.remove() }
        try fixture.markLegacyConflict()
        try await fixture.requestDelete()
        _ = await fixture.cloud.appendFromAnotherDevice()

        let status = try await fixture.sync()

        XCTAssertEqual(status.conflicts, 1)
        let sent = await fixture.cloud.deletes
        XCTAssertTrue(sent.isEmpty)
        let texts = await fixture.cloud.messageTexts()
        XCTAssertEqual(texts, ["New synthetic message"])
    }

    func testUnsentPendingDeleteChecksForNewMessagesAfterRestart() async throws {
        let fixture = try await Fixture()
        defer { fixture.remove() }
        try await fixture.requestDelete()
        await fixture.cloud.loseNextDeleteBeforeCommit()
        do {
            _ = try await fixture.sync()
            XCTFail("Expected a disconnected delete attempt")
        } catch let error as NativeChatSyncError {
            XCTAssertEqual(error, .unavailable)
        }
        _ = await fixture.cloud.appendFromAnotherDevice()
        let reopened = NativeChatSyncCoordinator(storage: fixture.storage)

        let status = try await reopened.synchronize(binding: fixture.binding, client: fixture.client)

        XCTAssertEqual(status.conflicts, 1)
        let sent = await fixture.cloud.deletes
        XCTAssertTrue(sent.isEmpty)
        let texts = await fixture.cloud.messageTexts()
        XCTAssertEqual(texts, ["New synthetic message"])
    }

    func testExpiredPendingDeleteChecksCloudInsteadOfBlockingSync() async throws {
        let fixture = try await Fixture()
        defer { fixture.remove() }
        try await fixture.requestDelete()
        await fixture.cloud.loseNextDeleteBeforeCommit()
        do {
            _ = try await fixture.sync()
            XCTFail("Expected a disconnected delete attempt")
        } catch let error as NativeChatSyncError {
            XCTAssertEqual(error, .unavailable)
        }
        await fixture.cloud.expireReceipt()
        _ = await fixture.cloud.appendFromAnotherDevice()
        let reopened = NativeChatSyncCoordinator(storage: fixture.storage)

        let status = try await reopened.synchronize(binding: fixture.binding, client: fixture.client)

        XCTAssertEqual(status.conflicts, 1)
        let sent = await fixture.cloud.deletes
        XCTAssertTrue(sent.isEmpty)
        let texts = await fixture.cloud.messageTexts()
        XCTAssertEqual(texts, ["New synthetic message"])
    }

    func testExpiredCommittedDeleteRespectsALaterLocalUndo() async throws {
        let fixture = try await Fixture()
        defer { fixture.remove() }
        try await fixture.append("Restored text", id: UUID())
        _ = try await fixture.sync()
        try await fixture.requestDelete()
        await fixture.cloud.loseNextDeleteAfterCommit()
        do {
            _ = try await fixture.sync()
            XCTFail("Expected to lose the committed delete response")
        } catch let error as NativeChatSyncError {
            XCTAssertEqual(error, .unavailable)
        }
        let cloudTrash = await fixture.cloud.tombstone
        XCTAssertNotNil(cloudTrash)
        let status = try await fixture.coordinator.status(for: fixture.binding)
        try await fixture.coordinator.undo(try XCTUnwrap(status.trashed.first),
                                           binding: fixture.binding, client: fixture.client)
        await fixture.cloud.expireReceipt()
        let reopened = NativeChatSyncCoordinator(storage: fixture.storage)

        _ = try await reopened.synchronize(binding: fixture.binding, client: fixture.client)

        let local = try await fixture.storage.syncSnapshot(threadID: fixture.id)
        XCTAssertEqual(local.messages.map(\.text), ["Restored text"])
        let cloudAfterUndo = await fixture.cloud.tombstone
        XCTAssertNil(cloudAfterUndo)
        let undos = await fixture.cloud.undos
        XCTAssertEqual(undos.count, 1)
    }

    func testLegacyConflictKeepsAnUnrelatedCloudChatWithTheSameIDSeparate() async throws {
        let fixture = try await Fixture()
        defer { fixture.remove() }
        try await fixture.append("Original local text", id: UUID())
        _ = try await fixture.sync()
        try fixture.markLegacyConflict()
        await fixture.cloud.replaceChatWithDifferentCreationTime()
        let reopened = NativeChatSyncCoordinator(storage: fixture.storage)

        let status = try await reopened.synchronize(binding: fixture.binding, client: fixture.client)

        XCTAssertEqual(status.conflicts, 1)
        let original = try await fixture.storage.syncSnapshot(threadID: fixture.id)
        XCTAssertEqual(original.messages.map(\.text), ["Original local text"])
        let copy = try XCTUnwrap(status.conflictReviews.first?.copyID)
        let separate = try await fixture.storage.syncSnapshot(threadID: copy)
        XCTAssertEqual(separate.messages.map(\.text), ["Independent Cloud text"])
    }

    func testLaterLocalMetadataWinsWithoutSticking() async throws {
        let fixture = try await Fixture()
        defer { fixture.remove() }
        await fixture.cloud.renameFromAnotherDevice("Earlier remote title")
        try await fixture.rename("Later local title", updatedAt: 1_005)

        let status = try await fixture.sync()

        XCTAssertEqual(status.conflicts, 0)
        let remote = await fixture.cloud.chat
        XCTAssertEqual(remote.title, "Later local title")
    }

    func testLaterRemoteMetadataWinsWithoutSticking() async throws {
        let fixture = try await Fixture()
        defer { fixture.remove() }
        try await fixture.rename("Earlier local title", updatedAt: 1_001)
        await fixture.cloud.renameFromAnotherDevice("Intermediate remote title")
        await fixture.cloud.renameFromAnotherDevice("Later remote title")

        let status = try await fixture.sync()

        XCTAssertEqual(status.conflicts, 0)
        let local = try await fixture.storage.syncSnapshot(threadID: fixture.id)
        XCTAssertEqual(local.chat.title, "Later remote title")
    }

    func testMetadataRefreshRetriesAtMostTwiceAndLetsTheNextSyncTryAgain() async throws {
        let fixture = try await Fixture()
        defer { fixture.remove() }
        try await fixture.rename("Pending title", updatedAt: 1_004)
        await fixture.cloud.refuseMetadataWrites(3)
        let first = try await fixture.sync()
        XCTAssertEqual(first.conflicts, 0)
        let firstCount = await fixture.cloud.metadataAttempts
        XCTAssertEqual(firstCount, 3)
        let second = try await fixture.sync()
        XCTAssertEqual(second.conflicts, 0)
        let remote = await fixture.cloud.chat
        XCTAssertEqual(remote.title, "Pending title")
        let secondCount = await fixture.cloud.metadataAttempts
        XCTAssertEqual(secondCount, 4)
    }

    func testRemoteSummaryClearDoesNotResendTheLocalRollingSummary() async throws {
        let fixture = try await Fixture()
        defer { fixture.remove() }
        let messageID = UUID()
        try await fixture.append("Message known to both copies", id: messageID)
        _ = try await fixture.sync()
        try await fixture.saveSummary("A rolling summary", through: messageID)
        _ = try await fixture.sync()
        let originalSummary = await fixture.cloud.chat.summary
        XCTAssertEqual(originalSummary?.text, "A rolling summary")
        await fixture.cloud.clearSummaryFromAnotherDevice()

        let cleared = try await fixture.sync()
        XCTAssertEqual(cleared.conflicts, 0)
        _ = try await fixture.sync()
        let remote = await fixture.cloud.chat.summary
        XCTAssertNil(remote)
        let local = try await fixture.storage.syncSnapshot(threadID: fixture.id)
        XCTAssertNil(local.chat.summary)
        XCTAssertEqual(local.messages.map(\.messageId), [messageID])
    }

    func testUnchangedMetadataReceivesTheRealServerTitle() async throws {
        let fixture = try await Fixture()
        defer { fixture.remove() }
        try await fixture.rename("New Chat", updatedAt: 1_002)
        await fixture.cloud.deriveTitleBeforeNextMetadataWrite("Title derived by Cloud")

        let result = try await fixture.sync()

        XCTAssertEqual(result.conflicts, 0)
        let local = try await fixture.storage.syncSnapshot(threadID: fixture.id)
        XCTAssertEqual(local.chat.title, "Title derived by Cloud")
    }

    func testRealMessageConflictKeepsBothTextsAndPublishesTheNextMessage() async throws {
        let fixture = try await Fixture()
        defer { fixture.remove() }
        let disputedID = UUID()
        try await fixture.append("Text from this Mac", id: disputedID)
        _ = await fixture.cloud.appendFromAnotherDevice(id: disputedID, text: "Text from the other Mac")
        let conflicted = try await fixture.sync()
        XCTAssertEqual(conflicted.conflicts, 1)
        try await fixture.append("This later message must still sync", id: UUID())

        let stillConflicted = try await fixture.sync()

        XCTAssertEqual(stillConflicted.conflicts, 1)
        let texts = await fixture.cloud.messageTexts()
        XCTAssertEqual(texts, ["Text from the other Mac", "This later message must still sync"])
        let original = try await fixture.storage.syncSnapshot(threadID: fixture.id)
        XCTAssertEqual(original.messages.map(\.text), ["Text from this Mac", "This later message must still sync"])
        let library = try await fixture.storage.load(ownerID: fixture.storage.owner)
        let copy = try XCTUnwrap(library.threads.first { $0.id != fixture.id })
        let alternate = try await fixture.storage.syncSnapshot(threadID: copy.id)
        XCTAssertEqual(alternate.messages.map(\.text), ["Text from the other Mac"])
    }

    func testLegacyMetadataConflictHealsAfterRestartWithoutNewFeedRows() async throws {
        let fixture = try await Fixture()
        defer { fixture.remove() }
        try fixture.markLegacyConflict()
        try await fixture.append("A later local message", id: UUID())
        let restarted = NativeChatSyncCoordinator(storage: fixture.storage)

        let status = try await restarted.synchronize(binding: fixture.binding, client: fixture.client)

        XCTAssertEqual(status.conflicts, 0)
        let texts = await fixture.cloud.messageTexts()
        XCTAssertEqual(texts, ["A later local message"])
    }

    @MainActor
    func testLegacyConflictAllowsNewRenameAndConfirmedTrashAfterRestart() async throws {
        let fixture = try await Fixture()
        defer { fixture.remove() }
        try fixture.markLegacyConflict()
        let reopened = NativeChatSyncCoordinator(storage: fixture.storage)
        let initial = try await reopened.status(for: fixture.binding)
        XCTAssertEqual(initial.conflicts, 1, "The saved journal must start with a 533 conflict")

        let profile = ExplicitDeletionProfile(owner: fixture.storage.owner)
        let library = NativeChatLibraryService(ownerID: fixture.storage.owner, profile: profile, storage: fixture.storage)
        await library.load()
        let original = try XCTUnwrap(library.thread(id: fixture.id))
        _ = try await library.rename(threadID: fixture.id, expectedRevision: original.revision, title: "Field notes")
        let afterRename = try await reopened.synchronize(binding: fixture.binding, client: fixture.client)
        let cloudBeforeTrash = await fixture.cloud.chat
        XCTAssertEqual(afterRename.conflicts, 0)
        XCTAssertEqual(cloudBeforeTrash.title, "Field notes")

        await library.load()
        let confirmation = try XCTUnwrap(library.makeDeleteConfirmation(threadID: fixture.id))
        try await library.delete(confirmation)
        _ = try await reopened.synchronize(binding: fixture.binding, client: fixture.client)
        let deletes = await fixture.cloud.deletes
        XCTAssertEqual(deletes.map(\.expectedRevision), [cloudBeforeTrash.revision])
        let tombstone = await fixture.cloud.tombstone
        XCTAssertNotNil(tombstone, "The newly confirmed Trash should reach the server")
        let drained = await library.drain()
        XCTAssertTrue(drained)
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

        func rename(_ title: String, appendingMessages: Bool = false, updatedAt: Int64? = nil) async throws {
            let old = try await storage.syncSnapshot(threadID: id)
            var messages = old.messages
            if appendingMessages {
                for offset in 1...2 {
                    messages.append(.init(chatId: id, messageId: UUID(), createdAt: old.chat.updatedAt + Int64(offset),
                        role: .user, text: "Mac message \(offset)"))
                }
            }
            let renamed = NativeChatSyncChat(chatId: id, revision: old.chat.revision, title: title,
                createdAt: old.chat.createdAt, updatedAt: updatedAt ?? messages.last?.createdAt ?? old.chat.updatedAt + 1, pinned: old.chat.pinned,
                archived: old.chat.archived, summary: old.chat.summary)
            _ = try await storage.mergeSyncSnapshot(.init(chat: renamed, messages: messages),
                expectedLocalRevision: old.chat.revision, preferRemoteMetadata: true)
        }

        func append(_ text: String, id messageID: UUID) async throws {
            let old = try await storage.syncSnapshot(threadID: id)
            let time = old.chat.updatedAt + 1
            let message = NativeChatSyncMessage(chatId: id, messageId: messageID, createdAt: time, role: .user, text: text)
            let chat = NativeChatSyncChat(chatId: id, revision: old.chat.revision, title: old.chat.title,
                createdAt: old.chat.createdAt, updatedAt: time, pinned: old.chat.pinned,
                archived: old.chat.archived, summary: old.chat.summary)
            _ = try await storage.mergeSyncSnapshot(.init(chat: chat, messages: old.messages + [message]),
                expectedLocalRevision: old.chat.revision, preferRemoteMetadata: true)
        }

        func saveSummary(_ summary: String, through messageID: UUID) async throws {
            let old = try await storage.syncSnapshot(threadID: id)
            let time = old.chat.updatedAt + 1
            let metadata = NativeChatSyncChat(chatId: id, revision: old.chat.revision, title: old.chat.title,
                createdAt: old.chat.createdAt, updatedAt: time, pinned: old.chat.pinned, archived: old.chat.archived,
                summary: .init(text: summary, throughMessageId: messageID, createdAt: time))
            _ = try await storage.mergeSyncSnapshot(.init(chat: metadata, messages: old.messages),
                expectedLocalRevision: old.chat.revision, preferRemoteMetadata: true)
        }

        func markLegacyConflict() throws {
            let path = root.appendingPathComponent("chat-sync-v1.json")
            var journal = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: path)) as? [String: Any])
            var threads = try XCTUnwrap(journal["threads"] as? [String: [String: Any]])
            let raw = id.uuidString.lowercased()
            var thread = try XCTUnwrap(threads[raw])
            thread["conflict"] = true
            threads[raw] = thread
            journal["threads"] = threads
            try JSONSerialization.data(withJSONObject: journal).write(to: path, options: .atomic)
        }

        @MainActor func requestDelete() async throws {
            let library = NativeChatLibraryService(ownerID: storage.owner,
                profile: ExplicitDeletionProfile(owner: storage.owner), storage: storage)
            await library.load()
            let confirmation = try XCTUnwrap(library.makeDeleteConfirmation(threadID: id))
            try await library.delete(confirmation)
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

private actor ExplicitDeletionProfile: NativeDeviceProfileProviding {
    let owner: LocalProfileID
    private var sequence: UInt64 = 0

    init(owner: LocalProfileID) { self.owner = owner }

    func bootstrap() -> LocalProfileID { owner }

    func mintChatMutationID(for ownerID: LocalProfileID) throws -> NativeChatMutationID {
        guard ownerID == owner else { throw NativeDeviceProfileError.ownerConflict }
        sequence += 1
        return try NativeChatMutationID(sequence: sequence)
    }
}

/// Gives acknowledgments immediately, but delivers their feed entries on the next pull.
actor DeleteSyncCloud: NativeHTTPTransport {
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
    private var serverDerivedTitle: String?
    private var refusedMetadataRemaining = 0
    private var dropNextDelete = false
    private var receiptExpired = false
    private var dropCommittedDelete = false
    private(set) var metadataAttempts = 0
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
    func messageCount() -> Int { messages.count }
    func messageTexts() -> [String] {
        messages.compactMap { if case .message(let message) = $0 { return message.text }; return nil }
    }
    func refuseMetadataWrites(_ count: Int) { refusedMetadataRemaining = count }
    func bumpRevisionKeepingSameContent() {
        let next = Self.revision(entries.count + metadataAttempts + 20)
        chat = .init(chatId: chat.chatId, revision: next, title: chat.title, createdAt: chat.createdAt,
                     updatedAt: chat.updatedAt, pinned: chat.pinned, archived: chat.archived, summary: chat.summary)
    }
    func setOffline(_ value: Bool) { offline = value }
    func requireSnapshot() { snapshotRequired = true }
    func loseNextDeleteBeforeCommit() { dropNextDelete = true }
    func loseNextDeleteAfterCommit() { dropCommittedDelete = true }
    func expireReceipt() { receiptExpired = true }

    func replaceChatWithDifferentCreationTime() {
        let time = chat.updatedAt + 100
        chat = .init(chatId: chat.chatId, revision: Self.revision(entries.count + 300), title: "Independent Cloud chat",
            createdAt: time, updatedAt: time, pinned: false, archived: false, summary: nil)
        messages.removeAll()
        entries.append(.chat(chat))
        _ = appendFromAnotherDevice(text: "Independent Cloud text")
    }

    func renameBeforeNextDelete(_ title: String) { renameAtDelete = title }
    func afterNextWrite(_ action: @escaping @Sendable () async throws -> Void) { nextWriteHook = action }

    func advanceTimestampWithoutChangingMetadata() {
        chat = .init(chatId: chat.chatId, revision: chat.revision, title: chat.title,
                     createdAt: chat.createdAt, updatedAt: chat.updatedAt + 5_000,
                     pinned: chat.pinned, archived: chat.archived, summary: chat.summary)
        entries.append(.chat(chat))
    }

    @discardableResult
    func renameFromAnotherDevice(_ title: String) -> Bool {
        guard chatExists, tombstone == nil else { return false }
        chat = .init(chatId: chat.chatId, revision: Self.revision(entries.count + 2), title: title,
            createdAt: chat.createdAt, updatedAt: chat.updatedAt + 1,
            pinned: chat.pinned, archived: chat.archived, summary: chat.summary)
        entries.append(.chat(chat))
        return true
    }

    func clearSummaryFromAnotherDevice() {
        chat = .init(chatId: chat.chatId, revision: Self.revision(entries.count + 2), title: chat.title,
            createdAt: chat.createdAt, updatedAt: chat.updatedAt + 1, pinned: chat.pinned,
            archived: chat.archived, summary: nil)
        entries.append(.chat(chat))
    }

    func deriveTitleBeforeNextMetadataWrite(_ title: String) {
        serverDerivedTitle = title
    }

    func appendFromAnotherDevice(id: UUID = UUID(), text: String = "New synthetic message") -> Bool {
        guard chatExists, tombstone == nil else { return false }
        let entry = NativeChatSyncEntry.message(.init(chatId: chat.chatId, messageId: id.uuidString.lowercased(),
            createdAt: chat.updatedAt, role: .user, text: text, reasoningSummary: nil,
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
            if dropNextDelete, changes.contains(where: { $0.kind == .delete }) {
                dropNextDelete = false
                throw NativeChatSyncError.unavailable
            }
            let results = try changes.map(apply)
            if dropCommittedDelete, changes.contains(where: { $0.kind == .delete }) {
                dropCommittedDelete = false
                throw NativeChatSyncError.unavailable
            }
            if let hook = nextWriteHook {
                nextWriteHook = nil
                try await hook()
            }
            return try response(NativeChatSyncOutcome(results: results))
        }
        if query.contains(where: { $0.name == "operationId" }) {
            if receiptExpired {
                return .init(statusCode: 410, url: url, mimeType: "application/json",
                             data: Data(#"{"error":{"code":"operation_expired"}}"#.utf8))
            }
            return .init(statusCode: 404, url: url, mimeType: "application/json",
                         data: Data(#"{"error":{"code":"operation_not_found"}}"#.utf8))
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
        if case .chat = change.entry {
            metadataAttempts += 1
            if let title = serverDerivedTitle {
                serverDerivedTitle = nil
                renameFromAnotherDevice(title)
                renameFromAnotherDevice(title)
                return .init(status: .unchanged, chatId: chat.chatId, messageId: nil, revision: chat.revision,
                             currentRevision: nil, code: nil)
            }
            if refusedMetadataRemaining > 0 {
                refusedMetadataRemaining -= 1
                bumpRevisionKeepingSameContent()
            }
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
