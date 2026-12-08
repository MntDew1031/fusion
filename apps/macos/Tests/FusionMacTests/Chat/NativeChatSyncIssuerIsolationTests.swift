import Foundation
import FusionCore
import XCTest
@testable import FusionMac

final class NativeChatSyncIssuerIsolationTests: XCTestCase {
    func testDifferentServerStartsOffAndKeepsLegacyJournalAndSnapshot() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let first = try fixture.binding("https://first.example.invalid")
        let second = try fixture.binding("https://second.example.invalid")
        _ = try await fixture.worker.setEnabled(true, binding: first, authorize: {})
        _ = try await fixture.worker.synchronize(binding: first, client: fixture.client(first))
        let original = try Data(contentsOf: fixture.legacy)

        let initial = try await fixture.worker.status(for: second)
        XCTAssertFalse(initial.enabled)
        _ = try await fixture.worker.setEnabled(true, binding: second, authorize: {})
        let synced = try await fixture.worker.synchronize(binding: second, client: fixture.client(second))
        XCTAssertTrue(synced.enabled)
        XCTAssertNotNil(synced.lastSync)
        XCTAssertEqual(try Data(contentsOf: fixture.legacy), original)

        let restarted = NativeChatSyncCoordinator(storage: fixture.storage)
        let previous = try await restarted.status(for: first)
        let current = try await restarted.status(for: second)
        XCTAssertTrue(previous.enabled)
        XCTAssertTrue(current.enabled)
        XCTAssertNotNil(current.lastSync)
    }

    func testWrongServerClientCannotPublishAnotherServersJournal() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let first = try fixture.binding("https://first.example.invalid")
        let second = try fixture.binding("https://second.example.invalid")
        _ = try await fixture.worker.setEnabled(true, binding: first, authorize: {})
        let before = try Data(contentsOf: fixture.legacy)
        do {
            _ = try await fixture.worker.synchronize(binding: first,
                client: fixture.client(second, transport: RejectAllIssuerRequests()))
            XCTFail("The request issuer must match the journal binding")
        } catch NativeChatSyncError.wrongAccount { }
        XCTAssertEqual(try Data(contentsOf: fixture.legacy), before)
    }

    func testSameServerCannotAdoptAnotherOwnerOrProfile() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let original = try fixture.binding("https://first.example.invalid")
        _ = try await fixture.worker.setEnabled(true, binding: original, authorize: {})
        let before = try Data(contentsOf: fixture.legacy)
        let issuer = try NativeIssuer(original.issuer)
        let changedOwner = NativeChatSyncCoordinator.Binding(
            key: .init(issuer: issuer, ownerId: "different-owner"), profile: fixture.profile)
        let changedProfile = NativeChatSyncCoordinator.Binding(
            key: .init(issuer: issuer, ownerId: original.owner), profile: LocalProfileID())
        for changed in [changedOwner, changedProfile] {
            do {
                _ = try await fixture.worker.setEnabled(true, binding: changed, authorize: {}, freshOptIn: true)
                XCTFail("A server switch must not weaken the owner/profile binding")
            } catch NativeChatSyncError.wrongAccount { }
        }
        XCTAssertEqual(try Data(contentsOf: fixture.legacy), before)
    }

    func testDifferentOwnerUTF8CannotAdoptSameServerJournal() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let issuer = try NativeIssuer("https://first.example.invalid")
        let original = NativeChatSyncCoordinator.Binding(key: .init(issuer: issuer, ownerId: "\u{E9}"), profile: fixture.profile)
        let other = NativeChatSyncCoordinator.Binding(key: .init(issuer: issuer, ownerId: "e\u{301}"), profile: fixture.profile)
        _ = try await fixture.worker.setEnabled(true, binding: original, authorize: {})
        do {
            _ = try await fixture.worker.status(for: other)
            XCTFail("Byte-distinct owner IDs must never share a server journal")
        } catch NativeChatSyncError.wrongAccount {}
    }

    func testFreshOptInMakesAnotherBackupAndPreservesCursorWithoutLiveSession() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let binding = try fixture.binding("https://first.example.invalid")
        _ = try await fixture.worker.setEnabled(true, binding: binding, authorize: {})
        _ = try await fixture.worker.synchronize(binding: binding, client: fixture.client(binding))
        // Model an interrupted already-prepared request: changing server activation
        // must not discard or regenerate its idempotency identity or exact bytes.
        let pending = try NativeChatSyncPrepared([.init(kind: .delete,
            chatId: UUID().uuidString.lowercased(), expectedRevision: String(repeating: "1", count: 64))])
        var interrupted = try fixture.journal()
        interrupted["pending"] = try JSONSerialization.jsonObject(with: JSONEncoder().encode(pending))
        try JSONSerialization.data(withJSONObject: interrupted).write(to: fixture.legacy)
        let before = try fixture.journal()
        let discovered = try await fixture.worker.enrolledLegacyIssuer(profile: fixture.profile)
        XCTAssertEqual(discovered?.rawValue, binding.issuer)
        let wrongProfile = try await fixture.worker.enrolledLegacyIssuer(profile: LocalProfileID())
        XCTAssertNil(wrongProfile)

        _ = try await fixture.worker.setEnabled(false, binding: binding, authorize: {
            XCTFail("Turning off sync cannot require a live session")
        })
        let disabledIssuer = try await fixture.worker.enrolledLegacyIssuer(profile: fixture.profile)
        XCTAssertNil(disabledIssuer)
        _ = try await fixture.worker.setEnabled(true, binding: binding, authorize: {}, freshOptIn: true)
        let after = try fixture.journal()
        XCTAssertNotEqual(before["backup"] as? String, after["backup"] as? String)
        XCTAssertEqual(before["cursor"] as? String, after["cursor"] as? String)
        XCTAssertEqual(before["lastSync"] as? Double, after["lastSync"] as? Double)
        XCTAssertEqual(before["pending"] as? NSDictionary, after["pending"] as? NSDictionary)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: fixture.root.path)
            .filter { $0.hasPrefix("chat-sync-backup-") }.count, 2)
        let backupName = try XCTUnwrap(after["backup"] as? String)
        let marker = "chats-v2/.sync-enrolled.json"
        XCTAssertEqual(try Data(contentsOf: fixture.root.appendingPathComponent(backupName)
            .appendingPathComponent(marker)), try Data(contentsOf: fixture.root.appendingPathComponent(marker)))
    }

    func testRevokedFreshOptInCannotReplaceExistingJournal() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let binding = try fixture.binding("https://first.example.invalid")
        _ = try await fixture.worker.setEnabled(true, binding: binding, authorize: {})
        _ = try await fixture.worker.setEnabled(false, binding: binding, authorize: {})
        let before = try Data(contentsOf: fixture.legacy)
        let selection = NativeMemoryVault.Lease()
        selection.revoke()
        do {
            _ = try await fixture.worker.setEnabled(true, binding: binding, authorize: {},
                selection: selection, freshOptIn: true)
            XCTFail("A revoked selection cannot finish the new opt-in")
        } catch NativeMemoryVault.Failure.unavailable { }
        XCTAssertEqual(try Data(contentsOf: fixture.legacy), before)
    }

    private struct Fixture {
        let root: URL
        let profile = LocalProfileID()
        let storage: NativeChatFolderThreadStorage
        let worker: NativeChatSyncCoordinator
        var legacy: URL { root.appendingPathComponent("chat-sync-v1.json") }

        init() throws {
            root = URL(fileURLWithPath: "/private/tmp", isDirectory: true)
                .appendingPathComponent("fusion-issuer-sync-\(UUID().uuidString)")
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false,
                attributes: [.posixPermissions: 0o700])
            storage = NativeChatFolderThreadStorage(rootURL: root, owner: profile)
            worker = NativeChatSyncCoordinator(storage: storage)
        }

        func remove() { try? FileManager.default.trashItem(at: root, resultingItemURL: nil) }
        func binding(_ issuer: String) throws -> NativeChatSyncCoordinator.Binding {
            .init(key: .init(issuer: try NativeIssuer(issuer), ownerId: "same-fixture-owner"), profile: profile)
        }
        func journal() throws -> [String: Any] {
            try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: legacy)) as? [String: Any])
        }
        func client(_ binding: NativeChatSyncCoordinator.Binding,
                    transport: any NativeHTTPTransport = EmptyIssuerSnapshot()) throws -> NativeChatSyncClient {
            let account = try NativeAccount(ownerId: binding.owner, displayName: "Synthetic",
                email: "fixture@example.invalid", organizationId: nil)
            let session = try NativeSession(issuer: NativeIssuer(binding.issuer), sessionId: UUID(), account: account,
                expiresAt: .now + 600, capabilities: NativeCapability.allCases, consentScopes: [.chatSync])
            return try NativeChatSyncClient(grant: .init(session: session,
                accessToken: NativeAccessToken("fna1_" + String(repeating: "q", count: 43))),
                transport: transport, authorize: {}, now: { .now })
        }
    }
}

private struct RejectAllIssuerRequests: NativeHTTPTransport {
    func send(_ request: URLRequest, maximumResponseBytes: Int) async throws -> NativeHTTPResult {
        XCTFail("A mismatched server client must never make a request")
        throw NativeChatSyncError.unavailable
    }
}

private struct EmptyIssuerSnapshot: NativeHTTPTransport {
    func send(_ request: URLRequest, maximumResponseBytes: Int) async throws -> NativeHTTPResult {
        XCTAssertEqual(request.httpMethod, "GET")
        let body = Data("""
        {"snapshotId":"11111111-1111-1111-1111-111111111111","capturedAt":1000,"expiresAt":901000,
        "entries":[],"hasMore":false,"cursor":"11111111-1111-1111-1111-111111111111:0"}
        """.utf8)
        return .init(statusCode: 200, url: try XCTUnwrap(request.url), mimeType: "application/json", data: body)
    }
}
