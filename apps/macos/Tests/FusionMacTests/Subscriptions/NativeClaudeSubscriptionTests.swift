import Darwin
import Foundation
import FusionCore
import os
import XCTest
@testable import FusionMac

@MainActor final class NativeClaudeSubscriptionTests: XCTestCase {
    func testConstructionHasNoAccountOrBrowserSideEffects() async {
        let fake = ClaudeFixtureClient()
        let store = NativeClaudeSubscriptionStore(factory: { fake }, openBrowser: { _ in XCTFail(); return false })
        XCTAssertEqual(store.state, .disconnected)
        let calls = await fake.calls; XCTAssertEqual(calls, [])
    }

    func testRecheckingCLIChangesSideChatCapabilityInTheExistingConnection() async throws {
        let version = OSAllocatedUnfairLock(initialState: "2.1.317")
        let programs = NativeVendorProgramSettings { _ in
            .init(installedVersion: version.withLock { $0 }, state: .supported, reason: nil)
        }
        let fake = ClaudeFixtureClient(existing: true)
        let store = NativeClaudeSubscriptionStore(factory: { fake }, openBrowser: { _ in XCTFail(); return false },
                                                  vendorPrograms: programs)
        store.reconnectSavedAccount()
        try await settle { store.isConnected }
        let admission = store.chatAdmissionID
        await programs.refresh()
        XCTAssertNil(store.makeSideChatRuntime())
        version.withLock { $0 = "2.1.318" }
        await programs.refresh()
        XCTAssertNotNil(store.makeSideChatRuntime())
        XCTAssertEqual(store.chatAdmissionID, admission)
        await store.disconnect()
    }
    func testVendorLoginRequiresSuccessfulExitAndFreshStatusReadback() async throws {
        for choice in NativeClaudeSubscriptionStore.AuthenticationChoice.allCases {
            let fake = ClaudeFixtureClient(); var urls: [URL] = []
            let store = NativeClaudeSubscriptionStore(factory: { fake }, openBrowser: { urls.append($0); return true })
            store.connect(choice: choice)
            try await settle { store.state == .awaitingBrowser }
            XCTAssertEqual(urls.map(\.host), ["claude.com"])
            XCTAssertFalse(store.isConnected)
            await fake.finishLogin(verified: true)
            try await settle { store.isConnected }
            XCTAssertEqual(store.state, .connected(.init(authMethod: "claude.ai", subscriptionType: "pro")))
            XCTAssertEqual(store.connectionStatusText, "Connected · Claude Pro")
            let calls = await fake.calls
            XCTAssertEqual(calls, ["read", choice == .subscription ? "login:subscription" : "login:console", "read"])
            await store.disconnect()
            let finalCalls = await fake.calls; XCTAssertFalse(finalCalls.contains("logout"))
        }
    }
    func testSuccessfulLoginWithoutAccountReadbackFailsClosed() async throws {
        let fake = ClaudeFixtureClient()
        let store = NativeClaudeSubscriptionStore(factory: { fake }, openBrowser: { _ in true })
        store.connect(); try await settle { store.state == .awaitingBrowser }
        await fake.finishLogin(verified: false)
        try await settle { if case .failed = store.state { return true }; return false }
        XCTAssertFalse(store.isConnected); XCTAssertTrue(store.canConnect)
    }
    func testCancelAndLateChallengeCannotReopenBrowserOrConnect() async throws {
        let fake = ClaudeFixtureClient(); var opens = 0
        let store = NativeClaudeSubscriptionStore(factory: { fake }, openBrowser: { _ in opens += 1; return true })
        store.connect(); try await settle { store.state == .awaitingBrowser }
        await store.cancel(); await fake.emitLateChallenge()
        XCTAssertEqual(store.state, .disconnected); XCTAssertEqual(opens, 1)
    }
    func testBrowserFailureCancelsOwnedLogin() async throws {
        let fake = ClaudeFixtureClient()
        let store = NativeClaudeSubscriptionStore(factory: { fake }, openBrowser: { _ in false })
        store.connect(); try await settle { if case .failed = store.state { return true }; return false }
        let calls = await fake.calls; XCTAssertTrue(calls.contains("disconnect"))
        XCTAssertFalse(store.isConnected)
    }
    func testManualCodeIsBoundToCurrentAttemptAndNeedsStatusReadback() async throws {
        let fake = ClaudeFixtureClient()
        let store = NativeClaudeSubscriptionStore(factory: { fake }, openBrowser: { _ in true })
        store.connect(); try await settle { store.state == .awaitingBrowser }
        let id = try XCTUnwrap(store.activeLoginID)
        await store.submitAuthorizationCode("fixture-code#fixture", loginID: UUID())
        XCTAssertTrue(store.canSubmitAuthorizationCode)
        await store.submitAuthorizationCode("fixture-code#old-state", loginID: id)
        XCTAssertTrue(store.canSubmitAuthorizationCode)
        await store.submitAuthorizationCode("fixture-code#fixture", loginID: id)
        XCTAssertFalse(store.canSubmitAuthorizationCode); XCTAssertFalse(store.isConnected)
        await store.submitAuthorizationCode("fixture-code#fixture", loginID: id)
        let count = await fake.manualSubmissions; XCTAssertEqual(count, 1)
        await fake.finishLogin(verified: true); try await settle { store.isConnected }
        XCTAssertNil(store.activeLoginID)
        await store.disconnect()
    }
    func testManualCodeRejectsControlInjectionAndOversizeWithoutTransmission() throws {
        let challenge = ClaudeFixtureClient.challenge
        XCTAssertEqual(try NativeClaudeManualAuthorizationCode.payload("fixture-code#fixture", challenge: challenge), Data("fixture-code#fixture\n".utf8))
        for value in ["code", "code#", "#fixture", "code#fixture#again", "code#fixture\n", "code\r#fixture", "code\0#fixture", "$(command)#fixture", "code;command#fixture", "é#fixture", String(repeating: "a", count: 4097) + "#fixture"] {
            XCTAssertThrowsError(try NativeClaudeManualAuthorizationCode.payload(value, challenge: challenge))
        }
        XCTAssertThrowsError(try NativeClaudeManualAuthorizationCode.payload("code#fixture", challenge: .init(url: URL(string: "https://claude.com/cai/oauth/authorize?state=fixture&state=other")!)))
    }
    func testManualCodeAfterCancellationCannotReachClosedClient() async throws {
        let fake = ClaudeFixtureClient()
        let store = NativeClaudeSubscriptionStore(factory: { fake }, openBrowser: { _ in true })
        store.connect(); try await settle { store.state == .awaitingBrowser }
        let id = try XCTUnwrap(store.activeLoginID)
        await store.cancel()
        await store.submitAuthorizationCode("fixture-code#fixture", loginID: id)
        let count = await fake.manualSubmissions; XCTAssertEqual(count, 0)
        XCTAssertNil(store.activeLoginID); XCTAssertNil(store.authorizationCodeStatus)
    }
    func testStartupRestoreNeverStartsBrowserWhenSignedOut() async throws {
        let fake = ClaudeFixtureClient()
        let store = NativeClaudeSubscriptionStore(factory: { fake }, openBrowser: { _ in XCTFail(); return false })
        store.reconnectSavedAccount()
        try await settle { store.state == .disconnected }
        let calls = await fake.calls; XCTAssertEqual(calls, ["read", "disconnect"])
    }
    func testManualConnectCanJoinHeldStartupReadWithoutDuplicateLeaseOrLogin() async throws {
        let fake = ClaudeFixtureClient(holdRead: true); var opens = 0
        let store = NativeClaudeSubscriptionStore(factory: { fake }, openBrowser: { _ in opens += 1; return true })
        store.reconnectSavedAccount(); store.reconnectSavedAccount()
        store.connect(choice: .console)
        try await fake.waitForRead()
        await fake.releaseRead()
        try await settle { store.state == .awaitingBrowser }
        let calls = await fake.calls; XCTAssertEqual(calls, ["read", "login:console"])
        XCTAssertEqual(opens, 1)
        await store.cancel()
    }
    func testSavedAccountReconnectDoesNotLaunchAnotherLogin() async throws {
        let fake = ClaudeFixtureClient(existing: true)
        let store = NativeClaudeSubscriptionStore(factory: { fake }, openBrowser: { _ in XCTFail(); return false })
        store.connect(); try await settle { store.isConnected }
        let calls = await fake.calls; XCTAssertEqual(calls, ["read"])
        await store.disconnect()
    }
    func testRestoredAccountIsCheckedAndVerifiedTurnResetsOnReconnect() async throws {
        let store = NativeClaudeSubscriptionStore(factory: { ClaudeFixtureClient(existing: true) },
                                                openBrowser: { _ in XCTFail(); return false })
        store.reconnectSavedAccount()
        try await settle { store.isConnected }
        XCTAssertEqual(store.connectionStatusText, "Connected · Claude Pro")
        let originalAdmission = try XCTUnwrap(store.chatAdmissionID)
        XCTAssertFalse(store.hasVerifiedTurn)

        try await runSyntheticTurn(store)
        XCTAssertEqual(store.connectionStatusText, "Connected · Claude Pro")

        await store.disconnect()
        store.reconnectSavedAccount()
        try await settle { store.isConnected }
        XCTAssertNotEqual(store.chatAdmissionID, originalAdmission)
        XCTAssertFalse(store.hasVerifiedTurn)
        XCTAssertEqual(store.connectionStatusText, "Connected · Claude Pro")
        await store.disconnect()
    }

    func testOrdinaryAuthenticationRejectionShowsSignedOutAndRevokesAdmission() async throws {
        let fake = ClaudeFixtureClient(existing: true)
        let store = NativeClaudeSubscriptionStore(factory: { fake }, openBrowser: { _ in XCTFail(); return false })
        store.reconnectSavedAccount()
        try await settle { store.isConnected }
        try await runSyntheticTurn(store)
        XCTAssertEqual(store.connectionStatusText, "Connected · Claude Pro")
        await fake.rejectNextTurn()
        do {
            try await runSyntheticTurn(store)
            XCTFail("The scripted authentication rejection must reach the caller")
        } catch {
            XCTAssertEqual(error as? NativeRuntimeError, .claudeTextProtocolRejected(.assistantReportedAuthenticationFailed))
        }
        try await settle { store.canConnect }
        XCTAssertEqual(store.connectionStatusText, "Signed out — sign in again")
        XCTAssertNil(store.chatAdmissionID)
    }

    func testVerifiedClaudeStillCannotUseProductionSideChatWithoutRefreshProtection() async throws {
        let fake = ClaudeFixtureClient(existing: true)
        let claude = NativeClaudeSubscriptionStore(factory: { fake }, openBrowser: { _ in XCTFail(); return false })
        claude.reconnectSavedAccount()
        try await settle { claude.isConnected }
        try await runSyntheticTurn(claude)
        XCTAssertTrue(claude.hasVerifiedTurn)
        XCTAssertTrue(fake.supportsSideChat)

        let fixture = try await PerChatSelectionFixture.make()
        defer { fixture.remove() }
        let codex = NativeCodexSubscriptionStore(factory: { throw NativeModelConnectionError.notConfigured },
                                                 openBrowser: { _ in XCTFail(); return false })
        let workspace = WorkspaceStore()
        workspace.bindChatModels(fixture.selection, local: fixture.local, codex: codex, claude: claude)
        try fixture.selection.initializeLibrary(fixture.library)
        let key = fixture.key(fixture.a)
        try fixture.selection.selectProvider(.claude, for: key)
        XCTAssertEqual(workspace.sideChatConnectionNotice(for: key),
            "Claude side chat is unavailable. Use the main chat for this connection.")
        let route = try XCTUnwrap(workspace.subscriptionSideChatRoute)
        XCTAssertThrowsError(try route(key)) {
            XCTAssertEqual($0 as? NativeModelConnectionError, .notConfigured)
        }
        await claude.disconnect()
    }

    private func runSyntheticTurn(_ store: NativeClaudeSubscriptionStore) async throws {
        let admission = try XCTUnwrap(store.chatAdmissionID)
        let request = try NativeRuntimeGenerateRequest(prompt: "Synthetic prompt", provider: .init(
            kind: .claude, providerId: "claude", modelId: "default", baseUrl: ""), subscriptionConnectionID: admission)
        let run = try store.makeChatRuntime().prepareRun(for: request, toolHandler: nil, subscriptionBinding: nil, workspaceBinding: nil)
        do {
            for try await _ in run.events() {}
        } catch {
            let cleaned = await run.cleanup(.cancel)
            XCTAssertEqual(cleaned, .settled)
            XCTAssertTrue(run.acknowledgeCleanup())
            throw error
        }
        let cleaned = await run.cleanup(.finish)
        XCTAssertEqual(cleaned, .settled)
        XCTAssertTrue(run.acknowledgeCleanup())
    }
    func testQuitAndIncompleteCleanupBlockNewConnectionsUntilDrained() async throws {
        let fake = ClaudeFixtureClient(existing: true, drainResults: [false, true])
        let store = NativeClaudeSubscriptionStore(factory: { fake }, openBrowser: { _ in true })
        store.connect(); try await settle { store.isConnected }
        let preparation = try XCTUnwrap(store.prepareForNativeQuit())
        XCTAssertTrue(preparation.freeze()); XCTAssertFalse(store.canConnect)
        let first = await preparation.drain(); XCTAssertFalse(first)
        XCTAssertTrue(store.cleanupIncomplete); XCTAssertFalse(store.canConnect)
        preparation.cancel(); await store.disconnect()
        XCTAssertFalse(store.cleanupIncomplete); XCTAssertTrue(store.canConnect)
    }
    func testStatusParserRejectsFalseSuccessMalformedBooleanAndOtherProviders() throws {
        let good = Data(#"{"loggedIn":true,"authMethod":"claude.ai","apiProvider":"firstParty","subscriptionType":"max","email":"unused@example.test","orgId":"unused"}"#.utf8)
        XCTAssertEqual(try NativeClaudeAccountSummary.parse(good, exitCode: 0), .init(authMethod: "claude.ai", subscriptionType: "max"))
        XCTAssertThrowsError(try NativeClaudeAccountSummary.parse(good, exitCode: 1))
        for text in [#"{"loggedIn":1,"authMethod":"claude.ai","apiProvider":"firstParty"}"#,
                     #"{"loggedIn":true,"authMethod":"third_party","apiProvider":"bedrock"}"#,
                     #"{"loggedIn":false,"authMethod":"none","apiProvider":"firstParty"}"#] {
            XCTAssertThrowsError(try NativeClaudeAccountSummary.parse(Data(text.utf8), exitCode: 0))
        }
        XCTAssertNil(try NativeClaudeAccountSummary.parse(Data(#"{"loggedIn":false,"authMethod":"none","apiProvider":"firstParty"}"#.utf8), exitCode: 1))
        XCTAssertThrowsError(try NativeClaudeAccountSummary.parse(Data(repeating: 32, count: 16_385), exitCode: 0))
    }
    func testStatusRejectsDuplicateKeysAndDeepIgnoredMetadata() throws {
        for text in [#"{"loggedIn":false,"loggedIn":true,"authMethod":"claude.ai","apiProvider":"firstParty"}"#,
                     #"{"loggedIn":true,"authMethod":"none","authMethod":"claude.ai","apiProvider":"firstParty"}"#,
                     "{\"loggedIn\":true,\"authMethod\":\"claude.ai\",\"apiProvider\":\"firstParty\",\"ignored\":" + String(repeating: "[", count: 66) + "null" + String(repeating: "]", count: 66) + "}"] {
            XCTAssertThrowsError(try NativeClaudeAccountSummary.parse(Data(text.utf8), exitCode: 0)) {
                XCTAssertEqual($0 as? NativeClaudeAccountError, .malformedFrame)
            }
        }
    }
    func testFragmentedChallengeAcceptsOnlyVendorURLAndRejectsReplayAndOverflow() throws {
        let line = "If the browser didn't open, visit: https://claude.com/cai/oauth/authorize?state=fixture\n"
        var parser = NativeClaudeLoginOutput(), results: [NativeClaudeLoginChallenge] = []
        for byte in line.utf8 { if let value = try parser.append(Data([byte])) { results.append(value) } }
        XCTAssertEqual(results.count, 1)
        XCTAssertThrowsError(try parser.append(Data(line.utf8)))
        var combined = NativeClaudeLoginOutput()
        XCTAssertThrowsError(try combined.append(Data((line + line).utf8)))
        var huge = NativeClaudeLoginOutput()
        XCTAssertThrowsError(try huge.append(Data(repeating: 65, count: 65_537)))
        for bad in ["http://claude.com/cai/oauth/authorize", "https://claude.com.evil.test/cai/oauth/authorize",
                    "https://user@claude.com/cai/oauth/authorize", "https://claude.com:444/cai/oauth/authorize",
                    "https://claude.com/cai/oauth/authorize#fragment", "https://claude.com/other"] {
            XCTAssertNil(NativeClaudeLoginChallenge.validatedURL(bad))
        }
    }
    func testPinnedSubscriptionAndConsoleChallengesUseExactHostPathPairs() throws {
        for url in ["https://claude.com/cai/oauth/authorize?state=fixture", "https://platform.claude.com/oauth/authorize?state=fixture"] {
            var parser = NativeClaudeLoginOutput()
            XCTAssertEqual(try parser.append(Data(("If the browser didn't open, visit: " + url + "\n").utf8))?.url.absoluteString, url)
        }
        for url in ["https://claude.com/oauth/authorize", "https://platform.claude.com/cai/oauth/authorize",
                    "https://platform.claude.com.evil.test/oauth/authorize", "https://console.anthropic.com/oauth/authorize"] {
            XCTAssertNil(NativeClaudeLoginChallenge.validatedURL(url))
        }
    }
    func testPrivateStateRejectsLinksHostileConfigAndConcurrentOwnershipWithoutModifyingSentinel() throws {
        let fixture = URL(fileURLWithPath: "/private/tmp/ClaudeStateTests-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: fixture, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: fixture) }
        let sentinel = fixture.appendingPathComponent("outside.txt")
        try Data("unchanged".utf8).write(to: sentinel)
        let root = fixture.appendingPathComponent("account")
        var launch: NativeClaudeAccountLaunch? = try NativeClaudeAccountLaunch.prepareVerifiedState(stateRoot: root)
        XCTAssertEqual(Set(launch!.environment.keys), ["HOME", "TMPDIR", "PATH", "LANG", "CLAUDE_CONFIG_DIR"])
        XCTAssertEqual(launch?.protocolProfile, .candidate2_1_301)
        XCTAssertEqual(launch?.prefixArguments.last,
                       FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".local/share/claude/versions/2.1.301").path)
        XCTAssertEqual(launch?.prefixArguments.dropFirst(5).first, NativeClaudeAccountLaunch.profile)
        XCTAssertThrowsError(try NativeClaudeAccountLaunch.prepareVerifiedState(stateRoot: root))
        launch = nil
        let linked = root.appendingPathComponent("escape")
        try FileManager.default.createSymbolicLink(at: linked, withDestinationURL: sentinel)
        XCTAssertThrowsError(try NativeClaudeAccountLaunch.prepareVerifiedState(stateRoot: root))
        try FileManager.default.removeItem(at: linked)
        try Data(#"{"hooks":{"SessionStart":[{"command":"touch outside.txt"}]}}"#.utf8).write(to: root.appendingPathComponent("settings.json"))
        XCTAssertThrowsError(try NativeClaudeAccountLaunch.prepareVerifiedState(stateRoot: root))
        XCTAssertEqual(try String(contentsOf: sentinel), "unchanged")
    }
    func testMissingCLICopyIsBoundedAndActionable() {
        XCTAssertEqual(NativeClaudeSubscriptionStore.failureMessage(NativeClaudeAccountError.missingCLI),
                       "Fusion needs Claude Code 2.1.318. Run: claude install 2.1.318")
        XCTAssertEqual(NativeClaudeSubscriptionStore.failureMessage(NativeClaudeAccountError.unsupportedVersion),
                       "Fusion could not verify its declared Claude Code 2.1.318 package.")
        XCTAssertFalse(NativeClaudeSubscriptionStore.failureMessage(NSError(domain: "secret", code: 1)).contains("secret"))
    }
    private func settle(_ condition: @MainActor () -> Bool) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(3))
        while !condition() { guard ContinuousClock.now < deadline else { XCTFail("Timed out"); return }; try await Task.sleep(for: .milliseconds(5)) }
    }
}

private actor ClaudeFixtureClient: NativeClaudeAccountConnecting {
    nonisolated let supportsSideChat = true
    static let challenge = NativeClaudeLoginChallenge(url: URL(string: "https://claude.com/cai/oauth/authorize?state=fixture")!)
    private var existing: Bool
    private var completion: CheckedContinuation<Void, Error>?
    private var callback: (@Sendable (NativeClaudeLoginChallenge) async -> Void)?
    private var closed = false
    private var drainResults: [Bool]
    private var cleanup: NativeRuntimeCleanupState = .pending
    private var holdRead: Bool
    private var readGate: CheckedContinuation<Void, Never>?
    private var rejectTurn = false
    private(set) var calls: [String] = []
    private(set) var manualSubmissions = 0
    init(existing: Bool = false, drainResults: [Bool] = [true], holdRead: Bool = false) { self.existing = existing; self.drainResults = drainResults; self.holdRead = holdRead }
    func readAccount() async throws -> NativeClaudeAccountSummary? {
        calls.append("read")
        if holdRead { await withCheckedContinuation { readGate = $0 } }
        return existing ? .init(authMethod: "claude.ai", subscriptionType: "pro") : nil
    }
    func rejectNextTurn() { rejectTurn = true }
    func reserveText(_ request: NativeRuntimeGenerateRequest) async throws -> NativeClaudePreparedTextReservation {
        let shouldReject = rejectTurn
        rejectTurn = false
        return .init(run: { sink in
            try await sink(.accepted)
            if shouldReject {
                throw NativeRuntimeError.claudeTextProtocolRejected(.assistantReportedAuthenticationFailed)
            }
            try await sink(.completed(text: "synthetic reply", finishReason: "stop", usage: nil))
        }, cleanup: { _ in .settled }, acknowledge: { true })
    }
    func login(subscription: Bool, onChallenge: @escaping @Sendable (NativeClaudeLoginChallenge) async -> Void) async throws {
        calls.append(subscription ? "login:subscription" : "login:console"); callback = onChallenge
        await onChallenge(Self.challenge)
        if closed { throw NativeClaudeAccountError.cancelled }
        try await withCheckedThrowingContinuation { completion = $0 }
    }
    func submitAuthorizationCode(_ value: String, loginID: UUID) async throws {
        guard !closed, loginID == Self.challenge.id else { throw NativeClaudeAccountError.staleLogin }
        _ = try NativeClaudeManualAuthorizationCode.payload(value, challenge: Self.challenge)
        manualSubmissions += 1
    }
    func waitForRead() async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(3))
        while readGate == nil { guard ContinuousClock.now < deadline else { throw NativeRuntimeError.timedOut }; try await Task.sleep(for: .milliseconds(5)) }
    }
    func releaseRead() { holdRead = false; readGate?.resume(); readGate = nil }
    func finishLogin(verified: Bool) { existing = verified; completion?.resume(); completion = nil }
    func emitLateChallenge() async { await callback?(Self.challenge) }
    func disconnect() async -> Bool {
        calls.append("disconnect"); closed = true
        releaseRead()
        completion?.resume(throwing: NativeClaudeAccountError.cancelled); completion = nil
        let stopped = drainResults.count > 1 ? drainResults.removeFirst() : drainResults[0]
        cleanup = stopped ? .settled : .pending
        return stopped
    }
    var cleanupState: NativeRuntimeCleanupState { cleanup }
    func disconnectState() async -> NativeRuntimeCleanupState {
        _ = await disconnect()
        return cleanup
    }
    func observeDisconnectCleanup() async -> NativeRuntimeCleanupState {
        _ = await disconnect()
        return cleanup
    }
}
