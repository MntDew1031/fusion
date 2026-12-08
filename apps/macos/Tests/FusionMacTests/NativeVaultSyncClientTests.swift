import Foundation
import FusionCore
import XCTest
@testable import FusionMac

@MainActor
final class NativeVaultSyncClientTests: XCTestCase {
    func testCheckedInFeedAndNoteFixture() async throws {
        let fixture = try fixture()
        let feed = try await fixture.client.feed()
        XCTAssertEqual(feed.changes.map(\.sequence), [2, 3, 4, 5])
        XCTAssertEqual(feed.changes.map(\.kind), [.create, .update, .rename, .delete])
        XCTAssertEqual(feed.changes[2].fromPath, "shared/add.md")
        let note = try await fixture.client.note(path: "shared/migration/review.md")
        XCTAssertEqual(note.content, "Mac update")
        XCTAssertEqual(note.size, 10)
        let requests = await fixture.transport.requests
        XCTAssertEqual(requests.count, 2)
        XCTAssertEqual(requests[0].value(forHTTPHeaderField: "X-Fusion-Hosted-Protocol"), "1")
        XCTAssertEqual(requests[0].value(forHTTPHeaderField: "Authorization"), "Bearer " + fixture.token.rawValue)
        XCTAssertFalse(requests[0].httpShouldHandleCookies)
        XCTAssertEqual(requests[0].url?.host, "fusion.example")
        XCTAssertTrue(URLComponents(url: try XCTUnwrap(requests[0].url), resolvingAgainstBaseURL: false)?.queryItems?
            .contains(URLQueryItem(name: "recovery", value: "snapshot")) == true)
        XCTAssertEqual(URLComponents(url: try XCTUnwrap(requests[1].url), resolvingAgainstBaseURL: false)?.queryItems?.first?.value,
                       "shared/migration/review.md")
    }

    func testBatchRetainsOrderAndRevisionConflict() async throws {
        let fixture = try fixture()
        let revision = "0c31428ba1110c9f9126783f7ebb3dca08f45df3071303b81bfca348a35a3ea8"
        let operation = try fixture.client.prepareBatch([
            .write(path: "shared/migration/review.md", expectedRevision: revision, content: "Mac later"),
            .rename(path: "workspaces/mac-project/import/main.md", toPath: "shared/moved.md", expectedRevision: revision),
            .delete(path: "handoffs/keep/for-review.md", expectedRevision: "12c71913cfbfc8deadef6a1399a94cfdc619dbcf6a797c0f82c9d4a1914a5f44")
        ])
        guard case let .batch(result) = try await fixture.client.dispatch(operation) else {
            return XCTFail("Expected a tracked batch result")
        }
        XCTAssertEqual(result.results.map(\.status), [.conflict, .applied, .applied])
        XCTAssertEqual(result.settings.sourceOfTruth, .mac)
        XCTAssertNil(result.results[0].conflict?.currentContent)
        let conflict = try XCTUnwrap(result.results[0].conflict)
        let current = try await fixture.client.note(path: conflict.path)
        XCTAssertEqual(current.revision, conflict.currentRevision)
        XCTAssertEqual(current.content, "Mac update")
        let requests = await fixture.transport.requests
        let body = try XCTUnwrap(requests.first?.httpBody)
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: body) as? [String: Any])
        XCTAssertEqual(object["action"] as? String, "batch")
        XCTAssertEqual(object["operationId"] as? String, operation.id)
        XCTAssertTrue(NativeVaultSyncPreparedOperation.validID(operation.id))
        XCTAssertEqual((object["changes"] as? [[String: Any]])?[1]["kind"] as? String, "rename")
    }

    func testConsentIssuerAndHandshakeGateBeforeNetwork() async throws {
        for (consent, issuerMatches, capability) in [(false, true, true), (true, false, true), (true, true, false)] {
            let fixture = try fixture(consent: consent, issuerMatches: issuerMatches, capability: capability)
            do { _ = try await fixture.client.feed(); XCTFail("Unapproved request succeeded") }
            catch let error as NativeVaultSyncError {
                XCTAssertEqual(error, consent ? .updateRequired : .consentRequired)
            }
            let requests = await fixture.transport.requests
            XCTAssertTrue(requests.isEmpty)
        }
    }

    func testDisabledMissingAndCursorErrorsStayDistinct() async throws {
        for (status, code, expected) in [
            (404, "vault_sync_disabled", NativeVaultSyncError.serviceDisabled),
            (404, "note_not_found", .noteMissing),
            (409, "cursor_invalid", .cursorInvalid)
        ] {
            let fixture = try fixture(status: status, response: ["error": ["code": code, "message": "not shown"]])
            do {
                if status == 409 { _ = try await fixture.client.feed() }
                else { _ = try await fixture.client.note(path: "shared/migration/review.md") }
                XCTFail("Expected \(expected)")
            } catch let error as NativeVaultSyncError { XCTAssertEqual(error, expected) }
        }
    }

    func testFeedGapAndChangedOriginFailClosed() async throws {
        var response = try XCTUnwrap(try fixtureObject()["feedResponse"] as? [String: Any])
        var changes = try XCTUnwrap(response["changes"] as? [[String: Any]])
        changes.remove(at: 1)
        response["changes"] = changes
        let gap = try fixture(response: response)
        do { _ = try await gap.client.feed(afterSequence: 1); XCTFail("Gap accepted") }
        catch let error as NativeVaultSyncError { XCTAssertEqual(error, .feedGap) }
        let redirected = try fixture(responseURL: URL(string: "https://elsewhere.example/api/native/v1/vault-sync")!)
        do { _ = try await redirected.client.feed(afterSequence: 1); XCTFail("Origin changed") }
        catch let error as NativeVaultSyncError { XCTAssertEqual(error, .invalidResponse) }
    }

    func testReviewedMigrationPayloadsAndResponses() async throws {
        let fixture = try fixture()
        let root = try fixtureObject()
        let request = try XCTUnwrap(root["migrationPreviewRequest"] as? [String: Any])
        let archiveData = try JSONSerialization.data(withJSONObject: request["archive"]!)
        let archive = try NativeMemoryVaultPortability.decode(archiveData)
        let mappings = [NativeVaultSyncWorkspaceMapping(sourceWorkspaceKey: "mac-project", targetWorkspaceKey: "hosted-project")]
        let expected = [NativeVaultSyncExpectedRevision(path: "shared/migration/review.md",
            revision: "12c71913cfbfc8deadef6a1399a94cfdc619dbcf6a797c0f82c9d4a1914a5f44")]
        let preview = try await fixture.client.previewMigration(archive: archive, workspaceMappings: mappings,
            expectedRevisions: expected, importWorkspaceConfigs: true, importHistory: true)
        XCTAssertEqual(preview.items.map(\.status), [.update, .create, .conflict, .unchanged])
        let operation = try fixture.client.prepareMigrationApply(archive: archive, workspaceMappings: mappings,
            expectedRevisions: expected, importWorkspaceConfigs: true, importHistory: true,
            planId: preview.planId, selectedPaths: ["shared/migration/review.md", "workspaces/hosted-project/import/main.md"])
        guard case let .migrationApplied(applied) = try await fixture.client.dispatch(operation) else {
            return XCTFail("Expected a tracked migration result")
        }
        XCTAssertEqual(applied.created, 1)
        XCTAssertEqual(applied.updated, 1)
        let undo = try fixture.client.prepareMigrationUndo(checkpointId: try XCTUnwrap(applied.checkpointId))
        guard case .migrationUndone = try await fixture.client.dispatch(undo) else { return XCTFail("Expected tracked Undo") }
        let requests = await fixture.transport.requests
        let actions = try requests.map { request -> String in
            let data = try XCTUnwrap(request.httpBody)
            let object = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
            return try XCTUnwrap(object["action"] as? String)
        }
        XCTAssertEqual(actions, ["previewMigration", "applyMigration", "undoMigration"])
        XCTAssertEqual(requests.dropFirst().map(\.httpBody), [operation.body, undo.body])
        XCTAssertNotEqual(operation.id, undo.id)
    }

    func testTypedGapSnapshotPagingAndOpaqueCursor() async throws {
        let fixture = try fixture(steps: [
            try .reply(409, fixture: "feedGapResponse"),
            try .reply(200, fixture: "snapshotFirstResponse"),
            try .reply(200, fixture: "snapshotFinalResponse"),
            try .reply(200, body: ["changes": [], "cursor": "opaque:cursor=1", "hasMore": false])
        ])
        do { _ = try await fixture.client.feed(cursor: "previous"); XCTFail("Feed gap accepted as success") }
        catch { XCTAssertEqual(error as? NativeVaultSyncError, .feedGap) }
        let first = try await fixture.client.snapshot(limit: 1)
        XCTAssertTrue(first.hasMore)
        XCTAssertNil(first.cursor)
        let token = try XCTUnwrap(first.nextPageToken)
        let second = try await fixture.client.snapshot(pageToken: token, limit: 1)
        XCTAssertEqual(second.snapshotId, first.snapshotId)
        XCTAssertEqual(second.capturedAt, first.capturedAt)
        XCTAssertEqual(second.expiresAt, first.expiresAt)
        XCTAssertFalse(second.hasMore)
        XCTAssertNil(second.nextPageToken)
        XCTAssertEqual(second.notes.map(\.path), ["shared/second.md"])
        XCTAssertNotNil(second.cursor)
        let noChanges = try await fixture.client.feed(cursor: "opaque:cursor=1")
        XCTAssertEqual(noChanges.cursor, "opaque:cursor=1")
        let requests = await fixture.transport.requests
        let query = try requests.map { request in
            try XCTUnwrap(URLComponents(url: XCTUnwrap(request.url), resolvingAgainstBaseURL: false)?.queryItems)
        }
        XCTAssertTrue(query[0].contains(URLQueryItem(name: "recovery", value: "snapshot")))
        XCTAssertTrue(query[1].contains(URLQueryItem(name: "snapshot", value: "1")))
        XCTAssertTrue(query[2].contains(URLQueryItem(name: "pageToken", value: token)))
    }

    func testSnapshotRefusalsAndInvalidPageDoNotReturnInventory() async throws {
        let firstPage = try XCTUnwrap(try fixtureObject()["snapshotFirstResponse"] as? [String: Any])
        var malformed = firstPage
        malformed["cursor"] = "must be final"
        for (step, expected) in [
            (try VaultFixtureStep.reply(409, fixture: "snapshotInvalidResponse"), NativeVaultSyncError.snapshotInvalid),
            (try .reply(413, fixture: "snapshotLimitResponse"), .snapshotLimit),
            (try .reply(200, body: malformed), .invalidResponse)
        ] {
            let fixture = try fixture(steps: [step])
            do { _ = try await fixture.client.snapshot(); XCTFail("Snapshot failure was accepted") }
            catch { XCTAssertEqual(error as? NativeVaultSyncError, expected) }
        }
        let wrongCursor = try fixture(steps: [try .reply(200, body: ["changes": [], "cursor": "changed", "hasMore": false])])
        do { _ = try await wrongCursor.client.feed(cursor: "original"); XCTFail("Empty feed advanced the cursor") }
        catch { XCTAssertEqual(error as? NativeVaultSyncError, .invalidResponse) }
    }

    func testUncertainBatchLookupAndReplayUsePersistedBytesExactly() async throws {
        let fixture = try fixture(steps: [
            .transportLoss,
            try .reply(404, fixture: "operationMissingResponse"),
            try .reply(200, fixture: "trackedBatchResponse"),
            try .reply(200, fixture: "operationResponse")
        ])
        let operation = try preparedFixture(key: "trackedBatchRequest", kind: .batch)
        let saved = try JSONEncoder().encode(operation)
        do { _ = try await fixture.client.dispatch(operation); XCTFail("The initial response should be lost") }
        catch { XCTAssertEqual(error as? NativeVaultSyncError, .unavailable) }
        let reopened = try JSONDecoder().decode(NativeVaultSyncPreparedOperation.self, from: saved)
        let missing = try await fixture.client.receipt(for: reopened)
        XCTAssertNil(missing)
        guard case let .batch(result) = try await fixture.client.dispatch(reopened) else {
            return XCTFail("Expected a tracked batch replay")
        }
        guard case let .batch(receipt)? = try await fixture.client.receipt(for: reopened) else {
            return XCTFail("The operation receipt was not decoded")
        }
        XCTAssertEqual(receipt.results.map(\.status), result.results.map(\.status))
        let requests = await fixture.transport.requests
        XCTAssertEqual(requests.map(\.httpMethod), ["POST", "GET", "POST", "GET"])
        XCTAssertEqual(requests[0].httpBody, operation.body)
        XCTAssertEqual(requests[2].httpBody, operation.body)
        XCTAssertNil(requests[1].httpBody)
        XCTAssertEqual(URLComponents(url: try XCTUnwrap(requests[1].url), resolvingAgainstBaseURL: false)?.queryItems,
                       [URLQueryItem(name: "operationId", value: operation.id)])
    }

    func testExpiredOrMismatchedReceiptNeverLooksLikeMissing() async throws {
        let operation = try preparedFixture(key: "trackedBatchRequest", kind: .batch)
        var mismatched = try XCTUnwrap(try fixtureObject()["operationResponse"] as? [String: Any])
        mismatched["operationId"] = "1795046400000:00000000-0000-4000-8000-000000000001"
        for (step, expected) in [
            (try VaultFixtureStep.reply(410, fixture: "operationExpiredResponse"), NativeVaultSyncError.operationExpired),
            (try .reply(200, body: mismatched), .invalidResponse)
        ] {
            let fixture = try fixture(steps: [step])
            do { _ = try await fixture.client.receipt(for: operation); XCTFail("Unsafe receipt admitted") }
            catch { XCTAssertEqual(error as? NativeVaultSyncError, expected) }
        }
        let foreign = NativeVaultSyncPreparedOperation(id: operation.id, kind: operation.kind, body: operation.body,
                                                       issuer: operation.issuer, owner: "different")
        let fixture = try fixture()
        do { _ = try await fixture.client.dispatch(foreign); XCTFail("Foreign owner's operation admitted") }
        catch { XCTAssertEqual(error as? NativeVaultSyncError, .invalidRequest) }
        let requests = await fixture.transport.requests
        XCTAssertTrue(requests.isEmpty)
    }

    func testLostApplyResponseUsesCheckpointLookupBeforeTrackedUndo() async throws {
        let fixture = try fixture(steps: [
            .transportLoss,
            try .reply(200, fixture: "migrationOperationResponse"),
            try .reply(200, fixture: "operationCheckpointResponse"),
            try .reply(200, fixture: "migrationUndoResponse")
        ])
        let operation = try preparedFixture(key: "trackedMigrationApplyRequest", kind: .applyMigration)
        do { _ = try await fixture.client.dispatch(operation); XCTFail("The apply response should be lost") }
        catch { XCTAssertEqual(error as? NativeVaultSyncError, .unavailable) }
        guard case let .migrationApplied(applied)? = try await fixture.client.receipt(for: operation) else {
            return XCTFail("Expected recovered apply receipt")
        }
        let checkpoint = try await fixture.client.checkpoint(operationID: operation.id)
        XCTAssertEqual(checkpoint, applied.checkpointId)
        let undo = try fixture.client.prepareMigrationUndo(checkpointId: checkpoint)
        guard case .migrationUndone = try await fixture.client.dispatch(undo) else { return XCTFail("Expected tracked Undo") }
        let requests = await fixture.transport.requests
        XCTAssertEqual(requests.map(\.httpMethod), ["POST", "GET", "GET", "POST"])
        XCTAssertEqual(URLComponents(url: try XCTUnwrap(requests[2].url), resolvingAgainstBaseURL: false)?.queryItems?.last,
                       URLQueryItem(name: "checkpoint", value: "1"))
    }

    func testAuthorityReadAndCompareAndSwap() async throws {
        let fixture = try fixture(steps: [
            try .reply(200, fixture: "defaultAuthorityResponse"),
            try .reply(200, fixture: "hostedAuthorityResponse"),
            try .reply(409, fixture: "authorityConflictResponse")
        ])
        let before = try await fixture.client.settings()
        XCTAssertEqual(before.sourceOfTruth, .mac)
        XCTAssertEqual(before.preferredResolution, .reviewMac)
        let operation = try fixture.client.prepareSourceOfTruth(expected: .mac, sourceOfTruth: .hosted)
        guard case let .sourceOfTruth(after) = try await fixture.client.dispatch(operation) else {
            return XCTFail("Expected the authority CAS to succeed")
        }
        XCTAssertEqual(after.preferredResolution, .keepHosted)
        let staleOperation = try fixture.client.prepareSourceOfTruth(expected: .mac, sourceOfTruth: .hosted)
        guard case let .authorityConflict(conflict) = try await fixture.client.dispatch(staleOperation) else {
            return XCTFail("Stale authority CAS succeeded")
        }
        XCTAssertEqual(conflict, after)
        let requests = await fixture.transport.requests
        let changes = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(requests[1].httpBody)) as? [String: String])
        XCTAssertEqual(changes, ["action": "setSourceOfTruth", "operationId": operation.id,
                                 "expectedSourceOfTruth": "mac", "sourceOfTruth": "hosted"])
    }

    private func preparedFixture(key: String, kind: NativeVaultSyncPreparedOperation.Kind) throws -> NativeVaultSyncPreparedOperation {
        let request = try XCTUnwrap(try fixtureObject()[key] as? [String: Any])
        let data = try JSONSerialization.data(withJSONObject: request, options: [.prettyPrinted, .sortedKeys])
        return NativeVaultSyncPreparedOperation(id: try XCTUnwrap(request["operationId"] as? String), kind: kind, body: data,
                                                issuer: "https://fusion.example", owner: "owner")
    }

    private func fixture(consent: Bool = true, issuerMatches: Bool = true, capability: Bool = true,
                         status: Int = 200, response: [String: Any]? = nil, responseURL: URL? = nil,
                         steps: [VaultFixtureStep] = []) throws
        -> (client: NativeVaultSyncClient, transport: VaultTransport, token: NativeAccessToken) {
        let issuer = try NativeIssuer("https://fusion.example")
        let token = try NativeAccessToken("fna1_" + String(repeating: "A", count: 43))
        let session = try NativeSession(issuer: issuer, sessionId: UUID(),
                                        account: NativeAccount(ownerId: "owner", displayName: "Fixture", email: "fixture@example.com"),
                                        expiresAt: .distantFuture, capabilities: NativeCapability.allCases,
                                        consentScope: consent ? .vaultSync : nil)
        let handshakeObject: [String: Any] = ["serverVersion": "0.19.10", "protocolVersion": 1,
                                              "minClientProtocol": 1, "maxClientProtocol": 1,
                                              "capabilities": capability ? ["vault-sync-v1"] : ["hosted-events"]]
        let handshake = try NativeHostedHandshake.decode(JSONSerialization.data(withJSONObject: handshakeObject))
        let body = try JSONSerialization.data(withJSONObject: response ?? fixtureObject()["feedResponse"]!)
        let transport = VaultTransport(status: status, data: body, responseURL: responseURL, steps: steps)
        let client = NativeVaultSyncClient(grant: NativeSessionGrant(session: session, accessToken: token), handshake: handshake,
                                          handshakeIssuer: issuerMatches ? issuer : try NativeIssuer("https://elsewhere.example"),
                                          transport: transport)
        return (client, transport, token)
    }
}

private func fixtureObject() throws -> [String: Any] {
    var root = URL(fileURLWithPath: #filePath)
    for _ in 0..<5 { root.deleteLastPathComponent() }
    let data = try Data(contentsOf: root.appendingPathComponent("tests/fixtures/vault-sync-v1.json"))
    return try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
}

private enum VaultFixtureStep: Sendable {
    case reply(status: Int, data: Data)
    case transportLoss

    static func reply(_ status: Int, fixture: String) throws -> Self {
        try reply(status, body: XCTUnwrap(try fixtureObject()[fixture]))
    }

    static func reply(_ status: Int, body: Any) throws -> Self {
        .reply(status: status, data: try JSONSerialization.data(withJSONObject: body))
    }
}

private actor VaultTransport: NativeHTTPTransport {
    let status: Int
    let data: Data
    let responseURL: URL?
    private var steps: [VaultFixtureStep]
    private(set) var requests: [URLRequest] = []

    init(status: Int, data: Data, responseURL: URL?, steps: [VaultFixtureStep]) {
        self.status = status; self.data = data; self.responseURL = responseURL; self.steps = steps
    }

    func send(_ request: URLRequest, maximumResponseBytes: Int) async throws -> NativeHTTPResult {
        requests.append(request)
        if !steps.isEmpty {
            switch steps.removeFirst() {
            case .transportLoss: throw NativeVaultSyncError.unavailable
            case let .reply(status, data):
                return NativeHTTPResult(statusCode: status, url: request.url!, mimeType: "application/json", data: data)
            }
        }
        let fixture = try fixtureObject()
        let action: String? = request.httpBody.flatMap { body in
            (try? JSONSerialization.jsonObject(with: body) as? [String: Any])?["action"] as? String
        }
        let key = action == "batch" ? "trackedBatchResponse" :
            action == "previewMigration" ? "migrationPreviewResponse" :
            action == "applyMigration" ? "migrationApplyResponse" :
            action == "undoMigration" ? "migrationUndoResponse" :
            URLComponents(url: request.url!, resolvingAgainstBaseURL: false)?.queryItems?.contains(where: { $0.name == "path" }) == true
                ? "noteResponse" : "feedResponse"
        let selectedData = status == 200 && key != "feedResponse"
            ? try JSONSerialization.data(withJSONObject: fixture[key]!) : data
        return NativeHTTPResult(statusCode: status, url: responseURL ?? request.url!, mimeType: "application/json", data: selectedData)
    }
}
