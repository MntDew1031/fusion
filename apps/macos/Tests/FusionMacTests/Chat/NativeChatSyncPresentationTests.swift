import Foundation
import FusionCore
import XCTest
@testable import FusionMac

@MainActor
final class NativeChatSyncPresentationTests: XCTestCase {
    func testRecoverableDeleteCopyBeforeAndAfterSyncEnrollment() async throws {
        let root = try fixtureRoot()
        defer { try? FileManager.default.trashItem(at: root, resultingItemURL: nil) }
        let profile = NativeDeviceProfileStore(rootURL: root)
        let owner = try await profile.bootstrap()
        let storage = NativeChatFolderThreadStorage(rootURL: root, owner: owner)
        let service = NativeChatLibraryService(ownerID: owner, profile: profile, storage: storage)
        await service.load()
        XCTAssertTrue(service.isReady)
        XCTAssertTrue(service.deletesChatsToTrash)
        XCTAssertEqual(SidebarChatDeletionCopy.singleMessage(title: "Fixture", recoverable: service.deletesChatsToTrash),
                       "Move to Trash. You can undo this for 30 days.")

        try await storage.setSyncEnrollmentMarker()
        await service.refreshChatDeletionPolicy()
        XCTAssertTrue(service.deletesChatsToTrash)
        XCTAssertEqual(SidebarChatDeletionCopy.singleMessage(title: "Fixture", recoverable: service.deletesChatsToTrash),
                       "Move to Trash. You can undo this for 30 days.")
    }

    func testOverLimitRefusalReportsOwnerCountsAndKeepsExistingChats() async throws {
        let root = try fixtureRoot()
        defer { try? FileManager.default.trashItem(at: root, resultingItemURL: nil) }
        let owner = LocalProfileID()
        let disk = NativeChatFolderStore(rootURL: root, ownerID: owner)
        let id = UUID()
        let chat = NativeChatSyncChat(chatId: id, revision: 1, title: "Keep this fixture",
            createdAt: 1_000, updatedAt: 2_000, pinned: false, archived: false)
        let message = NativeChatSyncMessage(chatId: id, messageId: UUID(), createdAt: 2_000,
            role: .user, text: "Local fixture only")
        _ = try await disk.mergeSyncSnapshot(.init(chat: chat, messages: [message]), expectedLocalRevision: nil)
        let original = try await disk.syncSnapshot(threadID: id)
        let storage = NativeChatFolderThreadStorage(rootURL: root, owner: owner)
        let coordinator = NativeChatSyncCoordinator(storage: storage)
        let issuer = try NativeIssuer("https://sync.example.invalid")
        let account = try NativeAccount(ownerId: "limit-fixture", displayName: "Synthetic",
            email: "fixture@example.invalid", organizationId: nil)
        let session = try NativeSession(issuer: issuer, sessionId: UUID(), account: account,
            expiresAt: .now + 600, capabilities: NativeCapability.allCases, consentScopes: [.chatSync])
        let client = NativeChatSyncClient(grant: .init(session: session,
            accessToken: try NativeAccessToken("fna1_" + String(repeating: "q", count: 43))),
            transport: OverLimitChatSyncFixture(), authorize: {}, now: { .now })
        let binding = NativeChatSyncCoordinator.Binding(key: session.key, profile: owner)
        _ = try await coordinator.setEnabled(true, binding: binding, authorize: {})
        do {
            _ = try await coordinator.synchronize(binding: binding, client: client)
            XCTFail("An over-limit snapshot must be refused.")
        } catch NativeChatSyncError.ownerLimit(let details) {
            XCTAssertEqual(details.notice,
                           "Your account has \(5_001.formatted()) chats; sync supports up to \(5_000.formatted()).")
        }
        let after = try await disk.syncSnapshot(threadID: id)
        XCTAssertEqual(after, original)
        let status = try await coordinator.status(for: binding)
        XCTAssertNil(status.lastSync)
    }

    private func fixtureRoot() throws -> URL {
        let result = URL(fileURLWithPath: "/private/tmp", isDirectory: true)
            .appendingPathComponent("m114c-chat-presentation-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: result, withIntermediateDirectories: false,
            attributes: [.posixPermissions: 0o700])
        return result
    }
}

private struct OverLimitChatSyncFixture: NativeHTTPTransport {
    func send(_ request: URLRequest, maximumResponseBytes: Int) async throws -> NativeHTTPResult {
        let body = Data("""
        {"error":{"code":"owner_limit","actual":{"chats":5001,"messages":5001},
        "limits":{"chats":5000,"messages":250000,"bytes":536870912}}}
        """.utf8)
        return .init(statusCode: 413, url: try XCTUnwrap(request.url),
                     mimeType: "application/json", data: body)
    }
}
