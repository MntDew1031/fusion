import Foundation
import FusionCore
import XCTest
@testable import FusionMac

@MainActor
final class NativeVaultSyncArchiveTests: XCTestCase {
    func testHostedConflictCopyPreservesBothVersionsAndIsIdempotent() async throws {
        try await verifyConflictCopy(sourcePath: "shared/review.md")
    }

    func testHostedConflictCopyWithTwoNestedSourceFolders() async throws {
        try await verifyConflictCopy(sourcePath: "shared/review/nested/plan.md")
    }

    private func verifyConflictCopy(sourcePath: String) async throws {
        let root = try stagingRoot()
        defer { try? FileManager.default.trashItem(at: root, resultingItemURL: nil) }
        let vaultURL = root.appendingPathComponent("Vault", isDirectory: true)
        let original = vaultURL.appendingPathComponent(sourcePath)
        try FileManager.default.createDirectory(at: original.deletingLastPathComponent(),
                                                withIntermediateDirectories: true)
        let macBytes = Data("Mac edit\n".utf8)
        try macBytes.write(to: original)
        let vault = try NativeMemoryVault(url: vaultURL, importWitnessDirectory: root.appendingPathComponent("Witnesses"))
        let hostedContent = "Hosted edit\n"
        let hostedBytes = Data(hostedContent.utf8)
        let revision = NativeMemoryVaultPortability.digest(hostedContent)
        let response = try ArchiveStep.reply(200, ["note": [
            "path": sourcePath, "size": hostedBytes.count, "updatedAt": 1, "content": hostedContent, "revision": revision
        ]])
        let (client, _) = try makeClient([response, response])
        let conflictFolder = vaultURL.appendingPathComponent(NativeVaultSyncCoordinator.conflictFolder)
        let filename = NativeMemoryVaultPortability.digest(sourcePath + ":" + revision) + ".md"
        for _ in 0..<2 {
            let hosted = try await client.note(path: sourcePath)
            XCTAssertEqual(hosted.revision, revision)
            let archive = NativeVaultSyncPanel.conflictCopyArchive([hosted])
            let preview = try await vault.previewArchive(archive, mappings: [], includeHistory: false)
            try await vault.applyImport(preview)
            XCTAssertEqual(try Data(contentsOf: original), macBytes)
            XCTAssertEqual(try Data(contentsOf: conflictFolder.appendingPathComponent(filename)), hostedBytes)
            XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: conflictFolder.path), [filename])
        }
    }

    func testArchiveContinuesTheExactExistingCaptureAfterNetworkFailure() async throws {
        let root = try stagingRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let fixture = try fixtures()
        let (client, transport) = try makeClient([
            try .reply(200, fixture["archiveFirstPage"]), .unavailable, try .reply(200, fixture["archiveFinalPage"])
        ])
        let capture = NativeVaultSyncArchiveCapture(stagingRoot: root)
        do { _ = try await capture.collect(using: client); XCTFail("A partial archive was exposed") }
        catch { XCTAssertEqual(error as? NativeVaultSyncError, .unavailable) }
        let archive = try await capture.collect(using: client)
        let token = "fixture-owner-bound-archive-page"
        let requests = await transport.queries
        XCTAssertEqual(requests.map { $0["pageToken"] }, [nil, token, token])
        XCTAssertTrue(requests.allSatisfy { $0["archive"] == "1" && $0["limit"] == "100" })
        XCTAssertEqual(archive.cursor, "00000000-0000-4000-8000-000000000009:5")
        XCTAssertEqual(archive.workspaceKeys, ["browser-browser"])
        XCTAssertEqual(archive.revisions, ["shared/review.md": NativeMemoryVaultPortability.digest("abc")])
        try archive.verify()
        var directories: [String] = [], notes: [String] = [], history: [String] = [], pinnedPaths: [String] = []
        try archive.forEachPage { page in
            directories += page.directories
            notes += page.documents.map(\.content)
            history += (page.history ?? []).flatMap { $0.revisions.map(\.content) }
            pinnedPaths += page.workspaceConfigs.flatMap { $0.config.selectedPaths }
        }
        XCTAssertEqual(directories, ["shared/empty"])
        XCTAssertEqual(notes, ["abc"])
        XCTAssertEqual(history, ["abc"])
        XCTAssertEqual(pinnedPaths, ["shared/review.md"])
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root.path), [])
    }

    func testOnlyTypedInvalidContinuationRestartsFromTheFirstPage() async throws {
        let root = try stagingRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let fixture = try fixtures()
        let (client, transport) = try makeClient([
            try .reply(200, fixture["archiveFirstPage"]), try .reply(409, fixture["archiveInvalidResponse"]),
            try .reply(200, fixture["archiveFirstPage"]), try .reply(200, fixture["archiveFinalPage"])
        ])
        let archive = try await NativeVaultSyncArchiveCapture(stagingRoot: root).collect(using: client)
        XCTAssertEqual(archive.stats.documents, 1)
        let token = "fixture-owner-bound-archive-page"
        let requests = await transport.queries
        XCTAssertEqual(requests.map { $0["pageToken"] }, [nil, token, nil, token])
    }

    func testDifferentSessionCannotContinueAnExistingCapture() async throws {
        let root = try stagingRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let fixture = try fixtures()
        let (first, _) = try makeClient([try .reply(200, fixture["archiveFirstPage"]), .unavailable])
        let (second, secondTransport) = try makeClient([try .reply(200, fixture["archiveFinalPage"])])
        let capture = NativeVaultSyncArchiveCapture(stagingRoot: root)
        do { _ = try await capture.collect(using: first); XCTFail("A partial archive was exposed") }
        catch { XCTAssertEqual(error as? NativeVaultSyncError, .unavailable) }
        do { _ = try await capture.collect(using: second); XCTFail("The continuation crossed sessions") }
        catch { XCTAssertEqual(error as? NativeVaultSyncError, .invalidRequest) }
        let requests = await secondTransport.queries
        XCTAssertTrue(requests.isEmpty)
    }

    func testArchiveRejectsMixedSnapshotsAndMalformedOrIncompleteAggregate() async throws {
        let root = try stagingRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let fixture = try fixtures()
        let first = try XCTUnwrap(fixture["archiveFirstPage"] as? [String: Any])
        let final = try XCTUnwrap(fixture["archiveFinalPage"] as? [String: Any])
        let firstBody = try XCTUnwrap(first["archive"] as? [String: Any])
        let finalBody = try XCTUnwrap(final["archive"] as? [String: Any])
        let document = try XCTUnwrap((firstBody["documents"] as? [[String: Any]])?.first)
        var mixed = final, incomplete = final, wrongHash = first, duplicates = final, privateConfig = final
        var orphaned = first, duplicateHistory = final
        mixed["snapshotId"] = "00000000-0000-4000-8000-000000000011"
        incomplete["archive"] = finalBody.merging(["history": []]) { _, replacement in replacement }
        wrongHash["archive"] = firstBody.merging(["documents": [document.merging(["content": "xyz"]) { _, update in update }]]) { _, update in update }
        orphaned["archive"] = firstBody.merging(["directories": ["shared/absent/nested"]]) { _, update in update }
        duplicates["archive"] = finalBody.merging(["directories": ["shared/EMPTY"]]) { _, update in update }
        let group = try XCTUnwrap((finalBody["history"] as? [[String: Any]])?.first)
        duplicateHistory["archive"] = finalBody.merging(["history": [group, group]]) { _, update in update }
        let config: [String: Any] = ["version": 1, "includeShared": true, "selectedPaths": [], "serverSelection": "not-allowed"]
        privateConfig["archive"] = finalBody.merging(["workspaceConfigs": [["workspaceKey": "fixture", "config": config]]]) { _, update in update }
        for (first, final) in [(first, mixed), (first, incomplete), (wrongHash, final),
                               (first, duplicates), (first, privateConfig), (orphaned, final), (first, duplicateHistory)] {
            let (client, transport) = try makeClient([try .reply(200, first), try .reply(200, final)])
            let capture = NativeVaultSyncArchiveCapture(stagingRoot: root)
            do { _ = try await capture.collect(using: client); XCTFail("An invalid archive was exposed") }
            catch { XCTAssertEqual(error as? NativeVaultSyncError, .invalidResponse) }
            let before = await transport.queries
            do { _ = try await capture.collect(using: client); XCTFail("An invalid capture restarted") }
            catch { XCTAssertEqual(error as? NativeVaultSyncError, .invalidRequest) }
            let after = await transport.queries
            XCTAssertEqual(after.count, before.count)
        }
    }

    func testStagesMoreThanTenThousandRowsInBoundedPages() async throws {
        let root = try stagingRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let fixture = try fixtures()
        let finalTemplate = try JSONSerialization.data(withJSONObject: XCTUnwrap(fixture["archiveFinalPage"]))
        let content = String(repeating: "c", count: 4_096)
        let digest = NativeMemoryVaultPortability.digest(content)
        let documents = 10_000
        let folderCount = 200
        let notePages = documents / 100
        let stats = ["directories": folderCount, "documents": documents, "revisions": 0, "bytes": documents * content.utf8.count]
        let folderPages = folderCount / 100
        let (client, transport) = try makeClient(steps: []) { token in
            let index: Int
            if let token {
                guard let pageIndex = Int(token), (1..<notePages + folderPages).contains(pageIndex) else {
                    throw NativeVaultSyncError.invalidRequest
                }
                index = pageIndex
            } else { index = 0 }
            let hasMore = index + 1 < notePages + folderPages
            let rows = (index * 100)..<(index * 100 + 100)
            let folders = index < folderPages ? rows.map { "shared/folder\($0)" } : []
            let notes = index < folderPages ? [] : rows.map {
                ["path": "shared/note\($0 - folderCount).md", "size": content.utf8.count, "updatedAt": 1,
                 "content": content, "hash": digest] as [String: Any]
            }
            var response = try XCTUnwrap(JSONSerialization.jsonObject(with: finalTemplate) as? [String: Any])
            let body = try XCTUnwrap(response["archive"] as? [String: Any])
            response["hasMore"] = hasMore
            response["nextPageToken"] = hasMore ? String(index + 1) as Any : NSNull()
            if hasMore { response["cursor"] = NSNull() }
            response["archive"] = body.merging(["stats": stats, "directories": folders, "documents": notes,
                                                 "workspaceConfigs": [], "history": []]) { _, update in update }
            return try JSONSerialization.data(withJSONObject: response)
        }
        let archive = try await NativeVaultSyncArchiveCapture(stagingRoot: root).collect(using: client)
        XCTAssertEqual(archive.revisions.count, documents)
        XCTAssertEqual(archive.stats.bytes, documents * content.utf8.count)
        var actual = 0
        try archive.forEachPage { page in
            XCTAssertLessThanOrEqual(page.documents.count + page.directories.count, 100)
            actual += page.documents.count
        }
        XCTAssertEqual(actual, documents)
        let requests = await transport.queries
        XCTAssertEqual(requests.count, notePages + folderPages)
    }

    func testHostedMoveClonesBackupSeedsCursorAndRestoresTheOriginalSelectionAfterRestart() async throws {
        try await testMove(.undo)
    }

    func testHostedMoveUndoRefusesWhenThePreviousVaultChanged() async throws {
        try await testMove(.refuseUndo)
    }

    func testConfirmedBackupRemovalMovesOnlyTheVerifiedCopyAndRetiresUndo() async throws {
        try await testMove(.remove)
    }

    func testBackupRemovalRefusesAChangedCopyAndKeepsUndo() async throws {
        try await testMove(.refuseRemove)
    }

    func testCancelledBackupRemovalRestoresTheBackupAndKeepsUndo() async throws {
        try await testMove(.cancelRemove)
    }

    private enum MoveAction { case undo, refuseUndo, remove, refuseRemove, cancelRemove }

    private func testMove(_ action: MoveAction) async throws {
        let root = try stagingRoot()
        let suite = "fusion-hosted-move-" + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: root)
        }
        let sourceURL = root.appendingPathComponent("Local", isDirectory: true)
        try FileManager.default.createDirectory(at: sourceURL.appendingPathComponent("shared"),
                                                withIntermediateDirectories: true)
        let localNote = sourceURL.appendingPathComponent("shared/local.md")
        let localBytes = Data("previous local bytes".utf8)
        try localBytes.write(to: localNote)
        let profile = LocalProfileID()
        let bookmarks = NativeMemoryGalaxyBookmarks(defaults: defaults, scope: TransferBookmarkScope())
        let previous = try await bookmarks.remember(sourceURL, profile: profile,
                                                    intent: bookmarks.beginIntent(profile), writable: true)
        let fixture = try fixtures()
        let (client, _) = try makeClient([
            try .reply(200, fixture["archiveFirstPage"]), try .reply(200, fixture["archiveFinalPage"])
        ])
        let capture = try await NativeVaultSyncArchiveCapture(stagingRoot: root).collect(using: client)
        let account = NativeAccountKey(issuer: try NativeIssuer("https://fusion.example"), ownerId: "fixture-owner")
        func binding(_ record: NativeMemoryGalaxyBookmarks.Record) -> NativeVaultSyncJournal.Binding {
            .init(issuer: account.issuer.rawValue, owner: account.ownerId, vaultID: record.id.uuidString.lowercased())
        }
        let journalRoot = root.appendingPathComponent("Journals", isDirectory: true)
        let store = try NativeVaultSyncJournalStore(binding: binding(previous), rootURL: journalRoot)
        let coordinator = try NativeVaultSyncCoordinator(binding: binding(previous), store: store)
        let access = NativeHostedSession.VaultAccess(key: account, generation: UUID(),
            publication: .init(lease: .init(), deadline: .distantFuture, now: { Date() }), client: client)
        let session = NativeVaultSyncDriver.Session(coordinator: coordinator, access: access, check: {})
        let container = try await NativeHostedVaultMove.apply(capture, into: root,
            source: NativeMemoryVault(url: sourceURL, importWitnessDirectory: root.appendingPathComponent("witness")),
            current: previous, bookmarks: bookmarks, session: session, journalRoot: journalRoot, canChangeVault: { true })
        let reopened = NativeMemoryGalaxyBookmarks(defaults: defaults, scope: TransferBookmarkScope())
        reopened.load(profile)
        let selected = try XCTUnwrap(reopened.record(profile))
        let undo = try XCTUnwrap(reopened.hostedUndo(profile))
        XCTAssertNotEqual(selected.id, previous.id)
        let hostedURL = try await reopened.restoreURL(selected, profile: profile)
        XCTAssertEqual(hostedURL.path, container.appendingPathComponent("Hosted Vault").path)
        let movedNote = hostedURL.appendingPathComponent("shared/review.md")
        XCTAssertEqual(try Data(contentsOf: movedNote), Data("abc".utf8))
        let moved = try NativeMemoryVault(url: hostedURL,
                                        importWitnessDirectory: root.appendingPathComponent("witness"))
        let history = try await moved.history("shared/review.md")
        XCTAssertEqual(history.count, 1)
        let preparedStore = try NativeVaultSyncJournalStore(binding: binding(selected), rootURL: journalRoot)
        let prepared = try await preparedStore.load()
        XCTAssertEqual(prepared?.journal.cursor, capture.cursor)
        XCTAssertEqual(prepared?.journal.agreed, capture.revisions)
        let frozen = container.appendingPathComponent("Previous Vault/shared/local.md")
        XCTAssertEqual(try Data(contentsOf: frozen), localBytes)
        switch action {
        case .remove, .refuseRemove, .cancelRemove:
            let retired = root.appendingPathComponent("fixture-trash", isDirectory: true)
            if action == .refuseRemove { try Data("retained edit".utf8).write(to: frozen) }
            if action == .remove {
                try await NativeHostedVaultMove.removePreviousBackup(undo, current: selected, bookmarks: reopened,
                    recycle: { staged in try FileManager.default.moveItem(at: staged, to: retired) })
                XCTAssertNil(reopened.hostedUndo(profile))
                XCTAssertEqual(try Data(contentsOf: retired.appendingPathComponent("shared/local.md")), localBytes)
                XCTAssertFalse(FileManager.default.fileExists(atPath: frozen.path))
            } else {
                do {
                    try await NativeHostedVaultMove.removePreviousBackup(undo, current: selected, bookmarks: reopened,
                        recycle: { staged in
                            if action == .cancelRemove {
                                withUnsafeCurrentTask { $0?.cancel() }
                                throw CancellationError()
                            }
                            try FileManager.default.moveItem(at: staged, to: retired)
                        })
                    XCTFail("An interrupted or changed backup must be retained for review")
                } catch {
                    XCTAssertEqual(reopened.hostedUndo(profile), undo)
                    XCTAssertFalse(FileManager.default.fileExists(atPath: retired.path))
                    XCTAssertEqual(try Data(contentsOf: frozen),
                                   action == .refuseRemove ? Data("retained edit".utf8) : localBytes)
                }
            }
            XCTAssertEqual(reopened.record(profile), selected)
            XCTAssertEqual(try Data(contentsOf: localNote), localBytes)
        case .refuseUndo:
            let edit = Data("new external local bytes".utf8)
            try edit.write(to: localNote)
            do {
                try await NativeHostedVaultMove.undo(undo, current: selected, bookmarks: reopened,
                    journalRoot: journalRoot, canChangeVault: { true })
                XCTFail("An external edit should refuse Undo")
            } catch {
                XCTAssertEqual(reopened.record(profile), selected)
                XCTAssertEqual(try Data(contentsOf: localNote), edit)
                XCTAssertEqual(try Data(contentsOf: frozen), localBytes)
            }
        case .undo:
            try await NativeHostedVaultMove.undo(undo, current: selected, bookmarks: reopened,
                journalRoot: journalRoot, canChangeVault: { true })
            XCTAssertEqual(reopened.record(profile), previous)
            XCTAssertNil(reopened.hostedUndo(profile))
            XCTAssertEqual(try Data(contentsOf: localNote), localBytes)
            let paused = try await store.load()
            XCTAssertEqual(paused?.journal.migrationPaused, true)
            let afterUndo = NativeMemoryGalaxyBookmarks(defaults: defaults, scope: TransferBookmarkScope())
            afterUndo.load(profile)
            XCTAssertTrue(afterUndo.isLocalMovePaused(profile), "The pause must survive relaunch and a different hosted account")
            XCTAssertFalse(afterUndo.isLocalMovePaused(LocalProfileID()))
            try afterUndo.resumeAfterLocalMove(previous)
            XCTAssertFalse(afterUndo.isLocalMovePaused(profile))
        }
        XCTAssertEqual(try Data(contentsOf: movedNote), Data("abc".utf8))
    }

    private func stagingRoot() throws -> URL {
        let root = URL(fileURLWithPath: "/private/tmp", isDirectory: true)
            .appendingPathComponent("fusion-archive-fixture-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        return root
    }

    private func fixtures() throws -> [String: Any] {
        var root = URL(fileURLWithPath: #filePath)
        for _ in 0..<5 { root.deleteLastPathComponent() }
        let data = try Data(contentsOf: root.appendingPathComponent("tests/fixtures/vault-sync-v1.json"))
        return try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
    }

    private func makeClient(_ steps: [ArchiveStep]) throws -> (NativeVaultSyncClient, ArchiveTransport) {
        try makeClient(steps: steps, generatePage: nil)
    }

    private func makeClient(steps: [ArchiveStep], generatePage: (@Sendable (String?) throws -> Data)?)
        throws -> (NativeVaultSyncClient, ArchiveTransport) {
        let issuer = try NativeIssuer("https://fusion.example")
        let account = try NativeAccount(ownerId: "fixture-owner", displayName: "Fixture", email: "fixture@example.invalid")
        let session = try NativeSession(issuer: issuer, sessionId: UUID(), account: account, expiresAt: .distantFuture,
                                        capabilities: NativeCapability.allCases, consentScope: .vaultSync)
        let grant = try NativeSessionGrant(session: session, accessToken: NativeAccessToken("fna1_" + String(repeating: "A", count: 43)))
        let handshake = try NativeHostedHandshake.decode(JSONSerialization.data(withJSONObject: [
            "serverVersion": "0.19.15", "protocolVersion": 1, "minClientProtocol": 1, "maxClientProtocol": 1,
            "capabilities": ["vault-sync-v1"]
        ]))
        let transport = ArchiveTransport(steps, generatePage: generatePage)
        return (NativeVaultSyncClient(grant: grant, handshake: handshake, handshakeIssuer: issuer, transport: transport), transport)
    }
}

private enum ArchiveStep: Sendable {
    case result(Int, Data)
    case unavailable

    static func reply(_ status: Int, _ object: Any?) throws -> Self {
        try .result(status, JSONSerialization.data(withJSONObject: XCTUnwrap(object)))
    }
}

private actor ArchiveTransport: NativeHTTPTransport {
    private var steps: [ArchiveStep]
    private let generatePage: (@Sendable (String?) throws -> Data)?
    private(set) var queries: [[String: String]] = []

    init(_ steps: [ArchiveStep], generatePage: (@Sendable (String?) throws -> Data)?) {
        self.steps = steps
        self.generatePage = generatePage
    }

    func send(_ request: URLRequest, maximumResponseBytes: Int) async throws -> NativeHTTPResult {
        let url = try XCTUnwrap(request.url)
        let items = try XCTUnwrap(URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems)
        let query = Dictionary(uniqueKeysWithValues: items.compactMap { item in item.value.map { (item.name, $0) } })
        queries.append(query)
        let code: Int
        let data: Data
        if let generatePage {
            code = 200; data = try generatePage(query["pageToken"])
        } else if !steps.isEmpty, case let .result(status, bytes) = steps.removeFirst() {
            code = status; data = bytes
        } else { throw NativeVaultSyncError.unavailable }
        XCTAssertLessThanOrEqual(data.count, maximumResponseBytes)
        return NativeHTTPResult(statusCode: code, url: url, mimeType: "application/json", data: data)
    }
}

private struct TransferBookmarkScope: SecurityScopedBookmarking {
    func start(_ url: URL) -> Bool { true }
    func stop(_ url: URL) {}
    func createReadOnly(_ url: URL) throws -> Data { Data(url.path.utf8) }
    func createReadWrite(_ url: URL) throws -> Data { Data(url.path.utf8) }
    func resolve(_ data: Data) throws -> ProjectBookmarkResolution {
        .init(url: URL(fileURLWithPath: String(decoding: data, as: UTF8.self), isDirectory: true), isStale: false)
    }
}
