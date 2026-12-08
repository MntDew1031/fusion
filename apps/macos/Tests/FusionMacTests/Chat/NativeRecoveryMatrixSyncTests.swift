import Foundation
import FusionCore
import XCTest
@testable import FusionMac

/// 72Z rows 3 and 10. Every path, identity, token and transport is synthetic.
/// Offline/online is injected at HTTP; this does not claim OS wake or UI coverage.
final class NativeRecoveryMatrixSyncTests: XCTestCase {
    func testOfflinePendingPushUsesCommittedReceiptWithoutDispatchingTwice() async throws {
        try await checkPendingRecovery(committedBeforeDisconnect: true)
    }

    func testOfflinePendingPushReplaysIdenticalBytesWhenReceiptIsMissing() async throws {
        try await checkPendingRecovery(committedBeforeDisconnect: false)
    }

    func testEditDuringRepeatedReceiptOutagesSurvivesReopenAndUploadsOnce() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        try await fixture.seedLocal(includeOfflineMessage: true)
        let transport = MatrixSyncTransport(rows: fixture.rows(), commitBeforeCut: true)
        let client = try fixture.client(transport)
        let original = NativeChatSyncCoordinator(storage: fixture.storage)
        _ = try await original.setEnabled(true, binding: fixture.binding, authorize: {})
        do {
            _ = try await original.synchronize(binding: fixture.binding, client: client)
            XCTFail("The first push must lose its committed response")
        } catch MatrixSyncTransport.Cut.disconnected { }
        let pending = try XCTUnwrap(fixture.journal().pending)
        let checkpoint = try Data(contentsOf: fixture.journalURL)
        let laterID = UUID()
        let current = try await fixture.storage.syncSnapshot(threadID: fixture.chatID)
        _ = try await fixture.storage.mergeSyncSnapshot(.init(chat: .init(chatId: fixture.chatID,
            revision: current.chat.revision, title: current.chat.title, createdAt: current.chat.createdAt,
            updatedAt: 4_000, pinned: false, archived: false), messages: [
                .init(chatId: fixture.chatID, messageId: laterID, createdAt: 4_000,
                      role: .user, text: "Second edit while receipt is unavailable")
            ]), expectedLocalRevision: current.chat.revision)
        let localBefore = try await fixture.storage.syncSnapshot(threadID: fixture.chatID)

        await transport.setOffline(true)
        for _ in 0..<2 {
            let reopened = NativeChatSyncCoordinator(storage: fixture.storage)
            do {
                _ = try await reopened.synchronize(binding: fixture.binding, client: client)
                XCTFail("Receipt lookup must remain offline")
            } catch MatrixSyncTransport.Cut.disconnected { }
            XCTAssertEqual(try Data(contentsOf: fixture.journalURL), checkpoint)
            let retained = try await fixture.storage.syncSnapshot(threadID: fixture.chatID)
            XCTAssertEqual(retained, localBefore)
        }

        await transport.setOffline(false)
        let recovered = NativeChatSyncCoordinator(storage: fixture.storage)
        _ = try await recovered.synchronize(binding: fixture.binding, client: client)
        _ = try await recovered.synchronize(binding: fixture.binding, client: client)
        let final = try await fixture.storage.syncSnapshot(threadID: fixture.chatID)
        XCTAssertEqual(final, localBefore)
        XCTAssertEqual(final.messages.map(\.messageId), [fixture.baseID, fixture.localID, laterID])
        XCTAssertNil(try fixture.journal().pending)
        let audit = await transport.audit()
        XCTAssertEqual(audit.posts.count, 2, "Only the original push and the later edit may be posted")
        XCTAssertEqual(audit.posts.first, pending.bytes)
        let later = try JSONDecoder().decode(MatrixSyncTransport.Operation.self,
            from: XCTUnwrap(audit.posts.last))
        XCTAssertNotEqual(later.operationId, pending.operationId)
        XCTAssertEqual(later.changes.count, 1)
        guard case .message(let message) = later.changes.first?.entry else {
            return XCTFail("The second push must contain only the later message")
        }
        XCTAssertEqual(message.messageId, laterID.uuidString.lowercased())
        XCTAssertEqual(message.text, "Second edit while receipt is unavailable")
        XCTAssertEqual(audit.appliedOperations, [pending.operationId, later.operationId])
        XCTAssertEqual(audit.receipts, [pending.operationId])
    }

    private func checkPendingRecovery(committedBeforeDisconnect: Bool) async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        try await fixture.seedLocal(includeOfflineMessage: true)
        let transport = MatrixSyncTransport(rows: fixture.rows(), commitBeforeCut: committedBeforeDisconnect)
        let client = try fixture.client(transport)
        let worker = NativeChatSyncCoordinator(storage: fixture.storage)
        _ = try await worker.setEnabled(true, binding: fixture.binding, authorize: {})
        do {
            _ = try await worker.synchronize(binding: fixture.binding, client: client)
            XCTFail("The connection must drop at the first pending push")
        } catch MatrixSyncTransport.Cut.disconnected { }
        let pending = try XCTUnwrap(fixture.journal().pending)
        let checkpoint = try fixture.journal()
        XCTAssertNil(checkpoint.lastSync)
        XCTAssertEqual(checkpoint.cursor, MatrixSyncTransport.initialCursor)

        await transport.setOffline(true)
        let restarted = NativeChatSyncCoordinator(storage: fixture.storage)
        do {
            _ = try await restarted.synchronize(binding: fixture.binding, client: client)
            XCTFail("Offline receipt lookup must leave the pending operation intact")
        } catch MatrixSyncTransport.Cut.disconnected { }
        XCTAssertEqual(try fixture.journal().pending?.operationId, pending.operationId)
        XCTAssertEqual(try fixture.journal().pending?.bytes, pending.bytes)
        XCTAssertEqual(try fixture.journal().cursor, checkpoint.cursor)

        await transport.setOffline(false)
        let recovered = try await restarted.synchronize(binding: fixture.binding, client: client)
        XCTAssertNotNil(recovered.lastSync)
        XCTAssertNil(try fixture.journal().pending)
        let beforeReplay = try await fixture.storage.syncSnapshot(threadID: fixture.chatID)
        _ = try await restarted.synchronize(binding: fixture.binding, client: client)
        let afterReplay = try await fixture.storage.syncSnapshot(threadID: fixture.chatID)
        XCTAssertEqual(afterReplay, beforeReplay)
        XCTAssertEqual(try fixture.journal().cursor, checkpoint.cursor)
        XCTAssertEqual(afterReplay.messages.map(\.messageId), [fixture.baseID, fixture.localID])
        let audit = await transport.audit()
        XCTAssertEqual(audit.posts.count, committedBeforeDisconnect ? 1 : 2)
        XCTAssertTrue(audit.posts.allSatisfy { $0 == pending.bytes })
        XCTAssertEqual(audit.appliedOperations, [pending.operationId])
        XCTAssertEqual(audit.receipts, [pending.operationId])
    }

    func testFeedGapAfterOfflineEditCapturesFreshSnapshotAndKeepsLocalMessage() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let transport = MatrixSyncTransport(rows: fixture.rows())
        let client = try fixture.client(transport)
        let worker = NativeChatSyncCoordinator(storage: fixture.storage)
        _ = try await worker.setEnabled(true, binding: fixture.binding, authorize: {})
        _ = try await worker.synchronize(binding: fixture.binding, client: client)
        try await fixture.appendOfflineMessage()
        let localBefore = try await fixture.storage.syncSnapshot(threadID: fixture.chatID)
        let checkpoint = try fixture.journal()
        await transport.setOffline(true)
        do {
            _ = try await worker.synchronize(binding: fixture.binding, client: client)
            XCTFail("The offline feed read must fail before changing local data")
        } catch MatrixSyncTransport.Cut.disconnected { }
        let localOffline = try await fixture.storage.syncSnapshot(threadID: fixture.chatID)
        XCTAssertEqual(localOffline, localBefore)
        XCTAssertEqual(try fixture.journal().cursor, checkpoint.cursor)
        XCTAssertEqual(try fixture.journal().lastSync, checkpoint.lastSync)

        await transport.reconnectWithGap(rows: fixture.rows(includeRemoteMessage: true))
        let restarted = NativeChatSyncCoordinator(storage: fixture.storage)
        _ = try await restarted.synchronize(binding: fixture.binding, client: client)
        let merged = try await fixture.storage.syncSnapshot(threadID: fixture.chatID)
        XCTAssertEqual(merged.messages.map(\.messageId), [fixture.baseID, fixture.localID, fixture.remoteID])
        XCTAssertEqual(merged.messages.map(\.text), ["Shared synthetic message", "Offline synthetic edit", "Remote synthetic edit"])
        XCTAssertEqual(try fixture.journal().cursor, MatrixSyncTransport.freshCursor)
        XCTAssertNil(try fixture.journal().pending)
        _ = try await restarted.synchronize(binding: fixture.binding, client: client)
        let replayed = try await fixture.storage.syncSnapshot(threadID: fixture.chatID)
        XCTAssertEqual(replayed, merged)
        let audit = await transport.audit()
        XCTAssertEqual(audit.snapshots, 2)
        XCTAssertEqual(audit.posts.count, 1)
        let pushed = try JSONDecoder().decode(MatrixSyncTransport.Operation.self, from: XCTUnwrap(audit.posts.first))
        XCTAssertEqual(pushed.changes.count, 1)
        guard case .message(let message) = pushed.changes.first?.entry else {
            return XCTFail("Only the missing local message should be pushed")
        }
        XCTAssertEqual(message.messageId, fixture.localID.uuidString.lowercased())
        XCTAssertEqual(audit.events.suffix(4), ["feed-gap", "snapshot", "post", "feed"])
    }

    func testDuplicateFeedPageCannotAdvanceCursorOrApplyMessageTwice() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let transport = MatrixSyncTransport(rows: fixture.rows())
        let client = try fixture.client(transport)
        let worker = NativeChatSyncCoordinator(storage: fixture.storage)
        _ = try await worker.setEnabled(true, binding: fixture.binding, authorize: {})
        _ = try await worker.synchronize(binding: fixture.binding, client: client)
        let duplicate = MatrixSyncTransport.Feed(changes: [
            .init(sequence: 2, entry: fixture.remoteMessage())
        ], cursor: MatrixSyncTransport.epoch + ":2")
        await transport.enqueueFeeds([duplicate, duplicate])
        _ = try await worker.synchronize(binding: fixture.binding, client: client)
        let before = try await fixture.storage.syncSnapshot(threadID: fixture.chatID)
        let checkpoint = try fixture.journal()
        do {
            _ = try await worker.synchronize(binding: fixture.binding, client: client)
            XCTFail("A stale duplicate page must fail sequence validation")
        } catch NativeChatSyncError.invalidResponse { }
        let after = try await fixture.storage.syncSnapshot(threadID: fixture.chatID)
        XCTAssertEqual(after, before)
        XCTAssertEqual(after.messages.map(\.messageId), [fixture.baseID, fixture.remoteID])
        XCTAssertEqual(try fixture.journal().cursor, checkpoint.cursor)
        XCTAssertEqual(try fixture.journal().lastSync, checkpoint.lastSync)
    }

    func testReconnectCannotSendPendingDataOrCursorWithAnotherIssuersSession() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        try await fixture.seedLocal(includeOfflineMessage: true)
        let firstTransport = MatrixSyncTransport(rows: fixture.rows(), commitBeforeCut: true)
        let worker = NativeChatSyncCoordinator(storage: fixture.storage)
        _ = try await worker.setEnabled(true, binding: fixture.binding, authorize: {})
        do {
            _ = try await worker.synchronize(binding: fixture.binding, client: fixture.client(firstTransport))
            XCTFail("The first issuer must have a pending request")
        } catch MatrixSyncTransport.Cut.disconnected { }
        let journalBytes = try Data(contentsOf: fixture.journalURL)
        let localBefore = try await fixture.storage.syncSnapshot(threadID: fixture.chatID)
        let secondTransport = MatrixSyncTransport(rows: [])
        let otherIssuer = try NativeIssuer("https://other-matrix.example.invalid")
        let secondBinding = NativeChatSyncCoordinator.Binding(
            key: .init(issuer: otherIssuer, ownerId: fixture.binding.owner), profile: fixture.profile)
        let secondClient = try fixture.client(secondTransport, issuer: otherIssuer)
        let restarted = NativeChatSyncCoordinator(storage: fixture.storage)
        do {
            _ = try await restarted.synchronize(binding: fixture.binding, client: secondClient)
            XCTFail("An issuer change cannot adopt an old pending operation")
        } catch NativeChatSyncError.wrongAccount { }
        do {
            _ = try await restarted.synchronize(binding: secondBinding, client: fixture.client(firstTransport))
            XCTFail("The previous issuer's session cannot serve the new issuer's binding")
        } catch NativeChatSyncError.wrongAccount { }
        let secondStatus = try await restarted.status(for: secondBinding)
        XCTAssertFalse(secondStatus.enabled)
        do {
            _ = try await restarted.synchronize(binding: secondBinding, client: secondClient)
            XCTFail("The other issuer requires its own explicit opt-in")
        } catch NativeChatSyncError.unauthorized { }
        let audit = await secondTransport.audit()
        XCTAssertEqual(audit.requestCount, 0, "No session, pending body or cursor may reach the second issuer")
        XCTAssertEqual(try Data(contentsOf: fixture.journalURL), journalBytes)
        let localAfter = try await fixture.storage.syncSnapshot(threadID: fixture.chatID)
        XCTAssertEqual(localAfter, localBefore)
        _ = try await restarted.synchronize(binding: fixture.binding, client: fixture.client(firstTransport))
        XCTAssertNil(try fixture.journal().pending)
        let firstAudit = await firstTransport.audit()
        XCTAssertEqual(firstAudit.posts.count, 1)
        XCTAssertTrue(firstAudit.hosts.allSatisfy { $0 == "matrix.example.invalid" })
    }

    private struct Fixture {
        struct Journal: Decodable {
            let cursor: String?
            let pending: NativeChatSyncPrepared?
            let lastSync: Date?
        }
        let root: URL
        let profile: LocalProfileID
        let storage: NativeChatFolderThreadStorage
        let binding: NativeChatSyncCoordinator.Binding
        let chatID = UUID()
        let baseID = UUID()
        let localID = UUID()
        let remoteID = UUID()
        var journalURL: URL { root.appendingPathComponent("chat-sync-v1.json") }

        init() throws {
            root = URL(fileURLWithPath: "/private/tmp", isDirectory: true)
                .appendingPathComponent("fusion-72z-sync-\(UUID().uuidString)")
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false,
                attributes: [.posixPermissions: 0o700])
            profile = LocalProfileID()
            storage = NativeChatFolderThreadStorage(rootURL: root, owner: profile)
            binding = .init(key: .init(issuer: try NativeIssuer("https://matrix.example.invalid"),
                ownerId: "synthetic-matrix-owner"), profile: profile)
        }

        func remove() { try? FileManager.default.trashItem(at: root, resultingItemURL: nil) }
        func journal() throws -> Journal { try JSONDecoder().decode(Journal.self, from: Data(contentsOf: journalURL)) }
        func client(_ transport: any NativeHTTPTransport, issuer: NativeIssuer? = nil) throws -> NativeChatSyncClient {
            let account = try NativeAccount(ownerId: binding.owner, displayName: "Synthetic matrix fixture",
                email: "fixture@example.invalid", organizationId: nil)
            let session = try NativeSession(issuer: issuer ?? NativeIssuer(binding.issuer), sessionId: UUID(),
                account: account, expiresAt: .now + 600, capabilities: NativeCapability.allCases, consentScopes: [.chatSync])
            return NativeChatSyncClient(grant: .init(session: session,
                accessToken: try NativeAccessToken("fna1_" + String(repeating: "z", count: 43))),
                transport: transport, authorize: {}, now: { .now })
        }
        func seedLocal(includeOfflineMessage: Bool) async throws {
            var messages = [NativeChatSyncMessage(chatId: chatID, messageId: baseID, createdAt: 1_000,
                role: .user, text: "Shared synthetic message")]
            if includeOfflineMessage { messages.append(localMessage()) }
            _ = try await storage.mergeSyncSnapshot(.init(chat: .init(chatId: chatID, revision: 1,
                title: "Synthetic recovery", createdAt: 1_000, updatedAt: includeOfflineMessage ? 2_000 : 1_000,
                pinned: false, archived: false), messages: messages), expectedLocalRevision: nil)
        }
        func appendOfflineMessage() async throws {
            let current = try await storage.syncSnapshot(threadID: chatID)
            _ = try await storage.mergeSyncSnapshot(.init(chat: .init(chatId: chatID, revision: current.chat.revision,
                title: current.chat.title, createdAt: current.chat.createdAt, updatedAt: 2_000,
                pinned: false, archived: false), messages: [localMessage()]), expectedLocalRevision: current.chat.revision)
        }
        func localMessage() -> NativeChatSyncMessage {
            .init(chatId: chatID, messageId: localID, createdAt: 2_000, role: .assistant, text: "Offline synthetic edit")
        }
        func remoteMessage() -> NativeChatSyncEntry {
            .message(.init(chatId: chatID.uuidString.lowercased(), messageId: remoteID.uuidString.lowercased(),
                createdAt: 3_000, role: .assistant, text: "Remote synthetic edit", reasoningSummary: nil,
                citations: nil, toolSummaries: nil, attachments: nil))
        }
        func rows(includeRemoteMessage: Bool = false) -> [NativeChatSyncEntry] {
            var entries: [NativeChatSyncEntry] = [
                .chat(.init(chatId: chatID.uuidString.lowercased(), revision: String(repeating: "1", count: 64),
                    title: "Synthetic recovery", createdAt: 1_000, updatedAt: includeRemoteMessage ? 3_000 : 1_000,
                    pinned: false, archived: false, summary: nil)),
                .message(.init(chatId: chatID.uuidString.lowercased(), messageId: baseID.uuidString.lowercased(),
                    createdAt: 1_000, role: .user, text: "Shared synthetic message", reasoningSummary: nil,
                    citations: nil, toolSummaries: nil, attachments: nil))
            ]
            if includeRemoteMessage { entries.append(remoteMessage()) }
            return entries
        }
    }
}

private actor MatrixSyncTransport: NativeHTTPTransport {
    enum Cut: Error { case disconnected }
    struct Operation: Decodable { let operationId: String; let changes: [NativeChatSyncWrite] }
    struct Feed: Encodable {
        struct Change: Encodable { let sequence: Int; let entry: NativeChatSyncEntry }
        var changes: [Change] = []
        let cursor: String
        let hasMore = false
    }
    struct Snapshot: Encodable {
        let snapshotId = UUID()
        let capturedAt = 1_000
        let expiresAt = 901_000
        let entries: [NativeChatSyncEntry]
        let hasMore = false
        let cursor: String
    }
    struct Receipt: Encodable {
        let operationId: String
        let status = "completed"
        let httpStatus = 200
        let result: NativeChatSyncOutcome
    }
    struct Audit {
        let posts: [Data]
        let receipts: [String]
        let appliedOperations: Set<String>
        let snapshots: Int
        let events: [String]
        let requestCount: Int
        let hosts: [String]
    }
    static let epoch = "11111111-1111-1111-1111-111111111111"
    static let initialCursor = epoch + ":1"
    static let freshCursor = "22222222-2222-2222-2222-222222222222:8"
    private var rows: [NativeChatSyncEntry]
    private var cursor = initialCursor
    private var offline = false
    private var gap = false
    private var commitBeforeCut: Bool?
    private var posts: [Data] = []
    private var receipts: [String] = []
    private var outcomes: [String: NativeChatSyncOutcome] = [:]
    private var snapshots = 0
    private var events: [String] = []
    private var hosts: [String] = []
    private var feeds: [Feed] = []

    init(rows: [NativeChatSyncEntry], commitBeforeCut: Bool? = nil) {
        self.rows = rows; self.commitBeforeCut = commitBeforeCut
    }
    func setOffline(_ value: Bool) { offline = value }
    func reconnectWithGap(rows: [NativeChatSyncEntry]) { offline = false; gap = true; self.rows = rows }
    func enqueueFeeds(_ values: [Feed]) { feeds.append(contentsOf: values) }
    func audit() -> Audit {
        .init(posts: posts, receipts: receipts, appliedOperations: Set(outcomes.keys), snapshots: snapshots,
              events: events, requestCount: hosts.count, hosts: hosts)
    }
    func send(_ request: URLRequest, maximumResponseBytes: Int) async throws -> NativeHTTPResult {
        let url = try XCTUnwrap(request.url)
        hosts.append(try XCTUnwrap(url.host))
        XCTAssertEqual(url.path, "/api/native/v1/chat-sync")
        if offline { throw Cut.disconnected }
        let query = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        func response<T: Encodable>(_ value: T) throws -> NativeHTTPResult {
            .init(statusCode: 200, url: url, mimeType: "application/json", data: try JSONEncoder().encode(value))
        }
        func failure(_ code: String, status: Int) -> NativeHTTPResult {
            .init(statusCode: status, url: url, mimeType: "application/json",
                data: Data(#"{"error":{"code":"\#(code)"}}"#.utf8))
        }
        if request.httpMethod == "POST" {
            events.append("post")
            let body = try XCTUnwrap(request.httpBody)
            posts.append(body)
            let operation = try JSONDecoder().decode(Operation.self, from: body)
            let outcome = NativeChatSyncOutcome(results: try operation.changes.map { change in
                guard case .message(let message) = change.entry else {
                    XCTFail("These fixtures only publish the missing local message")
                    throw NativeChatSyncError.invalidResponse
                }
                return .init(status: .applied, chatId: message.chatId, messageId: message.messageId,
                    revision: nil, currentRevision: nil, code: nil)
            })
            if let committed = commitBeforeCut {
                commitBeforeCut = nil
                if committed { outcomes[operation.operationId] = outcome }
                throw Cut.disconnected
            }
            outcomes[operation.operationId] = outcome
            return try response(outcome)
        }
        if let operation = query.first(where: { $0.name == "operationId" })?.value {
            events.append("receipt")
            receipts.append(operation)
            guard let outcome = outcomes[operation] else { return failure("operation_not_found", status: 404) }
            return try response(Receipt(operationId: operation, result: outcome))
        }
        if query.contains(where: { $0.name == "snapshot" }) {
            snapshots += 1; events.append("snapshot")
            return try response(Snapshot(entries: rows, cursor: cursor))
        }
        let requested = try XCTUnwrap(query.first(where: { $0.name == "cursor" })?.value)
        if gap {
            gap = false; cursor = Self.freshCursor; events.append("feed-gap")
            XCTAssertEqual(requested, Self.initialCursor)
            return failure("feed_gap", status: 409)
        }
        events.append("feed")
        if !feeds.isEmpty { return try response(feeds.removeFirst()) }
        return try response(Feed(cursor: requested))
    }
}
