import Darwin
import Foundation
import FusionCore
import XCTest
@testable import FusionMac

final class NativeChatSyncSnapshotStagingTests: XCTestCase {
    func testInterruptedDownloadResumesDurablePageWithoutPublishingEarly() async throws {
        let fixture = try await Fixture()
        defer { fixture.clean() }
        let rows = (0..<101).map(Self.chat)
        let transport = SnapshotTestTransport(rows: rows, interruptOnce: true)
        let client = try fixture.client(transport)
        let coordinator = NativeChatSyncCoordinator(storage: fixture.storage)
        _ = try await coordinator.setEnabled(true, binding: fixture.binding, authorize: {})
        do {
            _ = try await coordinator.synchronize(binding: fixture.binding, client: client)
            XCTFail("Expected interrupted download")
        } catch SnapshotTestTransport.Cut.interrupted {}
        try await assertUnpublished(fixture)
        let resumed = NativeChatSyncCoordinator(storage: fixture.storage)
        _ = try await resumed.synchronize(binding: fixture.binding, client: client)
        let loaded = try await fixture.storage.load(ownerID: fixture.owner)
        XCTAssertEqual(loaded.threads.count, 101)
        let starts = await transport.initialRequests
        XCTAssertEqual(starts, 1, "Resume uses the saved lease token")
        let checkpoint = try JSONSerialization.jsonObject(with: Data(contentsOf:
            fixture.root.appendingPathComponent(".chat-sync-snapshot/checkpoint.json"))) as? [String: Any]
        XCTAssertEqual(checkpoint?["committedBytes"] as? Int, 0)
    }

    func testLateOrphanFailsBeforeAnyChatOrCursorPublishes() async throws {
        let fixture = try await Fixture()
        defer { fixture.clean() }
        var rows = (0..<100).map(Self.chat)
        rows.append(.message(.init(chatId: "missing-parent", messageId: "message", createdAt: 2_000,
            role: .assistant, text: "Orphan", reasoningSummary: nil, citations: nil,
            toolSummaries: nil, attachments: nil)))
        let coordinator = NativeChatSyncCoordinator(storage: fixture.storage)
        _ = try await coordinator.setEnabled(true, binding: fixture.binding, authorize: {})
        do {
            _ = try await coordinator.synchronize(binding: fixture.binding,
                client: fixture.client(SnapshotTestTransport(rows: rows)))
            XCTFail("Orphan snapshot must be rejected")
        } catch NativeChatSyncError.invalidResponse {}
        try await assertUnpublished(fixture)
    }

    func testCorrectedServerReplacesRejectedCompleteSnapshot() async throws {
        let fixture = try await Fixture()
        defer { fixture.clean() }
        let coordinator = NativeChatSyncCoordinator(storage: fixture.storage)
        _ = try await coordinator.setEnabled(true, binding: fixture.binding, authorize: {})
        let malformed = [Self.chat(0), Self.chat(0)]
        do {
            _ = try await coordinator.synchronize(binding: fixture.binding,
                client: fixture.client(SnapshotTestTransport(rows: malformed)))
            XCTFail("Duplicate metadata must fail validation")
        } catch NativeChatSyncError.invalidResponse {}
        try await assertUnpublished(fixture)
        let corrected = SnapshotTestTransport(rows: [Self.chat(0)])
        _ = try await NativeChatSyncCoordinator(storage: fixture.storage).synchronize(binding: fixture.binding,
            client: fixture.client(corrected))
        let requests = await corrected.initialRequests
        XCTAssertEqual(requests, 1)
        let loaded = try await fixture.storage.load(ownerID: fixture.owner)
        XCTAssertEqual(loaded.threads.count, 1)
    }

    func testConsumedSnapshotCannotReplayAfterNewerJournalAndFullResync() async throws {
        let fixture = try await Fixture()
        defer { fixture.clean() }
        let coordinator = NativeChatSyncCoordinator(storage: fixture.storage)
        _ = try await coordinator.setEnabled(true, binding: fixture.binding, authorize: {})
        let original = SnapshotTestTransport(rows: [Self.chat(0)])
        _ = try await coordinator.synchronize(binding: fixture.binding, client: fixture.client(original))
        let generation = await original.snapshotID
        // Simulate a consumed snapshot left by a crash, then a journal advanced by a newer feed.
        do {
            let staged = try NativeChatSyncSnapshotStaging(root: fixture.root, binding: fixture.binding)
            try staged.append(.init(snapshotId: UUID(), capturedAt: 1_000, expiresAt: 901_000,
                entries: [.tombstone(.init(chatId: "chat-0", revision: String(repeating: "2", count: 64), deletedAt: 2_000))],
                hasMore: false, nextPageToken: nil, cursor: "\(generation):1"))
        }
        let journalURL = fixture.root.appendingPathComponent("chat-sync-v1.json")
        var journal = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: journalURL)) as? [String: Any])
        journal["cursor"] = "\(generation):2"
        try JSONSerialization.data(withJSONObject: journal).write(to: journalURL)
        let corrected = SnapshotTestTransport(rows: [Self.chat(0)])
        _ = try await NativeChatSyncCoordinator(storage: fixture.storage).synchronize(binding: fixture.binding,
            client: fixture.client(corrected))
        let requests = await corrected.initialRequests
        XCTAssertEqual(requests, 1, "Full resync must fetch instead of replaying an already-consumed tombstone")
        let loaded = try await fixture.storage.load(ownerID: fixture.owner)
        XCTAssertEqual(loaded.threads.count, 1)
        let trash = try await fixture.storage.syncTombstones()
        XCTAssertTrue(trash.isEmpty)
    }

    func testCompletedSnapshotMatchingSourceCursorIsDiscarded() async throws {
        let fixture = try await Fixture()
        defer { fixture.clean() }
        let cursor = "\(UUID()):0"
        do {
            let staged = try NativeChatSyncSnapshotStaging(root: fixture.root, binding: fixture.binding, sourceCursor: cursor)
            try staged.append(.init(snapshotId: UUID(), capturedAt: 1_000, expiresAt: 901_000,
                entries: [], hasMore: false, nextPageToken: nil, cursor: cursor))
        }
        let resumed = try NativeChatSyncSnapshotStaging(root: fixture.root, binding: fixture.binding, sourceCursor: cursor)
        XCTAssertNil(resumed.cursor)
        XCTAssertNil(resumed.pageToken)
        XCTAssertEqual(resumed.entryBytes, 0)
    }

    func testOwnerChatOverflowLeavesExistingLibraryAndCursorUnchanged() async throws {
        let fixture = try await Fixture()
        defer { fixture.clean() }
        let id = UUID()
        _ = try await fixture.storage.mergeSyncSnapshot(.init(chat: .init(chatId: id, revision: 1,
            title: "Keep this local chat", createdAt: 1_000, updatedAt: 2_000, pinned: false, archived: false),
            messages: [.init(chatId: id, messageId: UUID(), createdAt: 2_000, role: .user, text: "Local bytes")]),
            expectedLocalRevision: nil)
        let before = try await fixture.storage.syncSnapshot(threadID: id)
        let coordinator = NativeChatSyncCoordinator(storage: fixture.storage)
        _ = try await coordinator.setEnabled(true, binding: fixture.binding, authorize: {})
        do {
            _ = try await coordinator.synchronize(binding: fixture.binding,
                client: fixture.client(SnapshotTestTransport(rows: (0...NativeChatSyncLimits.maxChats).map(Self.chat))))
            XCTFail("Owner above the envelope must be rejected")
        } catch NativeChatSyncError.limit {}
        let after = try await fixture.storage.syncSnapshot(threadID: id)
        XCTAssertEqual(after, before)
        let loaded = try await fixture.storage.load(ownerID: fixture.owner)
        XCTAssertEqual(loaded.threads.map(\.id), [id])
        try assertNoCursor(fixture)
    }

    func testUncommittedSpoolTailIsNotReplayedAfterRestart() async throws {
        let fixture = try await Fixture()
        defer { fixture.clean() }
        let snapshotID = UUID()
        do {
            let staging = try NativeChatSyncSnapshotStaging(root: fixture.root, binding: fixture.binding)
            try staging.append(.init(snapshotId: snapshotID, capturedAt: 1_000, expiresAt: 901_000,
                entries: [Self.chat(0)], hasMore: true, nextPageToken: "saved", cursor: nil))
        }
        let file = try FileHandle(forWritingTo: fixture.root.appendingPathComponent(".chat-sync-snapshot/entries.jsonl"))
        try file.seekToEnd()
        try file.write(contentsOf: Data("uncommitted interrupted page".utf8))
        try file.close()
        let staging = try NativeChatSyncSnapshotStaging(root: fixture.root, binding: fixture.binding)
        XCTAssertEqual(staging.pageToken, "saved")
        XCTAssertEqual(staging.chatCount, 1)
        try staging.append(.init(snapshotId: snapshotID, capturedAt: 1_000, expiresAt: 901_000,
            entries: [Self.chat(1)], hasMore: false, nextPageToken: nil, cursor: "\(UUID()):2"))
        XCTAssertEqual(staging.chatCount, 2)
        XCTAssertEqual(try staging.entries(for: "chat-1"), [Self.chat(1)])
    }

    private static func chat(_ index: Int) -> NativeChatSyncEntry {
        .chat(.init(chatId: "chat-\(index)", revision: String(repeating: "1", count: 64), title: "Fixture \(index)",
            createdAt: 1_000, updatedAt: 2_000, pinned: false, archived: false, summary: nil))
    }

    private func assertUnpublished(_ fixture: Fixture) async throws {
        let loaded = try await fixture.storage.load(ownerID: fixture.owner)
        XCTAssertTrue(loaded.threads.isEmpty)
        try assertNoCursor(fixture)
    }

    private func assertNoCursor(_ fixture: Fixture) throws {
        let journal = try JSONSerialization.jsonObject(with: Data(contentsOf:
            fixture.root.appendingPathComponent("chat-sync-v1.json"))) as? [String: Any]
        XCTAssertNil(journal?["cursor"])
        XCTAssertNil(journal?["lastSync"])
    }

    private struct Fixture {
        let root: URL
        let owner = LocalProfileID()
        let storage: NativeChatFolderThreadStorage
        let session: NativeSession
        var binding: NativeChatSyncCoordinator.Binding { .init(key: session.key, profile: owner) }

        init() async throws {
            root = URL(fileURLWithPath: "/private/tmp", isDirectory: true)
                .appendingPathComponent("fusion-sync-spool-test-\(UUID())")
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false,
                attributes: [.posixPermissions: 0o700])
            storage = NativeChatFolderThreadStorage(rootURL: root, owner: owner)
            _ = try await storage.load(ownerID: owner)
            session = try NativeSession(issuer: NativeIssuer("https://sync.example.invalid"), sessionId: UUID(),
                account: NativeAccount(ownerId: "staging-fixture", displayName: "Synthetic", email: "fixture@example.invalid",
                    organizationId: nil), expiresAt: .now + 600, capabilities: NativeCapability.allCases, consentScopes: [.chatSync])
        }

        func client(_ transport: SnapshotTestTransport) throws -> NativeChatSyncClient {
            NativeChatSyncClient(grant: .init(session: session,
                accessToken: try NativeAccessToken("fna1_" + String(repeating: "q", count: 43))),
                transport: transport, authorize: {}, now: { .now })
        }
        func clean() { try? FileManager.default.trashItem(at: root, resultingItemURL: nil) }
    }
}

private actor SnapshotTestTransport: NativeHTTPTransport {
    enum Cut: Error { case interrupted }
    private struct Page: Encodable {
        let snapshotId: UUID
        let capturedAt = 1_000
        let expiresAt = 901_000
        let entries: [NativeChatSyncEntry]
        let hasMore: Bool
        let nextPageToken: String?
        let cursor: String?
    }
    let snapshotID = UUID()
    let rows: [NativeChatSyncEntry]
    var interruptOnce: Bool
    private(set) var initialRequests = 0
    init(rows: [NativeChatSyncEntry], interruptOnce: Bool = false) {
        self.rows = rows; self.interruptOnce = interruptOnce
    }
    func send(_ request: URLRequest, maximumResponseBytes: Int) async throws -> NativeHTTPResult {
        let url = try XCTUnwrap(request.url)
        XCTAssertEqual(request.httpMethod, "GET")
        let query = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        if query.contains(where: { $0.name == "cursor" }) {
            return .init(statusCode: 409, url: url, mimeType: "application/json",
                data: Data(#"{"error":{"code":"cursor_invalid"}}"#.utf8))
        }
        let token = query.first(where: { $0.name == "pageToken" })?.value
        if token == nil { initialRequests += 1 }
        if token != nil, interruptOnce { interruptOnce = false; throw Cut.interrupted }
        let start = token.flatMap(Int.init) ?? 0
        let end = min(start + 100, rows.count)
        let more = end < rows.count
        let data = try NativeChatSyncLimits.encoder().encode(Page(snapshotId: snapshotID,
            entries: Array(rows[start..<end]), hasMore: more, nextPageToken: more ? String(end) : nil,
            cursor: more ? nil : "\(snapshotID):\(rows.count)"))
        XCTAssertLessThanOrEqual(data.count, maximumResponseBytes)
        return .init(statusCode: 200, url: url, mimeType: "application/json", data: data)
    }
}
