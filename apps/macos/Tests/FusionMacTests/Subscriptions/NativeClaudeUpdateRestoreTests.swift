import Foundation
import os
import XCTest
@testable import FusionMac

/// Disposable old/new helper launches through the real account process/client.
/// The shell understands only auth status/login; it has no vendor or network access.
@MainActor final class NativeClaudeUpdateRestoreTests: XCTestCase {
    func testFreshSyntheticSignInSurvivesNewHelperAtSameProfile() async throws {
        let fixture = try ClaudeUpdateAuthFixture()
        defer { fixture.trash() }
        let old = try fixture.client(build: "454")
        do {
            try await old.login(subscription: true) { _ in XCTFail("No real browser login") }
            let saved = try await old.readAccount()
            XCTAssertEqual(saved?.displayLabel, "Claude Pro")
        } catch { _ = await old.disconnectState(); throw error }
        let oldCleanup = await old.disconnectState()
        XCTAssertEqual(oldCleanup, .settled)
        let before = try Data(contentsOf: fixture.syntheticSession)

        let new = try fixture.client(build: "455")
        let store = NativeClaudeSubscriptionStore(factory: { ClaudeUpdateAuthOnlyClient(new) },
            openBrowser: { _ in XCTFail("Update restore must not sign in"); return false },
            savedAccountDirectory: fixture.state)
        do {
            store.reconnectSavedAccount()
            try await settle { store.isConnected }
            XCTAssertEqual(store.connectionStatusText, "Connected · Claude Pro")
            XCTAssertFalse(store.hasVerifiedTurn)
            XCTAssertEqual(try Data(contentsOf: fixture.syntheticSession), before)
            XCTAssertEqual(try fixture.calls(), ["454:login", "454:status", "455:status"])
        } catch { await store.disconnect(); throw error }
        await store.disconnect()
        XCTAssertEqual(store.cleanupState, .settled)
    }

    func testUnavailableSavedSignInOffersActionAndRetryPreservesSyntheticSession() async throws {
        let fixture = try ClaudeUpdateAuthFixture()
        defer { fixture.trash() }
        let old = try fixture.client(build: "454")
        do { try await old.login(subscription: true) { _ in XCTFail("No real browser login") } }
        catch { _ = await old.disconnectState(); throw error }
        let oldCleanup = await old.disconnectState()
        XCTAssertEqual(oldCleanup, .settled)
        let before = try Data(contentsOf: fixture.syntheticSession)
        try Data("unavailable".utf8).write(to: fixture.availability)
        let store = NativeClaudeSubscriptionStore(factory: { ClaudeUpdateAuthOnlyClient(try fixture.client(build: "455")) },
            openBrowser: { _ in XCTFail("Restore cannot open the browser"); return false },
            savedAccountDirectory: fixture.state)
        do {
            store.reconnectSavedAccount()
            try await settle { store.state == .disconnected }
            XCTAssertEqual(store.connectionStatusText, "No saved Claude sign-in is available. Sign in to continue.")
            XCTAssertTrue(store.canConnect)
            XCTAssertTrue(store.savedSignInUnavailable)
            XCTAssertNil(store.chatAdmissionID)
            XCTAssertEqual(store.cleanupState, .settled)
            XCTAssertEqual(try Data(contentsOf: fixture.syntheticSession), before)
            store.refreshSavedAccountIfNeeded()
            XCTAssertEqual(store.state, .disconnected, "Explicit signed-out status must not automatically retry")
            XCTAssertEqual(try fixture.calls(), ["454:login", "455:status"])

            // Recovery is another vendor status read, never deletion or a fabricated login.
            try Data("available".utf8).write(to: fixture.availability)
            store.reconnectSavedAccount()
            try await settle { store.isConnected }
            XCTAssertEqual(store.connectionStatusText, "Connected · Claude Pro")
            XCTAssertEqual(try Data(contentsOf: fixture.syntheticSession), before)
            XCTAssertEqual(try fixture.calls(), ["454:login", "455:status", "455:status"])
        } catch { await store.disconnect(); throw error }
        await store.disconnect()
        XCTAssertEqual(store.cleanupState, .settled)
    }

    func testTransientStartupLaunchFailureRetriesOnceWithoutLoginAndDisconnectStaysDisconnected() async throws {
        let fixture = try ClaudeUpdateAuthFixture()
        defer { fixture.trash() }
        let old = try fixture.client(build: "454")
        do { try await old.login(subscription: true) { _ in XCTFail("No real browser login") } }
        catch { _ = await old.disconnectState(); throw error }
        let cleanup = await old.disconnectState()
        XCTAssertEqual(cleanup, .settled)
        let before = try Data(contentsOf: fixture.syntheticSession)
        let attempts = OSAllocatedUnfairLock(initialState: 0)
        let store = NativeClaudeSubscriptionStore(factory: {
            let count = attempts.withLock { $0 += 1; return $0 }
            if count == 1 { throw NativeClaudeAccountError.launchFailed }
            return ClaudeUpdateAuthOnlyClient(try fixture.client(build: "455"))
        }, openBrowser: { _ in XCTFail("Retry must not sign in"); return false }, savedAccountDirectory: fixture.state)
        do {
            store.reconnectSavedAccount()
            try await settle { if case .failed = store.state { return true }; return false }
            XCTAssertFalse(store.savedSignInUnavailable, "A failed check is not proof of a signed-out account")
            store.refreshSavedAccountIfNeeded()
            store.refreshSavedAccountIfNeeded()
            try await settle { store.isConnected }
            XCTAssertEqual(attempts.withLock { $0 }, 2)
            XCTAssertEqual(store.connectionStatusText, "Connected · Claude Pro")
            XCTAssertEqual(try Data(contentsOf: fixture.syntheticSession), before)
            XCTAssertEqual(try fixture.calls(), ["454:login", "455:status"])
        } catch { await store.disconnect(); throw error }
        await store.disconnect()
        store.refreshSavedAccountIfNeeded()
        XCTAssertEqual(store.state, .disconnected)
        XCTAssertEqual(attempts.withLock { $0 }, 2)
    }

    func testTransientStartupRetryIsBoundedAndUserDisconnectRevokesIt() async throws {
        for disconnectFirst in [false, true] {
            let attempts = OSAllocatedUnfairLock(initialState: 0)
            let store = NativeClaudeSubscriptionStore(factory: {
                attempts.withLock { $0 += 1 }
                throw NativeClaudeAccountError.timedOut
            }, openBrowser: { _ in XCTFail("Read-only retry cannot sign in"); return false })
            store.reconnectSavedAccount()
            try await settle { if case .failed = store.state { return true }; return false }
            if disconnectFirst { await store.disconnect() }
            store.refreshSavedAccountIfNeeded()
            if !disconnectFirst {
                try await settle { if case .failed = store.state { return true }; return false }
            }
            store.refreshSavedAccountIfNeeded()
            XCTAssertEqual(attempts.withLock { $0 }, disconnectFirst ? 1 : 2)
            XCTAssertFalse(store.isConnected)
            await store.disconnect()
        }
    }

    func testVerificationAndProtocolFailuresDoNotAutomaticallyRetry() async throws {
        for error in [NativeClaudeAccountError.unsupportedVersion, .privateState, .malformedFrame, .outputLimit, .busy] {
            let attempts = OSAllocatedUnfairLock(initialState: 0)
            let store = NativeClaudeSubscriptionStore(factory: {
                attempts.withLock { $0 += 1 }
                throw error
            }, openBrowser: { _ in XCTFail("Failure cannot sign in"); return false })
            store.reconnectSavedAccount()
            try await settle { if case .failed = store.state { return true }; return false }
            store.refreshSavedAccountIfNeeded()
            XCTAssertEqual(attempts.withLock { $0 }, 1)
            XCTAssertFalse(store.isConnected)
            await store.disconnect()
        }
    }

    private func settle(_ ready: @MainActor () -> Bool) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while !ready() {
            guard ContinuousClock.now < deadline else { throw NativeClaudeAccountError.timedOut }
            try await Task.sleep(for: .milliseconds(5))
        }
    }
}

private struct ClaudeUpdateAuthFixture: Sendable {
    let root: URL
    var state: URL { root.appendingPathComponent("same-profile") }
    var syntheticSession: URL { state.appendingPathComponent("config/synthetic-session") }
    var availability: URL { state.appendingPathComponent("config/availability") }
    init() throws {
        root = URL(fileURLWithPath: "/private/tmp/FusionClaudeUpdate-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false,
            attributes: [.posixPermissions: 0o700])
        for build in ["454", "455"] {
            let helper = root.appendingPathComponent("helper-" + build)
            let script = """
            #!/bin/sh
            set -eu
            umask 077
            test "$1" = auth || exit 90
            printf '\(build):%s\\n' "$2" >> "$CLAUDE_CONFIG_DIR/calls"
            case "$2" in
              login)
                printf 'synthetic-session-only' > "$CLAUDE_CONFIG_DIR/synthetic-session"
                exit 0 ;;
              status)
                if test -f "$CLAUDE_CONFIG_DIR/synthetic-session" &&
                   { test ! -f "$CLAUDE_CONFIG_DIR/availability" || test "$(cat "$CLAUDE_CONFIG_DIR/availability")" = available; }; then
                  printf '%s\\n' '{"loggedIn":true,"authMethod":"claude.ai","apiProvider":"firstParty","subscriptionType":"pro"}'
                  exit 0
                fi
                printf '%s\\n' '{"loggedIn":false,"authMethod":"none","apiProvider":"firstParty"}'
                exit 1 ;;
              *) exit 91 ;;
            esac
            """
            try Data(script.utf8).write(to: helper)
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: helper.path)
        }
    }
    func client(build: String) throws -> NativeClaudeAccountClient {
        let helper = root.appendingPathComponent("helper-" + build)
        let launch = try NativeClaudeAccountLaunch.prepareVerifiedState(stateRoot: state, executable: helper)
        return NativeClaudeAccountClient(launch: launch, accountProcessFactory: { arguments, environment in
            guard arguments.first == "auth" else { throw NativeClaudeAccountError.invalidRequest }
            return try NativeClaudeAccountProcess(executable: URL(fileURLWithPath: "/bin/sh"),
                arguments: [helper.path] + arguments, directory: launch.directory,
                environment: environment, lifetime: launch.lease)
        })
    }
    func calls() throws -> [String] {
        try String(contentsOf: state.appendingPathComponent("config/calls"), encoding: .utf8).split(separator: "\n").map(String.init)
    }
    func trash() { try? FileManager.default.trashItem(at: root, resultingItemURL: nil) }
}

/// Model discovery is intentionally excluded: this fixture tests auth only.
private struct ClaudeUpdateAuthOnlyClient: NativeClaudeAccountConnecting {
    let client: NativeClaudeAccountClient
    init(_ client: NativeClaudeAccountClient) { self.client = client }
    func readAccount() async throws -> NativeClaudeAccountSummary? { try await client.readAccount() }
    func models() async throws -> [NativeClaudeModel] { [] }
    func login(subscription: Bool, onChallenge: @escaping @Sendable (NativeClaudeLoginChallenge) async -> Void) async throws {
        throw NativeClaudeAccountError.invalidRequest
    }
    func submitAuthorizationCode(_ value: String, loginID: UUID) async throws { throw NativeClaudeAccountError.invalidRequest }
    func disconnect() async -> Bool { await client.disconnect() }
    var cleanupState: NativeRuntimeCleanupState { get async { await client.cleanupState } }
    func disconnectState() async -> NativeRuntimeCleanupState { await client.disconnectState() }
    func observeDisconnectCleanup() async -> NativeRuntimeCleanupState { await client.observeDisconnectCleanup() }
}
