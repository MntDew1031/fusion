import Foundation
import FusionCore
import XCTest
@testable import FusionMac

@MainActor
final class NativeNamedModelContextCarryoverTests: XCTestCase {
    func testAuthenticatedLegacyProofAppliesOnlyToItsExactNamedRoute() async throws {
        let fixture = try await Fixture(automatic: true)
        let (models, named, imported) = try await fixture.openNamed()
        let original = try models.namedConfiguration(connectionID: imported.id, modelID: fixture.model)
        XCTAssertEqual(original.provider.providerId, imported.id.uuidString.lowercased())
        XCTAssertEqual(original.provider.baseUrl, fixture.endpoint)
        XCTAssertEqual(original.apiKey, fixture.key)
        XCTAssertEqual(original.contextCapacity?.source, .liveProven)
        XCTAssertEqual(original.contextCapacity?.limit, fixture.target)

        let otherModel = NativeNamedModelOption(id: "other-qwen3.8:27b", name: "Other model")
        try await named.edit(id: imported.id, name: imported.name, type: imported.type,
                             baseURL: imported.baseURL, models: imported.models + [otherModel])
        let other = try models.namedConfiguration(connectionID: imported.id, modelID: otherModel.id)
        XCTAssertNotEqual(other.contextCapacity?.source, .liveProven)
        let duplicate = try await named.add(name: "Same address and key", type: imported.type,
            baseURL: imported.baseURL, models: imported.models, keyUpdate: .replace(fixture.key))
        let duplicatedRoute = try models.namedConfiguration(connectionID: duplicate, modelID: fixture.model)
        XCTAssertEqual(duplicatedRoute.apiKey, fixture.key)
        XCTAssertEqual(duplicatedRoute.provider.baseUrl, fixture.endpoint)
        XCTAssertNotEqual(duplicatedRoute.contextCapacity?.source, .liveProven)

        XCTAssertThrowsError(try models.namedConfiguration(connectionID: imported.id, modelID: fixture.model,
                                                             expectedEndpoint: fixture.otherEndpoint))
        XCTAssertEqual(try models.namedConfiguration(connectionID: imported.id, modelID: fixture.model)
            .contextCapacity?.source, .liveProven)
        try await named.edit(id: imported.id, name: imported.name, type: imported.type,
                             baseURL: fixture.otherEndpoint, models: imported.models, keyUpdate: .replace(fixture.key))
        let moved = try models.namedConfiguration(connectionID: imported.id, modelID: fixture.model)
        XCTAssertEqual(moved.provider.baseUrl, fixture.otherEndpoint)
        XCTAssertNotEqual(moved.contextCapacity?.source, .liveProven)
        let probeCalls = await fixture.probe.calls
        XCTAssertEqual(probeCalls, 1)
    }

    func testSavingSameKeyAgainRevokesNamedProofAndLeavesLegacyRollbackIntact() async throws {
        let fixture = try await Fixture()
        let (models, named, imported) = try await fixture.openNamed()
        XCTAssertEqual(try models.namedConfiguration(connectionID: imported.id, modelID: fixture.model)
            .contextCapacity?.source, .liveProven)
        let proofBytes = try XCTUnwrap(fixture.proofPreferences.read())
        let oldRevision = try XCTUnwrap(imported.credentialRevision)
        let originalBinding = try XCTUnwrap(fixture.backend.read(account: fixture.bindingAccount))

        try await named.edit(id: imported.id, name: imported.name, type: imported.type, baseURL: imported.baseURL,
                             models: imported.models, keyUpdate: .replace(fixture.key))
        XCTAssertNotEqual(named.connection(imported.id)?.credentialRevision, oldRevision)
        let route = try models.namedConfiguration(connectionID: imported.id, modelID: fixture.model)
        XCTAssertEqual(route.apiKey, fixture.key)
        XCTAssertNotEqual(route.contextCapacity?.source, .liveProven)

        let (reopened, _, sameID) = try await fixture.openNamed()
        XCTAssertEqual(sameID.id, imported.id)
        let afterRestart = try reopened.namedConfiguration(connectionID: sameID.id, modelID: fixture.model)
        XCTAssertEqual(afterRestart.apiKey, fixture.key)
        XCTAssertNotEqual(afterRestart.contextCapacity?.source, .liveProven)
        XCTAssertEqual(fixture.proofPreferences.read(), proofBytes)
        XCTAssertEqual(fixture.backend.read(account: fixture.bindingAccount), originalBinding)

        let rollback = fixture.makeStore()
        await rollback.load()
        XCTAssertEqual(try rollback.chatConfiguration(for: .litellm).contextCapacity?.source, .liveProven)
    }

    func testInvalidLegacyBindingLeavesTheNamedRouteUsableWithOrdinaryCapacity() async throws {
        let fixture = try await Fixture()
        fixture.backend.write(Data("{}".utf8), account: fixture.bindingAccount)

        let (models, _, imported) = try await fixture.openNamed()
        let configuration = try models.namedConfiguration(connectionID: imported.id, modelID: fixture.model)
        XCTAssertEqual(configuration.apiKey, fixture.key)
        XCTAssertEqual(configuration.provider.providerId, imported.id.uuidString.lowercased())
        XCTAssertNotEqual(configuration.contextCapacity?.source, .liveProven)
        let probeCalls = await fixture.probe.calls
        XCTAssertEqual(probeCalls, 1)
    }

    func testRetiredNamedProofStaysRetiredAcrossRestartWithoutChangingTheLegacyBinding() async throws {
        let fixture = try await Fixture(automatic: true)
        let (models, _, imported) = try await fixture.openNamed()
        let oldBinding = fixture.backend.read(account: fixture.bindingAccount)
        let approved = try models.namedConfiguration(connectionID: imported.id, modelID: fixture.model)
        let retired = try await models.invalidateContextProof(for: approved)
        XCTAssertTrue(retired)
        let (reopened, _, sameID) = try await fixture.openNamed()
        XCTAssertEqual(sameID.id, imported.id)
        XCTAssertNotEqual(try reopened.namedConfiguration(connectionID: sameID.id, modelID: fixture.model)
            .contextCapacity?.source, .liveProven)
        XCTAssertEqual(fixture.backend.read(account: fixture.bindingAccount), oldBinding)
    }

    func testWorkerPreparationCarriesSelectedNamedUUIDAndNeverFallsBack() async throws {
        let fixture = try await Fixture()
        let (models, named, imported) = try await fixture.openNamed()
        let implicit = try models.reserveLocalWorkerRunConfiguration()
        XCTAssertEqual(implicit.snapshot.configuration.provider.providerId, imported.id.uuidString.lowercased())
        XCTAssertEqual(implicit.snapshot.configuration.provider.baseUrl, fixture.endpoint)
        XCTAssertEqual(implicit.snapshot.configuration.apiKey, fixture.key)
        XCTAssertNotNil(implicit.snapshot.liveContextProof)
        models.releaseLocalWorkerRunConfiguration(implicit)
        XCTAssertFalse(try XCTUnwrap(implicit.snapshot.localWorkerAdmission).claim())

        let secondKey = "synthetic-independent-worker-key"
        let second = try await named.add(name: "Other worker", type: .openAICompatible,
            baseURL: fixture.endpoint, models: imported.models, keyUpdate: .replace(secondKey))
        let handle = NativeLocalWorkerModelRoute(connectionID: second, endpoint: fixture.endpoint)
        let explicit = try models.reserveLocalWorkerRunConfiguration(for: .litellm, namedRoute: handle,
                                                                     modelID: fixture.model)
        defer { models.releaseLocalWorkerRunConfiguration(explicit) }
        XCTAssertNil(explicit.snapshot.liveContextProof)

        let root = FileManager.default.temporaryDirectory.appendingPathComponent("FusionNamedWorker-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: root) }
        let selection = ProjectSelectionContext(requestID: UUID(), windowID: UUID(), profileID: LocalProfileID(),
            grantID: ProjectGrantID(UUID()), grantRevision: 1, rootIdentity: try ProjectFileIdentity(bytes: Data([1, 2, 3, 4])),
            displayName: "Fixture project", persistence: .sessionOnly)
        let taskStore = try NativeLocalWorkerTaskStore(rootURL: root)
        let task = try await taskStore.create(.init(brief: "Check the fixture note.", compactPlan: "Read the fixture note.",
            allowedPaths: ["README.md"], validationCommands: [], project: .init(selection: selection),
            worktree: .init(relativePath: ".", repositoryIdentity: "fixture-repository", rootIdentity: "fixture-worktree",
                            baseHEAD: String(repeating: "a", count: 40), branch: "codex/fixture-worker",
                            statusDigest: String(repeating: "b", count: 64)),
            scope: .init(toolNames: ["readFile"], approvalMode: "fullAccess")),
              modelID: fixture.model, modelRoute: handle, now: 1)
        let reopenedTasks = try await NativeLocalWorkerTaskStore(rootURL: root).tasks()
        XCTAssertEqual(reopenedTasks.first?.modelRoute, handle)
        let lease = try WorkerLease(task: task, selection: selection)
        let owner = NativeLocalWorkerRuntimeOwner(
            coordinator: NativeLocalWorkerRunCoordinator(store: taskStore, worktrees: lease),
            supervisor: NativeRuntimeProcessSupervisor(locator: StaticNativeRuntimeExecutableLocator(
                location: .init(executableURL: URL(fileURLWithPath: "/unused")))))

        let preparation = try await owner.prepare(taskID: task.id, revalidatedSelection: selection,
                                                  model: explicit.snapshot, liveProof: explicit.snapshot.liveContextProof)
        XCTAssertEqual(preparation.request.provider.providerId, second.uuidString.lowercased())
        XCTAssertEqual(preparation.request.provider.baseUrl, fixture.endpoint)
        XCTAssertEqual(preparation.request.provider.modelId, fixture.model)
        XCTAssertEqual(preparation.request.apiKey, secondKey)
        XCTAssertEqual(preparation.budget.evidence, .conservativeFallback)
        let stopped = await owner.cancelAndDrain(taskID: task.id)
        XCTAssertTrue(stopped)
        models.releaseLocalWorkerRunConfiguration(explicit)

        try await named.setEnabled(false, for: second)
        XCTAssertThrowsError(try models.reserveLocalWorkerRunConfiguration(for: .litellm, namedRoute: handle,
                                                                            modelID: fixture.model))
        try await named.setEnabled(true, for: second)
        let stale = NativeLocalWorkerModelRoute(connectionID: second, endpoint: fixture.otherEndpoint)
        XCTAssertThrowsError(try models.reserveLocalWorkerRunConfiguration(for: .litellm, namedRoute: stale,
                                                                            modelID: fixture.model))
        try await named.setEnabled(false, for: imported.id)
        XCTAssertThrowsError(try models.reserveLocalWorkerRunConfiguration())
    }
}

@MainActor
private final class Fixture {
    let endpoint = "http://127.0.0.1:31031/v1"
    let otherEndpoint = "http://127.0.0.1:31032/v1"
    let model = "example-legacy-qwen3.8:27b"
    let key = "synthetic-worker-context-key"
    let target = 131_072
    let backend = MemoryProofBackend()
    let preferences = EphemeralNativeContextProofPreferences()
    let proofPreferences = EphemeralNativeContextProofPreferences()
    let persistence = MemoryNamedDocument()
    let namedVault = KeychainNativeNamedModelCredentialVault(backend: MemoryProofBackend())
    let probe = FixtureContextProbe()
    private let catalog: FixtureCatalog
    private let vault: KeychainNativeModelCredentialVault
    private let bindings: KeychainNativeContextProofBindingVault
    private(set) var bindingAccount = ""

    init(automatic: Bool = false) async throws {
        catalog = .init(model: model, limit: target)
        vault = .init(backend: backend)
        bindings = .init(backend: backend)
        let legacy = makeStore()
        await legacy.load()
        if automatic {
            _ = try await legacy.discoveredModels(kind: .litellm, baseURL: endpoint, apiKeyUpdate: .replace(key))
        }
        try await legacy.save(kind: .litellm, baseURL: endpoint, modelID: model,
                              customContextLimit: automatic ? nil : target, advertisedContextLimit: automatic ? target : nil,
                              apiKeyUpdate: .replace(key))
        _ = try await legacy.measureQwenWorkerContext()
        let proofBytes = try XCTUnwrap(proofPreferences.read())
        let record = try XCTUnwrap(JSONDecoder().decode(NativeSavedContextProof.self, from: proofBytes).proof)
        bindingAccount = KeychainNativeContextProofBindingVault.accountPrefix + record.id.uuidString
    }

    func makeStore(named: NativeNamedModelConnectionStore? = nil) -> NativeModelConnectionStore {
        .init(preferences: preferences, vault: vault, catalog: catalog, contextProbe: probe,
              proofPreferences: proofPreferences, proofBindings: bindings,
              away: .init(namedStorage: named != nil, readGateway: { nil }, readTailscale: { false }),
              network: .init(gateway: { nil }, interfaces: { [:] }), named: named)
    }

    func openNamed() async throws -> (NativeModelConnectionStore, NativeNamedModelConnectionStore, NativeNamedModelConnection) {
        let migration = NativeNamedModelMigration(persistence: persistence, legacyVault: vault, newVault: namedVault)
        let saved = try await migration.migrate(.init(connections: preferences.read()))
        let imported = try XCTUnwrap(saved.records.first { $0.exactLegacyKind == .litellm })
        let named = NativeNamedModelConnectionStore(persistence: persistence, vault: namedVault)
        let models = makeStore(named: named)
        await models.load()
        return (models, named, imported)
    }
}

private struct FixtureCatalog: NativeModelCatalog {
    let model: String
    let limit: Int
    func models(kind: NativeLocalProviderKind, baseURL: String, apiKey: String?) async throws -> [String] { [model] }
    func discoveredModels(kind: NativeLocalProviderKind, baseURL: String, apiKey: String?) async throws -> [NativeDiscoveredModel] {
        [.init(id: model, contextLimit: limit)]
    }
}

private actor FixtureContextProbe: NativeModelContextProbing {
    private(set) var calls = 0
    func prove(_ snapshot: NativeModelRunConfigurationSnapshot) async throws -> NativeModelContextLiveProof {
        calls += 1
        return try .init(kind: snapshot.connection.kind, baseURL: snapshot.connection.baseURL,
                         modelID: snapshot.connection.modelID, serverObservedInputTokens: 122_880,
                         requestedOutputTokens: 8_192, preservedBoundaryMarkers: true)
    }
}

private final class MemoryProofBackend: NativeKeychainBackend, @unchecked Sendable {
    private let lock = NSLock()
    private var entries: [String: Data] = [:]
    func write(_ data: Data, account: String) { lock.withLock { entries[account] = data } }
    func read(account: String) -> Data? { lock.withLock { entries[account] } }
    func remove(account: String) { _ = lock.withLock { entries.removeValue(forKey: account) } }
}

private actor MemoryNamedDocument: NativeNamedModelPersisting {
    private var document: NativeNamedModelDocument?
    func load() -> NativeNamedModelDocument? { document }
    func replace(_ replacement: NativeNamedModelDocument, expecting prior: NativeNamedModelDocument?) -> Bool {
        guard document == prior else { return false }
        document = replacement
        return true
    }
}

private struct WorkerLease: NativeLocalWorkerWorktreeLease, NativeLocalWorkerWorktreeServing {
    let taskID: UUID
    let selection: ProjectSelectionContext
    let worktree: NativeLocalWorkerTaskStore.WorktreeSnapshot
    let projectRevalidation: NativeLocalWorkerTaskStore.ProjectSnapshot.Revalidation

    init(task: NativeLocalWorkerTaskStore.Task, selection: ProjectSelectionContext) throws {
        taskID = task.id
        self.selection = selection
        worktree = task.worktree
        projectRevalidation = try XCTUnwrap(task.project.exactRevalidation(taskID: task.id, selection))
    }

    func worktreeLease(task: NativeLocalWorkerTaskStore.Task, selection: ProjectSelectionContext) async throws
        -> any NativeLocalWorkerWorktreeLease { self }
    func claim() async throws {}
    func validate() async throws {}
    func workspaceBinding() async throws -> NativeWorkspaceRunBinding {
        let configuration = try NativeWorkspaceConfiguration(grantID: UUID().uuidString.lowercased(), tools: ["readFile"],
                                                              projectName: selection.displayName)
        return try .init(configuration: configuration) { _, _ in
            XCTFail("Preparing the fixture must not call a workspace tool")
            return .init(success: false, output: "Fixture tools are disabled.")
        }
    }
    func captureFinalGitEvidence() async -> NativeLocalWorkerGitEvidence.Outcome { .failed(.gitExecutionFailed) }
    func cancel() async {}
    func drain() async -> Bool { true }
}
