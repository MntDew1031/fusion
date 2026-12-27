import AppKit
import Foundation
import FusionCore
import XCTest
@testable import FusionMac

/// 72Z rows 1/2/4: real native stores, synthetic transport/lifecycle inputs.
/// These are source-level seam tests, not evidence of actual OS sleep or network loss.
@MainActor
final class NativeRecoveryMatrixSessionTests: XCTestCase {
    func testLocalStreamSurvivesSleepWakeWithoutRedispatch() async throws {
        try await checkSurvivingStream(kind: .ollama)
    }

    func testAPIStreamSurvivesSleepWakeWithoutRedispatch() async throws {
        try await checkSurvivingStream(kind: .openai)
    }

    private func checkSurvivingStream(kind: NativeLocalProviderKind) async throws {
        let f = try await SessionMatrixFixture(kind: kind)
        f.pane.draft = "Synthetic sleep/wake prompt"
        XCTAssertTrue(f.pane.send())
        try await settle("initial stream dispatch", fixture: f) { await f.runtime.requests.count == 1 }
        let recordedRequests = await f.runtime.requests
        let request = try XCTUnwrap(recordedRequests.first)
        await f.runtime.emit(.delta("Before sleep"), id: request.requestID)
        try await settle("pre-sleep prefix", fixture: f) { f.pane.streamingResponse == "Before sleep" }
        f.workspace.post(name: NSWorkspace.willSleepNotification, object: nil)
        f.workspace.post(name: NSWorkspace.didWakeNotification, object: nil)
        f.application.post(name: NSApplication.didBecomeActiveNotification, object: nil)
        f.lifecycle.networkPathChanged(isSatisfied: true)
        await f.runtime.emit(.delta(" after wake"), id: request.requestID)
        try await settle("post-wake prefix", fixture: f) { f.pane.streamingResponse == "Before sleep after wake" }
        await f.runtime.complete("Before sleep after wake", id: request.requestID)
        await f.pane.drain().value
        try await settle("surviving stream cleanup", fixture: f) { await f.library.drain(threadID: f.threadID) }
        let saved = try XCTUnwrap(f.library.thread(id: f.threadID))
        XCTAssertEqual(saved.messages.map(\.content), ["Synthetic sleep/wake prompt", "Before sleep after wake"])
        XCTAssertEqual(saved.executions.map(\.executionID), [request.requestID])
        XCTAssertEqual(saved.executions.map(\.status), [.complete])
        let requests = await f.runtime.requests
        XCTAssertEqual(requests.count, 1)
        XCTAssertEqual(requests.first?.provider.kind, kind)
        XCTAssertNil(f.pane.errorMessage)
        await f.pane.retire().value
    }

    func testNetworkDropKeepsPartialAndRestoreAllowsOnlyOneExplicitRetry() async throws {
        let f = try await SessionMatrixFixture(kind: .openai)
        f.pane.draft = "Synthetic network prompt"
        XCTAssertTrue(f.pane.send())
        try await settle("network stream dispatch", fixture: f) { await f.runtime.requests.count == 1 }
        let recordedRequests = await f.runtime.requests
        let originalRequest = try XCTUnwrap(recordedRequests.first)
        let prefix = "Retained e\u{301} 🌎 prefix"
        await f.runtime.emit(.delta(prefix), id: originalRequest.requestID)
        try await settle("pre-drop prefix", fixture: f) { f.pane.streamingResponse == prefix }
        f.lifecycle.networkPathChanged(isSatisfied: false)
        await f.runtime.fail(URLError(.networkConnectionLost), id: originalRequest.requestID)
        await f.pane.drain().value
        try await settle("failed stream cleanup", fixture: f) { await f.library.drain(threadID: f.threadID) }
        let failed = try XCTUnwrap(f.library.thread(id: f.threadID))
        XCTAssertEqual(failed.executions.map(\.status), [.error])
        XCTAssertEqual(failed.messages.map(\.content), ["Synthetic network prompt"])
        XCTAssertEqual(failed.responseStates.last?.content, prefix)
        XCTAssertEqual(f.pane.state, .failed)
        XCTAssertNotNil(f.pane.errorMessage)
        for _ in 0..<3 {
            f.lifecycle.networkPathChanged(isSatisfied: true)
            f.workspace.post(name: NSWorkspace.didWakeNotification, object: nil)
        }
        await Task.yield()
        XCTAssertEqual(f.library.thread(id: f.threadID), failed)
        let beforeRetry = await f.runtime.requests.count
        XCTAssertEqual(beforeRetry, 1, "Network restoration cannot silently repeat the prompt")
        try await settle("retry admission", fixture: f) { f.pane.canRetryLastResponse }
        f.pane.requestRetry()
        f.pane.requestRetry()
        try await settle("explicit retry dispatch", fixture: f) { await f.runtime.requests.count == 2 }
        let requests = await f.runtime.requests
        let retry = try XCTUnwrap(requests.last)
        XCTAssertNotEqual(retry.requestID, originalRequest.requestID)
        XCTAssertEqual(retry.prompt, originalRequest.prompt)
        XCTAssertEqual(f.library.threads.count, 1)
        XCTAssertEqual(f.pane.selectedThreadID, f.threadID)
        await f.runtime.complete("Single retry answer", id: retry.requestID)
        await f.pane.drain().value
        let retryThreadID = try XCTUnwrap(f.pane.selectedThreadID)
        try await settle("retry cleanup", fixture: f) { await f.library.drain(threadID: retryThreadID) }
        let recovered = try XCTUnwrap(f.library.thread(id: f.threadID))
        XCTAssertEqual(recovered.executions.first, failed.executions.first, "Retry preserves the failed original")
        XCTAssertEqual(recovered.messages.map(\.content),
                       ["Synthetic network prompt", "Synthetic network prompt", "Single retry answer"])
        XCTAssertEqual(f.pane.messages.map(\.content), ["Synthetic network prompt", "Single retry answer"])
        let finalCount = await f.runtime.requests.count
        XCTAssertEqual(finalCount, 2)
        let disk = try await NativeChatFolderStore(rootURL: f.root, ownerID: f.library.ownerID).snapshot(threadID: f.threadID)
        XCTAssertEqual(disk.page.records.flatMap(\.responseStates).last?.content, prefix)
        await f.pane.retire().value
    }

    func testWakeRefreshIsSingleFlightThenDenialSignsOutAndKeepsLocalChat() async throws {
        let f = try await SessionMatrixFixture(kind: .ollama)
        try await f.restoreAccount()
        XCTAssertNotNil(f.connection.connected)
        let baseline = await f.auth.refreshCalls
        let initialSession = try XCTUnwrap(f.connection.connected)
        f.pane.draft = "Local chat survives hosted sign-out"
        XCTAssertTrue(f.pane.send())
        try await settle("local chat dispatch", fixture: f) { await f.runtime.requests.count == 1 }
        let recordedRequests = await f.runtime.requests
        let request = try XCTUnwrap(recordedRequests.first)
        await f.runtime.complete("Local saved answer", id: request.requestID)
        await f.pane.drain().value
        try await settle("local chat cleanup", fixture: f) { await f.library.drain(threadID: f.threadID) }
        let localBefore = try XCTUnwrap(f.library.thread(id: f.threadID))
        let entered = expectation(description: "Wake refresh entered")
        await f.auth.holdNextRefresh(entered)
        f.clock.advance(960)
        f.workspace.post(name: NSWorkspace.didWakeNotification, object: nil)
        await fulfillment(of: [entered], timeout: 3)
        for _ in 0..<3 {
            f.workspace.post(name: NSWorkspace.didWakeNotification, object: nil)
            f.application.post(name: NSApplication.didBecomeActiveNotification, object: nil)
            f.lifecycle.networkPathChanged(isSatisfied: true)
        }
        await Task.yield()
        let inFlight = await f.auth.refreshCalls
        XCTAssertEqual(inFlight, baseline + 1)
        XCTAssertEqual(f.connection.connected, initialSession)
        XCTAssertEqual(f.connection.phase, .refreshing)
        await f.auth.releaseRefresh(denied: false)
        await f.connection.waitForCurrentOperation()
        XCTAssertNotNil(f.connection.connected)
        XCTAssertGreaterThan(try XCTUnwrap(f.connection.connected?.expiresAt), initialSession.expiresAt)
        let denied = expectation(description: "Second wake refresh entered")
        await f.auth.holdNextRefresh(denied)
        f.clock.advance(960)
        f.workspace.post(name: NSWorkspace.didWakeNotification, object: nil)
        await fulfillment(of: [denied], timeout: 3)
        await f.auth.releaseRefresh(denied: true)
        await f.connection.waitForCurrentOperation()
        XCTAssertNil(f.connection.connected)
        XCTAssertEqual(f.connection.notice, "Signed out on this Mac. Sign in again")
        let credentials = try await f.vault.loadCredentials(for: initialSession.credentialKey)
        XCTAssertNil(credentials)
        XCTAssertEqual(f.library.thread(id: f.threadID), localBefore)
        XCTAssertEqual(f.pane.messages.map(\.content), localBefore.messages.map(\.content))
        let disk = try await NativeChatFolderStore(rootURL: f.root, ownerID: f.library.ownerID).snapshot(threadID: f.threadID)
        XCTAssertEqual(disk.page.records.reversed().flatMap(\.messages), localBefore.messages)
        f.pane.draft = "Local remains usable"
        XCTAssertTrue(f.pane.canSend)
        await f.pane.retire().value
    }

    private func settle(_ stage: String, fixture: SessionMatrixFixture,
                        _ predicate: @MainActor () async -> Bool) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while !(await predicate()) {
            guard ContinuousClock.now < deadline else {
                let count = await fixture.runtime.requests.count
                throw SessionMatrixTimeout(stage: stage, requestCount: count,
                    paneFailed: fixture.pane.state == .failed, showsError: fixture.pane.errorMessage != nil)
            }
            try await Task.sleep(for: .milliseconds(5))
        }
    }
}

@MainActor
private final class SessionMatrixFixture {
    let root = URL(fileURLWithPath: "/private/tmp/fusion-72z-session-\(UUID())", isDirectory: true)
    let library: NativeChatLibraryService
    let pane: NativeChatPaneStore
    let threadID: UUID
    let runtime = SessionMatrixRuntime()
    let clock = SessionMatrixClock()
    let vault = SessionMatrixVault()
    let metadata = SessionMatrixMetadata()
    let auth: SessionMatrixAuth
    let connection: NativeConnectionStore
    let lifecycle: NativeSessionRenewalLifecycle
    let application = NotificationCenter(), workspace = NotificationCenter()

    init(kind: NativeLocalProviderKind) async throws {
        let session = try NativeSession(issuer: NativeIssuer("https://matrix.example.test"), sessionId: UUID(),
            account: NativeAccount(ownerId: "synthetic-72z", displayName: "Synthetic Matrix", email: "matrix@example.test"),
            expiresAt: clock.now().addingTimeInterval(900), capabilities: NativeCapability.allCases)
        auth = try SessionMatrixAuth(session: session, clock: clock)
        let clock = self.clock
        connection = NativeConnectionStore(client: auth, handshakeClient: SessionMatrixHandshake(),
            vault: vault, metadata: metadata, diagnosticLog: { _ in }, now: { clock.now() },
            sleep: { _ in try await Task.sleep(for: .seconds(86_400)) })
        lifecycle = NativeSessionRenewalLifecycle(connection: connection,
            applicationNotifications: application, workspaceNotifications: workspace, monitorNetwork: false)
        let owner = LocalProfileID()
        library = NativeChatLibraryService(ownerID: owner, profile: ChatCleanupTestProfile(owner),
            storage: NativeChatFolderThreadStorage(rootURL: root, owner: owner))
        await library.load()
        threadID = try await library.createThread().id
        let provider = NativeLocalModelProvider(kind: kind, providerId: "matrix-\(kind.rawValue)",
            modelId: "synthetic-only", baseUrl: kind.publicAPIEndpoint ?? "http://127.0.0.1:11434")
        // Validate routing metadata before asynchronous pane preparation. The injected
        // runtime consumes requests in memory and never contacts these endpoints.
        _ = try NativeRuntimeGenerateRequest(prompt: "Synthetic fixture preflight", provider: provider)
        pane = NativeChatPaneStore(paneID: UUID(), runtime: runtime, provider: provider, library: library)
        pane.select(threadID: threadID)
        // Synthetic fixture folders are deliberately retained; no user data is opened or removed.
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        pane.draft = "Fixture"
        while !pane.canSend {
            guard ContinuousClock.now < deadline else {
                throw SessionMatrixTimeout(stage: "fixture pane readiness", requestCount: 0,
                    paneFailed: pane.state == .failed, showsError: pane.errorMessage != nil)
            }
            try await Task.sleep(for: .milliseconds(5))
        }
    }
    func restoreAccount() async throws {
        let grant = await auth.grant
        await metadata.upsert(NativeStoredAccount(session: grant.session))
        try await vault.saveCredentials(grant.credentials, for: grant.session.credentialKey)
        connection.loadAccounts()
        await connection.waitForCurrentOperation()
    }
}

private actor SessionMatrixRuntime: LegacyPreparedTestRuntime {
    private(set) var requests: [NativeRuntimeGenerateRequest] = []
    private var streams: [String: AsyncThrowingStream<NativeRuntimeEvent, Error>.Continuation] = [:]
    nonisolated func events(for request: NativeRuntimeGenerateRequest) -> AsyncThrowingStream<NativeRuntimeEvent, Error> {
        AsyncThrowingStream { continuation in Task { await self.register(request, continuation) } }
    }
    private func register(_ request: NativeRuntimeGenerateRequest, _ continuation: AsyncThrowingStream<NativeRuntimeEvent, Error>.Continuation) {
        requests.append(request); streams[request.requestID] = continuation
        continuation.yield(.accepted)
    }
    func emit(_ event: NativeRuntimeEvent, id: String) { streams[id]?.yield(event) }
    func complete(_ text: String, id: String) {
        streams[id]?.yield(.completed(text: text, finishReason: "stop", usage: nil))
        streams.removeValue(forKey: id)?.finish()
    }
    func fail(_ error: any Error, id: String) { streams.removeValue(forKey: id)?.finish(throwing: error) }
    func cancel(requestID: String) { streams.removeValue(forKey: requestID)?.finish(throwing: NativeRuntimeError.cancelled) }
}

private final class SessionMatrixClock: @unchecked Sendable {
    private let lock = NSLock()
    private var value = Date(timeIntervalSince1970: 1_800_000_000)
    func now() -> Date { lock.lock(); defer { lock.unlock() }; return value }
    func advance(_ seconds: TimeInterval) { lock.lock(); defer { lock.unlock() }; value += seconds }
}

private actor SessionMatrixAuth: NativeAuthClient {
    private(set) var grant: NativeSessionGrant
    let clock: SessionMatrixClock
    private(set) var refreshCalls = 0
    private var entered: XCTestExpectation?
    private var pending: CheckedContinuation<Bool, Never>?
    init(session: NativeSession, clock: SessionMatrixClock) throws {
        self.clock = clock
        grant = NativeSessionGrant(session: session,
            accessToken: try NativeAccessToken("fna1_" + String(repeating: "a", count: 43)),
            refreshCredential: try NativeRefreshCredential("fnr1_" + String(repeating: "r", count: 43), expiresAt: clock.now().addingTimeInterval(1800)))
    }
    func capabilities(issuer: NativeIssuer) -> NativeCapabilityDescriptor {
        NativeCapabilityDescriptor(issuer: issuer, capabilities: NativeCapability.allCases, refreshSupported: true)
    }
    func start(_ attempt: NativeAuthAttempt) throws -> NativeAuthStart { throw NativeIdentityError.invalidCallback }
    func exchange(start: NativeAuthStart, code: String, attempt: NativeAuthAttempt) -> NativeSessionGrant { grant }
    func session(issuer: NativeIssuer, accessToken: NativeAccessToken) -> NativeSession { grant.session }
    func cancel(start: NativeAuthStart, attempt: NativeAuthAttempt) {}
    func revoke(issuer: NativeIssuer, accessToken: NativeAccessToken) {}
    func holdNextRefresh(_ expectation: XCTestExpectation) { entered = expectation }
    func releaseRefresh(denied: Bool) { let value = pending; pending = nil; value?.resume(returning: denied) }
    func refresh(session: NativeSession, credential: NativeRefreshCredential) async throws -> NativeSessionGrant {
        refreshCalls += 1
        if let entered {
            self.entered = nil
            let denied = await withCheckedContinuation { pending = $0; entered.fulfill() }
            if denied { throw NativeIdentityError.signedOut }
        }
        let renewed = try NativeSession(issuer: session.issuer, sessionId: session.sessionId, account: session.account,
            expiresAt: clock.now().addingTimeInterval(900), capabilities: session.capabilities)
        grant = NativeSessionGrant(session: renewed,
            accessToken: try NativeAccessToken("fna1_" + String(repeating: "b", count: 43)),
            refreshCredential: try NativeRefreshCredential("fnr1_" + String(repeating: "s", count: 43), expiresAt: clock.now().addingTimeInterval(1800)))
        return grant
    }
}

private actor SessionMatrixVault: NativeCredentialVault {
    private var values: [NativeCredentialKey: NativeSessionCredentials] = [:]
    func save(_ token: NativeAccessToken, for key: NativeCredentialKey) async throws { values[key] = .init(accessToken: token) }
    func load(for key: NativeCredentialKey) async throws -> NativeAccessToken? { values[key]?.accessToken }
    func remove(for key: NativeCredentialKey) async throws { values[key] = nil }
    func saveCredentials(_ credentials: NativeSessionCredentials, for key: NativeCredentialKey) async throws { values[key] = credentials }
    func loadCredentials(for key: NativeCredentialKey) async throws -> NativeSessionCredentials? { values[key] }
    func removeCredentials(_ credentials: NativeSessionCredentials, for key: NativeCredentialKey) async throws -> Bool {
        guard values[key] == credentials else { return false }; values[key] = nil; return true
    }
}

private actor SessionMatrixMetadata: NativeAccountMetadataStorage {
    private var records: [NativeStoredAccount] = []
    func load() -> [NativeStoredAccount] { records }
    func upsert(_ account: NativeStoredAccount) { records.removeAll { $0.key == account.key }; records.append(account) }
    func replace(_ account: NativeStoredAccount, expecting prior: NativeStoredAccount?) -> Bool {
        guard records.first(where: { $0.key == account.key }) == prior else { return false }
        upsert(account); return true
    }
    func remove(key: NativeAccountKey, matchingSessionId: UUID) {
        records.removeAll { $0.key == key && $0.session.sessionId == matchingSessionId }
    }
    func restore(_ prior: NativeStoredAccount?, replacing account: NativeStoredAccount) {
        guard records.contains(account) else { return }; records.removeAll { $0.key == account.key }
        if let prior { records.append(prior) }
    }
}

private struct SessionMatrixHandshake: NativeHostedHandshaking {
    func handshake(issuer: NativeIssuer, accessToken: NativeAccessToken) async throws -> NativeHostedHandshake {
        NativeHostedHandshake(serverVersion: "synthetic", protocolVersion: 1, minClientProtocol: 1, maxClientProtocol: 1,
                              capabilities: [])
    }
}

private struct SessionMatrixTimeout: Error, CustomStringConvertible {
    let stage: String
    let requestCount: Int
    let paneFailed: Bool
    let showsError: Bool
    var description: String {
        "72Z session fixture timed out at \(stage); requests=\(requestCount), paneFailed=\(paneFailed), showsError=\(showsError)"
    }
}
