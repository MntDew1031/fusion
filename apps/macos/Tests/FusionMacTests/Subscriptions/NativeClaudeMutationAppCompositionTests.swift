import CryptoKit
import Foundation
import FusionCore
import XCTest
@testable import FusionMac

/// Opt-in integration of the actual pinned CLI, account owner, subscription
/// runtime, native mutation owner, pane and file-backed history. Only account discovery
/// and model responses are synthetic; no existing account state is opened.
@MainActor final class NativeClaudeMutationAppCompositionTests: XCTestCase {
    func testPinnedReviewedMutationsCommitNativeReceiptsAndDurableChat() async throws {
        try await exerciseCompletion(mode: .reviewChanges)
    }
    func testPinnedFullAccessMutationsCommitNativeReceiptsAndDurableChat() async throws {
        try await exerciseCompletion(mode: .fullAccess)
    }
    private func exerciseCompletion(mode: NativeAgentApprovalMode) async throws {
        try await withHarness(mode: mode) { h in
            h.pane.draft = "Perform five native changes"
            XCTAssertTrue(h.pane.send())
            let reviewedTools = mode == .reviewChanges ? NativeSubscriptionToolCatalog.mutationNames.filter { $0 != "trashPath" } :
                ["createFile", "replaceFile", "editFile"]
            try await h.approveChanges(reviewedTools)
            try await h.wait { !h.pane.isRunning }
            XCTAssertNil(h.pane.errorMessage)
            try h.assertNativeChangesAndReceipts()
            let original = try XCTUnwrap(h.lastBinding)
            // Normal completion sets .idle after protected commit and delivery;
            // the state observer then closes the completed run's publication fence.
            XCTAssertFalse(original.publicationFence.authorize(grantID: original.configuration.grantId))
            let saved = try await h.savedThread()
            XCTAssertEqual(saved.messages.map(\.content), ["Perform five native changes", "Five native mutations verified."])
            XCTAssertEqual(saved.executions.map(\.status), [.complete])
            XCTAssertEqual(h.pane.messages.map(\.content), saved.messages.map(\.content))
            XCTAssertEqual(h.observer.messages.map(\.content), saved.messages.map(\.content))
            let child = await h.client.active, operation = await h.client.workspaceOperation
            XCTAssertNil(child); XCTAssertNil(operation)
        }
    }

    func testStopDuringPinnedMutationReviewCancelsWithoutDiskOrHistorySuccess() async throws {
        try await exerciseStopDuringReview(useReviewAction: false)
    }

    func testReviewStopActionCancelsOriginalPinnedRunWithoutDiskOrHistorySuccess() async throws {
        try await exerciseStopDuringReview(useReviewAction: true)
    }

    private func exerciseStopDuringReview(useReviewAction: Bool) async throws {
        try await withHarness(mode: .reviewChanges) { h in
            h.pane.draft = "Stop before the first native write"
            XCTAssertTrue(h.pane.send())
            try await h.wait { h.access.pendingReview != nil || !h.pane.isRunning }
            let review = try XCTUnwrap(h.access.pendingReview)
            XCTAssertEqual(review.toolName, "createFile")
            let original = try XCTUnwrap(h.lastBinding)
            if useReviewAction {
                XCTAssertFalse(h.access.stopReview(id: UUID()) { _ in
                    XCTFail("A stale review must not dispatch cancellation"); return true
                })
                XCTAssertFalse(h.access.stopReview(id: review.id) { _ in false })
                XCTAssertEqual(h.access.pendingReview?.id, review.id)
                XCTAssertTrue(original.publicationFence.authorize(grantID: original.configuration.grantId))
                XCTAssertTrue(h.access.stopReview(id: review.id) { fence in
                    XCTAssertTrue(fence === original.publicationFence)
                    XCTAssertFalse(h.observer.cancelWorkspaceRun(publicationFence: fence))
                    return h.pane.cancelWorkspaceRun(publicationFence: fence)
                })
                XCTAssertFalse(h.access.stopReview(id: review.id) { _ in
                    XCTFail("Consumed review cancellation must not replay"); return true
                })
            } else {
                h.pane.cancel()
            }
            XCTAssertFalse(original.publicationFence.authorize(grantID: original.configuration.grantId))
            try await h.wait { !h.pane.isRunning }
            // A stale approval must not revive a cancelled native operation.
            h.access.resolveReview(id: review.id, approved: true)
            XCTAssertNil(h.access.pendingReview); XCTAssertFalse(h.access.isApplying)
            XCTAssertEqual(h.releases, 0)
            XCTAssertFalse(FileManager.default.fileExists(atPath: h.workspace.appendingPathComponent("a.txt").path))
            XCTAssertFalse(FileManager.default.fileExists(atPath: h.workspace.appendingPathComponent("folder").path))
            XCTAssertFalse(try FileManager.default.contentsOfDirectory(atPath: h.workspace.path).contains { $0.hasPrefix(".fusion-agent-recovery-") })
            let saved = try await h.savedThread()
            XCTAssertEqual(saved.messages.map(\.content), ["Stop before the first native write"])
            XCTAssertEqual(saved.executions.map(\.status), [.cancelled])
            XCTAssertEqual(h.observer.messages.map(\.content), saved.messages.map(\.content))
            XCTAssertTrue(h.pane.streamingResponse.isEmpty)
            let child = await h.client.active, operation = await h.client.workspaceOperation
            XCTAssertNil(child); XCTAssertNil(operation)
            XCTAssertEqual(try h.modelRequestCount(), 1)
        }
    }

    private func withHarness(mode: NativeAgentApprovalMode,
                             _ body: (MutationAppHarness) async throws -> Void) async throws {
        guard ProcessInfo.processInfo.environment["FUSION_CLAUDE_PINNED_COMPATIBILITY"] == "1" else {
            throw XCTSkip("Set FUSION_CLAUDE_PINNED_COMPATIBILITY=1 for synthetic pinned mutation app composition")
        }
        let harness = try await MutationAppHarness.make(mode: mode)
        do { try await body(harness) }
        catch { await harness.stop(); throw error }
        await harness.stop()
    }
}

@MainActor private final class MutationAppHarness {
    let root: URL
    let workspace: URL
    let server: Process
    let serverError: FileHandle
    let client: NativeClaudeAccountClient
    let host: NativeAgentWorkspaceHost
    let approvalMode: NativeAgentApprovalMode
    let store: NativeClaudeSubscriptionStore
    let storage: NativeChatFolderThreadStorage
    let profileID: LocalProfileID
    let provider = NativeLocalModelProvider(kind: .claude, providerId: "claude", modelId: "default", baseUrl: "")
    let access: NativeAgentWorkspaceAccessStore
    let selection: ProjectSelectionContext
    let receipts = MutationAppReceipts()
    var releases = 0
    var lastBinding: NativeWorkspaceRunBinding?
    var library: NativeChatLibraryService!
    var pane: NativeChatPaneStore!
    var observer: NativeChatPaneStore!

    private init(root: URL, workspace: URL, server: Process, serverError: FileHandle,
                 client: NativeClaudeAccountClient, host: NativeAgentWorkspaceHost,
                 mode: NativeAgentApprovalMode) {
        self.root = root; self.workspace = workspace; self.server = server; self.serverError = serverError
        self.client = client; self.host = host; approvalMode = mode
        let owner = LocalProfileID(); profileID = owner
        let settings = NativeAgentApprovalSettings(); settings.setMode(mode)
        access = NativeAgentWorkspaceAccessStore(approvalSettings: settings)
        selection = ProjectSelectionContext(requestID: UUID(), windowID: UUID(), profileID: owner,
            grantID: ProjectGrantID(), grantRevision: 1, rootIdentity: host.rootIdentity,
            displayName: host.displayName, persistence: .sessionOnly)
        storage = NativeChatFolderThreadStorage(rootURL: root.appendingPathComponent("history"), owner: owner)
        let connection = MutationAppAccount(client: client)
        store = NativeClaudeSubscriptionStore(factory: { connection },
            openBrowser: { _ in XCTFail("Synthetic composition must never open sign-in"); return false })
    }

    static func make(mode: NativeAgentApprovalMode) async throws -> MutationAppHarness {
        let fm = FileManager.default
        let root = URL(fileURLWithPath: "/private/tmp/FusionClaudeMutationAppComposition-" + UUID().uuidString)
        let runtime = root.appendingPathComponent("runtime"), workspace = root.appendingPathComponent("workspace")
        try fm.createDirectory(at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        try fm.createDirectory(at: workspace, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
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
        server.arguments = [script.path, root.path, "mutations"]
        server.currentDirectoryURL = root
        server.environment = ["PATH": "/usr/bin:/bin", "HOME": root.path, "TMPDIR": root.path, "LANG": "en_US.UTF-8"]
        server.standardOutput = FileHandle.nullDevice; server.standardError = errorHandle
        try server.run()
        var harness: MutationAppHarness?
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
            let h = MutationAppHarness(root: root, workspace: workspace, server: server, serverError: errorHandle,
                client: NativeClaudeAccountClient(launch: launch, workspaceCapability: .reviewedMutations),
                host: try NativeAgentWorkspaceHost(rootURL: workspace, allowsEditing: true),
                mode: mode)
            harness = h
            XCTAssertTrue(h.client.supportsWorkspaceReads)
            XCTAssertTrue(h.client.supportsWorkspaceMutations)
            h.access.acquireMutationLease = { [weak h] _, _ in
                NativeAgentEditorMutationLease { h?.releases += 1 }
            }
            await h.access.replaceHost(h.host, selection: h.selection)
            if mode == .reviewChanges { h.access.requireApprovalForSession() }
            h.store.reconnectSavedAccount()
            try await h.wait { h.store.isConnected }
            XCTAssertTrue(h.store.workspaceReadsAvailable)
            XCTAssertTrue(h.store.workspaceMutationsAvailable)
            h.library = NativeChatLibraryService(ownerID: h.profileID,
                profile: MutationAppProfile(h.profileID), storage: h.storage)
            await h.library.load()
            let thread = try await h.library.createThread()
            let selectedRuntime = h.store.makeChatRuntime()
            let router = NativeProviderRoutingRuntime(local: MutationAppRejectingRuntime(), resolve: { kind, _ in
                guard kind == .claude else { return nil }
                return selectedRuntime
            })
            h.pane = NativeChatPaneStore(paneID: UUID(), runtime: router, provider: h.provider,
                configuration: { [weak h] in
                    guard let h else { throw NativeRuntimeError.cancelled }
                    let configuration = NativeModelConfiguration(provider: h.provider, subscriptionConnectionID: h.store.chatAdmissionID,
                        supportsSubscriptionWorkspaceReads: h.store.workspaceReadsAvailable,
                        supportsSubscriptionWorkspaceMutations: h.store.workspaceMutationsAvailable)
                    XCTAssertTrue(configuration.supportsSubscriptionWorkspaceMutations)
                    XCTAssertFalse(configuration.supportsSubscriptionWorkspaceCommands)
                    return configuration
                }, workspaceBinding: { [weak h] in
                    guard let h else { throw NativeRuntimeError.cancelled }
                    let original = try XCTUnwrap(h.access.binding(selection: h.selection, isCurrent: { true }))
                    XCTAssertEqual(original.configuration.grantId, h.host.grantID)
                    let mutations = NativeSubscriptionToolCatalog.mutationNames.filter {
                        h.approvalMode == .askForApproval || $0 != "trashPath"
                    }
                    XCTAssertEqual(Set(original.configuration.tools), Set(NativeSubscriptionToolCatalog.readNames + mutations))
                    XCTAssertFalse(original.configuration.tools.contains("runCommand"))
                    let receipts = h.receipts
                    let observed = original.observingResults { call, result in receipts.capture(call, result) }
                    XCTAssertTrue(observed.publicationFence === original.publicationFence)
                    h.lastBinding = original
                    return observed
                }, library: h.library, requiresDurableLibrary: true)
            h.observer = NativeChatPaneStore(paneID: UUID(), runtime: h.store.makeChatRuntime(),
                                             provider: h.provider, library: h.library)
            h.pane.select(threadID: thread.id); h.observer.select(threadID: thread.id)
            print("CLAUDE_PINNED_MUTATION_APP_ARTIFACT=\(root.path) mode=\(mode.rawValue)")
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
    func approveChanges(_ names: [String]) async throws {
        for name in names {
            try await wait { access.pendingReview != nil || !pane.isRunning }
            let review = try XCTUnwrap(access.pendingReview, pane.errorMessage ?? "Native mutation review did not appear")
            XCTAssertEqual(review.toolName, name)
            if name == "createFile" {
                let large = String(repeating: "é🌱\u{1}\n", count: 32768)
                XCTAssertEqual(Data(review.newText.utf8), Data(large.utf8))
                XCTAssertFalse(FileManager.default.fileExists(atPath: workspace.appendingPathComponent("a.txt").path))
            }
            access.resolveReview(id: review.id, approved: true)
        }
    }
    func assertNativeChangesAndReceipts() throws {
        let fm = FileManager.default
        XCTAssertNil(access.pendingReview); XCTAssertFalse(access.isApplying)
        XCTAssertEqual(releases, 5)
        XCTAssertEqual(try Data(contentsOf: workspace.appendingPathComponent("folder/moved.txt")), Data("edited café 🌱\n".utf8))
        XCTAssertFalse(fm.fileExists(atPath: workspace.appendingPathComponent("a.txt").path))
        XCTAssertEqual(access.mutationStatus, "Moved and verified: folder/moved.txt")
        let captures = receipts.values
        XCTAssertEqual(captures.map(\.name), NativeSubscriptionToolCatalog.mutationNames.filter { $0 != "trashPath" })
        XCTAssertTrue(captures.allSatisfy { $0.grantID == host.grantID && $0.success })
        let records = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: root.appendingPathComponent("requests.json"))) as? [[String: Any]])
        let requests = records.filter { !(($0["path"] as? String)?.contains("count_tokens") ?? true) }
        XCTAssertEqual(requests.count, 6)
        let last = try XCTUnwrap(requests.last?["file"] as? String)
        let body = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: root.appendingPathComponent(last))) as? [String: Any])
        let tools = try XCTUnwrap(body["tools"] as? [[String: Any]])
        let names = tools.compactMap { $0["name"] as? String }
        let mutations = NativeSubscriptionToolCatalog.mutationNames.filter {
            approvalMode == .askForApproval || $0 != "trashPath"
        }
        let expected = (NativeSubscriptionToolCatalog.readNames + mutations).map { "mcp__fusion__" + $0 }
        XCTAssertEqual(names.count, expected.count); XCTAssertEqual(Set(names), Set(expected))
        let transcript = try XCTUnwrap(body["messages"] as? [[String: Any]])
        let results = transcript.flatMap { $0["content"] as? [[String: Any]] ?? [] }.filter { $0["type"] as? String == "tool_result" }
        XCTAssertEqual(results.count, 5)
        guard results.count == 5, captures.count == 5 else { throw NativeRuntimeError.unsafeCapabilities }
        for (index, result) in results.enumerated() {
            let blocks = try XCTUnwrap(result["content"] as? [[String: String]])
            XCTAssertEqual(blocks.count, 1)
            XCTAssertEqual(Data(try XCTUnwrap(blocks.first?["text"]).utf8), captures[index].bytes)
            let receipt = try XCTUnwrap(JSONSerialization.jsonObject(with: captures[index].bytes) as? [String: Any])
            let recovery = try XCTUnwrap(receipt["recoveryPath"] as? String)
            XCTAssertTrue(fm.fileExists(atPath: workspace.appendingPathComponent(recovery).appendingPathComponent("verified.json").path))
            if index == 0 {
                let bytes = Data(String(repeating: "é🌱\u{1}\n", count: 32768).utf8)
                XCTAssertEqual(bytes.count, 262144)
                XCTAssertEqual(receipt["byteCount"] as? Int, bytes.count)
                XCTAssertEqual(receipt["sha256"] as? String, SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined())
            }
        }
    }
    func stop() async {
        pane?.cancel()
        await store.disconnect()
        let drained = await client.disconnect()
        XCTAssertTrue(drained)
        if let pane { try? await wait { !pane.isRunning }; pane.retire() }
        observer?.retire()
        access.disconnect()
        await host.revoke()
        try? Data().write(to: root.appendingPathComponent("stop-server"))
        if server.isRunning { server.terminate() }
        try? serverError.close()
    }
}

private struct MutationAppRejectingRuntime: NativeChatRuntime {
    func events(for request: NativeRuntimeGenerateRequest) -> AsyncThrowingStream<NativeRuntimeEvent, Error> {
        XCTFail("Claude composition must not fall back to the local runtime")
        return AsyncThrowingStream { $0.finish(throwing: NativeRuntimeError.unsafeCapabilities) }
    }
    func cancel(requestID: String) async { XCTFail("Cancellation must reach the captured Claude runtime") }
}

/// Deliberate test-only discovery seam; execution and drain use the real owner.
private struct MutationAppAccount: NativeClaudeAccountConnecting {
    let client: NativeClaudeAccountClient
    var supportsWorkspaceReads: Bool { client.supportsWorkspaceReads }
    var supportsWorkspaceMutations: Bool { client.supportsWorkspaceMutations }
    func readAccount() async throws -> NativeClaudeAccountSummary? { .init(authMethod: "claude.ai", subscriptionType: "pro") }
    func login(subscription: Bool, onChallenge: @escaping @Sendable (NativeClaudeLoginChallenge) async -> Void) async throws {
        throw NativeClaudeAccountError.invalidRequest
    }
    func generateWorkspace(_ request: NativeRuntimeGenerateRequest, binding: NativeSubscriptionRunBinding,
                           onEvent: @escaping @Sendable (NativeRuntimeEvent) throws -> Void) async throws {
        try await client.generateWorkspace(request, binding: binding, onEvent: onEvent)
    }
    func reserveWorkspace(_ request: NativeRuntimeGenerateRequest,
                          binding: NativeSubscriptionRunBinding) async throws -> NativeClaudeWorkspaceReservation {
        try await client.reserveWorkspace(request, binding: binding)
    }
    func cancelWorkspace(requestID: String) async { await client.cancelWorkspace(requestID: requestID) }
    func disconnect() async -> Bool { await client.disconnect() }
    var cleanupState: NativeRuntimeCleanupState { get async { await client.cleanupState } }
    func disconnectState() async -> NativeRuntimeCleanupState { await client.disconnectState() }
    func observeDisconnectCleanup() async -> NativeRuntimeCleanupState { await client.observeDisconnectCleanup() }
}

private actor MutationAppProfile: NativeDeviceProfileProviding {
    let owner: LocalProfileID
    var sequence: UInt64 = 0
    init(_ owner: LocalProfileID) { self.owner = owner }
    func bootstrap() -> LocalProfileID { owner }
    func mintChatMutationID(for ownerID: LocalProfileID) throws -> NativeChatMutationID {
        guard ownerID == owner else { throw NativeDeviceProfileError.ownerConflict }
        sequence += 1
        return try .init(sequence: sequence)
    }
}

private final class MutationAppReceipts: @unchecked Sendable {
    struct Capture { let name: String; let grantID: String; let success: Bool; let bytes: Data }
    private let lock = NSLock()
    private var storage: [Capture] = []
    var values: [Capture] { lock.withLock { storage } }
    func capture(_ call: NativeWorkspaceToolCall, _ result: NativeWorkspaceToolResult) {
        lock.withLock { storage.append(Capture(name: call.toolName, grantID: call.grantID,
            success: result.success, bytes: Data(result.output.utf8))) }
    }
}
