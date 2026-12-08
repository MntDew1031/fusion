import Foundation
import FusionCore
import XCTest
@testable import FusionMac

final class NativeChatSyncScaleTests: XCTestCase {
    func testDocumentedLimitsAndSnapshotAtFullEnvelopeThenFeed() async throws {
        let specURL = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("docs/chat-sync-v1.md")
        let specification = try String(contentsOf: specURL, encoding: .utf8)
        for (key, value) in [
            ("maxTitleBytes", NativeChatSyncLimits.maxTitleBytes),
            ("maxMessageBytes", NativeChatSyncLimits.maxMessageBytes),
            ("maxChats", NativeChatSyncLimits.maxChats),
            ("maxMessages", NativeChatSyncLimits.maxMessages),
            ("maxOwnerBytes", NativeChatSyncLimits.maxOwnerBytes)
        ] {
            XCTAssertTrue(specification.contains("| \(key) | \(value) |"), key)
        }

        let root = URL(fileURLWithPath: "/private/tmp", isDirectory: true)
            .appendingPathComponent("fusion-chat-sync-scale-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false,
                                               attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.trashItem(at: root, resultingItemURL: nil) }
        let owner = LocalProfileID()
        let storage = NativeChatFolderThreadStorage(rootURL: root, owner: owner)
        _ = try await storage.load(ownerID: owner)
        let encoder = NativeChatSyncLimits.encoder()
        let ids = (0..<NativeChatSyncLimits.maxChats).map { ChatSyncScaleTransport.chatID($0) }
        let messageCount = NativeChatSyncLimits.maxMessages
        let fullWidthMessageID = ChatSyncScaleTransport.messageID(0)
        let transport = try ChatSyncScaleTransport()
        let issuer = try NativeIssuer("https://sync.example.invalid")
        let account = try NativeAccount(ownerId: "scale-fixture", displayName: "Synthetic user",
                                        email: "fixture@example.invalid", organizationId: nil)
        let session = try NativeSession(issuer: issuer, sessionId: UUID(), account: account,
            expiresAt: .now + 600, capabilities: NativeCapability.allCases, consentScopes: [.chatSync])
        let client = NativeChatSyncClient(grant: .init(session: session,
            accessToken: try NativeAccessToken("fna1_" + String(repeating: "q", count: 43))),
            transport: transport, authorize: {}, now: { .now })
        let binding = NativeChatSyncCoordinator.Binding(key: session.key, profile: owner)
        let coordinator = NativeChatSyncCoordinator(storage: storage)
        _ = try await coordinator.setEnabled(true, binding: binding, authorize: {})
        let start = Date()
        _ = try await coordinator.synchronize(binding: binding, client: client)
        let snapshotMs = Date().timeIntervalSince(start) * 1_000
        let diskStore = NativeChatFolderStore(rootURL: root, ownerID: owner)
        let chats = try await diskStore.list()
        XCTAssertEqual(chats.count, ids.count)
        XCTAssertEqual(chats.map(\.messageCount).reduce(0, +), messageCount)
        let first = try await storage.syncSnapshot(threadID: ids[0])
        XCTAssertEqual(first.chat.title.utf8.count, 1_024)
        let wide = try XCTUnwrap(first.messages.first { $0.messageId == fullWidthMessageID })
        let wire = NativeHostedChatSyncMessage(chatId: ids[0].uuidString, messageId: wide.messageId.uuidString,
            createdAt: 2_000, role: .assistant, text: wide.text, reasoningSummary: nil, citations: nil,
            toolSummaries: nil, attachments: nil)
        XCTAssertEqual(try encoder.encode(wire).count, NativeChatSyncLimits.maxMessageBytes)
        XCTAssertTrue(wide.text.utf8.allSatisfy { $0 == 115 })

        let next = Date()
        _ = try await coordinator.synchronize(binding: binding, client: client)
        let feedMs = Date().timeIntervalSince(next) * 1_000
        let refreshed = try await storage.syncSnapshot(threadID: ids[0])
        XCTAssertEqual(refreshed.chat.title, "Feed renamed")
        XCTAssertTrue(refreshed.chat.pinned && refreshed.chat.archived)
        XCTAssertEqual(refreshed.messages, first.messages)
        var usage = rusage()
        XCTAssertEqual(getrusage(RUSAGE_SELF, &usage), 0)
        let measured = await transport.serializedEntryBytes
        XCTAssertEqual(measured, 536_870_912)
        XCTAssertEqual(ids.count, 5_000)
        XCTAssertEqual(messageCount, 250_000)
        XCTAssertLessThan(snapshotMs, 300_000, "The entire first coordinator sync includes local publication/index work")
        XCTAssertLessThan(usage.ru_maxrss, 600_000_000)
        print("M114C Mac 5000 chats / 250000 messages / \(measured) entry bytes; snapshot \(snapshotMs) ms; incremental \(feedMs) ms; peak RSS \(usage.ru_maxrss) bytes")
    }

    func testTranscriptPagesPreserveUTF8AtMultibyteBoundary() {
        let fixture = String(repeating: "s", count: ChatMessagePages.pageBytes - 2)
            + String(repeating: "🗃️\u{2028}", count: 30_000)
        let pages = ChatMessagePages.split(fixture)
        XCTAssertGreaterThan(pages.count, 2)
        XCTAssertTrue(pages.allSatisfy { $0.utf8.count <= ChatMessagePages.pageBytes })
        XCTAssertEqual(Data(pages.joined().utf8), Data(fixture.utf8))
    }
}

private actor ChatSyncScaleTransport: NativeHTTPTransport {
    struct Page: Encodable {
        let snapshotId: UUID
        let capturedAt = 1_000
        let expiresAt = 901_000
        let entries: [NativeChatSyncEntry]
        let hasMore: Bool
        let nextPageToken: String?
        let cursor: String?
    }
    struct Feed: Encodable {
        struct Change: Encodable { let sequence: Int; let entry: NativeChatSyncEntry }
        let changes: [Change]
        let cursor: String
        let hasMore = false
    }
    let snapshotID = UUID()
    let end = NativeChatSyncLimits.maxChats + NativeChatSyncLimits.maxMessages
    let firstTextBytes: Int
    let ordinaryTextBytes: Int
    let extraTextMessages: Int
    private(set) var serializedEntryBytes = 0

    nonisolated static func chatID(_ index: Int) -> UUID {
        UUID(uuidString: String(format: "10000000-0000-0000-0000-%012d", index))!
    }
    nonisolated static func messageID(_ index: Int) -> UUID {
        UUID(uuidString: String(format: "20000000-0000-0000-0000-%012d", index))!
    }
    nonisolated static func chat(_ index: Int) -> NativeChatSyncEntry {
        .chat(.init(chatId: chatID(index).uuidString, revision: String(repeating: "1", count: 64),
            title: index == 0 ? String(repeating: "t", count: 1_024) : "Fixture \(index)",
            createdAt: 1_000, updatedAt: 2_000, pinned: false, archived: false, summary: nil))
    }
    nonisolated static func message(_ index: Int, textBytes: Int) -> NativeChatSyncEntry {
        .message(.init(chatId: chatID(index / 50).uuidString, messageId: messageID(index).uuidString,
            createdAt: 2_000, role: .assistant, text: String(repeating: "s", count: textBytes),
            reasoningSummary: nil, citations: nil, toolSummaries: nil, attachments: nil))
    }

    init() throws {
        let encoder = NativeChatSyncLimits.encoder()
        let overhead = try encoder.encode(Self.message(0, textBytes: 0)).count
        var remaining = NativeChatSyncLimits.maxOwnerBytes - overhead * NativeChatSyncLimits.maxMessages
        for index in 0..<NativeChatSyncLimits.maxChats { remaining -= try encoder.encode(Self.chat(index)).count }
        firstTextBytes = NativeChatSyncLimits.maxMessageBytes - overhead
        remaining -= firstTextBytes
        ordinaryTextBytes = remaining / (NativeChatSyncLimits.maxMessages - 1)
        extraTextMessages = remaining % (NativeChatSyncLimits.maxMessages - 1)
    }

    func send(_ request: URLRequest, maximumResponseBytes: Int) async throws -> NativeHTTPResult {
        let url = try XCTUnwrap(request.url)
        XCTAssertEqual(request.httpMethod, "GET")
        let query = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        let generation = snapshotID.uuidString
        let encoder = NativeChatSyncLimits.encoder()
        let json: Data
        if query.contains(where: { $0.name == "snapshot" }) {
            var index = query.first(where: { $0.name == "pageToken" })?.value.flatMap(Int.init) ?? 0
            var page: [NativeChatSyncEntry] = []
            var bytes = 0
            while index < end, page.count < 100 {
                let thread = index / 51, position = index % 51
                let messageIndex = thread * 50 + position - 1
                let textBytes = messageIndex == 0 ? firstTextBytes : ordinaryTextBytes +
                    (messageIndex > 0 && messageIndex <= extraTextMessages ? 1 : 0)
                let entry = position == 0 ? Self.chat(thread) : Self.message(messageIndex, textBytes: textBytes)
                let size = try encoder.encode(entry).count
                if bytes + size > 990_000 { break }
                page.append(entry); bytes += size; index += 1
            }
            serializedEntryBytes += bytes
            let more = index < end
            json = try encoder.encode(Page(snapshotId: snapshotID, entries: page, hasMore: more,
                nextPageToken: more ? String(index) : nil, cursor: more ? nil : "\(generation):\(end)"))
        } else {
            XCTAssertEqual(query.first(where: { $0.name == "cursor" })?.value, "\(generation):\(end)")
            let increment = NativeChatSyncEntry.chat(.init(chatId: Self.chatID(0).uuidString,
                revision: String(repeating: "2", count: 64), title: "Feed renamed", createdAt: 1_000, updatedAt: 3_000,
                pinned: true, archived: true, summary: nil))
            json = try encoder.encode(Feed(changes: [.init(sequence: end + 1, entry: increment)],
                cursor: "\(generation):\(end + 1)"))
        }
        XCTAssertLessThanOrEqual(json.count, maximumResponseBytes)
        return .init(statusCode: 200, url: url, mimeType: "application/json", data: json)
    }
}
