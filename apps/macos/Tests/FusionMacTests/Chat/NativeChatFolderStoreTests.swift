import Darwin
import Foundation
import FusionCore
import XCTest
@testable import FusionMac

final class NativeChatFolderStoreTests: XCTestCase {
    private struct Fixture {
        let root: URL
        let owner = LocalProfileID()
        init() throws {
            root = URL(fileURLWithPath: "/private/tmp", isDirectory: true)
                .appendingPathComponent("fusion-folder-store-\(UUID().uuidString)")
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false,
                                                     attributes: [.posixPermissions: 0o700])
        }
        func store(checkpoint: @escaping @Sendable (NativeChatFolderStore.Phase) throws -> Void = { _ in }) -> NativeChatFolderStore {
            NativeChatFolderStore(rootURL: root, ownerID: owner, checkpoint: checkpoint)
        }
        func metadata() -> NativeChatFolderMetadata {
            NativeChatFolderMetadata(ownerID: owner, createdAtMilliseconds: 1_000)
        }
        func chat(_ id: UUID) -> URL { root.appendingPathComponent("chats-v2/\(id.uuidString)") }
        func cleanup() { try? FileManager.default.removeItem(at: root) }
    }
    private enum Injected: Error { case stop }
    private func record(_ text: String, id: UUID = UUID()) throws -> NativeChatFolderTransaction {
        NativeChatFolderTransaction(id: id, messages: [try NativeChatMessageRecord(
            role: .user, content: text, createdAt: Date(timeIntervalSince1970: 2))], updatedAtMilliseconds: 2_000)
    }

    func testCreationPermissionsNewestPagesAndOffsets() async throws {
        let fixture = try Fixture(); defer { fixture.cleanup() }
        let store = fixture.store(), metadata = fixture.metadata()
        let records = try (0..<70).map { try record("message \($0)") }
        let created = try await store.create(metadata: metadata, initialRecords: records)
        XCTAssertEqual(created.metadata.messageCount, 70)
        XCTAssertEqual(created.page.records.map(\.id), records.suffix(32).reversed().map(\.id))
        let older = try await store.page(threadID: metadata.id, before: XCTUnwrap(created.page.nextBefore))
        let oldest = try await store.page(threadID: metadata.id, before: XCTUnwrap(older.nextBefore))
        XCTAssertEqual(older.records.map(\.id), records[6..<38].reversed().map(\.id))
        XCTAssertEqual(oldest.records.map(\.id), records.prefix(6).reversed().map(\.id))
        XCTAssertNil(oldest.nextBefore)
        for (url, mode) in [(fixture.chat(metadata.id), 0o700),
                            (fixture.chat(metadata.id).appendingPathComponent("meta.json"), 0o600),
                            (fixture.chat(metadata.id).appendingPathComponent("messages.jsonl"), 0o600)] {
            let values = try FileManager.default.attributesOfItem(atPath: url.path)
            XCTAssertEqual((values[.posixPermissions] as? NSNumber)?.intValue, mode)
        }
        do { _ = try await store.page(threadID: metadata.id, before: 1); XCTFail("Accepted non-boundary cursor") }
        catch { XCTAssertEqual(error as? NativeChatLibraryError, .staleThread) }
    }

    func testTornTailIsIgnoredThenTruncatedAndRetryIsDurable() async throws {
        let fixture = try Fixture(); defer { fixture.cleanup() }
        let store = fixture.store(), metadata = fixture.metadata()
        let first = try record("first"), second = try record("second")
        let created = try await store.create(metadata: metadata, initialRecords: [first])
        let log = fixture.chat(metadata.id).appendingPathComponent("messages.jsonl")
        let handle = try FileHandle(forWritingTo: log)
        try handle.seekToEnd(); try handle.write(contentsOf: Data("{\"torn\":".utf8)); try handle.close()
        let before = try await store.page(threadID: metadata.id)
        XCTAssertEqual(before.records, [first])
        let appended = try await store.append(threadID: metadata.id, transaction: second, expectedRevision: created.metadata.revision)
        XCTAssertEqual(appended.metadata.messageCount, 2)
        XCTAssertEqual(try Data(contentsOf: log).filter { $0 == 10 }.count, 2)
        let reopened = fixture.store()
        let retry = try await reopened.append(threadID: metadata.id, transaction: first, expectedRevision: 1)
        XCTAssertEqual(retry.metadata, appended.metadata)
        let changed = try record("different payload", id: first.id)
        do { _ = try await reopened.append(threadID: metadata.id, transaction: changed, expectedRevision: retry.metadata.revision)
            XCTFail("Accepted different payload with the same transaction ID")
        } catch { XCTAssertEqual(error as? NativeChatLibraryError, .staleThread) }
    }

    func testCrashAfterLogSyncRepairsMetadataWithoutRegressingCAS() async throws {
        let fixture = try Fixture(); defer { fixture.cleanup() }
        let store = fixture.store { if $0 == .logSynced { throw Injected.stop } }
        let metadata = fixture.metadata(), transaction = try record("durable before metadata")
        let created = try await store.create(metadata: metadata)
        do { _ = try await store.append(threadID: metadata.id, transaction: transaction, expectedRevision: created.metadata.revision)
            XCTFail("Failure injection did not run")
        } catch { XCTAssertTrue(error is Injected) }
        let reopened = fixture.store()
        let recovered = try await reopened.metadata(threadID: metadata.id)
        XCTAssertEqual(recovered.messageCount, 1)
        XCTAssertEqual(recovered.revision, created.metadata.revision + 1)
        let retry = try await reopened.append(threadID: metadata.id, transaction: transaction, expectedRevision: created.metadata.revision)
        XCTAssertEqual(retry.metadata, recovered)
        do { _ = try await reopened.append(threadID: metadata.id, transaction: record("stale"), expectedRevision: created.metadata.revision)
            XCTFail("Accepted stale writer after crash recovery")
        } catch { XCTAssertEqual(error as? NativeChatLibraryError, .staleThread) }
    }

    func testMetadataUpdatesAndDeletesRequireCurrentRevision() async throws {
        let fixture = try Fixture(); defer { fixture.cleanup() }
        let store = fixture.store(), metadata = fixture.metadata()
        _ = try await store.create(metadata: metadata)
        var renamed = metadata; renamed.title = "Renamed"; renamed.titleIsUserDefined = true
        let result = try await store.updateMetadata(renamed, expectedRevision: metadata.revision)
        XCTAssertEqual(result.revision, metadata.revision + 1)
        do { _ = try await store.updateMetadata(renamed, expectedRevision: metadata.revision); XCTFail("Stale rename") }
        catch { XCTAssertEqual(error as? NativeChatLibraryError, .staleThread) }
        do { try await store.delete(threadID: metadata.id, expectedRevision: metadata.revision); XCTFail("Stale delete") }
        catch { XCTAssertEqual(error as? NativeChatLibraryError, .staleThread) }
        try await store.delete(threadID: metadata.id, expectedRevision: result.revision)
        let remaining = try await store.list()
        XCTAssertTrue(remaining.isEmpty)
    }

    func testLocalDeleteKeepsExactMessageLogForUndo() async throws {
        let fixture = try Fixture(); defer { fixture.cleanup() }
        let store = fixture.store(), metadata = fixture.metadata()
        let transactions = try ["first fixture", "second fixture"].map { try record($0) }
        let created = try await store.create(metadata: metadata, initialRecords: transactions)
        let original = try Data(contentsOf: fixture.chat(metadata.id).appendingPathComponent("messages.jsonl"))

        try await store.delete(threadID: metadata.id, expectedRevision: created.metadata.revision)
        let trashLog = fixture.root.appendingPathComponent("chats-v2/.local-trash/\(metadata.id.uuidString)/messages.jsonl")
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.chat(metadata.id).path))
        XCTAssertEqual(try Data(contentsOf: trashLog), original)

        let reopened = fixture.store()
        let entries = try await reopened.localTrash()
        let entry = try XCTUnwrap(entries.first)
        XCTAssertEqual(entries.map(\.id), [metadata.id])
        let deletionDate = Date(timeIntervalSince1970: Double(entry.tombstone.deletedAt) / 1_000)
        let expiry = deletionDate.addingTimeInterval(30 * 24 * 60 * 60)
        XCTAssertTrue(entry.canRestore(at: expiry.addingTimeInterval(-1)))
        XCTAssertFalse(entry.canRestore(at: expiry))
        do {
            try await reopened.restoreLocalTrash(entry, now: expiry)
            XCTFail("Restored an expired Trash entry")
        } catch { XCTAssertEqual(error as? NativeChatLibraryError, .staleThread) }

        try await reopened.restoreLocalTrash(entry, now: expiry.addingTimeInterval(-1))
        XCTAssertEqual(try Data(contentsOf: fixture.chat(metadata.id).appendingPathComponent("messages.jsonl")), original)
        let restored = try await reopened.list()
        XCTAssertEqual(restored.map(\.id), [metadata.id])
        let emptied = try await reopened.localTrash()
        XCTAssertTrue(emptied.isEmpty)
    }

    func testEmptyLocalTrashRemovesOnlyReviewedEntries() async throws {
        let fixture = try Fixture(); defer { fixture.cleanup() }
        let store = fixture.store()
        let first = fixture.metadata()
        let second = fixture.metadata()
        _ = try await store.create(metadata: first)
        _ = try await store.create(metadata: second)
        try await store.delete(threadID: first.id, expectedRevision: first.revision)
        let reviewed = try await store.localTrash()
        XCTAssertEqual(reviewed.map(\.id), [first.id])
        let original = try XCTUnwrap(reviewed.first)
        let stale = NativeLocalChatTrashEntry(tombstone: original.tombstone, title: "Stale title")
        do {
            try await store.emptyLocalTrash([stale])
            XCTFail("Permanently removed an entry that did not match the review")
        } catch { XCTAssertEqual(error as? NativeChatLibraryError, .staleThread) }
        try await store.delete(threadID: second.id, expectedRevision: second.revision)

        try await store.emptyLocalTrash(reviewed)
        let remaining = try await fixture.store().localTrash()
        XCTAssertEqual(remaining.map(\.id), [second.id])
    }

    func testRenameDeleteAndUnpublishedStagingRecoverOnRestart() async throws {
        let fixture = try Fixture(); defer { fixture.cleanup() }
        let deleting = fixture.store { if $0 == .deletionRenamed { throw Injected.stop } }
        let metadata = fixture.metadata()
        _ = try await deleting.create(metadata: metadata, initialRecords: [record("private")])
        do { try await deleting.delete(threadID: metadata.id, expectedRevision: metadata.revision + 1); XCTFail("Injection") }
        catch { XCTAssertTrue(error is Injected) }
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.chat(metadata.id).path))
        let reopened = fixture.store(); try await reopened.prepare()
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: fixture.root.appendingPathComponent("chats-v2/.trash").path).isEmpty)
        let staging = fixture.store { if $0 == .stagingSynced { throw Injected.stop } }
        let unpublished = fixture.metadata()
        do { _ = try await staging.create(metadata: unpublished, initialRecords: [record("unpublished")]); XCTFail("Injection") }
        catch { XCTAssertTrue(error is Injected) }
        let fresh = fixture.store(); try await fresh.prepare()
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: fixture.root.appendingPathComponent("chats-v2/.staging").path).isEmpty)
        let remaining = try await fresh.list()
        XCTAssertTrue(remaining.isEmpty)
    }

    func testStartupLeavesStrayLegacyDirectoryUntouched() async throws {
        let fixture = try Fixture(); defer { fixture.cleanup() }
        let legacy = fixture.root.appendingPathComponent("chats")
        try FileManager.default.createDirectory(at: legacy, withIntermediateDirectories: false,
                                                 attributes: [.posixPermissions: 0o700])
        let opaque = legacy.appendingPathComponent("unknown-format")
        try Data([0, 255, 1]).write(to: opaque)
        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: opaque.path)
        try await fixture.store().prepare()
        XCTAssertTrue(FileManager.default.fileExists(atPath: opaque.path))
        let names = try FileManager.default.contentsOfDirectory(atPath: fixture.root.path)
        XCTAssertFalse(names.contains { $0.hasPrefix("chats-legacy-") })
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: opaque.path)
        XCTAssertEqual(try Data(contentsOf: opaque), Data([0, 255, 1]))
    }

    func testWrongOwnerSymlinksAndHardlinksAreRejected() async throws {
        let fixture = try Fixture(); defer { fixture.cleanup() }
        let store = fixture.store(), metadata = fixture.metadata()
        _ = try await store.create(metadata: metadata, initialRecords: [record("protected")])
        let wrong = NativeChatFolderStore(rootURL: fixture.root, ownerID: LocalProfileID())
        do { _ = try await wrong.list(); XCTFail("Wrong owner") }
        catch { XCTAssertEqual(error as? NativeChatLibraryError, .wrongOwner) }
        let log = fixture.chat(metadata.id).appendingPathComponent("messages.jsonl")
        let link = fixture.root.appendingPathComponent("hardlink")
        XCTAssertEqual(Darwin.link(log.path, link.path), 0)
        do { _ = try await store.page(threadID: metadata.id); XCTFail("Hardlinked log") }
        catch { XCTAssertEqual(error as? NativeChatLibraryError, .unsafeStorage) }
        try FileManager.default.removeItem(at: link)
        let original = try Data(contentsOf: log)
        let target = fixture.root.appendingPathComponent("target")
        try FileManager.default.moveItem(at: log, to: target)
        try FileManager.default.createSymbolicLink(at: log, withDestinationURL: target)
        do { _ = try await store.page(threadID: metadata.id); XCTFail("Symlink log") }
        catch { XCTAssertEqual(error as? NativeChatLibraryError, .unsafeStorage) }
        XCTAssertEqual(try Data(contentsOf: target), original)
    }

    func testCompleteMalformedLineIsNotTreatedAsTornTail() async throws {
        let fixture = try Fixture(); defer { fixture.cleanup() }
        let store = fixture.store(), metadata = fixture.metadata()
        _ = try await store.create(metadata: metadata)
        let handle = try FileHandle(forWritingTo: fixture.chat(metadata.id).appendingPathComponent("messages.jsonl"))
        try handle.write(contentsOf: Data("not-json\n".utf8)); try handle.close()
        do { _ = try await store.metadata(threadID: metadata.id); XCTFail("Silently skipped malformed complete record") }
        catch { XCTAssertFalse(error is Injected) }
    }

    func testTransactionsCannotHideMessagesBeyondTwoAndIDsAreUnique() async throws {
        let fixture = try Fixture(); defer { fixture.cleanup() }
        let store = fixture.store(), metadata = fixture.metadata()
        let message = try NativeChatMessageRecord(role: .user, content: "one")
        _ = try await store.create(metadata: metadata)
        let oversized = NativeChatFolderTransaction(messages: [message, message, message], updatedAtMilliseconds: 2_000)
        do { _ = try await store.append(threadID: metadata.id, transaction: oversized, expectedRevision: 1); XCTFail("Three-message record") }
        catch { XCTAssertEqual(error as? NativeChatLibraryError, .invalidMessage) }
        let first = NativeChatFolderTransaction(messages: [message], updatedAtMilliseconds: 2_000)
        let appended = try await store.append(threadID: metadata.id, transaction: first, expectedRevision: 1)
        let duplicate = NativeChatFolderTransaction(messages: [message], updatedAtMilliseconds: 2_000)
        do { _ = try await store.append(threadID: metadata.id, transaction: duplicate, expectedRevision: appended.metadata.revision); XCTFail("Duplicate message") }
        catch { XCTAssertEqual(error as? NativeChatLibraryError, .duplicateMessageID) }
    }

    func testTwoStoresSerializeCASOnSameChat() async throws {
        let fixture = try Fixture(); defer { fixture.cleanup() }
        let first = fixture.store(), second = fixture.store(), metadata = fixture.metadata()
        _ = try await first.create(metadata: metadata)
        let a = try record("a"), b = try record("b")
        let results = await withTaskGroup(of: Bool.self, returning: [Bool].self) { group in
            group.addTask { do { _ = try await first.append(threadID: metadata.id, transaction: a, expectedRevision: 1); return true } catch { return false } }
            group.addTask { do { _ = try await second.append(threadID: metadata.id, transaction: b, expectedRevision: 1); return true } catch { return false } }
            var values: [Bool] = []; for await value in group { values.append(value) }; return values
        }
        XCTAssertEqual(results.filter { $0 }.count, 1)
        let saved = try await first.metadata(threadID: metadata.id)
        XCTAssertEqual(saved.messageCount, 1)
    }

    func testContextCheckpointLivesAndDeletesWithItsChat() async throws {
        let fixture = try Fixture(); defer { fixture.cleanup() }
        let store = fixture.store(), metadata = fixture.metadata(), transaction = try record("prefix")
        let created = try await store.create(metadata: metadata, initialRecords: [transaction])
        let checkpoint = try NativeChatContextCheckpoint(threadID: metadata.id,
            sourceThreadRevision: created.metadata.revision, throughMessageID: transaction.messages[0].id,
            sourceDigest: Data(repeating: 1, count: 32), summary: "A summary", createdAtMilliseconds: 2_000)
        try await store.writeContextCheckpoints(threadID: metadata.id, checkpoints: [checkpoint], expectedRevision: created.metadata.revision)
        let reopened = fixture.store()
        let loaded = try await reopened.readContextCheckpoints(threadID: metadata.id)
        XCTAssertEqual(loaded, [checkpoint])
        try await reopened.delete(threadID: metadata.id, expectedRevision: created.metadata.revision)
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.chat(metadata.id).path))
    }

    func testAutomaticTitleRecoversAndUserDefinedTitleWins() async throws {
        let fixture = try Fixture(); defer { fixture.cleanup() }
        let store = fixture.store { if $0 == .logSynced { throw Injected.stop } }
        let metadata = fixture.metadata()
        _ = try await store.create(metadata: metadata)
        let transaction = NativeChatFolderTransaction(messages: try record("first prompt").messages,
            updatedAtMilliseconds: 2_000, automaticTitle: "Derived title")
        do { _ = try await store.append(threadID: metadata.id, transaction: transaction, expectedRevision: 1); XCTFail("Injection") }
        catch { XCTAssertTrue(error is Injected) }
        let reopened = fixture.store()
        var recovered = try await reopened.metadata(threadID: metadata.id)
        XCTAssertEqual(recovered.title, "Derived title")
        recovered.title = "My title"; recovered.titleIsUserDefined = true
        recovered.pinned = true; recovered.archived = true
        let renamed = try await reopened.updateMetadata(recovered, expectedRevision: recovered.revision)
        let next = NativeChatFolderTransaction(updatedAtMilliseconds: 2_001, automaticTitle: "Must not replace")
        let result = try await reopened.append(threadID: metadata.id, transaction: next, expectedRevision: renamed.revision)
        XCTAssertEqual(result.metadata.title, "My title")
        XCTAssertTrue(result.metadata.pinned)
        XCTAssertTrue(result.metadata.archived)
    }

    func testBranchStreamsPrefixBeforeExactTargetAndPublishesSubmittedPrompt() async throws {
        let fixture = try Fixture(); defer { fixture.cleanup() }
        let store = fixture.store(), metadata = fixture.metadata()
        let records = try (0..<80).map { try record("source \($0)") }
        let original = try await store.create(metadata: metadata, initialRecords: records)
        let target = records[65].messages[0]
        let submitted = try NativeChatMessageRecord(role: .user, content: "edited target", createdAt: Date(timeIntervalSince1970: 3))
        let branch = NativeChatFolderMetadata(ownerID: fixture.owner, title: "Branch", createdAtMilliseconds: 3_000)
        let result = try await store.clonePrefix(sourceThreadID: metadata.id, target: target,
            expectedSourceRevision: original.metadata.revision, metadata: branch, submitted: submitted)
        XCTAssertEqual(result.metadata.messageCount, 66)
        var cursor = result.page.nextBefore
        var recordsBackwards = result.page.records
        while let before = cursor {
            let page = try await store.page(threadID: branch.id, before: before)
            recordsBackwards += page.records; cursor = page.nextBefore
        }
        let messages = recordsBackwards.reversed().flatMap(\.messages)
        XCTAssertEqual(messages.map(\.content), (0..<65).map { "source \($0)" } + ["edited target"])
        XCTAssertEqual(messages.last, submitted)
        XCTAssertTrue(Set(messages.dropLast().map(\.id)).isDisjoint(with: records.flatMap(\.messages).map(\.id)))
        XCTAssertTrue(messages.dropLast().allSatisfy { $0.createdAtMilliseconds == 3_000 })
        let unchanged = try await store.metadata(threadID: metadata.id)
        XCTAssertEqual(unchanged, original.metadata)
        let wrongTarget = try NativeChatMessageRecord(id: target.id, role: target.role,
            content: "changed since preview", createdAtMilliseconds: target.createdAtMilliseconds)
        let rejected = fixture.metadata()
        do { _ = try await store.clonePrefix(sourceThreadID: metadata.id, target: wrongTarget,
                expectedSourceRevision: original.metadata.revision, metadata: rejected, submitted: submitted)
            XCTFail("Cloned a changed target")
        } catch { XCTAssertEqual(error as? NativeChatLibraryError, .staleThread) }
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.chat(rejected.id).path))
        do { _ = try await store.clonePrefix(sourceThreadID: metadata.id, target: target,
                expectedSourceRevision: original.metadata.revision - 1, metadata: fixture.metadata(), submitted: submitted)
            XCTFail("Cloned a stale source revision")
        } catch { XCTAssertEqual(error as? NativeChatLibraryError, .staleThread) }
    }

    func testLifetimeLeaseIsExclusiveIdempotentAndReleasedOnDeinit() async throws {
        let fixture = try Fixture(); defer { fixture.cleanup() }
        var holder: NativeChatFolderStore? = fixture.store()
        weak var released = holder
        try await holder!.acquireSession()
        try await holder!.acquireSession()
        let contender = fixture.store()
        do { try await contender.acquireSession(); XCTFail("Second actor acquired an active session") }
        catch { XCTAssertEqual(error as? NativeChatLibraryError, .lockTimedOut) }
        let wrongOwner = NativeChatFolderStore(rootURL: fixture.root, ownerID: LocalProfileID())
        do { try await wrongOwner.acquireSession(); XCTFail("Wrong owner acquired session") }
        catch { XCTAssertEqual(error as? NativeChatLibraryError, .wrongOwner) }
        holder = nil
        XCTAssertNil(released)
        try await contender.acquireSession()
        try await contender.prepare()
        let created = try await contender.create(metadata: fixture.metadata())
        XCTAssertEqual(created.metadata.messageCount, 0)
    }

    func testSessionAcquisitionDoesNotRunCleanupBeforeLeaseAdmission() async throws {
        let fixture = try Fixture(); defer { fixture.cleanup() }
        let holder = fixture.store()
        try await holder.acquireSession()
        let staged = fixture.root.appendingPathComponent("chats-v2/.staging/\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: staged, withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700])
        let contender = fixture.store()
        do { try await contender.acquireSession(); XCTFail("Active session admitted") }
        catch { XCTAssertEqual(error as? NativeChatLibraryError, .lockTimedOut) }
        XCTAssertTrue(FileManager.default.fileExists(atPath: staged.path))
        try await holder.prepare()
        XCTAssertFalse(FileManager.default.fileExists(atPath: staged.path))
    }

    func testSessionLeaseRejectsSymlinkWithoutTouchingTarget() async throws {
        let fixture = try Fixture(); defer { fixture.cleanup() }
        let store = fixture.store()
        try await store.prepare()
        let target = fixture.root.appendingPathComponent("session-target")
        let bytes = Data("must remain unchanged".utf8)
        try bytes.write(to: target)
        let lock = fixture.root.appendingPathComponent("chats-v2/.session.lock")
        try FileManager.default.createSymbolicLink(at: lock, withDestinationURL: target)
        do { try await store.acquireSession(); XCTFail("Followed symlink session lock") }
        catch { XCTAssertEqual(error as? NativeChatLibraryError, .unsafeStorage) }
        XCTAssertEqual(try Data(contentsOf: target), bytes)
    }

    func testEvictedDedupeIndexRebuildsWithoutLosingRetryIdentity() async throws {
        let fixture = try Fixture(); defer { fixture.cleanup() }
        let store = fixture.store(), first = fixture.metadata()
        let transaction = try record("first chat")
        let original = try await store.create(metadata: first, initialRecords: [transaction])
        _ = try await store.create(metadata: fixture.metadata(), initialRecords: [record("second chat")])
        _ = try await store.create(metadata: fixture.metadata(), initialRecords: [record("third chat")])
        let retry = try await store.append(threadID: first.id, transaction: transaction, expectedRevision: 1)
        XCTAssertEqual(retry.metadata, original.metadata)
        let duplicate = NativeChatFolderTransaction(messages: transaction.messages, updatedAtMilliseconds: 2_000)
        do { _ = try await store.append(threadID: first.id, transaction: duplicate, expectedRevision: original.metadata.revision)
            XCTFail("Rebuilt index forgot message IDs")
        } catch { XCTAssertEqual(error as? NativeChatLibraryError, .duplicateMessageID) }
        let next = try await store.append(threadID: first.id, transaction: record("next"), expectedRevision: original.metadata.revision)
        XCTAssertEqual(next.metadata.messageCount, 2)
    }

    func testEmptyCreatePublicationRetryIsBoundToExactOperation() async throws {
        let fixture = try Fixture(); defer { fixture.cleanup() }
        let store = fixture.store { if $0 == .chatPublished { throw Injected.stop } }
        let metadata = fixture.metadata(), operationID = UUID()
        do { _ = try await store.create(metadata: metadata, operationID: operationID); XCTFail("Injection") }
        catch { XCTAssertTrue(error is Injected) }
        let reopened = fixture.store()
        let retry = try await reopened.create(metadata: metadata, operationID: operationID)
        XCTAssertEqual(retry.metadata.operationID, operationID)
        XCTAssertEqual(retry.metadata.operationDigest?.count, 32)
        XCTAssertEqual(retry.metadata.messageCount, 0)
        let chats = try await reopened.list()
        XCTAssertEqual(chats.count, 1)
        var changed = metadata; changed.title = "Changed intent"
        do { _ = try await reopened.create(metadata: changed, operationID: operationID); XCTFail("Changed create intent") }
        catch { XCTAssertEqual(error as? NativeChatLibraryError, .staleThread) }
        do { _ = try await reopened.create(metadata: metadata, operationID: UUID()); XCTFail("Different create operation") }
        catch { XCTAssertEqual(error as? NativeChatLibraryError, .staleThread) }
        do { _ = try await reopened.create(metadata: metadata); XCTFail("Unproved duplicate create") }
        catch { XCTAssertEqual(error as? NativeChatLibraryError, .duplicateThreadID) }
    }

    func testCreatePublicationRetryRejectsChangedInitialRecord() async throws {
        let fixture = try Fixture(); defer { fixture.cleanup() }
        let store = fixture.store(), metadata = fixture.metadata(), operationID = UUID()
        let first = try record("original")
        let created = try await store.create(metadata: metadata, initialRecords: [first], operationID: operationID)
        let retry = try await store.create(metadata: metadata, initialRecords: [first], operationID: operationID)
        XCTAssertEqual(retry, created)
        let changed = try record("different", id: first.id)
        do { _ = try await store.create(metadata: metadata, initialRecords: [changed], operationID: operationID)
            XCTFail("Reused create operation for different records")
        } catch { XCTAssertEqual(error as? NativeChatLibraryError, .staleThread) }
    }

    func testBranchPublicationRetrySucceedsAfterSourceDeletion() async throws {
        let fixture = try Fixture(); defer { fixture.cleanup() }
        let base = fixture.store(), source = fixture.metadata()
        let prefix = try record("prefix"), target = try record("target")
        let original = try await base.create(metadata: source, initialRecords: [prefix, target])
        let operationID = UUID()
        let submitted = try NativeChatMessageRecord(role: .user, content: "edited", createdAt: Date(timeIntervalSince1970: 2))
        var branch = fixture.metadata()
        branch.updatedAtMilliseconds = submitted.createdAtMilliseconds
        let failing = fixture.store { if $0 == .chatPublished { throw Injected.stop } }
        do { _ = try await failing.clonePrefix(sourceThreadID: source.id, target: target.messages[0],
                expectedSourceRevision: original.metadata.revision, metadata: branch, submitted: submitted, operationID: operationID)
            XCTFail("Injection")
        } catch { XCTAssertTrue(error is Injected) }
        try await base.delete(threadID: source.id, expectedRevision: original.metadata.revision)
        let replay = try await base.clonePrefix(sourceThreadID: source.id, target: target.messages[0],
            expectedSourceRevision: original.metadata.revision, metadata: branch, submitted: submitted, operationID: operationID)
        XCTAssertEqual(replay.metadata.messageCount, 2)
        XCTAssertEqual(replay.metadata.operationID, operationID)
        XCTAssertEqual(replay.page.records.first?.messages, [submitted])
        let changed = try NativeChatMessageRecord(role: .user, content: "different", createdAt: submitted.createdAt)
        do { _ = try await base.clonePrefix(sourceThreadID: source.id, target: target.messages[0],
                expectedSourceRevision: original.metadata.revision, metadata: branch, submitted: changed, operationID: operationID)
            XCTFail("Changed branch intent")
        } catch { XCTAssertEqual(error as? NativeChatLibraryError, .staleThread) }
    }

    func testExplicitDeleteRetrySucceedsOnlyForAbsentOrCurrentTarget() async throws {
        let fixture = try Fixture(); defer { fixture.cleanup() }
        let store = fixture.store { if $0 == .deletionRenamed { throw Injected.stop } }
        let metadata = fixture.metadata(), operationID = UUID()
        _ = try await store.create(metadata: metadata)
        do { try await store.delete(threadID: metadata.id, expectedRevision: metadata.revision, operationID: operationID); XCTFail("Injection") }
        catch { XCTAssertTrue(error is Injected) }
        let reopened = fixture.store()
        try await reopened.delete(threadID: metadata.id, expectedRevision: metadata.revision, operationID: operationID)
        do { try await reopened.delete(threadID: metadata.id, expectedRevision: metadata.revision); XCTFail("Unproved absent target") }
        catch { XCTAssertEqual(error as? NativeChatLibraryError, .threadNotFound) }
        let fresh = fixture.metadata()
        _ = try await reopened.create(metadata: fresh)
        do { try await reopened.delete(threadID: fresh.id, expectedRevision: 2, operationID: operationID); XCTFail("Stale present target") }
        catch { XCTAssertEqual(error as? NativeChatLibraryError, .staleThread) }
        let wrong = NativeChatFolderStore(rootURL: fixture.root, ownerID: LocalProfileID())
        do { try await wrong.delete(threadID: metadata.id, expectedRevision: metadata.revision, operationID: operationID); XCTFail("Wrong root owner") }
        catch { XCTAssertEqual(error as? NativeChatLibraryError, .wrongOwner) }
    }

    func testOneHundredThousandMessageLimitIsPerChat() async throws {
        let fixture = try Fixture(); defer { fixture.cleanup() }
        let store = fixture.store(), metadata = fixture.metadata()
        var initial: [NativeChatFolderTransaction] = []
        for index in 0..<50_000 {
            let messages = try (0..<2).map { part in
                try NativeChatMessageRecord(role: .user, content: "\(index):\(part)", createdAt: Date(timeIntervalSince1970: 2))
            }
            initial.append(NativeChatFolderTransaction(messages: messages, updatedAtMilliseconds: 2_000))
        }
        let full = try await store.create(metadata: metadata, initialRecords: initial)
        XCTAssertEqual(full.metadata.messageCount, 100_000)
        XCTAssertEqual(full.page.records.count, 32)
        do { _ = try await store.append(threadID: metadata.id, transaction: record("over limit"), expectedRevision: full.metadata.revision); XCTFail("Exceeded per-chat cap") }
        catch { XCTAssertEqual(error as? NativeChatLibraryError, .messageLimit) }
        let other = try await store.create(metadata: fixture.metadata(), initialRecords: [record("independent")])
        XCTAssertEqual(other.metadata.messageCount, 1)
        let loaded = try await store.list()
        XCTAssertEqual(loaded.reduce(0) { $0 + $1.messageCount }, 100_001)
    }
}
