#if FUSION_QA_PROFILE
import Darwin
import Foundation
import FusionCore
import XCTest
@testable import FusionMac

@MainActor
final class NativeQAProfileTests: XCTestCase {
#if FUSION_CUSTOM_CATALOG_QA_PROFILE
    func testCustomCatalogMetadataRejectsOtherHostsPortsAndCrashInjection() throws {
        for endpoint in ["http://localhost:18080/v1", "http://127.0.0.2:18080/v1",
                         "http://10.168.1.1:18080/v1", "https://127.0.0.1:18080/v1",
                         "http://127.0.0.1/v1", "http://127.0.0.1:0/v1"] {
            let fixture = try makeFixture(endpoint: endpoint)
            defer { fixture.remove() }
            XCTAssertThrowsError(try NativeQAProfile.Configuration.validated(bundleURL: fixture.bundleURL,
                bundleIdentifier: fixture.bundleIdentifier, metadataURL: fixture.metadataURL), endpoint)
        }
        let fixture = try makeFixture()
        defer { fixture.remove() }
        try writeMetadata(fixture, values: ["candidateID": fixture.candidateID,
            "appRootPath": fixture.rootURL.path, "endpoint": fixture.endpoint,
            "migrationCrashCheckpoint": "not-admitted"])
        XCTAssertThrowsError(try NativeQAProfile.Configuration.validated(bundleURL: fixture.bundleURL,
            bundleIdentifier: fixture.bundleIdentifier, metadataURL: fixture.metadataURL))
        XCTAssertThrowsError(try NativeQAProfile.Configuration.validated(bundleURL: fixture.bundleURL,
            bundleIdentifier: "com.obsidian-raven.fusion.mac.app", metadataURL: fixture.metadataURL))
        XCTAssertThrowsError(try NativeQAProfile.Configuration.validated(bundleURL: fixture.bundleURL,
            bundleIdentifier: "com.obsidian-raven.fusion.mac.dev", metadataURL: fixture.metadataURL))
    }
#endif
#if FUSION_FAKE_MODEL_QA_PROFILE && !FUSION_RENDER328_QA_PROFILE
    func testFakeModelProfilePinsSyntheticIdentityWithoutCredentials() async throws {
        XCTAssertEqual(NativeQAProfile.modelID, "fusion-browser308-fixture")
        XCTAssertEqual(NativeQAProfile.providerKind, .custom)
        let catalog = NativeQAProfile.FixedCatalog(endpoint: "http://127.0.0.1:18080/v1")
        await assertDisabled {
            _ = try await catalog.models(kind: .custom, baseURL: catalog.endpoint, apiKey: "synthetic-key")
        }
    }

#endif
#if FUSION_RENDER328_QA_PROFILE
    func testRender328ScriptsPauseAtBothIncrementalStagesAndFinishWithoutProvider() async throws {
        let ids: Set<String> = ["table-pieces", "malformed-table", "wide-table", "three-sources-image",
                                "mismatched-link", "inline-destinations", "reasoning", "text-tool-call", "invalid-structured-call",
                                "long-code-block"]
        XCTAssertEqual(Set(NativeRender328QA.scripts.keys), ids)
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("render328-tests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let endpoint = "http://127.0.0.1:1/v1"
        let runtime = NativeRender328QA(root: root, endpoint: endpoint)
        let provider = NativeLocalModelProvider(kind: .custom, providerId: "custom",
                                                modelId: NativeQAProfile.modelID, baseUrl: endpoint)
        for id in ids.sorted() {
            let script = try XCTUnwrap(NativeRender328QA.scripts[id])
            XCTAssertEqual(script.chunks.count, 3)
            let request = try NativeRuntimeGenerateRequest(prompt: "QA328 \(id)", provider: provider)
            let prepared = try runtime.prepareRun(for: request, toolHandler: nil,
                                                  subscriptionBinding: nil, workspaceBinding: nil)
            var iterator = prepared.events().makeAsyncIterator()
            let accepted = try await iterator.next()
            XCTAssertEqual(accepted, .accepted)
            let run = root.appendingPathComponent("render328/\(request.requestID)")
            for stage in 1...2 {
                let delta = try await iterator.next()
                XCTAssertEqual(delta, .delta(script.chunks[stage - 1]), id)
                let waiting = run.appendingPathComponent("stage-\(stage).waiting")
                for _ in 0..<50 where !FileManager.default.fileExists(atPath: waiting.path) {
                    try await Task.sleep(for: .milliseconds(20))
                }
                XCTAssertTrue(FileManager.default.fileExists(atPath: waiting.path), id)
                XCTAssertFalse(FileManager.default.fileExists(atPath: run.appendingPathComponent("stage-\(stage).release").path))
                try Data().write(to: run.appendingPathComponent("stage-\(stage).release"))
            }
            let lastDelta = try await iterator.next()
            XCTAssertEqual(lastDelta, .delta(script.chunks[2]), id)
            if id == "invalid-structured-call" {
                do {
                    _ = try await iterator.next()
                    XCTFail("Invalid structured call must be refused")
                } catch NativeRuntimeError.runtimeFailure(let code, _, _) {
                    XCTAssertEqual(code, "tool-call-arguments-invalid")
                }
            } else {
                let completed = try await iterator.next()
                XCTAssertEqual(completed, .completed(text: script.answer, finishReason: "fixture", usage: nil), id)
                let end = try await iterator.next()
                XCTAssertNil(end, id)
            }
            let cleanup = await prepared.cleanup(.finish)
            XCTAssertEqual(cleanup, .settled)
            XCTAssertTrue(prepared.acknowledgeCleanup())
        }
        let unknown = try NativeRuntimeGenerateRequest(prompt: "QA328 unknown", provider: provider)
        XCTAssertThrowsError(try runtime.prepareRun(for: unknown, toolHandler: nil,
                                                    subscriptionBinding: nil, workspaceBinding: nil))
    }

    func testRender328StopSettlesAWaitingScript() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("render328-stop-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let endpoint = "http://127.0.0.1:1/v1"
        let runtime = NativeRender328QA(root: root, endpoint: endpoint)
        let provider = NativeLocalModelProvider(kind: .custom, providerId: "custom",
                                                modelId: NativeQAProfile.modelID, baseUrl: endpoint)
        let request = try NativeRuntimeGenerateRequest(prompt: "QA328 table-pieces", provider: provider)
        let prepared = try runtime.prepareRun(for: request, toolHandler: nil,
                                              subscriptionBinding: nil, workspaceBinding: nil)
        var iterator = prepared.events().makeAsyncIterator()
        _ = try await iterator.next()
        _ = try await iterator.next()
        prepared.requestCancellation()
        let cleanup = await prepared.cleanup(.cancel)
        XCTAssertEqual(cleanup, .settled)
        XCTAssertTrue(prepared.acknowledgeCleanup())
    }
#endif

    func testConfigurationAcceptsExactPrivateCandidatesWithSeparateRootsAndDefaults() async throws {
        let first = try makeFixture(endpoint: "http://127.0.0.1:18081/v1")
        let second = try makeFixture(endpoint: "http://127.0.0.1:18082/v1")
        defer { first.remove(); second.remove() }

        let firstConfiguration = try NativeQAProfile.Configuration.validated(
            bundleURL: first.bundleURL, bundleIdentifier: first.bundleIdentifier, metadataURL: first.metadataURL
        )
        let secondConfiguration = try NativeQAProfile.Configuration.validated(
            bundleURL: second.bundleURL, bundleIdentifier: second.bundleIdentifier, metadataURL: second.metadataURL
        )
        XCTAssertEqual(firstConfiguration.candidateID, first.candidateID)
        XCTAssertEqual(firstConfiguration.root, first.rootURL)
        XCTAssertEqual(firstConfiguration.endpoint, "http://127.0.0.1:18081/v1")
        XCTAssertNotEqual(firstConfiguration.candidateID, secondConfiguration.candidateID)
        XCTAssertNotEqual(firstConfiguration.root, secondConfiguration.root)

        let firstSuite = "fusion.qa-profile.tests.\(first.candidateID)"
        let secondSuite = "fusion.qa-profile.tests.\(second.candidateID)"
        let firstDefaults = try XCTUnwrap(UserDefaults(suiteName: firstSuite))
        let secondDefaults = try XCTUnwrap(UserDefaults(suiteName: secondSuite))
        defer {
            firstDefaults.removePersistentDomain(forName: firstSuite)
            secondDefaults.removePersistentDomain(forName: secondSuite)
        }
        let firstModels = NativeQAProfile.modelStore(endpoint: firstConfiguration.endpoint, defaults: firstDefaults)
        let secondModels = NativeQAProfile.modelStore(endpoint: secondConfiguration.endpoint, defaults: secondDefaults)
        await firstModels.load()
        await secondModels.load()
        XCTAssertEqual(try firstModels.configuration().provider.baseUrl, firstConfiguration.endpoint)
        XCTAssertEqual(try secondModels.configuration().provider.baseUrl, secondConfiguration.endpoint)
        XCTAssertNotEqual(
            firstDefaults.data(forKey: UserDefaultsNativeModelPreferences.key),
            secondDefaults.data(forKey: UserDefaultsNativeModelPreferences.key)
        )
    }

    func testConfigurationRejectsIdentityAliasesModesAndUnsafeMetadata() throws {
        let identity = try makeFixture()
        defer { identity.remove() }
        XCTAssertThrowsError(try NativeQAProfile.Configuration.validated(
            bundleURL: identity.bundleURL, bundleIdentifier: "com.obsidian-raven.fusion.mac.qa.other",
            metadataURL: identity.metadataURL
        ))

        let metadataLink = try makeFixture()
        defer { metadataLink.remove() }
        let alternateMetadata = metadataLink.resourcesURL.appendingPathComponent("QAProfile-real.plist")
        try FileManager.default.moveItem(at: metadataLink.metadataURL, to: alternateMetadata)
        try FileManager.default.createSymbolicLink(atPath: metadataLink.metadataURL.path,
                                                    withDestinationPath: alternateMetadata.path)
        XCTAssertThrowsError(try NativeQAProfile.Configuration.validated(
            bundleURL: metadataLink.bundleURL, bundleIdentifier: metadataLink.bundleIdentifier,
            metadataURL: metadataLink.metadataURL
        ))

        let metadataHardLink = try makeFixture()
        defer { metadataHardLink.remove() }
        try FileManager.default.linkItem(
            at: metadataHardLink.metadataURL,
            to: metadataHardLink.resourcesURL.appendingPathComponent("QAProfile-linked.plist")
        )
        XCTAssertThrowsError(try NativeQAProfile.Configuration.validated(
            bundleURL: metadataHardLink.bundleURL, bundleIdentifier: metadataHardLink.bundleIdentifier,
            metadataURL: metadataHardLink.metadataURL
        ))

        let rootLink = try makeFixture()
        defer { rootLink.remove() }
        let realRoot = rootLink.parentURL.appendingPathComponent("data-real", isDirectory: true)
        try FileManager.default.moveItem(at: rootLink.rootURL, to: realRoot)
        try FileManager.default.createSymbolicLink(atPath: rootLink.rootURL.path, withDestinationPath: realRoot.path)
        XCTAssertThrowsError(try NativeQAProfile.Configuration.validated(
            bundleURL: rootLink.bundleURL, bundleIdentifier: rootLink.bundleIdentifier,
            metadataURL: rootLink.metadataURL
        ))

        let writableMetadata = try makeFixture()
        defer { writableMetadata.remove() }
        try setMode(writableMetadata.metadataURL, 0o666)
        XCTAssertThrowsError(try NativeQAProfile.Configuration.validated(
            bundleURL: writableMetadata.bundleURL, bundleIdentifier: writableMetadata.bundleIdentifier,
            metadataURL: writableMetadata.metadataURL
        ))

        let nonPrivateRoot = try makeFixture()
        defer { nonPrivateRoot.remove() }
        try setMode(nonPrivateRoot.rootURL, 0o755)
        XCTAssertThrowsError(try NativeQAProfile.Configuration.validated(
            bundleURL: nonPrivateRoot.bundleURL, bundleIdentifier: nonPrivateRoot.bundleIdentifier,
            metadataURL: nonPrivateRoot.metadataURL
        ))

        let extraMetadata = try makeFixture()
        defer { extraMetadata.remove() }
        try writeMetadata(extraMetadata, values: [
            "candidateID": extraMetadata.candidateID,
            "appRootPath": extraMetadata.rootURL.path,
            "endpoint": extraMetadata.endpoint,
            "unexpected": "value",
        ])
        XCTAssertThrowsError(try NativeQAProfile.Configuration.validated(
            bundleURL: extraMetadata.bundleURL, bundleIdentifier: extraMetadata.bundleIdentifier,
            metadataURL: extraMetadata.metadataURL
        ))

        let malformedMetadata = try makeFixture()
        defer { malformedMetadata.remove() }
        try writeMetadata(malformedMetadata, data: Data("not a property list".utf8))
        XCTAssertThrowsError(try NativeQAProfile.Configuration.validated(
            bundleURL: malformedMetadata.bundleURL, bundleIdentifier: malformedMetadata.bundleIdentifier,
            metadataURL: malformedMetadata.metadataURL
        ))

        let oversizedMetadata = try makeFixture()
        defer { oversizedMetadata.remove() }
        try writeMetadata(oversizedMetadata, data: Data(repeating: 65, count: 8_193))
        XCTAssertThrowsError(try NativeQAProfile.Configuration.validated(
            bundleURL: oversizedMetadata.bundleURL, bundleIdentifier: oversizedMetadata.bundleIdentifier,
            metadataURL: oversizedMetadata.metadataURL
        ))

        let noncanonicalEndpoint = try makeFixture(endpoint: "http://LOCALHOST:80/v1/")
        defer { noncanonicalEndpoint.remove() }
        XCTAssertThrowsError(try NativeQAProfile.Configuration.validated(
            bundleURL: noncanonicalEndpoint.bundleURL, bundleIdentifier: noncanonicalEndpoint.bundleIdentifier,
            metadataURL: noncanonicalEndpoint.metadataURL
        ))
    }

    func testFixedModelStoreSeedsOnlyExactPinnedModelAndRejectsPreferenceChanges() async throws {
        let suite = "fusion.qa-profile.models.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let endpoint = "http://127.0.0.1:18083/v1"
        let store = NativeQAProfile.modelStore(endpoint: endpoint, defaults: defaults)

        XCTAssertThrowsError(try store.configuration()) {
            XCTAssertEqual($0 as? NativeModelConnectionError, .notLoaded)
        }
        await store.load()

        let configuration = try store.configuration()
        XCTAssertEqual(configuration.provider.kind, NativeQAProfile.providerKind)
        XCTAssertEqual(configuration.provider.baseUrl, endpoint)
        XCTAssertEqual(configuration.provider.modelId, NativeQAProfile.modelID)
        XCTAssertNil(configuration.apiKey)
        XCTAssertEqual(store.connections, [
            NativeModelConnection(kind: NativeQAProfile.providerKind, baseURL: endpoint, modelID: NativeQAProfile.modelID),
        ])
#if FUSION_OFFLINE_QA_PROFILE
        let expectedCatalog = [NativeQAProfile.modelID, "fusion-offline-ui-only-alternate"]
#else
        let expectedCatalog = [NativeQAProfile.modelID]
#endif
        let discovered = try await store.models(kind: NativeQAProfile.providerKind, baseURL: endpoint, apiKeyUpdate: .unchanged)
        XCTAssertEqual(discovered, expectedCatalog)

        do {
            try await store.selectModel("different-model", for: NativeQAProfile.providerKind)
            XCTFail("The QA preferences accepted an arbitrary model")
        } catch { XCTAssertTrue(error is NativeQAProfile.Disabled) }
        do {
            try await store.save(kind: NativeQAProfile.providerKind, baseURL: endpoint, modelID: "different-model", apiKeyUpdate: .unchanged)
            XCTFail("The QA preferences accepted an arbitrary model")
        } catch {
            XCTAssertEqual(error as? NativeModelConnectionError, .preferencesUnavailable)
        }
        XCTAssertEqual(try store.configuration().provider.modelId, NativeQAProfile.modelID)

        let catalog = NativeQAProfile.FixedCatalog(endpoint: endpoint)
        let fixedModels = try await catalog.models(kind: NativeQAProfile.providerKind, baseURL: endpoint, apiKey: nil)
        XCTAssertEqual(fixedModels, expectedCatalog)
#if FUSION_OFFLINE_QA_PROFILE
        let pinnedPreferences = try XCTUnwrap(defaults.data(forKey: UserDefaultsNativeModelPreferences.key))
        let pinnedConnections = store.connections
        do {
            try await store.selectModel("fusion-offline-ui-only-alternate", for: NativeQAProfile.providerKind)
            XCTFail("The QA preferences accepted an alternate model")
        } catch { XCTAssertTrue(error is NativeQAProfile.Disabled) }
        XCTAssertEqual(defaults.data(forKey: UserDefaultsNativeModelPreferences.key), pinnedPreferences)
        XCTAssertEqual(store.connections, pinnedConnections)
        do {
            try await store.save(kind: NativeQAProfile.providerKind, baseURL: endpoint,
                modelID: "fusion-offline-ui-only-alternate", apiKeyUpdate: .unchanged)
            XCTFail("Catalog metadata must not change the pinned QA connection")
        } catch {
            XCTAssertEqual(error as? NativeModelConnectionError, .preferencesUnavailable)
        }
        XCTAssertEqual(defaults.data(forKey: UserDefaultsNativeModelPreferences.key), pinnedPreferences)
        XCTAssertEqual(store.connections, pinnedConnections)
        XCTAssertEqual(try store.configuration().provider, configuration.provider)
        XCTAssertNil(try store.configuration().apiKey)
#endif
        await assertDisabled {
            _ = try await catalog.models(kind: NativeQAProfile.providerKind, baseURL: endpoint, apiKey: "synthetic-key")
        }
        await assertDisabled {
            _ = try await catalog.models(kind: NativeQAProfile.providerKind, baseURL: "http://127.0.0.1:18084/v1", apiKey: nil)
        }
        await assertDisabled {
            _ = try await catalog.models(kind: .ollama, baseURL: endpoint, apiKey: nil)
        }
    }

    func testMalformedModelPreferencesArePreservedAndNeverProduceAConfiguration() async throws {
        let suite = "fusion.qa-profile.malformed.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let malformed = Data("malformed QA preferences".utf8)
        defaults.set(malformed, forKey: UserDefaultsNativeModelPreferences.key)
        let store = NativeQAProfile.modelStore(endpoint: "http://127.0.0.1:18085/v1", defaults: defaults)

        await store.load()

        XCTAssertEqual(defaults.data(forKey: UserDefaultsNativeModelPreferences.key), malformed)
        XCTAssertEqual(store.errorMessage, NativeModelConnectionError.preferencesUnavailable.localizedDescription)
        XCTAssertThrowsError(try store.configuration()) {
            XCTAssertEqual($0 as? NativeModelConnectionError, .preferencesUnavailable)
        }
    }

    func testEmptyKeysAndDeniedBrowserRejectAllMutationAndAuthentication() async throws {
        let keys = NativeQAProfile.EmptyKeys()
        XCTAssertNil(try keys.read(account: "synthetic-account"))
        XCTAssertThrowsError(try keys.write(Data("synthetic".utf8), account: "synthetic-account")) {
            XCTAssertTrue($0 is NativeQAProfile.Disabled)
        }
        XCTAssertThrowsError(try keys.remove(account: "synthetic-account")) {
            XCTAssertTrue($0 is NativeQAProfile.Disabled)
        }

        let browser = NativeQAProfile.DeniedBrowser()
        let authenticationURL = try XCTUnwrap(URL(string: "https://example.invalid/auth"))
        let http = NativeQAProfile.DeniedHTTP()
        await assertDisabled {
            _ = try await http.send(URLRequest(url: authenticationURL), maximumResponseBytes: 1_024)
        }
        await assertDisabled {
            _ = try await browser.authenticate(at: authenticationURL, callbackScheme: "fusion-qa")
        }
        browser.cancel()
    }

    /// QA keeps its fixed connection: no manual context limit.
    func testQARejectsManualContextLimit() async throws {
        let suite = "fusion.qa-profile.context.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let endpoint = "http://127.0.0.1:18092/v1"
        let store = NativeQAProfile.modelStore(endpoint: endpoint, defaults: defaults)
        await store.load()
        let seeded = defaults.data(forKey: UserDefaultsNativeModelPreferences.key)
        do {
            try await store.save(kind: NativeQAProfile.providerKind, baseURL: endpoint, modelID: NativeQAProfile.modelID,
                                 customContextLimit: 131_072, apiKeyUpdate: .unchanged)
            XCTFail("QA accepted a manual context limit")
        } catch {
            XCTAssertEqual(error as? NativeModelConnectionError, .preferencesUnavailable)
        }
        XCTAssertEqual(defaults.data(forKey: UserDefaultsNativeModelPreferences.key), seeded)
        XCTAssertNil(store.connections.first?.customContextLimit)
    }

    private func assertDisabled(_ operation: () async throws -> Void,
                                file: StaticString = #filePath, line: UInt = #line) async {
        do {
            try await operation()
            XCTFail("Expected QA profile rejection", file: file, line: line)
        } catch {
            XCTAssertTrue(error is NativeQAProfile.Disabled, "Unexpected error: \(error)", file: file, line: line)
        }
    }

    private func makeFixture(endpoint: String = "http://127.0.0.1:18080/v1") throws -> QAProfileFixture {
        let candidateID = UUID().uuidString
        let parent = URL(fileURLWithPath: "/private/tmp/FusionQAProfile-\(candidateID)", isDirectory: true)
        let bundle = parent.appendingPathComponent("Fusion Chat QA.app", isDirectory: true)
        let resources = bundle.appendingPathComponent("Contents/Resources", isDirectory: true)
        let root = parent.appendingPathComponent("data", isDirectory: true)
        let metadata = resources.appendingPathComponent("QAProfile.plist")
        let fileManager = FileManager.default
        try fileManager.createDirectory(at: resources, withIntermediateDirectories: true)
        try fileManager.createDirectory(at: root, withIntermediateDirectories: true)
        try setMode(parent, 0o700)
        try setMode(root, 0o700)
        try setMode(bundle, 0o755)
        try setMode(bundle.appendingPathComponent("Contents", isDirectory: true), 0o755)
        try setMode(resources, 0o755)
        let fixture = QAProfileFixture(candidateID: candidateID, parentURL: parent, bundleURL: bundle,
                                       resourcesURL: resources, rootURL: root, metadataURL: metadata, endpoint: endpoint)
        try writeMetadata(fixture, values: [
            "candidateID": candidateID,
            "appRootPath": root.path,
            "endpoint": endpoint,
        ])
        return fixture
    }

    private func writeMetadata(_ fixture: QAProfileFixture, values: [String: String]) throws {
        let data = try PropertyListSerialization.data(fromPropertyList: values, format: .xml, options: 0)
        try writeMetadata(fixture, data: data)
    }

    private func writeMetadata(_ fixture: QAProfileFixture, data: Data) throws {
        try data.write(to: fixture.metadataURL, options: .atomic)
        try setMode(fixture.metadataURL, 0o600)
    }

    private func setMode(_ url: URL, _ mode: mode_t) throws {
        guard Darwin.chmod(url.path, mode) == 0 else { throw QAProfileTestError.permissions }
    }
}

private final class QAProfileFixture {
    let candidateID: String
    let parentURL: URL
    let bundleURL: URL
    let resourcesURL: URL
    let rootURL: URL
    let metadataURL: URL
    let endpoint: String
    var bundleIdentifier: String { "com.obsidian-raven.fusion.mac.qa." + candidateID.lowercased() }

    init(candidateID: String, parentURL: URL, bundleURL: URL, resourcesURL: URL, rootURL: URL,
         metadataURL: URL, endpoint: String) {
        self.candidateID = candidateID
        self.parentURL = parentURL
        self.bundleURL = bundleURL
        self.resourcesURL = resourcesURL
        self.rootURL = rootURL
        self.metadataURL = metadataURL
        self.endpoint = endpoint
    }

    func remove() { try? FileManager.default.removeItem(at: parentURL) }
}

private enum QAProfileTestError: Error { case permissions }

#endif
