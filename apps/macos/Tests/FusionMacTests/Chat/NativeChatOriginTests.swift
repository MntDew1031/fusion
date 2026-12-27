import Foundation
import FusionCore
import XCTest
@testable import FusionMac

/// Where a chat came from decides whether this Mac may show it on linked devices.
final class NativeChatOriginTests: XCTestCase {
    func testAChatMadeHereAndAReceivedChatAreToldApartAfterARestart() async throws {
        let fixture = try Fixture(); defer { fixture.remove() }
        let storage = NativeChatFolderThreadStorage(rootURL: fixture.root, owner: fixture.owner)
        let loaded = try await storage.load(ownerID: fixture.owner)
        let thread = try NativeChatThreadRecord(createdAt: Date(timeIntervalSince1970: 1))
        _ = try await storage.mutate(ownerID: fixture.owner, mutationID: .init(sequence: 1),
            mutation: .create(thread: thread, expectedGeneration: loaded.generation))
        let received = fixture.snapshot()
        _ = try await fixture.store.mergeSyncSnapshot(received, expectedLocalRevision: nil)

        let made = try await fixture.store.metadata(threadID: thread.id)
        let other = try await fixture.store.metadata(threadID: received.chat.chatId)
        XCTAssertEqual(made.madeElsewhere, false)
        XCTAssertEqual(other.madeElsewhere, true)
    }

    func testLaterChangesKeepTheMark() async throws {
        let fixture = try Fixture(); defer { fixture.remove() }
        let store = fixture.store, first = fixture.snapshot()
        _ = try await store.mergeSyncSnapshot(first, expectedLocalRevision: nil)
        var head = try await store.metadata(threadID: first.chat.chatId)
        head.title = "Renamed here"
        head = try await store.updateMetadata(head, expectedRevision: head.revision)
        XCTAssertEqual(head.madeElsewhere, true)
        let more = NativeChatSyncMessage(chatId: head.id, messageId: UUID(), createdAt: 3_000, role: .user, text: "three")
        _ = try await store.mergeSyncSnapshot(fixture.snapshot(first, messages: first.messages + [more]),
                                              expectedLocalRevision: head.revision)
        let merged = try await store.metadata(threadID: head.id)
        XCTAssertEqual(merged.messageCount, 3)
        XCTAssertEqual(merged.madeElsewhere, true)
    }

    func testAChangeFromAnotherDeviceDoesNotMakeALocalChatForeign() async throws {
        let fixture = try Fixture(); defer { fixture.remove() }
        let store = fixture.store, id = UUID()
        var made = NativeChatFolderMetadata(ownerID: fixture.owner, id: id, title: "Synced", createdAtMilliseconds: 1_000)
        made.madeElsewhere = false
        let saved = try await store.create(metadata: made).metadata
        _ = try await store.mergeSyncSnapshot(fixture.snapshot(id: id), expectedLocalRevision: saved.revision)
        let merged = try await store.metadata(threadID: id)
        XCTAssertEqual(merged.messageCount, 2)
        XCTAssertEqual(merged.madeElsewhere, false)
    }

    func testAConflictedCopyIsForeign() async throws {
        let fixture = try Fixture(); defer { fixture.remove() }
        let store = fixture.store, first = fixture.snapshot()
        _ = try await store.mergeSyncSnapshot(first, expectedLocalRevision: nil)
        let head = try await store.metadata(threadID: first.chat.chatId)
        let changed = NativeChatSyncMessage(chatId: head.id, messageId: first.messages[0].messageId,
                                            createdAt: 1_000, role: .user, text: "different")
        let result = try await store.mergeSyncSnapshot(fixture.snapshot(first, messages: [changed, first.messages[1]]),
                                                       expectedLocalRevision: head.revision)
        guard case .conflictedCopy(let copy) = result else { return XCTFail("No conflicted copy") }
        let saved = try await store.metadata(threadID: copy)
        XCTAssertEqual(saved.madeElsewhere, true)
    }

    func testABranchComesFromWhereItsChatCameFrom() async throws {
        let fixture = try Fixture(); defer { fixture.remove() }
        let store = fixture.store, first = fixture.snapshot()
        _ = try await store.mergeSyncSnapshot(first, expectedLocalRevision: nil)
        let source = try await store.snapshot(threadID: first.chat.chatId)
        let target = try XCTUnwrap(source.page.records.flatMap(\.messages).first { $0.content == "two" })
        let branch = NativeChatFolderMetadata(ownerID: fixture.owner, title: "Branch", createdAtMilliseconds: 5_000)
        let saved = try await store.clonePrefixThroughMessage(sourceThreadID: source.metadata.id, target: target,
            expectedSourceRevision: source.metadata.revision, metadata: branch, operationID: UUID())
        XCTAssertEqual(saved.metadata.madeElsewhere, true)
    }

    /// Saved data of 507 has no mark, and 507 drops it when it saves a chat. Both mean unknown.
    func testDataWithoutTheMarkOpensAndMeansUnknown() async throws {
        let fixture = try Fixture(); defer { fixture.remove() }
        let first = fixture.snapshot()
        _ = try await fixture.store.mergeSyncSnapshot(first, expectedLocalRevision: nil)
        let file = fixture.root.appending(path: "chats-v2/\(first.chat.chatId.uuidString)/meta.json")
        var fields = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any])
        XCTAssertEqual(fields.removeValue(forKey: "madeElsewhere") as? Bool, true)
        let bytes = try JSONSerialization.data(withJSONObject: fields)
        let handle = try FileHandle(forWritingTo: file)
        try handle.truncate(atOffset: 0); try handle.write(contentsOf: bytes); try handle.close()

        let head = try await fixture.store.metadata(threadID: first.chat.chatId)
        XCTAssertNil(head.madeElsewhere)
        let saved = try await fixture.store.updateMetadata(head, expectedRevision: head.revision)
        XCTAssertNil(saved.madeElsewhere)
        let written = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any])
        XCTAssertNil(written["madeElsewhere"], "An unknown origin is not written")
    }

    /// A create that is repeated after an update must still match what the older version saved.
    func testTheMarkDoesNotChangeARepeatedCreate() async throws {
        let fixture = try Fixture(); defer { fixture.remove() }
        let operation = UUID()
        var head = NativeChatFolderMetadata(ownerID: fixture.owner, createdAtMilliseconds: 1_000)
        let first = try await fixture.store.create(metadata: head, operationID: operation)
        head.madeElsewhere = false
        let again = try await fixture.store.create(metadata: head, operationID: operation)
        XCTAssertEqual(again.metadata, first.metadata)
    }

    private struct Fixture {
        let root = URL(fileURLWithPath: "/private/tmp/fusion-origin-\(UUID().uuidString)", isDirectory: true)
        let owner = LocalProfileID()
        var store: NativeChatFolderStore { .init(rootURL: root, ownerID: owner) }
        init() throws {
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false,
                                                    attributes: [.posixPermissions: 0o700])
        }
        func remove() { try? FileManager.default.removeItem(at: root) }
        func snapshot(id: UUID = UUID()) -> NativeChatSyncSnapshot {
            .init(chat: .init(chatId: id, revision: 1, title: "Synced", createdAt: 1_000, updatedAt: 2_000,
                              pinned: false, archived: false),
                  messages: ["one", "two"].enumerated().map { index, text in
                .init(chatId: id, messageId: UUID(), createdAt: 1_000 + Int64(index),
                      role: index == 0 ? .user : .assistant, text: text)
            })
        }
        func snapshot(_ old: NativeChatSyncSnapshot, messages: [NativeChatSyncMessage]) -> NativeChatSyncSnapshot {
            .init(chat: .init(chatId: old.chat.chatId, revision: 2, title: old.chat.title, createdAt: old.chat.createdAt,
                              updatedAt: 3_000, pinned: false, archived: false), messages: messages)
        }
    }
}
