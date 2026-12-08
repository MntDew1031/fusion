import Foundation
import FusionCore
import XCTest
@testable import FusionMac

final class NativeVaultSyncIndexTests: XCTestCase {
    @MainActor
    func testVerifiedConsentAndCapabilityAreIndependentAndRevocable() async throws {
        let (grant, handshake) = try fixture()
        let identityOnly = try NativeSession(issuer: grant.session.issuer, sessionId: grant.session.sessionId,
            account: grant.session.account, expiresAt: grant.session.expiresAt, capabilities: NativeCapability.allCases)
        let legacy = NativeHostedSession(grant: .init(session: identityOnly, accessToken: grant.accessToken),
            client: FixedVaultHandshake(handshake))
        legacy.checkConnection(checkEvents: false)
        await legacy.waitForCurrentOperation()
        XCTAssertTrue(legacy.canRequestVaultSyncConsent)
        XCTAssertNil(legacy.vaultAccess())

        let scoped = NativeHostedSession(grant: grant, client: FixedVaultHandshake(handshake))
        XCTAssertNil(scoped.vaultAccess())
        scoped.checkConnection(checkEvents: false)
        await scoped.waitForCurrentOperation()
        let transport = VaultIndexTransport([])
        let access = try XCTUnwrap(scoped.vaultAccess(transport: transport))
        scoped.disableVaultSync(access.generation)
        XCTAssertNil(scoped.vaultAccess())
        do {
            _ = try await access.client.feed(afterSequence: 0)
            XCTFail("A retired grant sent a request")
        } catch {}
        let requests = await transport.requestCount
        XCTAssertEqual(requests, 0)
        scoped.update(grant)
        XCTAssertNil(scoped.vaultAccess())
    }

    func testRejectedCursorPublishesACompleteSnapshotBeforeFollowing() async throws {
        let (grant, handshake) = try fixture()
        let path = "shared/fixture.md"
        let revision = NativeMemoryVaultPortability.digest("fixture")
        let first = try feed(cursor: "first-cursor", sequence: 1, path: path, revision: revision)
        let fresh = try snapshot(cursor: "fresh-cursor", path: path, revision: revision)
        let transport = VaultIndexTransport([
            (200, first),
            (409, Data(#"{"error":{"code":"cursor_invalid","message":"invalid"}}"#.utf8)),
            (200, fresh)
        ])
        let client = NativeVaultSyncClient(grant: grant, handshake: handshake, handshakeIssuer: grant.session.issuer,
            transport: transport)
        let binding = NativeVaultSyncJournal.Binding(issuer: grant.session.issuer.rawValue,
            owner: grant.session.account.ownerId, vaultID: UUID().uuidString)
        let empty = try NativeVaultSyncIndex(binding: binding)
        let earlier = try await empty.refreshed(using: client)
        XCTAssertEqual(earlier.journal.cursor, "first-cursor")
        let rebuilt = try await earlier.refreshed(using: client)
        XCTAssertTrue(rebuilt.rebuiltFromStart)
        XCTAssertEqual(rebuilt.journal.cursor, "fresh-cursor")
        XCTAssertEqual(rebuilt.journal.bases, [path: revision])
        XCTAssertEqual(earlier.journal.cursor, "first-cursor")
        let cursors = await transport.cursors
        XCTAssertEqual(cursors, [nil, "first-cursor", nil])
        let snapshots = await transport.snapshots
        XCTAssertEqual(snapshots, [false, false, true])
        XCTAssertNil(rebuilt.journal.validatedSequence)
    }

    func testFeedGapAndInvalidSnapshotLeaveOldIndexIntact() async throws {
        let (grant, handshake) = try fixture()
        let path = "shared/fixture.md"
        let revision = NativeMemoryVaultPortability.digest("fixture")
        let first = try feed(cursor: "old", sequence: 1, path: path, revision: revision)
        let gap = try feed(cursor: "gap", sequence: 3, path: path, revision: revision)
        let transport = VaultIndexTransport([(200, first), (200, gap),
            (409, Data(#"{"error":{"code":"snapshot_invalid","message":"expired"}}"#.utf8)),
            (409, Data(#"{"error":{"code":"snapshot_invalid","message":"expired again"}}"#.utf8))])
        let client = NativeVaultSyncClient(grant: grant, handshake: handshake, handshakeIssuer: grant.session.issuer,
            transport: transport)
        let binding = NativeVaultSyncJournal.Binding(issuer: grant.session.issuer.rawValue,
            owner: grant.session.account.ownerId, vaultID: UUID().uuidString)
        let previous = try await NativeVaultSyncIndex(binding: binding).refreshed(using: client)
        do {
            _ = try await previous.refreshed(using: client)
            XCTFail("A broken replay replaced the previous cursor")
        } catch { XCTAssertEqual(error as? NativeVaultSyncError, .snapshotInvalid) }
        XCTAssertEqual(previous.journal.cursor, "old")
        XCTAssertEqual(previous.journal.bases, [path: revision])
    }

    func testSnapshotContinuesFromDurableTokenAfterTransientFailure() async throws {
        let (grant, handshake) = try fixture()
        let binding = NativeVaultSyncJournal.Binding(issuer: grant.session.issuer.rawValue,
            owner: grant.session.account.ownerId, vaultID: UUID().uuidString)
        let directory = URL(fileURLWithPath: "/private/tmp/fusion-snapshot-resume-" + UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = try NativeVaultSyncJournalStore(binding: binding, rootURL: directory)
        let old = try NativeVaultSyncJournal(binding: binding)
        let id = UUID()
        let revision = NativeMemoryVaultPortability.digest("fixture")
        let firstPage = try snapshot(cursor: nil, path: "shared/a.md", revision: revision, id: id, next: "page-two")
        let lastPage = try snapshot(cursor: "complete", path: "shared/b.md", revision: revision, id: id)
        let first = VaultIndexTransport([(200, firstPage), (503, Data())])
        let client = NativeVaultSyncClient(grant: grant, handshake: handshake, handshakeIssuer: grant.session.issuer,
            transport: first)
        do {
            _ = try await NativeVaultSyncIndex(saved: old).refreshed(using: client,
                resume: .init(store: store, saved: nil, check: {}))
            XCTFail("An interrupted capture was published")
        } catch {
            XCTAssertEqual(error as? NativeVaultSyncError, .unavailable)
        }
        let staged = try await store.load()
        let saved = try XCTUnwrap(staged)
        XCTAssertNil(saved.journal.cursor)
        XCTAssertEqual(saved.journal.bases, [:])
        XCTAssertEqual(saved.journal.snapshotProgress?.tokens, ["page-two"])
        XCTAssertEqual(saved.journal.snapshotProgress?.revisions, ["shared/a.md": revision])

        let second = VaultIndexTransport([(200, lastPage)])
        let restartedStore = try NativeVaultSyncJournalStore(binding: binding, rootURL: directory)
        let finished = try await NativeVaultSyncIndex(saved: saved.journal).refreshed(
            using: NativeVaultSyncClient(grant: grant, handshake: handshake, handshakeIssuer: grant.session.issuer,
                transport: second),
            resume: .init(store: restartedStore, saved: saved, check: {}))
        let tokens = await second.tokens
        XCTAssertEqual(tokens, ["page-two"])
        XCTAssertEqual(finished.journal.cursor, "complete")
        XCTAssertEqual(finished.journal.bases, ["shared/a.md": revision, "shared/b.md": revision])
        XCTAssertNil(finished.journal.snapshotProgress)
    }

    private func snapshot(cursor: String?, path: String, revision: String, id: UUID = UUID(), next: String? = nil) throws -> Data {
        try JSONSerialization.data(withJSONObject: [
            "snapshotId": id.uuidString, "capturedAt": 1, "expiresAt": 900_001,
            "notes": [["path": path, "content": "fixture", "revision": revision, "size": 7, "updatedAt": 1]],
            "hasMore": next != nil, "nextPageToken": next as Any? ?? NSNull(), "cursor": cursor as Any? ?? NSNull(),
        ])
    }

    private func fixture() throws -> (NativeSessionGrant, NativeHostedHandshake) {
        let issuer = try NativeIssuer("https://vault.example.test")
        let session = try NativeSession(issuer: issuer, sessionId: UUID(),
            account: NativeAccount(ownerId: "fixture", displayName: "Fixture", email: "fixture@example.test"),
            expiresAt: .now + 600, capabilities: NativeCapability.allCases, consentScope: .vaultSync)
        let handshake = try NativeHostedHandshake.decode(Data(
            #"{"serverVersion":"1.2.3","protocolVersion":1,"minClientProtocol":1,"maxClientProtocol":1,"capabilities":["vault-sync-v1"]}"#.utf8))
        return (try .init(session: session, accessToken: NativeAccessToken("fna1_" + String(repeating: "f", count: 43))), handshake)
    }

    private func feed(cursor: String, sequence: Int, path: String, revision: String) throws -> Data {
        try JSONSerialization.data(withJSONObject: [
            "cursor": cursor, "hasMore": false, "changes": [
                ["kind": "create", "path": path, "sequence": sequence, "revision": revision,
                 "previousRevision": NSNull(), "occurredAt": 1]
            ]
        ])
    }
}

private struct FixedVaultHandshake: NativeHostedHandshaking {
    let fixture: NativeHostedHandshake
    init(_ fixture: NativeHostedHandshake) { self.fixture = fixture }
    func handshake(issuer: NativeIssuer, accessToken: NativeAccessToken) async throws -> NativeHostedHandshake { fixture }
}

private actor VaultIndexTransport: NativeHTTPTransport {
    private var replies: [(Int, Data)]
    private(set) var cursors: [String?] = []
    private(set) var snapshots: [Bool] = []
    private(set) var tokens: [String?] = []
    var requestCount: Int { cursors.count }

    init(_ replies: [(Int, Data)]) { self.replies = replies }
    func send(_ request: URLRequest, maximumResponseBytes: Int) throws -> NativeHTTPResult {
        let url = try XCTUnwrap(request.url)
        let query = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems
        cursors.append(query?.first(where: { $0.name == "cursor" })?.value)
        tokens.append(query?.first(where: { $0.name == "pageToken" })?.value)
        snapshots.append(query?.contains(where: { $0.name == "snapshot" && $0.value == "1" }) == true)
        guard !replies.isEmpty else { throw NativeVaultSyncError.invalidResponse }
        let (status, bytes) = replies.removeFirst()
        return .init(statusCode: status, url: url, mimeType: "application/json", data: bytes)
    }
}
