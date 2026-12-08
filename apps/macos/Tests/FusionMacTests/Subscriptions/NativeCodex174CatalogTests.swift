import Darwin
import Foundation
import XCTest
@testable import FusionMac

@MainActor final class NativeCodex174CatalogTests: XCTestCase {
    func testActualOffline174CatalogPreservesIdentityDefaultAndCapabilities() throws {
        let models = try NativeCodexModel.parse(NativeCodex174CatalogFixture.data)
        XCTAssertEqual(models.count, 14)
        XCTAssertEqual(models.filter { !$0.isHidden }.count, 11)
        XCTAssertEqual(models.filter(\.isDefault).map(\.id), ["gpt-6.2-sol"])
        XCTAssertTrue(models.contains { $0.id == "gpt-6-luna" && $0.model == "gpt-6-luna" })
        XCTAssertEqual(models.first?.reasoningEfforts?.map(\.effort), ["low", "medium", "high", "xhigh", "max", "ultra"])
    }

    func testConnectedAccountCatalogAdmitsOnlyItsExactProjectDefault() async throws {
        let project = try NativeCodexModel.parse(NativeCodex174CatalogFixture.data).filter { !$0.isHidden }
        // The account API supplies identity/capabilities but no isDefault field.
        let account = project.map { NativeCodexModel(id: $0.id, displayName: $0.displayName,
            reasoningEfforts: $0.reasoningEfforts, defaultReasoningEffort: $0.defaultReasoningEffort) }
        let fake = FakeAccountClient(existing: true)
        await fake.setModels(account)
        let store = NativeCodexSubscriptionStore(factory: { fake }, openBrowser: { _ in XCTFail(); return false },
            usesChatGPTAccount: true, projectCatalogLoader: { project })
        store.reconnectSavedAccount()
        try await settle { store.hasLoadedModels && !store.loadingModels }
        XCTAssertTrue(store.isConnected)
        XCTAssertEqual(store.models.map(\.id), account.map(\.id))
        XCTAssertEqual(store.models.filter(\.isDefault).map(\.id), ["gpt-6.2-sol"],
            "The current-default action needs the real project default admitted by the connected account")
        XCTAssertNil(store.projectModelProblem(for: "gpt-6-luna"))
        await store.disconnect()
    }

    func testProjectDefaultCannotAddAccountModelOrChangeItsWireIdentity() async throws {
        let project = try NativeCodexModel.parse(NativeCodex174CatalogFixture.data)
        let fake = FakeAccountClient(existing: true)
        await fake.setModels([.init(id: "gpt-6.2-sol", displayName: "Different identity", model: "other-wire-model"),
                              .init(id: "account-only", displayName: "Account only")])
        let store = NativeCodexSubscriptionStore(factory: { fake }, openBrowser: { _ in XCTFail(); return false },
            usesChatGPTAccount: true, projectCatalogLoader: { project })
        store.reconnectSavedAccount()
        try await settle { store.hasLoadedModels && !store.loadingModels }
        XCTAssertTrue(store.models.filter(\.isDefault).isEmpty)
        XCTAssertEqual(store.models.map(\.model), ["other-wire-model", "account-only"])
        XCTAssertNotNil(store.projectModelProblem(for: "gpt-6.2-sol"))
        await store.disconnect()
    }

    func testConnectedCatalogRemainsPendingUntilProjectOwnerCommitsThenReportsRealFailure() async throws {
        for fails in [false, true] {
            let project = try NativeCodexModel.parse(NativeCodex174CatalogFixture.data).filter { !$0.isHidden }
            let gate = NativeCodex174ProjectCatalogGate(models: project, fails: fails)
            let fake = FakeAccountClient(existing: true)
            await fake.setModels(project)
            let store = NativeCodexSubscriptionStore(factory: { fake }, openBrowser: { _ in XCTFail(); return false },
                usesChatGPTAccount: true, projectCatalogLoader: { try await gate.load() })
            addTeardownBlock { await gate.release(); await store.disconnect() }
            store.reconnectSavedAccount()
            try await settle { store.isConnected && store.loadingProjectModels }
            XCTAssertEqual(store.projectModelProblem(for: "gpt-6-luna"), "Checking Codex project models…")
            XCTAssertFalse(store.hasLoadedModels, "The account response cannot publish before the project task joins")
            XCTAssertNil(store.projectModels)
            XCTAssertNil(store.projectModelStatus)
            await gate.release()
            try await settle { !store.loadingModels && store.hasLoadedModels }
            XCTAssertTrue(store.isConnected)
            if fails {
                XCTAssertEqual(store.projectModelStatus, NativeCodexProjectCatalog.unavailableMessage)
                XCTAssertEqual(store.projectModelProblem(for: "gpt-6-luna"), NativeCodexProjectCatalog.unavailableMessage)
            } else {
                XCTAssertNil(store.projectModelStatus)
                XCTAssertNil(store.projectModelProblem(for: "gpt-6-luna"))
                XCTAssertEqual(store.projectModels?.map(\.id), project.map(\.id))
            }
            await store.disconnect()
        }
    }

    private func settle(_ predicate: () -> Bool) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while !predicate() {
            guard ContinuousClock.now < deadline else { throw NativeCodexTransportError.timedOut }
            try await Task.sleep(for: .milliseconds(1))
        }
    }
}

final class NativeCodex174OfflineLaunchTests: XCTestCase {
    func testProductionOfflineCatalogStagesWhenExplicitlyEnabled() async throws {
        guard getenv("FUSION_TEST_CODEX_174_OFFLINE_CATALOG") != nil else {
            throw XCTSkip("Explicit offline public-package catalog diagnostic only")
        }
        let root = URL(fileURLWithPath: "/private/tmp/fusion-74x-production-catalog-" + UUID().uuidString)
        let client = NativeCodexAppServerClient()
        var launch: NativeCodexAccountLaunch?
        var stage = "prepare"
        do {
            launch = try NativeCodexAccountLaunch.prepareProjectCatalog(stateRoot: root)
            let prepared = try XCTUnwrap(launch)
            stage = "recheck"; try prepared.recheckExecutable()
            stage = "spawn"
            try await client.start(executable: URL(fileURLWithPath: "/usr/bin/sandbox-exec"),
                arguments: prepared.arguments, directory: prepared.directory, version: prepared.version,
                environment: prepared.environment, lifetime: prepared.lease, vendorProgram: prepared.program)
            stage = "initialize"; _ = try await client.request(.initialize)
            stage = "model-list"
            let models = try await NativeCodexModel.loadCatalog { cursor in try await client.request(.models(cursor: cursor)) }
            XCTAssertTrue(models.contains { $0.id == "gpt-6.2-sol" && $0.isDefault })
            print("FUSION_74X_OFFLINE_CATALOG model-list passed; visible=\(models.filter { !$0.isHidden }.count)")
        } catch {
            let category: String
            if let value = error as? NativeCodexTransportError { category = String(describing: value) }
            else if let value = error as? NativeCodexAccountLaunchError { category = String(describing: value) }
            else if error is NativeVendorPrograms.CandidateRejection { category = "package-rejected" }
            else { category = "closed-unknown" }
            XCTFail("FUSION_74X_OFFLINE_CATALOG stage=\(stage) category=\(category)")
        }
        await client.cancel()
        let stopped = await client.isStopped
        XCTAssertTrue(stopped)
        let settled = launch?.lease.releaseAfterOwnedDrain() ?? .settled
        XCTAssertEqual(settled, .settled)
        if stopped && settled == .settled && FileManager.default.fileExists(atPath: root.path) {
            try FileManager.default.trashItem(at: root, resultingItemURL: nil)
        }
    }
}

private actor NativeCodex174ProjectCatalogGate {
    let models: [NativeCodexModel]
    let fails: Bool
    private var released = false
    private var continuation: CheckedContinuation<Void, Never>?
    init(models: [NativeCodexModel], fails: Bool) { self.models = models; self.fails = fails }
    func load() async throws -> [NativeCodexModel] {
        if !released { await withCheckedContinuation { continuation = $0 } }
        if fails { throw NativeCodexTransportError.timedOut }
        return models
    }
    func release() { released = true; continuation?.resume(); continuation = nil }
}
