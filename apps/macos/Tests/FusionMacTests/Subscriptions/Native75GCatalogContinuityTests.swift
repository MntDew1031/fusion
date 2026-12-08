import Foundation
import XCTest
@testable import FusionMac

@MainActor final class Native75GCatalogContinuityTests: XCTestCase {
    func testSameAccountRefreshKeepsLastGoodProjectCatalog() async throws {
        let account = Catalog75GAccount(), project = Catalog75GProject()
        let store = NativeCodexSubscriptionStore(factory: { account }, openBrowser: { _ in false },
            projectCatalogLoader: { try await project.load() })
        addTeardownBlock { await account.release(); await store.disconnect() }
        store.reconnectSavedAccount()
        try await wait { store.hasLoadedModels && !store.loadingModels }
        let ticket = store.chatAdmissionID
        await account.holdNext()
        store.loadModels()
        try await wait { await account.held }
        XCTAssertEqual(store.projectModels?.map(\.id), ["fixture"])
        XCTAssertNil(store.projectModelProblem(for: "fixture"), "Refresh must keep the last admitted project catalog")
        XCTAssertEqual(store.chatAdmissionID, ticket)
        await account.release()
        try await wait { !store.loadingModels }
    }

    func testFailedProjectRefreshKeepsSameAccountLastGoodCatalog() async throws {
        let account = Catalog75GAccount(), project = Catalog75GProject()
        let store = NativeCodexSubscriptionStore(factory: { account }, openBrowser: { _ in false },
            projectCatalogLoader: { try await project.load() })
        addTeardownBlock { await account.release(); await store.disconnect() }
        store.reconnectSavedAccount()
        try await wait { store.hasLoadedModels && !store.loadingModels }
        await project.fail()
        store.loadModels()
        try await wait { !store.loadingModels }
        XCTAssertEqual(store.projectModels?.map(\.id), ["fixture"])
        XCTAssertNil(store.projectModelProblem(for: "fixture"))
        XCTAssertNotNil(store.projectModelStatus, "The failed refresh remains visible")
    }

    func testAccountChangeDiscardsOldRefreshFailureAndRequiresFreshCatalog() async throws {
        let account = Catalog75GAccount(), project = Catalog75GProject()
        let store = NativeCodexSubscriptionStore(factory: { account }, openBrowser: { _ in false },
            projectCatalogLoader: { try await project.load() })
        addTeardownBlock { await account.release(); await store.disconnect() }
        store.reconnectSavedAccount()
        try await wait { store.hasLoadedModels && !store.loadingModels }
        let ticket = store.chatAdmissionID
        await account.holdNext(fail: true)
        store.loadModels()
        try await wait { await account.held }
        await account.changeAccount()
        try await wait { store.state == .verifyingAccount }
        XCTAssertNil(store.chatAdmissionID)
        XCTAssertTrue(store.models.isEmpty)
        XCTAssertNil(store.projectModels)
        await project.fail()
        await account.release()
        try await wait { !store.loadingModels && (store.isConnected || store.canConnect) }
        XCTAssertTrue(store.isConnected, "The obsolete account refresh cannot retire the newly verified account")
        XCTAssertNotEqual(store.chatAdmissionID, ticket)
        XCTAssertNil(store.projectModels, "New identity must not inherit the prior identity's project catalog")
        XCTAssertNotNil(store.projectModelProblem(for: "fixture"))
    }

    func testStalePreparedHandleDoesNotWaitForSuccessorCatalog() async throws {
        let account = Catalog75GAccount()
        let store = NativeCodexSubscriptionStore(factory: { account }, openBrowser: { _ in false })
        addTeardownBlock { await account.release(); await store.disconnect() }
        store.reconnectSavedAccount()
        try await wait { store.hasLoadedModels && !store.loadingModels }
        let oldTicket = try XCTUnwrap(store.chatAdmissionID)
        let request = try NativeRuntimeGenerateRequest(prompt: "Stale synthetic handle",
            provider: .init(kind: .codex, providerId: "codex", modelId: "fixture", baseUrl: ""),
            subscriptionConnectionID: oldTicket)
        let run = try store.makeChatRuntime().prepareRun(for: request, toolHandler: nil,
            subscriptionBinding: nil, workspaceBinding: nil)
        await account.holdNext()
        await account.changeAccount()
        try await wait { await account.held }
        XCTAssertNotEqual(store.chatAdmissionID, oldTicket)
        var returned = false
        let consumer = Task {
            defer { returned = true }
            do { for try await _ in run.events() {}; XCTFail("Stale handle dispatched") }
            catch { XCTAssertEqual(error as? NativeRuntimeError, .cancelled) }
        }
        try await wait { returned }
        await consumer.value
        XCTAssertTrue(store.loadingModels, "Stale handle must not join successor discovery")
        let runs = await account.textRuns
        XCTAssertEqual(runs, 0)
        try await wait { await run.cleanup(.finish) == .settled }
        XCTAssertTrue(run.acknowledgeCleanup())
        await account.release()
    }

    func testPreparedSendJoinsExistingRefreshBeforeNativeAdmission() async throws {
        try await checkPreparedSendDuringRefresh(cancel: false)
    }

    func testStoppingRefreshWaiterSettlesWithoutCancellingCatalog() async throws {
        try await checkPreparedSendDuringRefresh(cancel: true)
    }

    private func checkPreparedSendDuringRefresh(cancel: Bool) async throws {
        let account = Catalog75GAccount()
        let store = NativeCodexSubscriptionStore(factory: { account }, openBrowser: { _ in false })
        addTeardownBlock { await account.release(); await store.disconnect() }
        store.reconnectSavedAccount()
        try await wait { store.hasLoadedModels && !store.loadingModels }
        await account.holdNext()
        store.loadModels()
        try await wait { await account.held }
        let request = try NativeRuntimeGenerateRequest(prompt: "Synthetic refresh waiter",
            provider: .init(kind: .codex, providerId: "codex", modelId: "fixture", baseUrl: ""),
            subscriptionConnectionID: XCTUnwrap(store.chatAdmissionID))
        let run = try store.makeChatRuntime().prepareRun(for: request, toolHandler: nil,
            subscriptionBinding: nil, workspaceBinding: nil)
        let consumer = Task { () -> Result<[NativeRuntimeEvent], Error> in
            do { var events: [NativeRuntimeEvent] = []; for try await event in run.events() { events.append(event) }; return .success(events) }
            catch { return .failure(error) }
        }
        try await Task.sleep(for: .milliseconds(25))
        if cancel {
            run.requestCancellation()
            try await wait { await run.cleanup(.cancel) == .settled }
            XCTAssertTrue(store.loadingModels, "Stop must not wait for or cancel shared catalog discovery")
            let held = await account.held
            XCTAssertTrue(held)
        }
        await account.release()
        let result = await consumer.value
        switch result {
        case .success(let events):
            XCTAssertFalse(cancel)
            XCTAssertTrue(events.contains { if case .completed = $0 { return true }; return false })
        case .failure(let error):
            XCTAssertTrue(cancel, "Usable refresh rejected Send: \(error)")
        }
        try await wait { await run.cleanup(cancel ? .cancel : .finish) == .settled }
        XCTAssertTrue(run.acknowledgeCleanup())
        let runs = await account.textRuns
        XCTAssertEqual(runs, cancel ? 0 : 1)
    }

    private func wait(_ predicate: () async -> Bool) async throws {
        for _ in 0..<1_000 { if await predicate() { return }; try await Task.sleep(for: .milliseconds(5)) }
        throw NativeCodexTransportError.timedOut
    }
}

private actor Catalog75GProject {
    private var fails = false
    func fail() { fails = true }
    func load() throws -> [NativeCodexModel] {
        if fails { throw NativeCodexTransportError.unexpectedResponse }
        return [.init(id: "fixture", displayName: "Fixture", model: "fixture")]
    }
}

private actor Catalog75GAccount: NativeCodexAccountConnecting {
    private let pair = AsyncStream<NativeCodexAccountEvent>.makeStream()
    private var hold = false, fail = false
    private(set) var held = false
    private(set) var textRuns = 0
    private var continuation: CheckedContinuation<Void, Never>?
    func holdNext(fail: Bool = false) { hold = true; self.fail = fail }
    func release() { hold = false; held = false; continuation?.resume(); continuation = nil }
    func changeAccount() { pair.continuation.yield(.accountChanged) }
    func prepare() async throws {}
    func events() async -> AsyncStream<NativeCodexAccountEvent> { pair.stream }
    func readAccount() async throws -> NativeCodexAccountSummary? { .init(plan: "plus") }
    func login() async throws -> NativeCodexLoginChallenge { throw NativeCodexTransportError.invalidRequest }
    func cancelLogin(id: String) async {}
    func models() async throws -> [NativeCodexModel] {
        let shouldFail = fail; fail = false
        if hold { held = true; await withCheckedContinuation { continuation = $0 } }
        if shouldFail { throw NativeChatGPTAccountUnavailableError(diagnosticCategory: .authorizationRejected) }
        return [.init(id: "fixture", displayName: "Fixture", model: "fixture")]
    }
    func preparedTextEvents(model: String, reasoningEffort: String?, transcript: String, timeout: Duration,
                            admission: NativeCodexPreparedNativeAdmission) async throws -> NativeCodexPreparedAccountRun {
        try admission.check()
        guard !held else { throw NativeRuntimeError.busy }
        textRuns += 1
        return .init(events: AsyncThrowingStream { continuation in
            continuation.yield(.accepted); continuation.yield(.completed("Synthetic reply")); continuation.finish()
        }, waitForSettlement: { .settled })
    }
    func disconnect() async -> Bool { await disconnectState() == .settled }
    func disconnectState() async -> NativeRuntimeCleanupState { release(); pair.continuation.finish(); return .settled }
    var cleanupState: NativeRuntimeCleanupState { get async { .settled } }
    func observeDisconnectCleanup() async -> NativeRuntimeCleanupState { .settled }
}
