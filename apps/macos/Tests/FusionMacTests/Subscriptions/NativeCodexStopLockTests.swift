import Foundation
import XCTest
@testable import FusionMac

@MainActor
final class NativeCodexStopLockTests: XCTestCase {
    func testWorkspaceStopReacquiresRealPrivateLockWhileOldAccountAndLaunchRemainRetained() async throws {
        let root = try stateRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let factory = StopLockFactory(root: root)
        let store = NativeCodexSubscriptionStore(factory: { try factory.make() }, openBrowser: { _ in XCTFail("No login"); return false })
        store.reconnectSavedAccount()
        try await wait { store.isConnected }
        let original = try XCTUnwrap(factory.records.first)
        let run = try startRead(store)
        try await wait { original.child.entered }
        XCTAssertTrue(original.launch.lease.isHeld)
        assertBusy(root)
        await store.cancelChat(requestID: "stop-lock-read")
        _ = await run.result
        try await wait { store.isConnected && factory.records.count == 2 }
        XCTAssertFalse(original.launch.lease.isHeld, "Successful disconnect must close ownership before a fresh factory runs")
        XCTAssertTrue(original.child.revoked)
        XCTAssertTrue(factory.records[1].launch.lease.isHeld)
        XCTAssertFalse(factory.records[1].launch.lease === original.launch.lease)
        // An old producer or stream can retain the old account and launch after
        // Stop. Neither a fresh owner nor a direct workspace may reuse it.
        let stale = NativeCodexAccountClient(launch: original.launch, transportFactory: { XCTFail("Released lease launched a transport"); return StopLockTransport() })
        do { try await stale.prepare(); XCTFail("Released launch reused") }
        catch { XCTAssertEqual(error as? NativeCodexTransportError, .cancelled) }
        await store.disconnect()
    }

    func testIncompleteWorkspaceDrainRetainsPrivateLockAndForbidsAutomaticReplacement() async throws {
        let root = try stateRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let factory = StopLockFactory(root: root, workspaceStopped: false)
        let store = NativeCodexSubscriptionStore(factory: { try factory.make() }, openBrowser: { _ in false })
        store.reconnectSavedAccount()
        try await wait { store.isConnected }
        let original = try XCTUnwrap(factory.records.first)
        let run = try startRead(store)
        try await wait { original.child.entered }
        await store.cancelChat(requestID: "stop-lock-read")
        _ = await run.result
        XCTAssertTrue(store.cleanupIncomplete)
        XCTAssertEqual(factory.records.count, 1)
        XCTAssertTrue(original.launch.lease.isHeld)
        assertBusy(root)
        original.child.allowDrain()
        await store.disconnect()
        XCTAssertFalse(store.cleanupIncomplete)
        XCTAssertFalse(original.launch.lease.isHeld)
        store.reconnectSavedAccount()
        try await wait { store.isConnected && factory.records.count == 2 }
        await store.disconnect()
    }

    func testIncompleteAccountDrainRetainsLockUntilConcurrentSuccessfulDisconnectsSettle() async throws {
        let root = try stateRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let launch = try NativeCodexAccountLaunch.prepare(stateRoot: root)
        let transport = StopLockTransport(stopped: false)
        let owner = NativeCodexAccountClient(launch: launch, transportFactory: { transport })
        try await owner.prepare()
        let incomplete = await owner.disconnect()
        XCTAssertFalse(incomplete)
        XCTAssertTrue(launch.lease.isHeld)
        assertBusy(root)
        transport.allowDrain()
        async let one = owner.disconnect()
        async let two = owner.disconnect()
        let results = await (one, two)
        XCTAssertTrue(results.0 && results.1)
        XCTAssertFalse(launch.lease.isHeld)
        let fresh = try NativeCodexAccountLaunch.prepare(stateRoot: root)
        XCTAssertTrue(fresh.lease.isHeld)
        // Repeated completion must never close the newly acquired descriptor.
        let repeated = await owner.disconnect()
        XCTAssertTrue(repeated)
        assertBusy(root)
        fresh.lease.releaseAfterOwnedDrain()
    }

    func testAccountOwnedWorkspaceRejectsReleasedLaunchBeforeAnyPublication() async throws {
        let root = try stateRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let launch = try NativeCodexAccountLaunch.prepare(stateRoot: root)
        let owner = NativeCodexAccountClient(launch: launch, transportFactory: { StopLockTransport() })
        try await owner.prepare()
        let stopped = await owner.disconnect()
        XCTAssertTrue(stopped)
        let binding = try makeBinding(connection: UUID().uuidString)
        let client = try NativeCodexWorkspaceClient.accountOwned(binding: binding,
            onAccepted: { XCTFail("Released launch accepted") }, onDelta: { _ in XCTFail("Released launch published") })
        do {
            _ = try await client.runBorrowed(launch: launch, model: "fixture-wire-model", prompt: "Read fixture", remaining: .seconds(1))
            XCTFail("Released launch executed")
        } catch { XCTAssertEqual(error as? NativeCodexTransportError, .cancelled) }
        let drained = await client.cancelAndDrain()
        XCTAssertTrue(drained)
    }

    private func startRead(_ store: NativeCodexSubscriptionStore) throws -> Task<Void, Error> {
        let connection = try XCTUnwrap(store.chatAdmissionID)
        let request = try NativeRuntimeGenerateRequest(requestID: "stop-lock-read", prompt: "Read fixture", history: [],
            provider: .init(kind: .codex, providerId: "codex", modelId: "fixture-choice", baseUrl: ""),
            timeout: .seconds(30), subscriptionConnectionID: connection)
        let binding = try makeBinding(connection: connection)
        return Task {
            for try await _ in store.makeChatRuntime().events(for: request, toolHandler: nil, subscriptionBinding: binding) {}
        }
    }
    private func makeBinding(connection: String) throws -> NativeSubscriptionRunBinding {
        let configuration = try NativeWorkspaceConfiguration(grantID: UUID().uuidString.lowercased(), tools: ["readFile"])
        let workspace = try NativeWorkspaceRunBinding(configuration: configuration) { _, _ in
            XCTFail("Synthetic held operation must not reach a native host")
            return .init(success: false, output: "")
        }
        return NativeSubscriptionRunBinding(requestID: "stop-lock-read", subscriptionConnectionID: connection,
            workspace: workspace, isCurrent: { workspace.publicationFence.authorize(grantID: configuration.grantId) })
    }
    private func stateRoot() throws -> URL {
        guard ProcessInfo.processInfo.environment["FUSION_TEST_CODEX_INITIALIZE_ONLY"] == "1" else {
            throw XCTSkip("Opt-in real pinned-launch private lock, synthetic account transport")
        }
        return URL(fileURLWithPath: "/private/tmp/fusion-codex-stop-lock-" + UUID().uuidString)
    }
    private func assertBusy(_ root: URL, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertThrowsError(try NativeCodexAccountLaunch.prepare(stateRoot: root), file: file, line: line) {
            XCTAssertEqual($0 as? NativeCodexTransportError, .busy, file: file, line: line)
        }
    }
    private func wait(_ predicate: () async -> Bool) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while !(await predicate()) {
            guard ContinuousClock.now < deadline else { XCTFail("Lifecycle transition did not settle"); throw NativeRuntimeError.timedOut }
            try await Task.sleep(for: .milliseconds(2))
        }
    }
}

private final class StopLockFactory: @unchecked Sendable {
    struct Record: Sendable { let launch: NativeCodexAccountLaunch; let account: NativeCodexAccountClient; let child: StopLockWorkspace }
    private let lock = NSLock()
    private var retained: [Record] = []
    private let root: URL
    private let workspaceStopped: Bool
    var records: [Record] { lock.withLock { retained } }
    init(root: URL, workspaceStopped: Bool = true) { self.root = root; self.workspaceStopped = workspaceStopped }
    func make() throws -> NativeCodexAccountClient {
        let launch = try NativeCodexAccountLaunch.prepare(stateRoot: root)
        let child = StopLockWorkspace(stopped: workspaceStopped)
        let account = NativeCodexAccountClient(launch: launch, transportFactory: { StopLockTransport() },
            workspaceFactory: { _, accepted, _ in
                .init(child: child, run: { _, _, _, _, _ in
                    try accepted()
                    child.markEntered()
                    try await Task.sleep(for: .seconds(30))
                    throw NativeCodexTransportError.unexpectedResponse
                })
            })
        lock.withLock { retained.append(.init(launch: launch, account: account, child: child)) }
        return account
    }
}

private final class StopLockWorkspace: NativeCodexAccountWorkspaceOwning, @unchecked Sendable {
    private let lock = NSLock()
    private var started = false, cancelled = false
    private var stopped: Bool
    private var cleanup: NativeRuntimeCleanupState = .pending
    init(stopped: Bool) { self.stopped = stopped }
    var entered: Bool { lock.withLock { started } }
    var revoked: Bool { lock.withLock { cancelled } }
    func markEntered() { lock.withLock { started = true } }
    func allowDrain() { lock.withLock { stopped = true } }
    func cancelAdmission() { lock.withLock { cancelled = true } }
    func cancelAndDrain() async -> Bool {
        lock.withLock { cleanup = .pending }
        let result = lock.withLock { stopped }
        lock.withLock { cleanup = result ? .settled : .pending }
        return result
    }
    var cleanupState: NativeRuntimeCleanupState { lock.withLock { cleanup } }
    func cancelAndDrainState() async -> NativeRuntimeCleanupState {
        _ = await cancelAndDrain()
        return cleanupState
    }
    func finishAndDrainState() async -> NativeRuntimeCleanupState { await cancelAndDrainState() }
}

private final class StopLockTransport: NativeCodexAccountTransporting, @unchecked Sendable {
    private let lock = NSLock()
    private var stopped: Bool
    private var cleanup: NativeRuntimeCleanupState = .pending
    private let pair = AsyncStream<NativeCodexAccountEvent>.makeStream()
    init(stopped: Bool = true) { self.stopped = stopped }
    func allowDrain() { lock.withLock { stopped = true } }
    func prepare(launch: NativeCodexAccountLaunch) async throws {}
    func events() async -> AsyncStream<NativeCodexAccountEvent> { pair.stream }
    func request(_ request: NativeCodexProtocol.Request, timeout: Duration) async throws -> Data {
        switch request {
        case .accountRead: return Data(#"{"account":{"type":"chatgpt","planType":"pro"}}"#.utf8)
        case .models: return Data(#"{"data":[{"id":"fixture-choice","displayName":"Fixture","model":"fixture-wire-model"}]}"#.utf8)
        default: throw NativeCodexTransportError.invalidRequest
        }
    }
    func textEvents(model: String, reasoningEffort: String? = nil, transcript: String, timeout: Duration,
                    admission: NativeCodexAccountTextAdmission) async throws -> AsyncThrowingStream<NativeCodexTextEvent, Error> {
        throw NativeCodexTransportError.invalidRequest
    }
    func cancelAndDrain() async -> Bool {
        pair.continuation.finish()
        lock.withLock { cleanup = .pending }
        let result = lock.withLock { stopped }
        lock.withLock { cleanup = result ? .settled : .pending }
        return result
    }
    var cleanupState: NativeRuntimeCleanupState { lock.withLock { cleanup } }
    func cancelAndDrainState() async -> NativeRuntimeCleanupState {
        _ = await cancelAndDrain()
        return cleanupState
    }
}
