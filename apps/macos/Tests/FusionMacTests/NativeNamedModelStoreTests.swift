import Foundation
import XCTest
@testable import FusionMac

@MainActor final class NativeNamedModelStoreTests: XCTestCase {
    private let home = "http://127.0.0.1:12441/v1"
    private let other = "http://127.0.0.1:12442/v1"
    private let option = NativeNamedModelOption(id: "identical-model", name: "Test model")

    func testSameTypeAndAddressKeepIndependentKeysAndExplicitModelChoice() async throws {
        let (store, _, _) = try await fixture()
        XCTAssertTrue(store.records.isEmpty)
        XCTAssertNil(store.defaultConnectionID)

        let first = try await store.add(name: "First", type: .openAICompatible, baseURL: home,
            models: [option], keyUpdate: .replace("fixture-first-key"))
        let second = try await store.add(name: "Second", type: .openAICompatible, baseURL: home + "/",
            models: [option], keyUpdate: .replace("fixture-second-key"))
        XCTAssertNotEqual(first, second)
        XCTAssertEqual(store.records.map(\.baseURL), [home, home])
        XCTAssertEqual(try store.credential(for: first, endpoint: home), "fixture-first-key")
        XCTAssertEqual(try store.credential(for: second, endpoint: home), "fixture-second-key")

        try await store.select(second, modelID: option.id)
        XCTAssertEqual(store.defaultConnectionID, second)
        XCTAssertEqual(store.defaultModelID, option.id)
        try await store.setEnabled(false, for: second)
        XCTAssertEqual(store.defaultConnectionID, second)
        XCTAssertThrowsError(try store.credential(for: second, endpoint: home)) {
            XCTAssertEqual($0 as? NativeNamedModelRouteError, .disabled)
        }

        let copy = try await store.duplicate(first)
        XCTAssertFalse(try XCTUnwrap(store.connection(copy)).isEnabled)
        XCTAssertNil(store.connection(copy)?.credentialRevision)
        try await store.setEnabled(true, for: copy)
        XCTAssertNil(try store.credential(for: copy, endpoint: home))
        try await store.remove(second)
        XCTAssertNil(store.defaultConnectionID)
        XCTAssertThrowsError(try store.credential(for: second, endpoint: home)) {
            XCTAssertEqual($0 as? NativeNamedModelRouteError, .missing)
        }
        XCTAssertEqual(try store.credential(for: first, endpoint: home), "fixture-first-key")
    }

    func testAddressChangeRequiresFreshCredentialChoiceAndCannotReviveAnOldKey() async throws {
        let (store, _, vault) = try await fixture()
        let id = try await store.add(name: "Server", type: .openAICompatible, baseURL: home,
            models: [option], keyUpdate: .replace("fixture-old-key"))
        let old = try XCTUnwrap(store.connection(id)?.credentialRevision)
        do {
            try await store.edit(id: id, name: "Server", type: .openAICompatible, baseURL: other, models: [option])
            XCTFail("Address changed without asking for the key again")
        } catch {
            XCTAssertEqual(error as? NativeNamedModelEditError, .chooseCredential)
        }
        XCTAssertEqual(store.connection(id)?.baseURL, home)

        try await store.edit(id: id, name: "Server", type: .openAICompatible, baseURL: other,
            models: [option], keyUpdate: .replace("fixture-new-key"))
        XCTAssertEqual(try store.credential(for: id, endpoint: other), "fixture-new-key")
        XCTAssertThrowsError(try store.credential(for: id, endpoint: home)) {
            XCTAssertEqual($0 as? NativeModelConnectionError, .invalidEndpoint)
        }
        let retiredKey = await vault.value(.init(connectionID: id, endpoint: home, revision: old))
        XCTAssertNil(retiredKey)

        try await store.edit(id: id, name: "Server", type: .openAICompatible, baseURL: home,
            models: [option], keyUpdate: .remove)
        XCTAssertNil(try store.credential(for: id, endpoint: home))
        XCTAssertThrowsError(try store.credential(for: id, endpoint: other))
    }

    func testSeparatelyScopedAlternateCannotReadThePrimaryCredential() async throws {
        let (store, _, _) = try await fixture()
        let original = "http://192.168.10.40:1234/v1"
        let alternate = "http://100.64.10.40:1234/v1"
        let id = try await store.add(name: "At home and away", type: .openAICompatible, baseURL: original,
            models: [option], keyUpdate: .replace("fixture-home-key"))
        XCTAssertThrowsError(try store.credential(for: id, endpoint: alternate))
        try await store.setAwaySettings(.init(tailscaleAddress: "100.64.10.40", mode: .automatic), for: id)
        XCTAssertThrowsError(try store.credential(for: id, endpoint: alternate))
        try await store.setAwaySettings(.init(tailscaleAddress: "100.64.10.40", mode: .automatic), for: id,
                                        keyUpdate: .replace("fixture-away-key"))
        XCTAssertEqual(try store.credential(for: id, endpoint: original), "fixture-home-key")
        XCTAssertEqual(try store.credential(for: id, endpoint: alternate), "fixture-away-key")
        XCTAssertThrowsError(try store.credential(for: id, endpoint: alternate + "/"))
        try await store.setAwaySettings(.init(tailscaleAddress: "100.64.10.41", mode: .automatic), for: id)
        XCTAssertThrowsError(try store.credential(for: id, endpoint: alternate))
        let newEndpoint = "http://100.64.10.41:1234/v1"
        XCTAssertThrowsError(try store.credential(for: id, endpoint: newEndpoint))
        try await store.setAwaySettings(.init(tailscaleAddress: newEndpoint, mode: .automatic), for: id,
                                        keyUpdate: .remove)
        XCTAssertNil(try store.credential(for: id, endpoint: newEndpoint))
        try await store.edit(id: id, name: "Changed", type: .openAICompatible, baseURL: other,
                             models: [option], keyUpdate: .remove)
        XCTAssertThrowsError(try store.credential(for: id, endpoint: alternate))
        XCTAssertThrowsError(try store.credential(for: id, endpoint: newEndpoint))
    }

    func testInterruptedAwaySavePublishesTheModeAndKeyDecisionTogether() async throws {
        let (store, persistence, vault) = try await fixture()
        let primary = "http://192.168.10.40:1234/v1"
        let alternate = "http://100.64.10.40:1234/v1"
        let id = try await store.add(name: "Desk", type: .openAICompatible, baseURL: primary, models: [option])
        try await store.setAwaySettings(.init(tailscaleAddress: alternate, mode: .off), for: id,
                                        keyUpdate: .replace("fixture-original-away-key"))
        let scope = try XCTUnwrap(store.connection(id)?.alternateCredential?.revision)
        await persistence.loseNextCommitReply()
        do {
            try await store.setAwaySettings(.init(tailscaleAddress: alternate, mode: .automatic), for: id,
                                            keyUpdate: .remove)
            XCTFail("Synthetic lost metadata response should fail this save")
        } catch {}
        let oldKey = await vault.value(.init(connectionID: id, endpoint: alternate, revision: scope))
        XCTAssertNotNil(oldKey)

        let reopened = NativeNamedModelConnectionStore(persistence: persistence, vault: vault)
        try await reopened.load()
        XCTAssertEqual(reopened.connection(id)?.awaySettings?.mode, .automatic)
        XCTAssertNil(try reopened.credential(for: id, endpoint: alternate))
    }

    func testOrphanKeyBeforeMetadataCommitIsNeverUsedAfterRestart() async throws {
        let (store, persistence, vault) = try await fixture()
        let id = try await store.add(name: "Server", type: .openAICompatible, baseURL: home,
            models: [option], keyUpdate: .replace("fixture-committed-key"))
        await vault.loseNextWriteReply()
        do {
            try await store.edit(id: id, name: "Server", type: .openAICompatible, baseURL: home,
                models: [option], keyUpdate: .replace("fixture-orphan-key"))
            XCTFail("Synthetic lost Keychain write reply was swallowed")
        } catch {}
        let reopened = NativeNamedModelConnectionStore(persistence: persistence, vault: vault)
        try await reopened.load()
        XCTAssertEqual(try reopened.credential(for: id, endpoint: home), "fixture-committed-key")
        let storedKeys = await vault.storedCount()
        XCTAssertEqual(storedKeys, 2)
    }

    func testLostCommitReplyFencesOldCacheAndReopensTheNewCredential() async throws {
        let (store, persistence, vault) = try await fixture()
        let id = try await store.add(name: "Server", type: .openAICompatible, baseURL: home,
            models: [option], keyUpdate: .replace("fixture-original-key"))
        await persistence.loseNextCommitReply()
        do {
            try await store.edit(id: id, name: "Server", type: .openAICompatible, baseURL: other,
                models: [option], keyUpdate: .replace("fixture-recovered-key"))
            XCTFail("Synthetic lost metadata commit reply was swallowed")
        } catch {}
        XCTAssertThrowsError(try store.credential(for: id, endpoint: home))

        let reopened = NativeNamedModelConnectionStore(persistence: persistence, vault: vault)
        try await reopened.load()
        XCTAssertEqual(reopened.connection(id)?.baseURL, other)
        XCTAssertEqual(try reopened.credential(for: id, endpoint: other), "fixture-recovered-key")
        XCTAssertThrowsError(try reopened.credential(for: id, endpoint: home))
    }

    func testMissingCommittedSecretRefusesInsteadOfSendingAnAnonymousRequest() async throws {
        let (store, persistence, vault) = try await fixture()
        let id = try await store.add(name: "Server", type: .openAICompatible, baseURL: home,
            models: [option], keyUpdate: .replace("fixture-key"))
        let revision = try XCTUnwrap(store.connection(id)?.credentialRevision)
        try await vault.save(nil, for: .init(connectionID: id, endpoint: home, revision: revision))
        let reopened = NativeNamedModelConnectionStore(persistence: persistence, vault: vault)
        try await reopened.load()
        XCTAssertNotNil(reopened.connection(id))
        XCTAssertThrowsError(try reopened.credential(for: id, endpoint: home)) {
            XCTAssertEqual($0 as? NativeModelConnectionError, .keychainUnavailable)
        }
    }

    func testSupersededTestAndHiddenModelCannotBecomeTheActiveChoice() async throws {
        let (store, _, _) = try await fixture()
        let hidden = NativeNamedModelOption(id: "hidden", name: "Hidden", isVisible: false)
        let id = try await store.add(name: "Server", type: .openAICompatible, baseURL: home, models: [option, hidden])
        let first = try store.beginTest(for: id)
        let second = try store.beginTest(for: id)
        let old = try await store.finishTest(for: id, attempt: first)
        let latest = try await store.finishTest(for: id, attempt: second)
        XCTAssertFalse(old)
        XCTAssertTrue(latest)
        XCTAssertEqual(store.testResult(for: id), .succeeded)
        do {
            try await store.select(id, modelID: hidden.id)
            XCTFail("Hidden model selected")
        } catch {
            XCTAssertEqual(error as? NativeNamedModelRouteError, .modelMissing)
        }
        let pending = try store.beginTest(for: id)
        try await store.edit(id: id, name: "Changed", type: .openAICompatible, baseURL: other,
                             models: [option], keyUpdate: .remove)
        let stale = try await store.finishTest(for: id, attempt: pending)
        XCTAssertFalse(stale)
        XCTAssertEqual(store.testResult(for: id), .untested)
    }

    func testConnectionTestPersistsOnlyItsTypedResultAndTime() async throws {
        let (store, persistence, vault) = try await fixture()
        let secret = "fixture-only-test-key"
        let id = try await store.add(name: "Server", type: .openAICompatible, baseURL: home,
            models: [option], keyUpdate: .replace(secret))
        let beforeSnapshot = await persistence.load()
        let before = try XCTUnwrap(beforeSnapshot)
        let date = Date(timeIntervalSince1970: 1_767_000_000)
        let attempt = try store.beginTest(for: id)
        let saved = try await store.finishTest(for: id, attempt: attempt, error: .unsupportedDiscovery, completedAt: date)
        XCTAssertTrue(saved)
        let savedSnapshot = await persistence.load()
        let durable = try XCTUnwrap(savedSnapshot)
        let data = try JSONEncoder().encode(durable)
        XCTAssertFalse(String(decoding: data, as: UTF8.self).contains(secret))
        let graph = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let rows = try XCTUnwrap(graph["records"] as? [[String: Any]])
        let test = try XCTUnwrap(rows.first?["lastTest"] as? [String: Any])
        XCTAssertEqual(Set(test.keys), ["outcome", "completedAt"])
        XCTAssertEqual(test["outcome"] as? String, "modelListUnavailable")
        XCTAssertNotNil(test["completedAt"] as? TimeInterval)

        let reopened = NativeNamedModelConnectionStore(
            persistence: NamedModelTestPersistence(document: try JSONDecoder().decode(NativeNamedModelDocument.self, from: data)),
            vault: vault)
        try await reopened.load()
        XCTAssertEqual(reopened.connection(id)?.lastTest,
            .init(outcome: .modelListUnavailable, completedAt: date))
        XCTAssertEqual(reopened.testResult(for: id), .failed(.unsupportedDiscovery))

        let older = try JSONDecoder().decode(NativeNamedModelDocument.self, from: JSONEncoder().encode(before))
        XCTAssertNil(older.records.first?.lastTest)
    }

    func testCancelledOrStaleConnectionChecksLeaveThePreviousResult() async throws {
        let (store, persistence, _) = try await fixture()
        let id = try await store.add(name: "Server", type: .openAICompatible, baseURL: home,
            models: [option], keyUpdate: .replace("fixture-primary-key"))
        let date = Date(timeIntervalSince1970: 1_767_000_000)
        let first = try store.beginTest(for: id)
        try await store.finishTest(for: id, attempt: first, completedAt: date)

        let cancelled = try store.beginTest(for: id)
        store.cancelTest(for: id, attempt: cancelled)
        let discarded = try await store.finishTest(for: id, attempt: cancelled, error: .unreachable)
        XCTAssertFalse(discarded)
        let transportCancellation = try store.beginTest(for: id)
        let refused = try await store.finishTest(for: id, attempt: transportCancellation, error: .cancelled)
        XCTAssertFalse(refused)
        XCTAssertEqual(store.connection(id)?.lastTest, .init(outcome: .passed, completedAt: date))

        try await store.edit(id: id, name: "Renamed", type: .openAICompatible, baseURL: home, models: [option])
        XCTAssertEqual(store.connection(id)?.lastTest?.completedAt, date)

        let stale = try store.beginTest(for: id)
        try await store.edit(id: id, name: "Renamed", type: .openAICompatible, baseURL: home,
            models: [option], keyUpdate: .replace("fixture-replacement-key"))
        let accepted = try await store.finishTest(for: id, attempt: stale)
        XCTAssertFalse(accepted)
        let changed = await persistence.load()
        XCTAssertNil(changed?.records.first?.lastTest)
    }

    func testRunRouteHookIgnoresDisplayAndStatusChanges() async throws {
        let (store, _, _) = try await fixture()
        let id = try await store.add(name: "Server", type: .openAICompatible, baseURL: home, models: [option])
        var withdrawn: [UUID] = []
        store.onRouteChange = { [weak store] changed in
            XCTAssertEqual(store?.isChanging, true)
            withdrawn.append(changed)
        }
        let attempt = try store.beginTest(for: id)
        try await store.finishTest(for: id, attempt: attempt)
        try await store.edit(id: id, name: "Renamed", type: .openAICompatible, baseURL: home, models: [option])
        XCTAssertTrue(withdrawn.isEmpty)

        var hidden = option
        hidden.isVisible = false
        try await store.edit(id: id, name: "Renamed", type: .openAICompatible, baseURL: home, models: [hidden])
        XCTAssertEqual(withdrawn, [id])
    }

    func testKeychainAccountChangesWithConnectionAddressOrCredentialGeneration() {
        let id = UUID(), revision = UUID()
        let first = NativeNamedModelKeyScope(connectionID: id, endpoint: home, revision: revision)
        let accounts = [
            first,
            .init(connectionID: UUID(), endpoint: home, revision: revision),
            .init(connectionID: id, endpoint: other, revision: revision),
            .init(connectionID: id, endpoint: home, revision: UUID())
        ].map(KeychainNativeNamedModelCredentialVault.account)
        XCTAssertEqual(Set(accounts).count, 4)
        XCTAssertTrue(accounts.allSatisfy { $0.utf8.count == 64 })
    }

    private func fixture() async throws -> (NativeNamedModelConnectionStore, NamedModelTestPersistence, NamedModelTestVault) {
        let persistence = NamedModelTestPersistence()
        let vault = NamedModelTestVault()
        let store = NativeNamedModelConnectionStore(persistence: persistence, vault: vault)
        try await store.load()
        return (store, persistence, vault)
    }
}

private enum NamedModelTestError: Error { case replyLost }

private actor NamedModelTestPersistence: NativeNamedModelPersisting {
    private var document: NativeNamedModelDocument?
    private var dropReply = false

    init(document: NativeNamedModelDocument? = nil) { self.document = document }

    func load() -> NativeNamedModelDocument? { document }

    func replace(_ replacement: NativeNamedModelDocument, expecting prior: NativeNamedModelDocument?) throws -> Bool {
        guard document == prior else { return false }
        document = replacement
        if dropReply {
            dropReply = false
            throw NamedModelTestError.replyLost
        }
        return true
    }

    func loseNextCommitReply() { dropReply = true }
}

private actor NamedModelTestVault: NativeNamedModelCredentialVault {
    private var keys: [NativeNamedModelKeyScope: String] = [:]
    private var dropReply = false

    func load(_ scope: NativeNamedModelKeyScope) -> String? { keys[scope] }

    func save(_ value: String?, for scope: NativeNamedModelKeyScope) throws {
        keys[scope] = value
        if dropReply {
            dropReply = false
            throw NamedModelTestError.replyLost
        }
    }

    func value(_ scope: NativeNamedModelKeyScope) -> String? { keys[scope] }
    func storedCount() -> Int { keys.count }
    func loseNextWriteReply() { dropReply = true }
}
