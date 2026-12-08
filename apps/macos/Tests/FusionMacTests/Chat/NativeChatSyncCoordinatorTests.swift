import Foundation
import FusionCore
import XCTest
@testable import FusionMac

final class NativeChatSyncCoordinatorTests: XCTestCase {
    func testHostedAssistantLargerThanLocalReplyLimitAdvancesTheFeed() async throws {
        try await checkHostedAssistantImports(messageAt: 2_000)
    }

    func testBrowserImportedMessageMayBeNewerThanThreadUpdatedAt() async throws {
        try await checkHostedAssistantImports(messageAt: 2_001)
    }

    private func checkHostedAssistantImports(messageAt: Int64) async throws {
        let root = URL(fileURLWithPath: "/private/tmp", isDirectory: true)
            .appendingPathComponent("fusion-chat-sync-wide-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false,
                                               attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.trashItem(at: root, resultingItemURL: nil) }
        let owner = LocalProfileID()
        let storage = NativeChatFolderThreadStorage(rootURL: root, owner: owner)
        _ = try await storage.load(ownerID: owner)
        let id = UUID()
        let messageID = UUID()
        let rawID = id.uuidString.lowercased()
        let wideText = String(repeating: "f", count: 17 * 1_024)
        let transport = InterruptedChatSyncTransport(rows: [
            .chat(.init(chatId: rawID, revision: String(repeating: "1", count: 64), title: "Wide fixture",
                createdAt: 1_000, updatedAt: 2_000, pinned: false, archived: false, summary: nil)),
            .message(.init(chatId: rawID, messageId: messageID.uuidString.lowercased(), createdAt: messageAt,
                role: .assistant, text: wideText, reasoningSummary: nil, citations: nil,
                toolSummaries: nil, attachments: nil))
        ], expectedUpload: "")
        let issuer = try NativeIssuer("https://sync.example.invalid")
        let account = try NativeAccount(ownerId: "wide-fixture", displayName: "Synthetic user",
                                        email: "fixture@example.invalid", organizationId: nil)
        let session = try NativeSession(issuer: issuer, sessionId: UUID(), account: account,
            expiresAt: .now + 600, capabilities: NativeCapability.allCases, consentScopes: [.chatSync])
        let client = NativeChatSyncClient(grant: .init(session: session,
            accessToken: try NativeAccessToken("fna1_" + String(repeating: "q", count: 43))),
            transport: transport, authorize: {}, now: { .now })
        let binding = NativeChatSyncCoordinator.Binding(key: session.key, profile: owner)
        let coordinator = NativeChatSyncCoordinator(storage: storage)
        _ = try await coordinator.setEnabled(true, binding: binding, authorize: {})
        let synced = try await coordinator.synchronize(binding: binding, client: client)
        XCTAssertNotNil(synced.lastSync)
        let stored = try await storage.syncSnapshot(threadID: id)
        XCTAssertEqual(stored.messages.map(\.messageId), [messageID])
        XCTAssertEqual(stored.messages.map(\.text), [wideText])
        XCTAssertEqual(stored.chat.updatedAt, messageAt)
    }

    func testFirstSyncMergesOverlapAndReplaysExactBytesAfterLostDispatch() async throws {
        let root = URL(fileURLWithPath: "/private/tmp", isDirectory: true)
            .appendingPathComponent("fusion-chat-sync-integration-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false,
                                               attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.trashItem(at: root, resultingItemURL: nil) }
        let owner = LocalProfileID()
        let id = UUID()
        let sharedMessage = UUID()
        let localOnlyMessage = UUID()
        let serverMessage = UUID()
        let local = NativeChatFolderStore(rootURL: root, ownerID: owner)
        let nativeChat = NativeChatSyncChat(chatId: id, revision: 1, title: "Synthetic overlap",
            createdAt: 1_000, updatedAt: 2_000, pinned: false, archived: false)
        _ = try await local.mergeSyncSnapshot(.init(chat: nativeChat, messages: [
            .init(chatId: id, messageId: sharedMessage, createdAt: 1_000, role: .user, text: "Shared fixture"),
            .init(chatId: id, messageId: localOnlyMessage, createdAt: 2_000, role: .assistant, text: "Local fixture")
        ]), expectedLocalRevision: nil)
        let storage = NativeChatFolderThreadStorage(rootURL: root, owner: owner)
        _ = try await storage.load(ownerID: owner)
        let legacy = try NativeChatSyncLegacyFixture.write(in: root, owner: owner)

        let rawChat = id.uuidString.lowercased()
        let entries: [NativeChatSyncEntry] = [
            .chat(.init(chatId: rawChat, revision: String(repeating: "1", count: 64), title: nativeChat.title,
                createdAt: 1_000, updatedAt: 3_000, pinned: false, archived: false, summary: nil)),
            .message(.init(chatId: rawChat, messageId: sharedMessage.uuidString.lowercased(), createdAt: 1_000,
                role: .user, text: "Shared fixture", reasoningSummary: nil, citations: nil, toolSummaries: nil, attachments: nil)),
            .message(.init(chatId: rawChat, messageId: serverMessage.uuidString.lowercased(), createdAt: 3_000,
                role: .assistant, text: "Web fixture", reasoningSummary: nil, citations: nil, toolSummaries: nil, attachments: nil))
        ]
        let transport = InterruptedChatSyncTransport(rows: entries, expectedUpload: localOnlyMessage.uuidString.lowercased())
        let issuer = try NativeIssuer("https://sync.example.invalid")
        let account = try NativeAccount(ownerId: "fixture-owner", displayName: "Synthetic user", email: "fixture@example.invalid",
                                        organizationId: nil)
        let session = try NativeSession(issuer: issuer, sessionId: UUID(), account: account,
            expiresAt: .now + 600, capabilities: NativeCapability.allCases, consentScopes: [.vaultSync, .chatSync])
        let placeholder = try NativeAccessToken("fna1_" + String(repeating: "q", count: 43))
        let client = NativeChatSyncClient(grant: .init(session: session, accessToken: placeholder),
            transport: transport, authorize: {}, now: { .now })
        let binding = NativeChatSyncCoordinator.Binding(key: session.key, profile: owner)
        let first = NativeChatSyncCoordinator(storage: storage)
        let initial = try await first.status(for: binding)
        XCTAssertFalse(initial.enabled)
        let marker = NativeChatSyncLegacyFixture.name
        let legacyPath = root.appendingPathComponent("chats-v2").appendingPathComponent(marker)
        let legacyInode = try XCTUnwrap(FileManager.default.attributesOfItem(atPath: legacyPath.path)[.systemFileNumber] as? NSNumber)
        let enrolled = try await first.setEnabled(true, binding: binding, authorize: {})
        XCTAssertTrue(enrolled.enabled)
        let backup = try XCTUnwrap(FileManager.default.contentsOfDirectory(atPath: root.path)
            .first { $0.hasPrefix("chat-sync-backup-") })
        XCTAssertEqual(try Data(contentsOf: root.appendingPathComponent(backup)
            .appendingPathComponent("chats-v2").appendingPathComponent(marker)), legacy)
        XCTAssertEqual(try Data(contentsOf: legacyPath), legacy)
        do {
            _ = try await first.synchronize(binding: binding, client: client)
            XCTFail("The first dispatch should be interrupted")
        } catch InterruptedChatSyncTransport.Cut.afterDispatch {
            // A newly constructed coordinator must use the private journal.
        }
        let resumed = NativeChatSyncCoordinator(storage: storage)
        let final = try await resumed.synchronize(binding: binding, client: client)
        XCTAssertEqual(final.conflicts, 0)
        let history = try await storage.syncSnapshot(threadID: id)
        XCTAssertEqual(Set(history.messages.map(\.messageId)), [sharedMessage, localOnlyMessage, serverMessage])
        XCTAssertEqual(history.messages.count, 3)
        XCTAssertEqual(try Data(contentsOf: legacyPath), legacy)
        XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: legacyPath.path)[.systemFileNumber] as? NSNumber,
                       legacyInode)
        let posts = await transport.postedBodies
        XCTAssertEqual(posts.count, 2)
        XCTAssertEqual(posts.first, posts.last)
        let receiptQueries = await transport.receiptQueries
        XCTAssertEqual(receiptQueries, 1)
        let stored = try Data(contentsOf: root.appendingPathComponent("chat-sync-v1.json"))
        XCTAssertFalse(stored.range(of: Data(placeholder.rawValue.utf8)) != nil)
    }
}

private actor InterruptedChatSyncTransport: NativeHTTPTransport {
    enum Cut: Error { case afterDispatch }
    struct Operation: Decodable { let changes: [NativeChatSyncWrite] }
    struct Snapshot: Encodable {
        let snapshotId = UUID()
        let capturedAt = 1_000
        let expiresAt = 901_000
        let entries: [NativeChatSyncEntry]
        let hasMore = false
        let nextPageToken: String? = nil
        let cursor = "1449566c-34f2-4982-9e38-cfbaa30c1dd5:3"
    }
    struct Feed: Encodable { let changes: [Int] = []; let cursor: String; let hasMore = false }
    struct Failure: Encodable {
        struct Detail: Encodable { let code = "operation_not_found" }
        let error = Detail()
    }

    let rows: [NativeChatSyncEntry]
    let expectedUpload: String
    private(set) var postedBodies: [Data] = []
    private(set) var receiptQueries = 0

    init(rows: [NativeChatSyncEntry], expectedUpload: String) { self.rows = rows; self.expectedUpload = expectedUpload }

    func send(_ request: URLRequest, maximumResponseBytes: Int) async throws -> NativeHTTPResult {
        let url = try XCTUnwrap(request.url)
        XCTAssertEqual(url.scheme, "https")
        XCTAssertEqual(url.host, "sync.example.invalid")
        XCTAssertEqual(url.path, "/api/native/v1/chat-sync")
        XCTAssertFalse(request.httpShouldHandleCookies)
        XCTAssertEqual(request.value(forHTTPHeaderField: "X-Fusion-Hosted-Protocol"), "1")
        let query = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        func response<T: Encodable>(_ result: T, _ status: Int = 200) throws -> NativeHTTPResult {
            .init(statusCode: status, url: url, mimeType: "application/json", data: try JSONEncoder().encode(result))
        }
        if request.httpMethod == "POST" {
            let body = try XCTUnwrap(request.httpBody)
            postedBodies.append(body)
            let operation = try JSONDecoder().decode(Operation.self, from: body)
            XCTAssertEqual(operation.changes.count, 1)
            guard case .message(let message) = operation.changes.first?.entry else {
                XCTFail("Expected only the missing local message")
                throw NativeChatSyncError.invalidResponse
            }
            XCTAssertEqual(message.messageId, expectedUpload)
            if postedBodies.count == 1 { throw Cut.afterDispatch }
            let result = NativeChatSyncOutcome.Result(status: .applied, chatId: message.chatId,
                messageId: message.messageId, revision: nil, currentRevision: nil, code: nil)
            return try response(NativeChatSyncOutcome(results: [result]))
        }
        if query.contains(where: { $0.name == "snapshot" }) { return try response(Snapshot(entries: rows)) }
        if query.contains(where: { $0.name == "operationId" }) {
            receiptQueries += 1
            return try response(Failure(), 404)
        }
        let cursor = try XCTUnwrap(query.first(where: { $0.name == "cursor" })?.value)
        return try response(Feed(cursor: cursor))
    }
}
