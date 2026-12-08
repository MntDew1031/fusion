import AppKit
import Foundation
import XCTest
@testable import FusionMac

@MainActor final class NativeChatGPTCatalogQAContractTests: XCTestCase {
    func testNormalKeychainNamespaceRemainsUnchanged() {
        XCTAssertEqual(SystemNativeChatGPTKeychainBackend().serviceName,
                       "com.obsidian-raven.fusion.mac.dev.chatgpt-siwc")
    }

#if FUSION_CHATGPT_CATALOG_QA
    func testValidatedCandidatesHaveDistinctRootsAndKeychainNamespacesWithoutAccess() async throws {
        let first = try fixture(), second = try fixture()
        let firstProfile = try first.profile(), secondProfile = try second.profile()
        XCTAssertEqual(firstProfile.rootURL, first.root.appendingPathComponent("Subscriptions/ChatGPT", isDirectory: true))
        XCTAssertEqual(firstProfile.keychain.serviceName,
            "com.obsidian-raven.fusion.mac.qa." + first.id.lowercased() + ".chatgpt-siwc")
        XCTAssertNotEqual(firstProfile.rootURL, secondProfile.rootURL)
        XCTAssertNotEqual(firstProfile.keychain.serviceName, secondProfile.keychain.serviceName)
        XCTAssertNotEqual(firstProfile.keychain.serviceName, SystemNativeChatGPTKeychainBackend.service)
        let services = NativeChatGPTConnectionServices(rootURL: firstProfile.rootURL,
            transport: NativeQAProfile.DeniedHTTP(), vault: NativeChatGPTCredentialVault(backend: NativeQAProfile.EmptyKeys()))
        let backend = NativeChatGPTCatalogQAProfile.backend(services)
        let snapshot = try await backend.snapshot()
        XCTAssertNil(snapshot)
        XCTAssertFalse(FileManager.default.fileExists(atPath: firstProfile.rootURL.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: first.root.appendingPathComponent("chats").path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: first.root.appendingPathComponent("projects").path))
    }

    func testCatalogProfileRejectsAlternateModesAndNamespaceAliases() throws {
        let wrongEndpoint = try fixture(endpoint: "http://127.0.0.1:18080/v1")
        XCTAssertThrowsError(try wrongEndpoint.profile())
        let crash = try fixture(crash: "temporarySynced")
        XCTAssertThrowsError(try crash.profile())
        for id in ["", UUID().uuidString.lowercased(), "../production", "com.obsidian-raven.fusion.mac.dev"] {
            XCTAssertThrowsError(try SystemNativeChatGPTKeychainBackend(catalogQACandidateID: id))
        }
        let first = try fixture(), second = try fixture()
        XCTAssertThrowsError(try NativeChatGPTCatalogQAProfile(bundleURL: first.bundle,
            bundleIdentifier: second.bundleID, metadataURL: first.metadata))
    }

    func testCatalogWrapperForwardsDiscoveryButRefusesAllInferenceEntryPoints() async throws {
        let underlying = CatalogQAAccountProbe()
        let account: any NativeCodexAccountConnecting = NativeChatGPTCatalogQAAccount(underlying)
        try await account.prepare()
        let summary = try await account.readAccount()
        XCTAssertNotNil(summary)
        let models = try await account.models()
        XCTAssertEqual(models.map(\.id), ["fixture-model"])
        await account.markLoginTimedOut(id: "fixture-login")
        let timedOutLogin = await underlying.timedOutLogin
        XCTAssertEqual(timedOutLogin, "fixture-login")
        XCTAssertFalse(account.supportsWorkspaceReads)
        XCTAssertFalse(account.supportsWorkspaceMutations)
        XCTAssertFalse(account.supportsWorkspaceCommands)
        let configuration = try NativeWorkspaceConfiguration(grantID: UUID().uuidString.lowercased(), tools: ["readFile"])
        let workspace = try NativeWorkspaceRunBinding(configuration: configuration) { _, _ in
            XCTFail("Catalog QA invoked a tool"); return .init(success: false, output: "")
        }
        let binding = NativeSubscriptionRunBinding(requestID: "qa", subscriptionConnectionID: "qa",
            workspace: workspace, isCurrent: { true })
        do {
            _ = try await account.textEvents(model: "fixture-model", reasoningEffort: nil, transcript: "fixture", timeout: .seconds(1))
            XCTFail("Catalog QA admitted legacy text")
        } catch { XCTAssertEqual(error as? NativeCodexTransportError, .capabilityNotAdmitted) }
        do {
            _ = try await account.workspaceReadEvents(model: "fixture-model", reasoningEffort: nil,
                transcript: "fixture", binding: binding, timeout: .seconds(1))
            XCTFail("Catalog QA admitted legacy workspace")
        } catch { XCTAssertEqual(error as? NativeCodexTransportError, .capabilityNotAdmitted) }
        do {
            _ = try await account.preparedTextEvents(model: "fixture-model", reasoningEffort: nil,
                transcript: "fixture", timeout: .seconds(1), admission: .init())
            XCTFail("Catalog QA admitted prepared text")
        } catch { XCTAssertEqual(error as? NativeCodexTransportError, .capabilityNotAdmitted) }
        do {
            _ = try await account.preparedWorkspaceEvents(model: "fixture-model", reasoningEffort: nil,
                transcript: "fixture", binding: binding, timeout: .seconds(1), admission: .init())
            XCTFail("Catalog QA admitted prepared workspace")
        } catch { XCTAssertEqual(error as? NativeCodexTransportError, .capabilityNotAdmitted) }
        let runs = await underlying.inferenceCalls
        XCTAssertEqual(runs, 0)
        let result = await account.disconnectState()
        XCTAssertEqual(result, .settled)
    }

    func testExistingDelegateWaitsForCatalogAccountCleanupWithoutRevoking() async throws {
        let gate = CatalogQAQuitGate(), underlying = CatalogQAAccountProbe()
        await underlying.holdCleanup(gate)
        let account = NativeChatGPTCatalogQAAccount(underlying)
        let saved = NativeChatGPTRegistrationStore.Snapshot(hostID: "urn:uuid:" + UUID().uuidString.lowercased(),
            entry: .init(id: UUID(), status: .active))
        let store = NativeChatGPTConnectionStore(backend: .init(snapshot: { saved },
            create: { XCTFail("Quit created registration"); throw NativeChatGPTConnectionError.unavailable },
            account: { _, _, _ in account }, signOut: { _, _ in XCTFail("Quit revoked account") }),
            openBrowser: { _ in XCTFail("Restore opened browser"); return false })
        let delegate = NativeApplicationDelegate()
        delegate.bindChatGPTConnections(store)
        store.restoreOnce()
        try await settle { store.subscription?.hasLoadedModels == true && store.subscription?.loadingModels == false }
        var reply: Bool?
        XCTAssertEqual(delegate.quitCoordinator.requestTermination { reply = $0 }, .terminateLater)
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while !(await underlying.stopping) {
            guard ContinuousClock.now < deadline else { throw NativeChatGPTConnectionError.unavailable }
            try await Task.sleep(for: .milliseconds(1))
        }
        XCTAssertNil(reply)
        XCTAssertEqual(store.registrationID, saved.entry.id)
        await gate.release()
        try await settle { reply != nil }
        XCTAssertEqual(reply, true)
        XCTAssertEqual(store.registrationID, saved.entry.id)
        let cleanup = await account.cleanupState
        XCTAssertEqual(cleanup, .settled)
    }

    func testBuilderRejectsConflictingCatalogFlagsBeforeBuilding() throws {
        let script = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("script/build_qa_profile.sh")
        let base = [script.path, "--endpoint", "http://127.0.0.1:1/v1", "--chatgpt-catalog"]
        for flags in [["--ad-hoc"], ["--visual-preview"], ["--offline-workflow"], ["--archive-responsive16"], ["--chatstore-69e"], ["--fake-model"],
                      ["--migration-crash-checkpoint", "temporarySynced"], ["--chatgpt-catalog"]] {
            let process = Process(), output = Pipe()
            process.executableURL = URL(fileURLWithPath: "/bin/bash")
            process.arguments = base + flags
            process.standardOutput = output; process.standardError = output
            try process.run()
            let data = output.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            XCTAssertNotEqual(process.terminationStatus, 0)
            let text = String(decoding: data, as: UTF8.self)
            XCTAssertFalse(text.contains("Minted QA candidate root:"))
            XCTAssertTrue(text.contains("ChatGPT catalog QA requires") || text.contains("--chatgpt-catalog may appear only once"))
        }
    }

    private func fixture(endpoint: String = "http://127.0.0.1:1/v1", crash: String? = nil) throws -> CatalogQAProfileFixture {
        let fixture = CatalogQAProfileFixture()
        let files = FileManager.default
        try files.createDirectory(at: fixture.metadata.deletingLastPathComponent(), withIntermediateDirectories: true)
        try files.createDirectory(at: fixture.root, withIntermediateDirectories: true)
        try files.setAttributes([.posixPermissions: 0o700], ofItemAtPath: fixture.parent.path)
        try files.setAttributes([.posixPermissions: 0o700], ofItemAtPath: fixture.root.path)
        var values = ["candidateID": fixture.id, "appRootPath": fixture.root.path, "endpoint": endpoint]
        if let crash { values["migrationCrashCheckpoint"] = crash }
        try PropertyListSerialization.data(fromPropertyList: values, format: .xml, options: 0).write(to: fixture.metadata)
        try files.setAttributes([.posixPermissions: 0o600], ofItemAtPath: fixture.metadata.path)
        addTeardownBlock { try FileManager.default.removeItem(at: fixture.parent) }
        return fixture
    }
    private func settle(_ predicate: () -> Bool) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while !predicate() {
            guard ContinuousClock.now < deadline else { throw NativeChatGPTConnectionError.unavailable }
            try await Task.sleep(for: .milliseconds(1))
        }
    }
#endif
}

#if FUSION_CHATGPT_CATALOG_QA
private struct CatalogQAProfileFixture: Sendable {
    let id = UUID().uuidString
    var parent: URL { URL(fileURLWithPath: "/private/tmp/FusionQAProfile-" + id, isDirectory: true) }
    var bundle: URL { parent.appendingPathComponent("Fusion Chat QA.app", isDirectory: true) }
    var root: URL { parent.appendingPathComponent("data", isDirectory: true) }
    var metadata: URL { bundle.appendingPathComponent("Contents/Resources/QAProfile.plist") }
    var bundleID: String { "com.obsidian-raven.fusion.mac.qa." + id.lowercased() }
    @MainActor func profile() throws -> NativeChatGPTCatalogQAProfile {
        try .init(bundleURL: bundle, bundleIdentifier: bundleID, metadataURL: metadata)
    }
}

private actor CatalogQAQuitGate {
    private var open = false
    private var waiters: [CheckedContinuation<Void, Never>] = []
    func wait() async { if !open { await withCheckedContinuation { waiters.append($0) } } }
    func release() { open = true; waiters.forEach { $0.resume() }; waiters.removeAll() }
}

private actor CatalogQAAccountProbe: NativeCodexAccountConnecting {
    nonisolated let supportsWorkspaceReads = true
    nonisolated let supportsWorkspaceMutations = true
    nonisolated let supportsWorkspaceCommands = true
    private let eventsPair = AsyncStream<NativeCodexAccountEvent>.makeStream()
    private var gate: CatalogQAQuitGate?
    private var stopped = false
    private(set) var stopping = false
    private(set) var inferenceCalls = 0
    private(set) var timedOutLogin: String?
    func holdCleanup(_ gate: CatalogQAQuitGate) { self.gate = gate }
    func prepare() {}
    func events() -> AsyncStream<NativeCodexAccountEvent> { eventsPair.stream }
    func readAccount() -> NativeCodexAccountSummary? { .init(plan: nil) }
    func login() throws -> NativeCodexLoginChallenge { throw NativeCodexTransportError.capabilityNotAdmitted }
    func cancelLogin(id: String) {}
    func markLoginTimedOut(id: String) { timedOutLogin = id }
    func models() -> [NativeCodexModel] { [.init(id: "fixture-model", displayName: "Fixture")] }
    func textEvents(model: String, reasoningEffort: String?, transcript: String, timeout: Duration) throws -> AsyncThrowingStream<NativeCodexTextEvent, Error> {
        inferenceCalls += 1; throw NativeCodexTransportError.invalidRequest
    }
    func workspaceReadEvents(model: String, reasoningEffort: String?, transcript: String, binding: NativeSubscriptionRunBinding,
                             timeout: Duration) throws -> AsyncThrowingStream<NativeCodexTextEvent, Error> {
        inferenceCalls += 1; throw NativeCodexTransportError.invalidRequest
    }
    func preparedTextEvents(model: String, reasoningEffort: String?, transcript: String, timeout: Duration,
                            admission: NativeCodexPreparedNativeAdmission) throws -> NativeCodexPreparedAccountRun {
        inferenceCalls += 1; throw NativeCodexTransportError.invalidRequest
    }
    func preparedWorkspaceEvents(model: String, reasoningEffort: String?, transcript: String, binding: NativeSubscriptionRunBinding,
                                 timeout: Duration, admission: NativeCodexPreparedNativeAdmission) throws -> NativeCodexPreparedAccountRun {
        inferenceCalls += 1; throw NativeCodexTransportError.invalidRequest
    }
    func disconnect() async -> Bool { await disconnectState() == .settled }
    var cleanupState: NativeRuntimeCleanupState { stopping && !stopped ? .pending : .settled }
    func disconnectState() async -> NativeRuntimeCleanupState {
        stopping = true; eventsPair.continuation.finish()
        await gate?.wait()
        stopped = true
        return .settled
    }
    func observeDisconnectCleanup() async -> NativeRuntimeCleanupState { await disconnectState() }
}
#endif
