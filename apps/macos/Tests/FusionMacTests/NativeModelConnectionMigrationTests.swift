import Foundation
import XCTest
@testable import FusionMac

@MainActor
final class NativeModelConnectionMigrationTests: XCTestCase {
    func testReleaseSnapshotsResumeEachCheckpointAndKeepRollbackBytesAndKeys() async throws {
        // The archived tree receipts establish that these releases use the same
        // six model preference and credential implementations. Exercise each
        // copy separately, including the data from its old preference reader.
        for release in [517, 519, 520] {
            for boundary in CrashBoundary.allCases {
                let fixture = try LegacyModelReleaseProfile(release: release)
                let disk = TryMigrationStorage()
                let legacy = TryLegacyCredentials(values: fixture.keys)
                let new = TryNamedCredentials()
                let interrupted = NativeNamedModelMigration(persistence: disk, legacyVault: legacy, newVault: new) {
                    if boundary.matches($0) { throw FixtureInterruption.crash }
                }
                do {
                    _ = try await interrupted.migrate(fixture.snapshot)
                    XCTFail("Did not stop at \(boundary) with release \(release)")
                } catch FixtureInterruption.crash {}
                let written = try await disk.load()
                let prior = try XCTUnwrap(written)
                XCTAssertEqual(prior.migrationPending, boundary != .afterCommit)
                XCTAssertEqual(prior.legacy, fixture.snapshot)
                let ensured = NativeNamedModelMigration(persistence: disk, legacyVault: legacy, newVault: new)
                let result = try await ensured.migrate(fixture.snapshot)
                XCTAssertFalse(result.migrationPending)
                XCTAssertEqual(result.records.map(\.id), prior.records.map(\.id))
                XCTAssertEqual(result.legacy, fixture.snapshot)
                let exact = try XCTUnwrap(result.records.first { $0.legacyKind == .custom })
                let different = try XCTUnwrap(result.records.first { $0.legacyKind == .litellm })
                let unkeyed = try XCTUnwrap(result.records.first { $0.legacyKind == .ollama })
                XCTAssertNotEqual(exact.id, different.id)
                XCTAssertEqual(exact.baseURL, different.baseURL)
                XCTAssertEqual(result.defaultConnectionID, exact.id)
                XCTAssertEqual(result.defaultModelID, "historical-model")
                XCTAssertEqual(exact.models.map(\.id), ["same-model", "historical-model", "older-choice", "known-catalog-model"])
                XCTAssertEqual(exact.customContextLimit, 19_000)
                XCTAssertNil(unkeyed.credentialRevision)
                let primary = try XCTUnwrap(exact.credentialRevision)
                let otherPrimary = try XCTUnwrap(different.credentialRevision)
                let storedKey = try await new.load(.init(connectionID: exact.id, endpoint: exact.baseURL, revision: primary))
                let otherKey = try await new.load(.init(connectionID: different.id, endpoint: different.baseURL, revision: otherPrimary))
                XCTAssertEqual(storedKey, "fixture-key-one-\(release)")
                XCTAssertEqual(otherKey, "fixture-key-two-\(release)")
                let alternate = try XCTUnwrap(exact.alternateCredential)
                XCTAssertEqual(alternate.endpoint, "http://100.64.0.8:8080/v1")
                let alternateRevision = try XCTUnwrap(alternate.revision)
                XCTAssertNotEqual(alternateRevision, primary)
                let alternateKey = try await new.load(.init(connectionID: exact.id, endpoint: alternate.endpoint,
                                                             revision: alternateRevision))
                XCTAssertEqual(alternateKey, storedKey)
                XCTAssertNil(different.alternateCredential, "Ask never conveys prior credential approval")
                XCTAssertEqual(different.awaySettings?.mode, .ask)
                XCTAssertNil(unkeyed.awaySettings, "A different home address cannot acquire this record's route")
                let rollbackKeys = await legacy.snapshot()
                let writesToOld = await legacy.changeCount
                XCTAssertEqual(rollbackKeys, fixture.keys)
                XCTAssertEqual(writesToOld, 0)
                try fixture.validateOldReadback(result.legacy)
                let metadata = try JSONEncoder().encode(result)
                XCTAssertFalse(String(decoding: metadata, as: UTF8.self).contains("fixture-key-"))
                let copyCount = await new.saveCount
                XCTAssertEqual(copyCount, 3, "A resumed copy does not overwrite an already verified slot")
            }
        }
    }

    func testUnreadableKeyKeepsPendingAndAllowsTheSameIDsAfterRecovery() async throws {
        let fixture = try LegacyModelReleaseProfile(release: 519)
        let persistence = TryMigrationStorage()
        let old = TryLegacyCredentials(values: fixture.keys, failsReads: true)
        let new = TryNamedCredentials()
        let migration = NativeNamedModelMigration(persistence: persistence, legacyVault: old, newVault: new)
        do {
            _ = try await migration.migrate(fixture.snapshot)
            XCTFail("An unreadable key is not an absent key")
        } catch NativeModelConnectionError.keychainUnavailable {}
        let loaded = try await persistence.load()
        let pending = try XCTUnwrap(loaded)
        XCTAssertTrue(pending.migrationPending)
        let destination = await new.saveCount
        XCTAssertEqual(destination, 0)
        await old.allowReads()
        let after = try await migration.migrate(fixture.snapshot)
        XCTAssertFalse(after.migrationPending)
        XCTAssertEqual(after.records.map(\.id), pending.records.map(\.id))
    }

    func testMismatchedSnapshotAndOccupiedTargetFailClosed() async throws {
        let fixture = try LegacyModelReleaseProfile(release: 520)
        let changed = try LegacyModelReleaseProfile(release: 519)
        let persistence = TryMigrationStorage()
        let old = TryLegacyCredentials(values: fixture.keys)
        let new = TryNamedCredentials()
        let interrupted = NativeNamedModelMigration(persistence: persistence, legacyVault: old, newVault: new) {
            if $0 == .prepared { throw FixtureInterruption.crash }
        }
        do {
            _ = try await interrupted.migrate(fixture.snapshot)
            XCTFail("Expected interruption after the pending commit")
        } catch FixtureInterruption.crash {}
        let migration = NativeNamedModelMigration(persistence: persistence, legacyVault: old, newVault: new)
        do {
            _ = try await migration.migrate(changed.snapshot)
            XCTFail("A changed legacy snapshot must stop migration")
        } catch NativeModelConnectionError.preferencesUnavailable {}
        let loaded = try await persistence.load()
        let pending = try XCTUnwrap(loaded)
        let exact = try XCTUnwrap(pending.records.first)
        let scope = NativeNamedModelKeyScope(connectionID: exact.id, endpoint: exact.baseURL,
                                             revision: try XCTUnwrap(exact.credentialRevision))
        try await new.save("separate-existing-value", for: scope)
        do {
            _ = try await migration.migrate(fixture.snapshot)
            XCTFail("The importer must not overwrite a different existing value")
        } catch NativeModelConnectionError.keychainUnavailable {}
        let untouched = try await new.load(scope)
        XCTAssertEqual(untouched, "separate-existing-value")
        let after = try await persistence.load()
        XCTAssertEqual(after, pending)
    }

    func testMalformedUnknownKeyNeverEntersSideBySideMetadata() async throws {
        let encoded = Data(#"{"version":1,"selectedKind":"custom","connections":[{"kind":"custom","baseURL":"http://127.0.0.1:1234/v1","modelID":"sample","apiKey":"outside-keychain"}]}"#.utf8)
        let snapshot = NativeNamedModelLegacySnapshot(connections: encoded)
        let persistence = TryMigrationStorage()
        let old = TryLegacyCredentials(values: [:])
        let new = TryNamedCredentials()
        let migration = NativeNamedModelMigration(persistence: persistence, legacyVault: old, newVault: new)
        do {
            _ = try await migration.migrate(snapshot)
            XCTFail("An undocumented field cannot enter the side-by-side snapshot")
        } catch NativeModelConnectionError.preferencesUnavailable {}
        let result = try await persistence.load()
        XCTAssertNil(result)
        let destination = await new.saveCount
        XCTAssertEqual(destination, 0)
    }

    func testDurableNamedDocumentOpensInFreshStoreAndRejectsStaleCAS() async throws {
        // SwiftPM/XCTest can choose an SDK-managed replacement directory.
        // Use the runner's exact owned tree when the storage sandbox is active.
        let base = ProcessInfo.processInfo.environment["FUSION_NAMED_MODEL_FIXTURE"].map {
            URL(fileURLWithPath: $0, isDirectory: true)
        } ?? FileManager.default.temporaryDirectory
        let scratch = base.resolvingSymlinksInPath()
            .appendingPathComponent("named-model-migration-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: scratch) }
        let fixture = try LegacyModelReleaseProfile(release: 519)
        let old = TryLegacyCredentials(values: fixture.keys)
        let new = TryNamedCredentials()
        let persistence = FileNativeNamedModelPersistence(rootURL: scratch)
        let initial = try await persistence.load()
        XCTAssertNil(initial)
        let interrupted = NativeNamedModelMigration(persistence: persistence, legacyVault: old, newVault: new) {
            if case .primaryVerified = $0 { throw FixtureInterruption.crash }
        }
        do {
            _ = try await interrupted.migrate(fixture.snapshot)
            XCTFail("Expected interruption after copying the first key")
        } catch FixtureInterruption.crash {} catch {
            XCTFail("Creating the pending durable document failed: \(error)")
            return
        }
        let fresh = FileNativeNamedModelPersistence(rootURL: scratch)
        let loaded = try await fresh.load()
        let pending = try XCTUnwrap(loaded)
        XCTAssertTrue(pending.migrationPending)
        let migration = NativeNamedModelMigration(persistence: fresh, legacyVault: old, newVault: new)
        let committed: NativeNamedModelDocument
        do { committed = try await migration.migrate(fixture.snapshot) }
        catch {
            XCTFail("Reopening and committing the pending durable document failed: \(error)")
            return
        }
        XCTAssertFalse(committed.migrationPending)
        let staleWrite = try await persistence.replace(pending, expecting: pending)
        XCTAssertFalse(staleWrite)
        let changedLegacy = try LegacyModelReleaseProfile(release: 520)
        let afterOldVersionEdit = try await migration.migrate(changedLegacy.snapshot)
        XCTAssertEqual(afterOldVersionEdit, committed)
        try fixture.validateOldReadback(committed.legacy)
    }
}

private enum FixtureInterruption: Error { case crash }

private enum CrashBoundary: CaseIterable {
    case afterPrepare, afterPrimary, afterAlternate, beforeCommit, afterCommit

    func matches(_ checkpoint: NativeNamedModelMigration.Checkpoint) -> Bool {
        switch (self, checkpoint) {
        case (.afterPrepare, .prepared), (.afterPrimary, .primaryVerified),
             (.afterAlternate, .alternateVerified), (.beforeCommit, .beforeCommit), (.afterCommit, .committed):
            true
        default:
            false
        }
    }
}

private struct LegacyModelReleaseProfile {
    struct Context: Codable {
        let version: Int
        let selectedKind: NativeLocalProviderKind
        let connections: [NativeModelConnection]
    }

    struct Selection: Codable {
        let version: Int
        let provider: NativeLocalProviderKind
        let models: [String: String]
    }

    struct RoutePreferences: Codable {
        struct Alternate: Codable {
            let homeAddress: String
            let settings: NativeAwaySettings
        }

        let location: NativeNetworkLocation
        let homes: [NativeHomeNetwork]
        let providers: [String: Alternate]
    }

    struct ChatChoices: Codable {
        struct ModelMemory: Codable {
            let seen: [Data]
            let lastListed: [Data]
        }

        let version: Int
        let defaults: NativeChatModelChoices
        let owners: [String: [String: NativeChatModelChoices]]
        let customCatalogMemory: [String: ModelMemory]
        let modelLimitOverrides: [NativeModelLimitOverride]
    }

    let snapshot: NativeNamedModelLegacySnapshot
    let keys: [String: String]

    init(release: Int) throws {
        precondition([517, 519, 520].contains(release))
        let sharedAddress = "http://192.168.18.7:8080/v1"
        let ollamaAddress = "http://127.0.0.1:11435"
        let one = NativeModelConnection(kind: .custom, baseURL: sharedAddress,
                                        modelID: "same-model", customContextLimit: 19_000)
        let two = NativeModelConnection(kind: .litellm, baseURL: sharedAddress, modelID: "same-model")
        let three = NativeModelConnection(kind: .ollama, baseURL: ollamaAddress, modelID: "ollama-model")
        let context = Context(version: 1, selectedKind: .custom, connections: [one, two, three])
        let selection = Selection(version: 1, provider: .custom, models: ["codex": "synthetic-subscription"])
        let current = NativeChatModelChoice(provider: .custom, endpoint: sharedAddress, modelID: "historical-model",
                                            manualContextLimit: 20_000, maximumTurnOutputTokens: 1_300)
        let older = NativeChatModelChoice(provider: .custom, endpoint: sharedAddress, modelID: "older-choice",
                                          manualContextLimit: 27_000)
        let stale = NativeChatModelChoice(provider: .custom, endpoint: "http://127.0.0.1:1234/v1", modelID: "unknown-route")
        let account = UUID().uuidString
        let listed = Data("known-catalog-model".utf8)
        let chatChoices = ChatChoices(version: 4,
            defaults: .init(provider: .custom, choices: ["custom": current]),
            owners: [account: [UUID().uuidString: .init(provider: .custom, choices: ["custom": older]),
                               UUID().uuidString: .init(provider: .custom, choices: ["custom": stale])]],
            customCatalogMemory: [Data(sharedAddress.utf8).base64EncodedString(): .init(seen: [listed], lastListed: [listed])],
            modelLimitOverrides: [.init(kind: .custom, endpoint: sharedAddress, modelID: "historical-model",
                                        contextLimit: 20_000, requestedReplyLimitTokens: 1_300)])
        let away = RoutePreferences(location: .automatic,
            homes: [NativeHomeNetwork(label: "Fixture home", gatewayMAC: try XCTUnwrap(NativeGatewayMAC(rawValue: "02:99:42:38:2c:3b")))],
            providers: [
                "custom": .init(homeAddress: sharedAddress, settings: .init(tailscaleAddress: "100.64.0.8", mode: .automatic)),
                "litellm": .init(homeAddress: sharedAddress, settings: .init(tailscaleAddress: "100.64.0.9", mode: .ask)),
                "ollama": .init(homeAddress: "http://127.0.0.1:11434", settings: .init(tailscaleAddress: "100.64.0.10"))
            ])
        let encoder = JSONEncoder()
        snapshot = .init(connections: try encoder.encode(context), selection: try encoder.encode(selection),
                         chatChoices: try encoder.encode(chatChoices), away: try encoder.encode(away))
        keys = [Self.key(.custom, sharedAddress): "fixture-key-one-\(release)",
                Self.key(.litellm, sharedAddress): "fixture-key-two-\(release)"]
    }

    static func key(_ kind: NativeLocalProviderKind, _ endpoint: String) -> String {
        kind.rawValue + "\u{0}" + endpoint
    }

    func validateOldReadback(_ actual: NativeNamedModelLegacySnapshot?) throws {
        let actual = try XCTUnwrap(actual)
        // This is the same Codable input retained by the qualified 519 reader.
        // No legacy preference is rewritten to carry a UUID field.
        XCTAssertEqual(actual, snapshot)
        let decoder = JSONDecoder()
        let connections = try decoder.decode(Context.self, from: try XCTUnwrap(actual.connections))
        let choices = try decoder.decode(ChatChoices.self, from: try XCTUnwrap(actual.chatChoices))
        let away = try decoder.decode(RoutePreferences.self, from: try XCTUnwrap(actual.away))
        XCTAssertEqual(connections.selectedKind, .custom)
        XCTAssertEqual(connections.connections.count, 3)
        XCTAssertEqual(choices.defaults.selected?.manualContextLimit, 20_000)
        XCTAssertEqual(choices.defaults.selected?.maximumTurnOutputTokens, 1_300)
        XCTAssertEqual(choices.modelLimitOverrides.first?.requestedReplyLimitTokens, 1_300)
        XCTAssertTrue(choices.owners.values.flatMap(\.values).contains { $0.selected?.modelID == "unknown-route" })
        XCTAssertEqual(away.providers["custom"]?.settings.mode, .automatic)
        XCTAssertEqual(away.providers["litellm"]?.settings.mode, .ask)
    }
}

private actor TryMigrationStorage: NativeNamedModelPersisting {
    private var document: NativeNamedModelDocument?

    func load() throws -> NativeNamedModelDocument? { document }

    func replace(_ replacement: NativeNamedModelDocument, expecting prior: NativeNamedModelDocument?) throws -> Bool {
        guard document == prior else { return false }
        document = replacement
        return true
    }
}

private actor TryLegacyCredentials: NativeModelCredentialVault {
    private let values: [String: String]
    private var failsReads: Bool
    private(set) var changeCount = 0

    init(values: [String: String], failsReads: Bool = false) {
        self.values = values
        self.failsReads = failsReads
    }

    func load(kind: NativeLocalProviderKind, endpoint: String) throws -> String? {
        guard !failsReads else { throw NativeModelConnectionError.keychainUnavailable }
        return values[LegacyModelReleaseProfile.key(kind, endpoint)]
    }

    func save(_: String?, kind _: NativeLocalProviderKind, endpoint _: String) throws {
        changeCount += 1
        throw NativeModelConnectionError.keychainUnavailable
    }

    func allowReads() { failsReads = false }
    func snapshot() -> [String: String] { values }
}

private actor TryNamedCredentials: NativeNamedModelCredentialVault {
    private var values: [NativeNamedModelKeyScope: String] = [:]
    private(set) var saveCount = 0
    func load(_ scope: NativeNamedModelKeyScope) throws -> String? { values[scope] }
    func save(_ value: String?, for scope: NativeNamedModelKeyScope) throws {
        saveCount += 1
        values[scope] = value
    }
}
