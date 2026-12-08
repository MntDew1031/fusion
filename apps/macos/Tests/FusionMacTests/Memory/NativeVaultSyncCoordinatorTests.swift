import Foundation
import FusionCore
import XCTest
@testable import FusionMac

final class NativeVaultSyncCoordinatorTests: XCTestCase {
    private let path = "shared/a.md"

    func testSourceOfTruthAndThreeWayReconciliationKeepDivergence() {
        let plan = NativeVaultSyncCoordinator.plan(
            local: ["shared/a.md": "local", "shared/c.md": "local", "shared/d.md": "old"],
            hosted: ["shared/a.md": "hosted", "shared/b.md": "hosted", "shared/d.md": "new"],
            agreed: ["shared/a.md": "old", "shared/d.md": "old"], source: .mac)
        XCTAssertEqual(plan.pull, ["shared/b.md", "shared/d.md"])
        XCTAssertEqual(plan.push, ["shared/c.md"])
        XCTAssertEqual(plan.conflicts.map(\.path), ["shared/a.md"])
        let hosted = NativeVaultSyncCoordinator.plan(
            local: ["shared/a.md": "local"], hosted: [:], agreed: [:], source: .hosted)
        XCTAssertTrue(hosted.push.isEmpty)
        XCTAssertEqual(hosted.conflicts.map(\.path), ["shared/a.md"])
    }

    func testInterruptedPushFindsCommittedReceiptAfterReopenWithoutDuplicate() async throws {
        try await interruptedPush(committed: true)
    }

    func testMissingReceiptReplaysExactSavedRequestAfterReopen() async throws {
        try await interruptedPush(committed: false)
    }

    func testNewerLocalEditSurvivesRepeatedReceiptOutagesAndUsesRecoveredRevision() async throws {
        let fixture = try Fixture()
        defer { try? FileManager.default.trashItem(at: fixture.directory, resultingItemURL: nil) }
        let original = try await fixture.vault.save(path, text: "first offline edit", expectedHash: nil)
        let first = FlowTransport([.value(settings), .value(snapshot()), .value(settings), .offline], store: fixture.store)
        let interrupted = try await fixture.coordinator().synchronize(client: fixture.client(first),
            vault: fixture.vault, publication: fixture.publication, check: {})
        XCTAssertTrue(interrupted.offline)
        let loaded = try await fixture.store.load()
        let saved = try XCTUnwrap(loaded)
        let pending = try XCTUnwrap(saved.journal.tracked)
        let newer = try await fixture.vault.save(path, text: "newer edit during outage", expectedHash: original.hash)

        for _ in 0..<2 {
            let unavailable = FlowTransport([.offline], store: fixture.store)
            let offline = try await fixture.coordinator().synchronize(client: fixture.client(unavailable),
                vault: fixture.vault, publication: fixture.publication, check: {})
            XCTAssertTrue(offline.offline)
            XCTAssertEqual(offline.queued, 1)
            let retained = try await fixture.store.load()
            XCTAssertEqual(retained?.sha256, saved.sha256)
            XCTAssertEqual(retained?.journal.tracked?.request, pending.request)
            let local = try await fixture.vault.syncDocument(path)
            XCTAssertEqual(local?.text, newer.text)
            let posts = await unavailable.posts
            XCTAssertTrue(posts.isEmpty, "An unavailable receipt must not cause another dispatch")
        }

        func result(_ revision: String) -> [String: Any] {
            ["results": [["index": 0, "status": "applied", "revision": revision]],
             "sourceOfTruth": "mac", "preferredResolution": "review_mac"]
        }
        let receipt: [String: Any] = ["operationId": pending.request.id, "status": "completed",
            "httpStatus": 200, "result": result(original.hash)]
        let feed: [String: Any] = ["cursor": "recovered-head", "hasMore": false, "changes": [
            ["kind": "create", "path": path, "sequence": 11, "revision": original.hash,
             "previousRevision": NSNull(), "occurredAt": 100]
        ]]
        let second = FlowTransport([.value(receipt), .value(settings), .value(feed),
            .value(settings), .value(result(newer.hash))], store: fixture.store)
        let recovered = try await fixture.coordinator().synchronize(client: fixture.client(second),
            vault: fixture.vault, publication: fixture.publication, check: {})
        XCTAssertTrue(recovered.recoveredOperation)
        XCTAssertFalse(recovered.offline)
        XCTAssertTrue(recovered.conflicts.isEmpty)
        XCTAssertEqual(recovered.queued, 0)
        let posts = await second.posts
        XCTAssertEqual(posts.count, 1)
        let payload = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(posts.first)) as? [String: Any])
        XCTAssertNotEqual(payload["operationId"] as? String, pending.request.id)
        let changes = try XCTUnwrap(payload["changes"] as? [[String: Any]])
        XCTAssertEqual(changes.count, 1)
        XCTAssertEqual(changes.first?["content"] as? String, newer.text)
        XCTAssertEqual(changes.first?["expectedRevision"] as? String, original.hash)
        let final = try await fixture.store.load()
        XCTAssertNil(final?.journal.tracked)
        XCTAssertEqual(final?.journal.agreed[path], newer.hash)
        let local = try await fixture.vault.syncDocument(path)
        XCTAssertEqual(local?.text, newer.text)
    }

    private func interruptedPush(committed: Bool) async throws {
        let fixture = try Fixture()
        defer { fixture.clean() }
        let first = FlowTransport([.value(settings), .value(snapshot()), .value(settings), .offline], store: fixture.store)
        let original = try fixture.coordinator()
        _ = try await fixture.vault.save(path, text: "offline fixture edit", expectedHash: nil)
        let offline = try await original.synchronize(client: fixture.client(first), vault: fixture.vault,
                                                      publication: fixture.publication, check: {})
        XCTAssertTrue(offline.offline)
        XCTAssertEqual(offline.queued, 1)
        let reloaded = try await fixture.store.load()
        let pending = try XCTUnwrap(reloaded?.journal.tracked)
        let revision = NativeMemoryVaultPortability.digest("offline fixture edit")
        let result: [String: Any] = ["results": [["index": 0, "status": "applied", "revision": revision]],
                                     "sourceOfTruth": "mac", "preferredResolution": "review_mac"]
        let receipt: [String: Any] = ["operationId": pending.request.id, "status": "completed",
                                      "httpStatus": 200, "result": result]
        let feed: [String: Any] = [
            "cursor": "next", "hasMore": false, "changes": [
                ["kind": "create", "path": path, "sequence": 11, "revision": revision,
                 "previousRevision": NSNull(), "occurredAt": 100],
            ],
        ]
        let responses: [FlowTransport.Reply] = committed ? [.value(receipt), .value(settings), .value(feed)] :
            [.error(404, "operation_not_found"), .value(result), .value(settings), .value(feed)]
        let second = FlowTransport(responses, store: fixture.store)
        let restarted = try fixture.coordinator()
        let recovered = try await restarted.synchronize(client: fixture.client(second), vault: fixture.vault,
                                                         publication: fixture.publication, check: {})
        XCTAssertFalse(recovered.offline)
        XCTAssertTrue(recovered.recoveredOperation)
        XCTAssertTrue(recovered.conflicts.isEmpty)
        XCTAssertEqual(recovered.queued, 0)
        let firstPosts = await first.posts
        let secondPosts = await second.posts
        XCTAssertEqual(firstPosts, [pending.request.body])
        XCTAssertEqual(secondPosts, committed ? [] : firstPosts)
        let settled = try await fixture.store.load()
        XCTAssertNil(settled?.journal.tracked)
        XCTAssertEqual(settled?.journal.agreed[path], revision)
        XCTAssertEqual(settled?.journal.cursor, "next")
    }

    func testFirstPullCreatesNestedNotesAndVerifiedDeleteRetainsRecovery() async throws {
        let fixture = try Fixture()
        defer { fixture.clean() }
        let path = "shared/nested/a.md"
        let text = "hosted first"
        let revision = NativeMemoryVaultPortability.digest(text)
        let item: [String: Any] = ["path": path, "content": text, "size": text.utf8.count,
                                   "updatedAt": 1, "revision": revision]
        let first = FlowTransport([.value(settings), .value(snapshot(notes: [item])), .value(["note": item])], store: fixture.store)
        let coordinator = try fixture.coordinator()
        let status = try await coordinator.synchronize(client: fixture.client(first), vault: fixture.vault,
                                                       publication: fixture.publication, check: {})
        XCTAssertTrue(status.modifiedLocal)
        let document = try await fixture.vault.read(path)
        XCTAssertEqual(document.text, text)
        let feed: [String: Any] = ["cursor": "after-delete", "hasMore": false, "changes": [
            ["kind": "delete", "path": path, "sequence": 12, "revision": NSNull(),
             "previousRevision": revision, "occurredAt": 100]
        ]]
        let second = FlowTransport([.value(settings), .value(feed)], store: fixture.store)
        let deleted = try await coordinator.synchronize(client: fixture.client(second), vault: fixture.vault,
                                                        publication: fixture.publication, check: {})
        XCTAssertTrue(deleted.modifiedLocal)
        XCTAssertEqual(deleted.movedToRecovery, 1)
        let removed = try await fixture.vault.syncDocument(path)
        XCTAssertNil(removed)
        let recovery = try await fixture.vault.recovery()
        XCTAssertEqual(recovery.map(\.path), [path])
    }

    func testLargeVaultSyncsEveryNoteInBothDirections() async throws {
        let fixture = try Fixture()
        defer { fixture.clean() }
        let paths = (0..<2_501).map { "shared/note-\($0).md" }
        let original = "hosted fixture"
        let edit = "edited on the Mac"
        let seed = Dictionary(uniqueKeysWithValues: paths.map { ($0, original) })
        let transport = LargeVaultTransport(seed, store: fixture.store)
        let client = fixture.client(transport)
        let coordinator = try fixture.coordinator()
        let downloaded = try await coordinator.synchronize(client: client, vault: fixture.vault,
                                                             publication: fixture.publication, check: {})
        XCTAssertTrue(downloaded.restoredSnapshot)
        XCTAssertTrue(downloaded.modifiedLocal)
        XCTAssertTrue(downloaded.conflicts.isEmpty)
        let local = try await fixture.vault.syncInventory(expected: Set(paths))
        XCTAssertEqual(local, seed.mapValues(NativeMemoryVaultPortability.digest))
        let first = try await fixture.store.load()
        XCTAssertEqual(first?.journal.bases, local)
        XCTAssertEqual(first?.journal.agreed, local)
        XCTAssertNil(first?.journal.snapshotProgress)

        let vaultRoot = fixture.directory.appendingPathComponent("Vault")
        for path in paths {
            try Data(edit.utf8).write(to: vaultRoot.appendingPathComponent(path))
        }
        let uploaded = try await coordinator.synchronize(client: client, vault: fixture.vault,
                                                           publication: fixture.publication, check: {})
        XCTAssertEqual(uploaded.queued, 0)
        XCTAssertTrue(uploaded.conflicts.isEmpty)
        let hosted = await transport.contents
        let posts = await transport.batchSizes
        XCTAssertEqual(hosted, seed.mapValues { _ in edit })
        XCTAssertEqual(posts.count, 26)
        XCTAssertEqual(posts.reduce(0, +), paths.count)
        let final = try await fixture.store.load()
        XCTAssertEqual(final?.journal.agreed, hosted.mapValues(NativeMemoryVaultPortability.digest))
        XCTAssertNil(final?.journal.tracked)
    }

    func testSyncInventoryCanEnumerateTenThousandNotesInOneFolder() async throws {
        let fixture = try Fixture()
        defer { fixture.clean() }
        let shared = fixture.directory.appendingPathComponent("Vault/shared")
        try FileManager.default.createDirectory(at: shared, withIntermediateDirectories: true)
        for index in 0..<10_000 {
            try Data().write(to: shared.appendingPathComponent("note-\(index).md"))
        }
        let entries = try await fixture.vault.syncEntries()
        XCTAssertEqual(entries.filter { !$0.isFolder }.count, 10_000)
        try Data().write(to: shared.appendingPathComponent("extra.md"))
        do {
            _ = try await fixture.vault.syncEntries()
            XCTFail("A larger vault returned a silently truncated inventory")
        } catch NativeMemoryVault.Failure.capacity {}
    }

    func testConcurrentChangeAfterSnapshotUsesItsCursorRatherThanRepeatingCapture() async throws {
        let fixture = try Fixture()
        defer { fixture.clean() }
        let earlier = "captured version"
        let later = "current version"
        let oldHash = NativeMemoryVaultPortability.digest(earlier)
        let newHash = NativeMemoryVaultPortability.digest(later)
        let oldItem: [String: Any] = ["path": path, "content": earlier, "size": earlier.utf8.count,
                                      "updatedAt": 1, "revision": oldHash]
        let newItem: [String: Any] = ["path": path, "content": later, "size": later.utf8.count,
                                      "updatedAt": 2, "revision": newHash]
        let first = FlowTransport([.value(settings), .value(snapshot(notes: [oldItem])), .value(["note": newItem])],
                                  store: fixture.store)
        let coordinator = try fixture.coordinator()
        do {
            _ = try await coordinator.synchronize(client: fixture.client(first), vault: fixture.vault,
                publication: fixture.publication, check: {})
            XCTFail("The Mac accepted a note that changed after capture")
        } catch NativeVaultSyncError.feedGap {}
        let before = try await fixture.vault.syncDocument(path)
        XCTAssertNil(before)
        let saved = try await fixture.store.load()
        XCTAssertEqual(saved?.journal.cursor, "snapshot-head")
        XCTAssertNil(saved?.journal.snapshotProgress)
        XCTAssertNil(saved?.journal.agreed[path])

        let feed: [String: Any] = ["cursor": "current-head", "hasMore": false, "changes": [
            ["kind": "update", "path": path, "sequence": 7, "revision": newHash,
             "previousRevision": oldHash, "occurredAt": 2]
        ]]
        let second = FlowTransport([.value(settings), .value(feed), .value(["note": newItem])], store: fixture.store)
        let restarted = try fixture.coordinator()
        let recovered = try await restarted.synchronize(client: fixture.client(second), vault: fixture.vault,
            publication: fixture.publication, check: {})
        XCTAssertFalse(recovered.restoredSnapshot)
        let after = try await fixture.vault.syncDocument(path)
        XCTAssertEqual(after?.hash, newHash)
    }

    func testLocalMoveRefusesLegacyAndTrackedWork() async throws {
        let fixture = try Fixture()
        defer { fixture.clean() }
        let coordinator = try fixture.coordinator()
        try await coordinator.requireSettledForLocalMove(check: {})
        var legacy = try NativeVaultSyncJournal(binding: fixture.binding)
        try legacy.installReviewedBaseline(revisions: [:], cursor: "ready", sequence: 0)
        try legacy.enqueue(.init(kind: .write, path: path, expectedRevision: nil, content: "pending"))
        _ = try legacy.beginDispatch()
        let saved = try await fixture.store.save(legacy, expectedSHA256: nil)
        do {
            try await coordinator.requireSettledForLocalMove(check: {})
            XCTFail("A local move hid pending legacy writes")
        } catch NativeVaultSyncJournal.Failure.reviewRequired {}

        var tracked = try NativeVaultSyncJournal(binding: fixture.binding)
        let client = fixture.client(FlowTransport([], store: fixture.store))
        let request = try client.prepareBatch([.write(path: path, expectedRevision: nil, content: "pending")])
        try tracked.track(request, mutations: [.init(kind: .write, path: path, expectedRevision: nil, content: "pending")])
        _ = try await fixture.store.save(tracked, expectedSHA256: saved.sha256)
        do {
            try await coordinator.requireSettledForLocalMove(check: {})
            XCTFail("A local move hid a tracked request")
        } catch NativeVaultSyncJournal.Failure.reviewRequired {}
    }

    func testHostedPublicationRefusesChangedLocalVersionAndRevokedLease() async throws {
        let fixture = try Fixture()
        defer { fixture.clean() }
        let first = try await fixture.vault.save(path, text: "first", expectedHash: nil)
        let second = try await fixture.vault.save(path, text: "local writer", expectedHash: first.hash)
        do {
            try await fixture.vault.publishHostedNote(path, text: "hosted", replacing: first.hash, publication: fixture.publication)
            XCTFail("A stale remote update overwrote a newer local note")
        } catch NativeMemoryVault.Failure.conflict {}
        fixture.publication.lease.revoke()
        do {
            try await fixture.vault.publishHostedNote(path, text: nil, replacing: second.hash, publication: fixture.publication)
            XCTFail("A retired scope deleted a note")
        } catch is CancellationError {}
        let retained = try await fixture.vault.syncDocument(path)
        XCTAssertEqual(retained?.text, "local writer")
    }

    func testOutboundUndoUsesRetainedCheckpointAndCannotReapplyOnRestart() async throws {
        let fixture = try Fixture()
        defer { fixture.clean() }
        let seed = try await fixture.vault.save(path, text: "local original", expectedHash: nil)
        let archive = try NativeMemoryVaultPortability.decode(await fixture.vault.exportArchive(includeHistory: true))
        var journal = try NativeVaultSyncJournal(binding: fixture.binding)
        try journal.agree(path: path, revision: seed.hash)
        _ = try await fixture.store.save(journal, expectedSHA256: nil)
        let checkpoint = UUID()
        let transport = FlowTransport([.value(["checkpointId": checkpoint.uuidString, "created": 1, "updated": 0])], store: fixture.store)
        let client = fixture.client(transport)
        let request = try client.prepareMigrationApply(archive: archive, workspaceMappings: [],
            planId: NativeMemoryVaultPortability.digest("fixture plan"), selectedPaths: [path])
        _ = try await fixture.coordinator().performMigration(request, client: client, check: {})
        let applied = try await fixture.store.load()
        let retained = try XCTUnwrap(applied?.journal.migration)
        XCTAssertTrue(try XCTUnwrap(applied?.journal.migrationPaused))
        XCTAssertEqual(retained.checkpointID, checkpoint)
        XCTAssertEqual(retained.paths, [path])
        let reopened = try fixture.coordinator()
        let undoTransport = FlowTransport([.value(["operationId": request.id, "checkpointId": checkpoint.uuidString]),
            .value(["undone": true]), .value(settings)], store: fixture.store)
        let undoClient = fixture.client(undoTransport)
        let undo = try await reopened.undoRequest(expecting: retained, client: undoClient, check: {})
        _ = try await reopened.performMigration(undo, client: undoClient, check: {})
        let status = try await fixture.coordinator().synchronize(client: undoClient, vault: fixture.vault,
                                                                 publication: fixture.publication, check: {})
        XCTAssertTrue(status.migrationPaused)
        XCTAssertNil(status.migration)
        let saved = try await fixture.store.load()
        XCTAssertNil(saved?.journal.agreed[path])
        let localNote = try await fixture.vault.syncDocument(path)
        XCTAssertEqual(localNote?.text, seed.text)
        let posts = await undoTransport.posts
        XCTAssertEqual(posts.count, 1, "Restart must not automatically reapply the reverted archive")
    }

    @MainActor
    func testLocalConflictCopyIsExcludedFromReviewedUploadAndKeptInFullBackup() async throws {
        let fixture = try Fixture()
        defer { fixture.clean() }
        _ = try await fixture.vault.save(path, text: "original", expectedHash: nil)
        try await fixture.vault.makeFolder("shared/Hosted conflicts")
        let copy = "shared/Hosted conflicts/retained.md"
        _ = try await fixture.vault.save(copy, text: "private conflict copy", expectedHash: nil)
        let full = try NativeMemoryVaultPortability.decode(await fixture.vault.exportArchive(includeHistory: true))
        let outbound = try NativeVaultSyncPanel.hostedArchive(full)
        XCTAssertTrue(full.documents.contains { $0.path == copy })
        XCTAssertTrue(full.directories.contains("shared/Hosted conflicts"))
        XCTAssertEqual(outbound.documents.map(\.path), [path])
        XCTAssertFalse(outbound.directories.contains("shared/Hosted conflicts"))
        XCTAssertEqual(outbound.stats.documents, 1)
    }

    private var settings: [String: Any] { ["sourceOfTruth": "mac", "preferredResolution": "review_mac"] }

    private func snapshot(notes: [[String: Any]] = []) -> [String: Any] {
        ["snapshotId": UUID().uuidString, "capturedAt": 100, "expiresAt": 900_100, "notes": notes,
         "hasMore": false, "nextPageToken": NSNull(), "cursor": "snapshot-head"]
    }

    private struct Fixture {
        let directory: URL
        let vault: NativeMemoryVault
        let store: NativeVaultSyncJournalStore
        let binding: NativeVaultSyncJournal.Binding
        let grant: NativeSessionGrant
        let handshake: NativeHostedHandshake
        let publication = NativeMemoryVault.ImportPublication(lease: .init(), deadline: .distantFuture, now: { .now })

        init() throws {
            directory = URL(fileURLWithPath: "/private/tmp/fusion-sync374-" + UUID().uuidString, isDirectory: true)
            let root = directory.appendingPathComponent("Vault", isDirectory: true)
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            vault = try NativeMemoryVault(url: root, importWitnessDirectory: directory.appendingPathComponent("Witness"))
            let issuer = try NativeIssuer("https://sync374.example.test")
            let account = try NativeAccount(ownerId: "fixture", displayName: "Fixture", email: "fixture@example.test")
            let session = try NativeSession(issuer: issuer, sessionId: UUID(), account: account, expiresAt: .now + 600,
                capabilities: NativeCapability.allCases, consentScope: .vaultSync)
            grant = try .init(session: session, accessToken: NativeAccessToken("fna1_" + String(repeating: "f", count: 43)))
            handshake = .init(serverVersion: "0.19.14", protocolVersion: 1, minClientProtocol: 1, maxClientProtocol: 1,
                              capabilities: ["vault-sync-v1"])
            binding = .init(issuer: issuer.rawValue, owner: account.ownerId, vaultID: UUID().uuidString)
            store = try NativeVaultSyncJournalStore(binding: binding, rootURL: directory.appendingPathComponent("Journal"))
        }

        func client(_ transport: any NativeHTTPTransport) -> NativeVaultSyncClient {
            .init(grant: grant, handshake: handshake, handshakeIssuer: grant.session.issuer, transport: transport)
        }

        func coordinator() throws -> NativeVaultSyncCoordinator {
            try NativeVaultSyncCoordinator(binding: binding,
                store: NativeVaultSyncJournalStore(binding: binding, rootURL: directory.appendingPathComponent("Journal")))
        }

        func clean() { try? FileManager.default.removeItem(at: directory) }
    }
}

private actor LargeVaultTransport: NativeHTTPTransport {
    let snapshotID = UUID()
    let paths: [String]
    let store: NativeVaultSyncJournalStore
    private(set) var contents: [String: String]
    private(set) var batchSizes: [Int] = []

    init(_ seed: [String: String], store: NativeVaultSyncJournalStore) {
        contents = seed
        paths = seed.keys.sorted()
        self.store = store
    }

    func send(_ request: URLRequest, maximumResponseBytes: Int) async throws -> NativeHTTPResult {
        let settings = ["sourceOfTruth": "mac", "preferredResolution": "review_mac"]
        let url = try XCTUnwrap(request.url)
        let query = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems
        func field(_ name: String) -> String? { query?.first(where: { $0.name == name })?.value }
        let response: [String: Any]
        if let body = request.httpBody, request.httpMethod == "POST" {
            let pending = try await store.load()?.journal.tracked
            XCTAssertEqual(pending?.request.body, body)
            let payload = try XCTUnwrap(JSONSerialization.jsonObject(with: body) as? [String: Any])
            XCTAssertEqual(payload["operationId"] as? String, pending?.request.id)
            let changes = try XCTUnwrap(payload["changes"] as? [[String: Any]])
            XCTAssertTrue((1...100).contains(changes.count))
            batchSizes.append(changes.count)
            var results: [[String: Any]] = []
            for (index, change) in changes.enumerated() {
                let path = try XCTUnwrap(change["path"] as? String)
                let text = try XCTUnwrap(change["content"] as? String)
                let before = try XCTUnwrap(contents[path])
                XCTAssertEqual(change["expectedRevision"] as? String, NativeMemoryVaultPortability.digest(before))
                contents[path] = text
                results.append(["index": index, "status": "applied", "revision": NativeMemoryVaultPortability.digest(text)])
            }
            response = ["results": results, "sourceOfTruth": settings["sourceOfTruth"]!,
                        "preferredResolution": settings["preferredResolution"]!]
        } else if field("settings") == "1" {
            response = settings
        } else if field("snapshot") == "1" {
            let offset = try XCTUnwrap(Int(field("pageToken") ?? "0"))
            XCTAssertTrue(paths.indices.contains(offset))
            let limit = min(offset + 100, paths.count)
            let more = limit < paths.count
            let notes = try paths[offset..<limit].map(note)
            response = ["snapshotId": snapshotID.uuidString, "capturedAt": 1, "expiresAt": 900_001,
                        "notes": notes, "hasMore": more, "nextPageToken": more ? String(limit) as Any : NSNull(),
                        "cursor": more ? NSNull() : "fixture-head" as Any]
        } else if let path = field("path") {
            response = ["note": try note(path)]
        } else {
            XCTAssertEqual(field("cursor"), "fixture-head")
            response = ["changes": [], "cursor": "fixture-head", "hasMore": false]
        }
        let data = try JSONSerialization.data(withJSONObject: response)
        XCTAssertLessThanOrEqual(data.count, maximumResponseBytes)
        return .init(statusCode: 200, url: url, mimeType: "application/json", data: data)
    }

    private func note(_ path: String) throws -> [String: Any] {
        let text = try XCTUnwrap(contents[path])
        return ["path": path, "content": text, "revision": NativeMemoryVaultPortability.digest(text),
                "size": text.utf8.count, "updatedAt": 1]
    }
}

private actor FlowTransport: NativeHTTPTransport {
    enum Reply {
        case value([String: Any])
        case error(Int, String)
        case offline
    }

    private var replies: [Reply]
    private let store: NativeVaultSyncJournalStore
    private(set) var posts: [Data] = []

    init(_ replies: [Reply], store: NativeVaultSyncJournalStore) {
        self.replies = replies
        self.store = store
    }

    func send(_ request: URLRequest, maximumResponseBytes: Int) async throws -> NativeHTTPResult {
        if let body = request.httpBody, request.httpMethod == "POST" {
            let pending = try await store.load()?.journal.tracked
            XCTAssertEqual(pending?.request.body, body, "Request bytes must be durable before POST")
            posts.append(body)
        }
        guard !replies.isEmpty else { throw NativeVaultSyncError.invalidResponse }
        let url = try XCTUnwrap(request.url)
        switch replies.removeFirst() {
        case .value(let value):
            return try .init(statusCode: 200, url: url, mimeType: "application/json",
                data: JSONSerialization.data(withJSONObject: value))
        case .error(let status, let code):
            return try .init(statusCode: status, url: url, mimeType: "application/json",
                data: JSONSerialization.data(withJSONObject: ["error": ["code": code, "message": "fixture"]]))
        case .offline: throw NativeIdentityError.transportUnavailable
        }
    }
}
