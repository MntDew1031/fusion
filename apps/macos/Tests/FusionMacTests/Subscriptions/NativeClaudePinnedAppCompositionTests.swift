import Foundation
import FusionCore
import XCTest
@testable import FusionMac

/// Opt-in integration of the actual pinned CLI, account owner, subscription
/// runtime, native read host, pane and file-backed history. Only account discovery
/// and model responses are synthetic; no existing account state is opened.
@MainActor final class NativeClaudePinnedAppCompositionTests: XCTestCase {
    func testTwoPinnedReadTurnsCommitToRealHistoryAndReleaseAccountOwnership() async throws {
        try await withHarness { h in
            var previous: NativeWorkspaceRunBinding?
            for prompt in ["Read sample.txt", "Read sample.txt again"] {
                h.pane.draft = prompt
                try await h.wait { h.pane.canSend }
                XCTAssertTrue(h.pane.send())
                try await h.wait { !h.pane.isRunning }
                XCTAssertNil(h.pane.errorMessage)
                let active = await h.client.active
                XCTAssertNil(active)
                let current = try XCTUnwrap(h.lastBinding)
                if let previous { XCTAssertFalse(current.publicationFence === previous.publicationFence) }
                previous = current
            }
            let saved = try await h.savedThread()
            XCTAssertEqual(saved.messages.map(\.content), ["Read sample.txt", "Read fixture content.",
                "Read sample.txt again", "Read fixture content."])
            XCTAssertEqual(saved.executions.map(\.status), [.complete, .complete])
            XCTAssertEqual(Set(saved.executions.map(\.executionID)).count, 2)
            XCTAssertEqual(h.pane.messages.map(\.content), saved.messages.map(\.content))
            XCTAssertEqual(h.observer.messages.map(\.content), saved.messages.map(\.content))
            let dispatch = await h.dispatch.snapshot()
            XCTAssertEqual(dispatch.preparedWorkspace, 2)
            XCTAssertEqual(dispatch.legacyWorkspace, 0)
            XCTAssertEqual(try h.modelRequestCount(), 4)
            try h.assertProjectUnchanged()
        }
    }

    func testStopDuringPinnedNativeReadRetainsOwnershipUntilJoinThenFreshTurnSucceeds() async throws {
        try await withHarness { h in
            h.nextHandlerGate = h.handlerGate
            h.pane.draft = "Read sample.txt"
            XCTAssertTrue(h.pane.send())
            try await h.wait { await h.handlerGate.entered }
            let original = try XCTUnwrap(h.lastBinding)
            h.pane.cancel()
            XCTAssertFalse(original.publicationFence.authorize(grantID: original.configuration.grantId))
            XCTAssertTrue(h.pane.isRunning)
            XCTAssertFalse(h.pane.canSend)
            let retained = await h.client.active
            XCTAssertNotNil(retained, "The account must retain even an exited child through native join")
            let blocked = try NativeRuntimeGenerateRequest(prompt: "Must stay busy", provider: h.provider,
                subscriptionConnectionID: h.store.chatAdmissionID)
            do {
                try await h.client.generateText(blocked) { _ in }
                XCTFail("Account admitted a second turn before the native handler joined")
            } catch { XCTAssertEqual(error as? NativeRuntimeError, .busy) }
            await h.handlerGate.release()
            try await h.wait { !h.pane.isRunning }
            let stopped = try await h.savedThread()
            XCTAssertEqual(stopped.messages.map(\.content), ["Read sample.txt"])
            XCTAssertEqual(stopped.executions.map(\.status), [.cancelled])
            XCTAssertTrue(h.pane.streamingResponse.isEmpty)

            h.pane.draft = "Read sample.txt after Stop"
            try await h.wait { h.pane.canSend }
            XCTAssertTrue(h.pane.send())
            try await h.wait { !h.pane.isRunning }
            XCTAssertNil(h.pane.errorMessage)
            let next = try XCTUnwrap(h.lastBinding)
            XCTAssertFalse(next.publicationFence === original.publicationFence)
            let saved = try await h.savedThread()
            XCTAssertEqual(saved.executions.map(\.status), [.cancelled, .complete])
            XCTAssertEqual(saved.messages.map(\.content), ["Read sample.txt", "Read sample.txt after Stop", "Read fixture content."])
            XCTAssertEqual(try h.modelRequestCount(), 3)
            try h.assertProjectUnchanged()
        }
    }

    func testDisconnectDuringPinnedNativeReadRejectsLateHistoryAndPaneOutput() async throws {
        try await withHarness { h in
            h.nextHandlerGate = h.handlerGate
            h.pane.draft = "Read sample.txt"
            XCTAssertTrue(h.pane.send())
            try await h.wait { await h.handlerGate.entered }
            let original = try XCTUnwrap(h.lastBinding)
            let disconnect = Task { await h.store.disconnect() }
            try await h.wait { !original.publicationFence.authorize(grantID: original.configuration.grantId) }
            await h.handlerGate.release()
            await disconnect.value
            try await h.wait { !h.pane.isRunning }
            XCTAssertFalse(h.store.workspaceReadsAvailable)
            XCTAssertFalse(original.publicationFence.authorize(grantID: original.configuration.grantId))
            let saved = try await h.savedThread()
            XCTAssertEqual(saved.messages.map(\.content), ["Read sample.txt"])
            XCTAssertEqual(saved.executions.map(\.status), [.cancelled])
            XCTAssertEqual(h.pane.messages.map(\.content), ["Read sample.txt"])
            XCTAssertEqual(h.observer.messages.map(\.content), ["Read sample.txt"])
            XCTAssertTrue(h.pane.streamingResponse.isEmpty)
            try h.assertProjectUnchanged()
        }
    }

    private func withHarness(_ body: (PinnedAppHarness) async throws -> Void) async throws {
        guard ProcessInfo.processInfo.environment["FUSION_CLAUDE_PINNED_COMPATIBILITY"] == "1" else {
            throw XCTSkip("Set FUSION_CLAUDE_PINNED_COMPATIBILITY=1 for synthetic pinned app composition")
        }
        let harness = try await PinnedAppHarness.make()
        do { try await body(harness) }
        catch { await harness.stop(); throw error }
        await harness.stop()
    }
}

@MainActor private final class PinnedAppHarness {
    let root: URL
    let workspace: URL
    let server: Process
    let serverError: FileHandle
    let client: NativeClaudeAccountClient
    let host: NativeAgentWorkspaceHost
    let store: NativeClaudeSubscriptionStore
    let storage: NativeChatFolderThreadStorage
    let profileID = LocalProfileID()
    let profile: PinnedAppProfile
    let provider = NativeLocalModelProvider(kind: .claude, providerId: "claude", modelId: "default", baseUrl: "")
    let handlerGate = PinnedAppGate()
    let dispatch: PinnedAppPreparedDispatch
    var nextHandlerGate: PinnedAppGate?
    var lastBinding: NativeWorkspaceRunBinding?
    var library: NativeChatLibraryService!
    var pane: NativeChatPaneStore!
    var observer: NativeChatPaneStore!

    private init(root: URL, workspace: URL, server: Process, serverError: FileHandle,
                 client: NativeClaudeAccountClient, host: NativeAgentWorkspaceHost) {
        self.root = root; self.workspace = workspace; self.server = server; self.serverError = serverError
        self.client = client; self.host = host; profile = PinnedAppProfile(profileID)
        dispatch = PinnedAppPreparedDispatch()
        storage = NativeChatFolderThreadStorage(rootURL: root.appendingPathComponent("history"), owner: profileID)
        let connection = PinnedAppAccount(client: client, dispatch: dispatch)
        store = NativeClaudeSubscriptionStore(factory: { connection },
            openBrowser: { _ in XCTFail("Synthetic composition must never open sign-in"); return false })
    }

    static func make() async throws -> PinnedAppHarness {
        let fm = FileManager.default
        let root = URL(fileURLWithPath: "/private/tmp/FusionClaudePinnedAppComposition-" + UUID().uuidString)
        let runtime = root.appendingPathComponent("runtime"), workspace = root.appendingPathComponent("workspace")
        try fm.createDirectory(at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        try fm.createDirectory(at: workspace, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        try Data(fixtureText.utf8).write(to: workspace.appendingPathComponent("sample.txt"))
        let base = try NativeClaudeLegacyPinnedFixture.prepare(stateRoot: runtime)
        let loopbackProfile = NativeClaudeAccountLaunch.profile.replacingOccurrences(
            of: "(allow network-outbound (remote ip \"*:*\"))",
            with: "(allow network-outbound (remote ip \"localhost:*\"))")
        guard loopbackProfile != NativeClaudeAccountLaunch.profile else { throw NativeRuntimeError.unsafeCapabilities }
        // Only the fixture admits env to add a fixed dummy key and localhost
        // endpoint. Production environment validation and CLI arguments still run.
        let profile = loopbackProfile + "\n(allow process-exec (literal \"/usr/bin/env\"))\n"
        let script = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Fixtures/claude_pinned_compatibility_server.py")
        let errorURL = root.appendingPathComponent("server-stderr.txt")
        try Data().write(to: errorURL)
        let errorHandle = try FileHandle(forWritingTo: errorURL)
        let server = Process()
        server.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        server.arguments = [script.path, root.path, "app-composition"]
        server.currentDirectoryURL = root
        server.environment = ["PATH": "/usr/bin:/bin", "HOME": root.path, "TMPDIR": root.path, "LANG": "en_US.UTF-8"]
        server.standardOutput = FileHandle.nullDevice; server.standardError = errorHandle
        try server.run()
        var harness: PinnedAppHarness?
        do {
            let portURL = root.appendingPathComponent("port")
            let deadline = ContinuousClock.now.advanced(by: .seconds(5))
            while !fm.fileExists(atPath: portURL.path) {
                guard server.isRunning, ContinuousClock.now < deadline else { throw NativeRuntimeError.timedOut }
                try await Task.sleep(for: .milliseconds(10))
            }
            let port = try XCTUnwrap(Int(String(contentsOf: portURL, encoding: .utf8)))
            guard (1...65535).contains(port) else { throw NativeRuntimeError.unsafeCapabilities }
            let vendor = NativeClaudeLegacyPinnedFixture.executable
            let launch = NativeClaudeAccountLaunch(directory: base.directory, environment: base.environment,
                prefixArguments: ["-D", "RUNTIME=" + runtime.path, "-D", "EXECUTABLE=" + vendor.path,
                    "-p", profile, "/usr/bin/env", "ANTHROPIC_API_KEY=fixture-not-a-real-key",
                    "ANTHROPIC_BASE_URL=http://127.0.0.1:\(port)", vendor.path],
                lease: base.lease, protocolProfile: .pinned2_1_133)
            let h = PinnedAppHarness(root: root, workspace: workspace, server: server, serverError: errorHandle,
                client: NativeClaudeAccountClient(launch: launch), host: try NativeAgentWorkspaceHost(rootURL: workspace))
            harness = h
            XCTAssertTrue(h.client.supportsWorkspaceReads)
            h.store.reconnectSavedAccount()
            try await h.wait { h.store.isConnected }
            h.library = NativeChatLibraryService(ownerID: h.profileID, profile: h.profile, storage: h.storage)
            await h.library.load()
            let thread = try await h.library.createThread()
            let selectedRuntime = h.store.makeChatRuntime()
            let router = NativeProviderRoutingRuntime(local: PinnedAppRejectingRuntime(), preparedSubscriptions: [.claude], resolve: { kind, _ in
                guard kind == .claude else { return nil }
                return selectedRuntime
            })
            h.pane = NativeChatPaneStore(paneID: UUID(), runtime: router, provider: h.provider,
                configuration: { [weak h] in
                    guard let h else { throw NativeRuntimeError.cancelled }
                    return .init(provider: h.provider, subscriptionConnectionID: h.store.chatAdmissionID,
                        supportsSubscriptionWorkspaceReads: h.store.workspaceReadsAvailable)
                }, workspaceBinding: { [weak h] in
                    guard let h else { throw NativeRuntimeError.cancelled }
                    let gate = h.nextHandlerGate; h.nextHandlerGate = nil
                    let host = h.host
                    let binding = try NativeWorkspaceRunBinding(configuration: NativeWorkspaceConfiguration(
                        grantID: host.grantID, tools: NativeSubscriptionToolCatalog.readNames, projectName: "fixture")) { call, _ in
                            await gate?.hold()
                            return await host.execute(call)
                        }
                    h.lastBinding = binding
                    return binding
                }, library: h.library, requiresDurableLibrary: true)
            h.observer = NativeChatPaneStore(paneID: UUID(), runtime: h.store.makeChatRuntime(),
                                             provider: h.provider, library: h.library)
            h.pane.select(threadID: thread.id); h.observer.select(threadID: thread.id)
            print("CLAUDE_PINNED_APP_COMPOSITION_ARTIFACT=\(root.path)")
            return h
        } catch {
            if let harness { await harness.stop() }
            else {
                if server.isRunning { server.terminate() }
                try? errorHandle.close()
            }
            throw error
        }
    }

    func wait(_ predicate: () async -> Bool) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(45))
        while !(await predicate()) {
            guard ContinuousClock.now < deadline else { throw NativeRuntimeError.timedOut }
            try await Task.sleep(for: .milliseconds(5))
        }
    }
    func savedThread() async throws -> NativeChatThreadRecord {
        let disk = NativeChatFolderStore(rootURL: root.appendingPathComponent("history"), ownerID: profileID)
        let id = try XCTUnwrap(library.threads.first?.id)
        let head = try await disk.metadata(threadID: id)
        let page = try await disk.page(threadID: id)
        return try NativeChatFolderThreadStorage.project(head, page.records)
    }
    func modelRequestCount() throws -> Int {
        let records = try XCTUnwrap(JSONSerialization.jsonObject(
            with: Data(contentsOf: root.appendingPathComponent("requests.json"))) as? [[String: Any]])
        return records.filter { !(($0["path"] as? String) ?? "").contains("count_tokens") }.count
    }
    func assertProjectUnchanged() throws {
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: workspace.path), ["sample.txt"])
        XCTAssertEqual(try String(contentsOf: workspace.appendingPathComponent("sample.txt"), encoding: .utf8), Self.fixtureText)
        XCTAssertFalse(try FileManager.default.contentsOfDirectory(atPath: root.appendingPathComponent("history").path)
            .contains { $0.hasSuffix(".tmp") })
    }
    func stop() async {
        pane?.cancel()
        await handlerGate.release()
        await store.disconnect()
        let drained = await client.disconnect()
        XCTAssertTrue(drained)
        if let pane { try? await wait { !pane.isRunning }; pane.retire() }
        observer?.retire()
        await host.revoke()
        try? Data().write(to: root.appendingPathComponent("stop-server"))
        if server.isRunning { server.terminate() }
        try? serverError.close()
    }
    static let fixtureText = "needle in the pinned compatibility fixture\nsecond line\n"
}

private struct PinnedAppRejectingRuntime: NativeChatRuntime {
    func events(for request: NativeRuntimeGenerateRequest) -> AsyncThrowingStream<NativeRuntimeEvent, Error> {
        XCTFail("Claude composition must not fall back to the local runtime")
        return AsyncThrowingStream { $0.finish(throwing: NativeRuntimeError.unsafeCapabilities) }
    }
    func cancel(requestID: String) async { XCTFail("Cancellation must reach the captured Claude runtime") }
}

/// Deliberate test-only discovery seam; execution and drain use the real owner.
private struct PinnedAppAccount: NativeClaudeAccountConnecting {
    let client: NativeClaudeAccountClient
    let dispatch: PinnedAppPreparedDispatch
    var supportsWorkspaceReads: Bool { client.supportsWorkspaceReads }
    var supportsWorkspaceMutations: Bool { client.supportsWorkspaceMutations }
    var supportsWorkspaceCommands: Bool { client.supportsWorkspaceCommands }
    func readAccount() async throws -> NativeClaudeAccountSummary? { .init(authMethod: "claude.ai", subscriptionType: "pro") }
    func login(subscription: Bool, onChallenge: @escaping @Sendable (NativeClaudeLoginChallenge) async -> Void) async throws {
        throw NativeClaudeAccountError.invalidRequest
    }
    func generateWorkspace(_ request: NativeRuntimeGenerateRequest, binding: NativeSubscriptionRunBinding,
                           onEvent: @escaping @Sendable (NativeRuntimeEvent) throws -> Void) async throws {
        await dispatch.usedLegacyWorkspace()
        try await client.generateWorkspace(request, binding: binding, onEvent: onEvent)
    }
    func reserveWorkspace(_ request: NativeRuntimeGenerateRequest,
                          binding: NativeSubscriptionRunBinding) async throws -> NativeClaudeWorkspaceReservation {
        await dispatch.usedPreparedWorkspace()
        return try await client.reserveWorkspace(request, binding: binding)
    }
    func cancelWorkspace(requestID: String) async { await client.cancelWorkspace(requestID: requestID) }
    func disconnect() async -> Bool { await client.disconnect() }
    var cleanupState: NativeRuntimeCleanupState { get async { await client.cleanupState } }
    func disconnectState() async -> NativeRuntimeCleanupState { await client.disconnectState() }
    func observeDisconnectCleanup() async -> NativeRuntimeCleanupState { await client.observeDisconnectCleanup() }
}

private actor PinnedAppPreparedDispatch {
    private var preparedWorkspace = 0
    private var legacyWorkspace = 0
    func usedPreparedWorkspace() { preparedWorkspace += 1 }
    func usedLegacyWorkspace() { legacyWorkspace += 1 }
    func snapshot() -> (preparedWorkspace: Int, legacyWorkspace: Int) { (preparedWorkspace, legacyWorkspace) }
}

private actor PinnedAppGate {
    private(set) var entered = false
    private var released = false
    private var waiter: CheckedContinuation<Void, Never>?
    func hold() async {
        entered = true
        if !released { await withCheckedContinuation { waiter = $0 } }
    }
    func release() { released = true; waiter?.resume(); waiter = nil }
}

private actor PinnedAppProfile: NativeDeviceProfileProviding {
    let owner: LocalProfileID
    var sequence: UInt64 = 0
    init(_ owner: LocalProfileID) { self.owner = owner }
    func bootstrap() -> LocalProfileID { owner }
    func mintChatMutationID(for ownerID: LocalProfileID) throws -> NativeChatMutationID {
        guard ownerID == owner else { throw NativeDeviceProfileError.ownerConflict }
        sequence += 1
        return try .init(sequence: sequence)
    }
    func readChatMutationSequence(for ownerID: LocalProfileID) async throws -> UInt64 {
        guard ownerID == owner else { throw NativeDeviceProfileError.ownerConflict }
        return sequence
    }
}
