import Darwin
import Foundation
import FusionCore
import XCTest
@testable import FusionMac

final class NativeClaudeSideChatTests: XCTestCase {
    func testSideChatLaunchKeepsConfigButConfinesMutableStateAndExactFlags() throws {
        let root = temporaryRoot()
        let launch = try NativeClaudeAccountLaunch.prepareVerifiedState(stateRoot: root, protocolProfile: .verified(version: "2.1.319"))
        let run = try launch.makeSideChatDirectory()
        defer {
            XCTAssertEqual(run.removeAfterOwnedDrain(), .settled)
            XCTAssertEqual(launch.lease.releaseAfterOwnedDrain(), .settled)
            try? FileManager.default.removeItem(at: root)
        }
        let name = "fusion-text-" + UUID().uuidString + ".json"
        let settings = run.root.appendingPathComponent(name)
        XCTAssertThrowsError(try launch.sideChatLaunch(run: run.root, settings: launch.directory.appendingPathComponent(name)))
        let accountEnvironment = launch.environment
        let side = try launch.sideChatLaunch(run: run.root, settings: settings)
        XCTAssertEqual(side.environment["CLAUDE_CONFIG_DIR"], launch.environment["CLAUDE_CONFIG_DIR"])
        XCTAssertEqual(launch.environment, accountEnvironment, "A side launch must not replace the ordinary account environment")
        XCTAssertEqual(Set(side.environment.keys), Set(accountEnvironment.keys), "The handoff must not inject copied credentials")
        for key in accountEnvironment.keys where key != "HOME" && key != "TMPDIR" {
            XCTAssertEqual(side.environment[key], accountEnvironment[key], key)
        }
        XCTAssertEqual(side.environment["HOME"], run.root.path)
        XCTAssertEqual(side.environment["TMPDIR"], run.root.path)
        XCTAssertEqual(side.directory, run.root)
        XCTAssertTrue(launch.prefixArguments.contains(NativeClaudeAccountLaunch.profile))
        XCTAssertTrue(NativeClaudeAccountLaunch.profile.contains("(allow file-write* (subpath (param \"RUNTIME\")))"))
        XCTAssertFalse(NativeClaudeAccountLaunch.sideChatProfile.contains("(allow file-write* (subpath (param \"RUNTIME\")))"))
        let arguments = try NativeClaudeAccountClient.textArguments(settings: settings, model: "default", sideChat: true)
        for flag in ["--print", "--no-session-persistence"] { XCTAssertTrue(arguments.contains(flag)) }
        XCTAssertEqual(Array(arguments.suffix(2)), ["--system-prompt-snapshot", "off"])
        XCTAssertFalse(arguments.contains { $0.hasPrefix("--debug") })
        XCTAssertFalse(try NativeClaudeAccountClient.textArguments(settings: settings, model: "default").contains("--system-prompt-snapshot"))
    }

    func testOtherVersionsCannotPrepareSideChat() throws {
        for profile: NativeClaudeProtocolProfile in [.pinned2_1_133, .candidate2_1_301, .current("2.1.317")] {
            let root = temporaryRoot()
            let launch = try NativeClaudeAccountLaunch.prepareVerifiedState(stateRoot: root, protocolProfile: profile)
            defer {
                XCTAssertEqual(launch.lease.releaseAfterOwnedDrain(), .settled)
                try? FileManager.default.removeItem(at: root)
            }
            XCTAssertThrowsError(try launch.makeSideChatDirectory())
            XCTAssertFalse(NativeClaudeAccountClient(launch: launch).supportsSideChat)
        }
    }

    func testKernelBoundaryKeepsAccountStateReadableButDeniesPersistentWritesAndLeaseTampering() throws {
        let root = temporaryRoot()
        let launch = try NativeClaudeAccountLaunch.prepareVerifiedState(stateRoot: root,
            executable: URL(fileURLWithPath: "/bin/bash"), protocolProfile: .candidate2_1_318)
        let run = try launch.makeSideChatDirectory()
        let settings = run.root.appendingPathComponent("fusion-text-" + UUID().uuidString + ".json")
        let owner = NativeClaudeWorkspaceSettingsOwner(url: settings, lifetime: launch.lease)
        try owner.createAndWrite()
        defer {
            XCTAssertEqual(owner.cleanup(), .settled)
            XCTAssertEqual(run.removeAfterOwnedDrain(), .settled)
            XCTAssertEqual(launch.lease.releaseAfterOwnedDrain(), .settled)
            try? FileManager.default.removeItem(at: root)
        }
        let side = try launch.sideChatLaunch(run: run.root, settings: settings)
        let config = try XCTUnwrap(launch.environment["CLAUDE_CONFIG_DIR"])
        let sentinel = URL(fileURLWithPath: config).appendingPathComponent("synthetic-account")
        try Data("unchanged".utf8).write(to: sentinel)
        // Synthetic markers only: this proves the filesystem handoff, not that
        // the vendor can authenticate or refresh its own credential read-only.
        let accountHome = URL(fileURLWithPath: try XCTUnwrap(launch.environment["HOME"]))
        let homeSentinel = accountHome.appendingPathComponent("synthetic-account-home")
        try Data("unchanged-home".utf8).write(to: homeSentinel)
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/sandbox-exec")
        process.arguments = side.prefixArguments + ["--noprofile", "--norc", "-c", """
        printf allowed > "$HOME/run-log" || exit 11
        if printf forbidden > "$1"; then exit 12; fi
        if printf forbidden > "$2"; then exit 13; fi
        if printf forbidden > "$CLAUDE_CONFIG_DIR/new-file"; then exit 14; fi
        if printf forbidden > "$HOME/.fusion-process.json"; then exit 15; fi
        if printf forbidden > "$HOME/.fusion-process.pending"; then exit 16; fi
        IFS= read -r configState < "$2"
        [[ "$configState" == unchanged ]] || exit 17
        IFS= read -r homeState < "$3"
        [[ "$homeState" == unchanged-home ]] || exit 18
        if printf forbidden > "$3"; then exit 19; fi
        if printf forbidden > "$4/new-file"; then exit 20; fi
        [[ ! -e "$HOME/synthetic-account" && ! -e "$HOME/synthetic-account-home" ]] || exit 21
        """, "fixture", settings.path, sentinel.path, homeSentinel.path, accountHome.path]
        process.currentDirectoryURL = side.directory
        process.environment = side.environment
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        process.waitUntilExit()
        XCTAssertEqual(process.terminationStatus, 0)
        XCTAssertEqual(try Data(contentsOf: sentinel), Data("unchanged".utf8))
        XCTAssertEqual(try Data(contentsOf: homeSentinel), Data("unchanged-home".utf8))
        XCTAssertEqual(try Data(contentsOf: settings), NativeClaudeWorkspaceSettingsOwner.content)
        XCTAssertEqual(try Data(contentsOf: run.root.appendingPathComponent("run-log")), Data("allowed".utf8))
    }

    func testFailedTextRunRetainsDisposableUntilExactPhysicalDrainSettles() async throws {
        let root = temporaryRoot()
        let launch = try NativeClaudeAccountLaunch.prepareVerifiedState(stateRoot: root, protocolProfile: .candidate2_1_318)
        let process = ClaudeSideChatProcess()
        let client = NativeClaudeAccountClient(launch: launch, accountProcessFactory: { arguments, environment in
            process.capture(arguments, environment)
            return process
        }, plainDiagnostic: { _ in })
        let request = try NativeRuntimeGenerateRequest(prompt: "synthetic prompt", provider: .init(
            kind: .claude, providerId: "claude", modelId: "default", baseUrl: ""), subscriptionConnectionID: UUID().uuidString)
        let receipt = try await client.reserveSideChat(request, dispatchEvidence: nil)
        do { try await receipt.run { _ in }; XCTFail("Empty fixture cannot produce a result") } catch {}
        let runPath = try XCTUnwrap(process.environment["HOME"])
        XCTAssertNotEqual(runPath, launch.environment["HOME"])
        XCTAssertTrue(FileManager.default.fileExists(atPath: runPath))
        let settings = try XCTUnwrap(process.settingsPath)
        XCTAssertEqual(URL(fileURLWithPath: settings).deletingLastPathComponent().path, runPath,
            "A side turn must place its synthetic settings inside its own run")
        XCTAssertFalse(FileManager.default.fileExists(atPath: launch.directory.appendingPathComponent(
            URL(fileURLWithPath: settings).lastPathComponent).path))
        let pending = await receipt.cleanup(.cancel)
        XCTAssertEqual(pending, .pending)
        XCTAssertTrue(FileManager.default.fileExists(atPath: runPath))
        XCTAssertEqual(Set(try FileManager.default.contentsOfDirectory(atPath: runPath)),
            [NativeSubscriptionRunDirectory.recordName, URL(fileURLWithPath: settings).lastPathComponent],
            "The run should contain only its lease and synthetic settings")
        process.settle()
        let settled = await receipt.cleanup(.cancel)
        XCTAssertEqual(settled, .settled)
        XCTAssertFalse(FileManager.default.fileExists(atPath: runPath))
        let acknowledged = await receipt.acknowledge()
        XCTAssertTrue(acknowledged)
        let disconnected = await client.disconnectState()
        XCTAssertEqual(disconnected, .settled)
        if disconnected == .settled { try FileManager.default.removeItem(at: root) }
    }

    @MainActor
    func testSideSandboxAuthenticationFailureDisablesOnlySideChat() async throws {
        let client = ClaudeSideChatStoreClient()
        let store = NativeClaudeSubscriptionStore(factory: { client }, openBrowser: { _ in XCTFail(); return false })
        store.connect()
        let deadline = ContinuousClock.now.advanced(by: .seconds(3))
        while !store.isConnected, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertTrue(store.isConnected)
        let admission = try XCTUnwrap(store.chatAdmissionID)
        let runtime = try XCTUnwrap(store.makeSideChatRuntime())
        XCTAssertNil(store.sideChatFailureNotice)
        let request = try NativeRuntimeGenerateRequest(prompt: "synthetic prompt", provider: .init(
            kind: .claude, providerId: "claude", modelId: "default", baseUrl: ""), subscriptionConnectionID: admission)
        let run = try runtime.prepareRun(for: request, toolHandler: nil, subscriptionBinding: nil, workspaceBinding: nil)
        do { for try await _ in run.events() {}; XCTFail("Fixture rejects side authentication") } catch {}
        let state = await run.cleanup(.cancel)
        XCTAssertEqual(state, .settled)
        XCTAssertTrue(run.acknowledgeCleanup())
        XCTAssertNil(store.makeSideChatRuntime())
        XCTAssertEqual(store.sideChatFailureNotice, "Claude side chat failed: authentication failed. Reconnect Claude or try again.")
        XCTAssertTrue(store.isConnected)
        XCTAssertEqual(store.chatAdmissionID, admission)
        await store.disconnect()
        XCTAssertNil(store.sideChatFailureNotice)
    }

    @MainActor
    func testReportedAPIErrorKeepsTheSameSideChatRuntimeAvailableForRetry() async throws {
        let errorText = "Claude could not start the model right now. Try again."
        let failure = NativeClaudeReportedAPIError(failure: NativeClaudeTextFailure.providerResult.error,
                                                    content: [["type": "text", "text": errorText]])
        let client = ClaudeSideChatStoreClient(firstError: failure)
        let store = NativeClaudeSubscriptionStore(factory: { client }, openBrowser: { _ in XCTFail(); return false })
        store.connect()
        let deadline = ContinuousClock.now.advanced(by: .seconds(3))
        while !store.isConnected, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        let admission = try XCTUnwrap(store.chatAdmissionID)
        let runtime = try XCTUnwrap(store.makeSideChatRuntime())
        let provider = NativeLocalModelProvider(kind: .claude, providerId: "claude", modelId: "default", baseUrl: "")
        let first = try NativeRuntimeGenerateRequest(prompt: "synthetic prompt", provider: provider, subscriptionConnectionID: admission)
        let run = try runtime.prepareRun(for: first, toolHandler: nil, subscriptionBinding: nil, workspaceBinding: nil)
        do {
            for try await _ in run.events() {}
            XCTFail("The provider error must end the first attempt")
        } catch {
            XCTAssertEqual(NativeChatPaneStore.responseFailureMessage(error, provider: .claude), errorText)
        }
        let failedCleanup = await run.cleanup(.cancel)
        XCTAssertEqual(failedCleanup, .settled)
        XCTAssertTrue(run.acknowledgeCleanup())
        XCTAssertNil(store.sideChatFailureNotice)
        XCTAssertEqual(store.chatAdmissionID, admission)
        let second = try NativeRuntimeGenerateRequest(prompt: "synthetic prompt", provider: provider, subscriptionConnectionID: admission)
        let retry = try runtime.prepareRun(for: second, toolHandler: nil, subscriptionBinding: nil, workspaceBinding: nil)
        var events: [NativeRuntimeEvent] = []
        for try await event in retry.events() { events.append(event) }
        XCTAssertEqual(events, [.accepted, .completed(text: "Synthetic retry reply", finishReason: "stop", usage: nil)])
        let retryCleanup = await retry.cleanup(.finish)
        XCTAssertEqual(retryCleanup, .settled)
        XCTAssertTrue(retry.acknowledgeCleanup())
        await store.disconnect()
    }

    private func temporaryRoot() -> URL {
        URL(fileURLWithPath: "/private/tmp", isDirectory: true)
            .appendingPathComponent("fusion-claude-sidechat-" + UUID().uuidString, isDirectory: true)
    }
}

private final class ClaudeSideChatProcess: NativeClaudeAccountProcessOwning, @unchecked Sendable {
    private let lock = NSLock()
    private var state: NativeRuntimeCleanupState = .pending
    private var values: [String: String] = [:]
    private var settings: String?
    var environment: [String: String] { lock.withLock { values } }
    var settingsPath: String? { lock.withLock { settings } }
    func capture(_ arguments: [String], _ environment: [String: String]) {
        lock.withLock {
            values = environment
            if let flag = arguments.firstIndex(of: "--settings"), arguments.indices.contains(flag + 1) {
                settings = arguments[flag + 1]
            }
        }
        XCTAssertTrue(arguments.contains("--system-prompt-snapshot"))
    }
    func settle() { lock.withLock { state = .settled } }
    var physicalCleanupState: NativeRuntimeCleanupState { lock.withLock { state } }
    var isStopping: Bool { false }
    var exitCode: Int32? { 0 }
    func readAvailable() throws -> Data? { nil }
    func write(_ bytes: Data) throws {}
    func closeInput() throws {}
    func stop() {}
    func drainState() async -> NativeRuntimeCleanupState { physicalCleanupState }
    func closeOwnedIOAfterJoin() -> NativeRuntimeCleanupState { physicalCleanupState }
}

private actor ClaudeSideChatStoreClient: NativeClaudeAccountConnecting {
    nonisolated let supportsSideChat = true
    private var firstError: Error?

    init(firstError: Error = NativeRuntimeError.claudeTextProtocolRejected(.assistantReportedAuthenticationFailed)) {
        self.firstError = firstError
    }

    func readAccount() async throws -> NativeClaudeAccountSummary? { .init(authMethod: "claude.ai", subscriptionType: "pro") }
    func login(subscription: Bool, onChallenge: @escaping @Sendable (NativeClaudeLoginChallenge) async -> Void) async throws {
        throw NativeClaudeAccountError.invalidRequest
    }
    func reserveSideChat(_ request: NativeRuntimeGenerateRequest,
                         dispatchEvidence: NativeSubscriptionDispatchRecord?) async throws -> NativeClaudePreparedTextReservation {
        let failure = firstError
        firstError = nil
        return .init(run: { onEvent in
            if let failure { throw failure }
            try await onEvent(.accepted)
            try await onEvent(.completed(text: "Synthetic retry reply", finishReason: "stop", usage: nil))
        }, cleanup: { _ in .settled }, acknowledge: { true })
    }
    func disconnect() async -> Bool { true }
    var cleanupState: NativeRuntimeCleanupState { .settled }
    func disconnectState() async -> NativeRuntimeCleanupState { .settled }
    func observeDisconnectCleanup() async -> NativeRuntimeCleanupState { .settled }
}
