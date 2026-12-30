import CryptoKit
import Foundation
import FusionCore
import XCTest
@testable import FusionMac

/// Actual pinned CLI, connected account store, router, pane, native offline command
/// owner and file-backed history. Only account discovery and model responses are synthetic.
@MainActor final class NativeClaudeCommandAppCompositionTests: XCTestCase {
    func testPinnedReviewedCommandsPreserveNativeOutputPreviewsAndDurableChat() async throws {
        try await exerciseCompletion(mode: .reviewChanges)
    }
    func testPinnedFullAccessCommandsPreserveNativeOutputPreviewsAndDurableChat() async throws {
        try await exerciseCompletion(mode: .fullAccess)
    }
    private func exerciseCompletion(mode: NativeAgentApprovalMode) async throws {
        try await withHarness(mode: mode) { h in
            let admission = try XCTUnwrap(h.store.chatAdmissionID)
            h.pane.draft = "Execute six native command fixture calls"
            XCTAssertTrue(h.pane.send())
            if mode == .reviewChanges { try await h.approveTheOnlyWriteCommand() }
            try await h.wait { !h.pane.isRunning }
            try h.assertNativeCommandsAndReceipts()
            let original = try XCTUnwrap(h.lastBinding)
            XCTAssertNil(h.pane.errorMessage)
            // Successful protected history publication precedes idle, which closes the run fence.
            XCTAssertFalse(original.publicationFence.authorize(grantID: original.configuration.grantId))
            let saved = try await h.savedThread()
            XCTAssertEqual(saved.messages.map(\.content), ["Execute six native command fixture calls", "Native commands verified."])
            XCTAssertEqual(saved.executions.map(\.status), [.complete])
            XCTAssertEqual(h.pane.messages.map(\.content), saved.messages.map(\.content))
            XCTAssertEqual(h.observer.messages.map(\.content), saved.messages.map(\.content))
            let child = await h.client.active, operation = await h.client.workspaceOperation
            XCTAssertNil(child); XCTAssertNil(operation)
            XCTAssertEqual(h.store.chatAdmissionID, admission)

            h.pane.draft = "Verify original account reuse."
            XCTAssertTrue(h.pane.send())
            try await h.wait { !h.pane.isRunning }
            XCTAssertNil(h.pane.errorMessage)
            let reused = try await h.savedThread()
            XCTAssertEqual(reused.messages.map(\.content), saved.messages.map(\.content) + ["Verify original account reuse.", "Account reused."])
            XCTAssertEqual(reused.executions.map(\.status), [.complete, .complete])
            XCTAssertEqual(h.observer.messages.map(\.content), reused.messages.map(\.content))
            XCTAssertEqual(h.store.chatAdmissionID, admission)
            XCTAssertEqual(h.receipts.values.count, 6); XCTAssertEqual(h.releases, mode == .reviewChanges ? 1 : 5)
            XCTAssertEqual(Data(try XCTUnwrap(h.access.lastCommandOutput).utf8), CommandAppHarness.fullOutputLimit)
            XCTAssertFalse(FileManager.default.fileExists(atPath: h.root.appendingPathComponent("fixture-error.txt").path))
        }
    }

    func testStopDuringPinnedCommandReviewCancelsWithoutLaunchOrDurableAssistant() async throws {
        try await withHarness(mode: .reviewChanges) { h in
            h.pane.draft = "Stop before the first native command"
            XCTAssertTrue(h.pane.send())
            try await h.wait { h.access.pendingCommandReview != nil || !h.pane.isRunning }
            let review = try XCTUnwrap(h.access.pendingCommandReview, h.pane.errorMessage ?? "Command review did not appear")
            let original = try XCTUnwrap(h.lastBinding)
            XCTAssertTrue(h.access.stopReview(id: review.id) { fence in
                XCTAssertTrue(fence === original.publicationFence)
                XCTAssertFalse(h.observer.cancelWorkspaceRun(publicationFence: fence))
                return h.pane.cancelWorkspaceRun(publicationFence: fence)
            })
            XCTAssertFalse(original.publicationFence.authorize(grantID: original.configuration.grantId))
            try await h.wait { !h.pane.isRunning }
            h.access.resolveReview(id: review.id, approved: true)
            XCTAssertNil(h.access.pendingCommandReview); XCTAssertFalse(h.access.isApplying)
            XCTAssertEqual(h.releases, 0); XCTAssertNil(h.access.lastCommandOutput)
            XCTAssertFalse(FileManager.default.fileExists(atPath: h.workspace.appendingPathComponent("marker.txt").path))
            XCTAssertFalse(h.receipts.values.contains { $0.result.success })
            let saved = try await h.savedThread()
            XCTAssertEqual(saved.messages.map(\.content), ["Stop before the first native command"])
            XCTAssertEqual(saved.executions.map(\.status), [.cancelled])
            XCTAssertEqual(h.observer.messages.map(\.content), saved.messages.map(\.content))
            XCTAssertTrue(h.pane.streamingResponse.isEmpty)
            let child = await h.client.active, operation = await h.client.workspaceOperation
            XCTAssertNil(child); XCTAssertNil(operation)
            XCTAssertEqual(try h.modelRequestCount(), 1)
        }
    }

    private func withHarness(mode: NativeAgentApprovalMode,
                             _ body: (CommandAppHarness) async throws -> Void) async throws {
        guard ProcessInfo.processInfo.environment["FUSION_CLAUDE_PINNED_COMPATIBILITY"] == "1" else {
            throw XCTSkip("Set FUSION_CLAUDE_PINNED_COMPATIBILITY=1 for synthetic pinned command app composition")
        }
        let harness = try await CommandAppHarness.make(mode: mode)
        do { try await body(harness) }
        catch { await harness.stop(); throw error }
        await harness.stop()
    }
}

@MainActor private final class CommandAppHarness {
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
    let receipts = CommandAppReceipts()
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
        let connection = CommandAppAccount(client: client)
        store = NativeClaudeSubscriptionStore(factory: { connection },
            openBrowser: { _ in XCTFail("Synthetic composition must never open sign-in"); return false })
    }

    static func make(mode: NativeAgentApprovalMode) async throws -> CommandAppHarness {
        let fm = FileManager.default
        let root = URL(fileURLWithPath: "/private/tmp/FusionClaudeCommandAppComposition-" + UUID().uuidString)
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
            .appendingPathComponent("Fixtures/claude_command_pinned_server.py")
        let errorURL = root.appendingPathComponent("server-stderr.txt")
        try Data().write(to: errorURL)
        let errorHandle = try FileHandle(forWritingTo: errorURL)
        let server = Process()
        server.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        server.arguments = [script.path, root.path, "commands"]
        server.currentDirectoryURL = root
        server.environment = ["PATH": "/usr/bin:/bin", "HOME": root.path, "TMPDIR": root.path, "LANG": "en_US.UTF-8"]
        server.standardOutput = FileHandle.nullDevice; server.standardError = errorHandle
        try server.run()
        var harness: CommandAppHarness?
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
            let h = CommandAppHarness(root: root, workspace: workspace, server: server, serverError: errorHandle,
                client: NativeClaudeAccountClient(launch: launch, workspaceCapability: .reviewedCommands),
                host: try NativeAgentWorkspaceHost(rootURL: workspace, allowsEditing: true),
                mode: mode)
            harness = h
            XCTAssertTrue(h.client.supportsWorkspaceReads)
            XCTAssertTrue(h.client.supportsWorkspaceMutations)
            XCTAssertTrue(h.client.supportsWorkspaceCommands)
            h.access.acquireCommandLease = { [weak h] _ in
                NativeAgentEditorMutationLease { h?.releases += 1 }
            }
            let commands = try NativeAgentCommandHost(rootURL: workspace, grantID: h.host.grantID)
            await h.access.replaceHost(h.host, selection: h.selection, commands: commands)
            if mode == .reviewChanges { h.access.requireApprovalForSession() }
            h.store.reconnectSavedAccount()
            try await h.wait { h.store.isConnected }
            XCTAssertTrue(h.store.workspaceReadsAvailable)
            XCTAssertTrue(h.store.workspaceMutationsAvailable)
            XCTAssertTrue(h.store.workspaceCommandsAvailable)
            h.library = NativeChatLibraryService(ownerID: h.profileID,
                profile: CommandAppProfile(h.profileID), storage: h.storage)
            await h.library.load()
            let thread = try await h.library.createThread()
            let selectedRuntime = h.store.makeChatRuntime()
            let router = NativeProviderRoutingRuntime(local: CommandAppRejectingRuntime(), resolve: { kind, _ in
                guard kind == .claude else { return nil }
                return selectedRuntime
            })
            h.pane = NativeChatPaneStore(paneID: UUID(), runtime: router, provider: h.provider,
                configuration: { [weak h] in
                    guard let h else { throw NativeRuntimeError.cancelled }
                    let configuration = NativeModelConfiguration(provider: h.provider, subscriptionConnectionID: h.store.chatAdmissionID,
                        supportsSubscriptionWorkspaceReads: h.store.workspaceReadsAvailable,
                        supportsSubscriptionWorkspaceMutations: h.store.workspaceMutationsAvailable,
                        supportsSubscriptionWorkspaceCommands: h.store.workspaceCommandsAvailable)
                    XCTAssertTrue(configuration.supportsSubscriptionWorkspaceMutations)
                    XCTAssertTrue(configuration.supportsSubscriptionWorkspaceCommands)
                    return configuration
                }, workspaceBinding: { [weak h] in
                    guard let h else { throw NativeRuntimeError.cancelled }
                    let original = try XCTUnwrap(h.access.binding(selection: h.selection, isCurrent: { true }))
                    XCTAssertEqual(original.configuration.grantId, h.host.grantID)
                    let mutations = NativeSubscriptionToolCatalog.mutationNames.filter {
                        h.approvalMode == .askForApproval || $0 != "trashPath"
                    }
                    XCTAssertEqual(Set(original.configuration.tools), Set(NativeSubscriptionToolCatalog.readNames + mutations + ["runCommand"]))
                    XCTAssertTrue(original.configuration.tools.contains("runCommand"))
                    let receipts = h.receipts
                    let observed = original.observingResults { call, result in receipts.capture(call, result) }
                    XCTAssertTrue(observed.publicationFence === original.publicationFence)
                    h.lastBinding = original
                    return observed
                }, library: h.library, requiresDurableLibrary: true)
            h.observer = NativeChatPaneStore(paneID: UUID(), runtime: h.store.makeChatRuntime(),
                                             provider: h.provider, library: h.library)
            h.pane.select(threadID: thread.id); h.observer.select(threadID: thread.id)
            print("CLAUDE_PINNED_COMMAND_APP_ARTIFACT=\(root.path) mode=\(mode.rawValue)")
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
    func approveTheOnlyWriteCommand() async throws {
        try await wait { access.pendingCommandReview != nil || !pane.isRunning }
        let review = try XCTUnwrap(access.pendingCommandReview, pane.errorMessage ?? "Native command review did not appear")
        XCTAssertEqual(Data(review.command.utf8), Data(try XCTUnwrap(Self.commands.first).utf8))
        XCTAssertEqual(review.workingDirectory, ".")
        XCTAssertEqual(review.timeoutSeconds, 5)
        XCTAssertTrue(review.projectWriteDeniedBeforeApproval)
        XCTAssertEqual(releases, 0)
        XCTAssertFalse(access.isApplying)
        XCTAssertFalse(FileManager.default.fileExists(atPath: workspace.appendingPathComponent("marker.txt").path))
        access.resolveReview(id: review.id, approved: true)
    }
    func assertNativeCommandsAndReceipts() throws {
        XCTAssertNil(access.pendingCommandReview); XCTAssertFalse(access.isApplying)
        XCTAssertEqual(releases, approvalMode == .reviewChanges ? 1 : 5)
        XCTAssertEqual(try Data(contentsOf: workspace.appendingPathComponent("marker.txt")), Data(Self.marker.utf8))
        let native = receipts.values
        try validateNativeReceipts(native)
        XCTAssertEqual(Data(try XCTUnwrap(access.lastCommandOutput).utf8), Self.fullOutputLimit)
        let original = try XCTUnwrap(lastBinding)
        for entry in native {
            XCTAssertEqual(entry.call.grantID, host.grantID)
            XCTAssertTrue(entry.result.publicationFence === original.publicationFence)
        }
        try validateCapturedRequests(root: root, native: native, binding: original, commandsExecuted: true)
    }
    private func validateNativeReceipts(_ native: [CommandAppReceipts.Entry]) throws {
        guard native.count == 6 else { throw NativeSubscriptionToolError.invalidResult }
        XCTAssertEqual(native.map { $0.call.toolName }, ["runCommand", "readFile", "runCommand", "runCommand", "runCommand", "runCommand"])
        XCTAssertEqual(native.map { $0.result.success }, [true, true, false, false, false, false])
        for (index, item) in native.enumerated() where index != 1 {
            let receipt = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(item.result.output.utf8)) as? [String: Any])
            XCTAssertEqual(receipt["launched"] as? Bool, true)
            XCTAssertEqual(receipt["cleanupIncomplete"] as? Bool, false)
            XCTAssertEqual(receipt["workspaceChanged"] as? Bool, false)
            switch index {
            case 0:
                XCTAssertEqual(receipt["status"] as? String, "completed")
                XCTAssertEqual(receipt["exitCode"] as? Int, 0)
                XCTAssertEqual(receipt["output"] as? String, Self.marker)
            case 2:
                XCTAssertEqual(receipt["status"] as? String, "completed")
                XCTAssertEqual(receipt["exitCode"] as? Int, 7)
                XCTAssertEqual(receipt["output"] as? String, "nonzero-output")
            case 3:
                XCTAssertEqual(receipt["status"] as? String, "timedOut")
                XCTAssertEqual(receipt["timedOut"] as? Bool, true)
                XCTAssertEqual(receipt["output"] as? String, "timeout-output")
            case 4:
                XCTAssertEqual(receipt["status"] as? String, "completed")
                XCTAssertEqual(receipt["exitCode"] as? Int, 7)
                XCTAssertEqual(receipt["truncated"] as? Bool, false)
                XCTAssertEqual(Data(try XCTUnwrap(receipt["output"] as? String).utf8), Data(String(repeating: "0123456789", count: 2000).utf8))
            case 5:
                XCTAssertEqual(receipt["status"] as? String, "outputLimit")
                XCTAssertEqual(receipt["truncated"] as? Bool, true)
                XCTAssertEqual(Data(try XCTUnwrap(receipt["output"] as? String).utf8),
                               Self.fullOutputLimit)
            default: XCTFail("Unexpected command position")
            }
        }
    }

    private func validateCapturedRequests(root: URL, native: [CommandAppReceipts.Entry], binding: NativeWorkspaceRunBinding, commandsExecuted: Bool) throws {
        let records = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: root.appendingPathComponent("requests.json"))) as? [[String: Any]])
        let messages = records.filter { !(($0["path"] as? String)?.contains("count_tokens") ?? true) }
        XCTAssertEqual(messages.count, native.count + 1)
        for (requestIndex, record) in messages.enumerated() {
            let file = try XCTUnwrap(record["file"] as? String)
            let body = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: root.appendingPathComponent(file))) as? [String: Any])
            let tools = try XCTUnwrap(body["tools"] as? [[String: Any]])
            let names = tools.compactMap { $0["name"] as? String }
            let mutations = NativeSubscriptionToolCatalog.mutationNames.filter {
                approvalMode == .askForApproval || $0 != "trashPath"
            }
            let expected = (NativeSubscriptionToolCatalog.readNames + mutations + ["runCommand"]).map { "mcp__fusion__" + $0 }
            XCTAssertEqual(names.sorted(), expected.sorted(), "No vendor Bash or foreign command capability")
            let transcript = try XCTUnwrap(body["messages"] as? [[String: Any]])
            let results = transcript.flatMap { $0["content"] as? [[String: Any]] ?? [] }.filter { $0["type"] as? String == "tool_result" }
            XCTAssertEqual(results.count, requestIndex)
            for (index, result) in results.enumerated() {
                guard index < native.count else { throw NativeSubscriptionToolError.invalidResult }
                let entry = native[index]
                XCTAssertEqual(result["tool_use_id"] as? String, "toolu_command_\(index + 1)")
                XCTAssertEqual(result["is_error"] as? Bool ?? false, !entry.result.success)
                if !entry.result.success {
                    // Pinned CLI uses Anthropic's string form for MCP failures;
                    // exact native bytes still own the result and error flag.
                    let text = try XCTUnwrap(result["content"] as? String)
                    let projection = try NativeSubscriptionToolProjection.make(call: entry.call, result: entry.result,
                        configuration: binding.configuration, expectedPublicationFence: binding.publicationFence,
                        strategy: .claudeCommandReceipt, capability: .reviewedCommands,
                        commandExecuted: commandsExecuted)
                    XCTAssertFalse(projection.nativeSuccess)
                    XCTAssertEqual(projection.sourceReceiptUTF8, Data(entry.result.output.utf8))
                    XCTAssertEqual(projection.sourceReceiptSHA256, Data(SHA256.hash(data: Data(entry.result.output.utf8))))
                    XCTAssertEqual(projection.textBlocks.count, 1)
                    XCTAssertEqual(Data(text.utf8), Data(try XCTUnwrap(projection.textBlocks.first).utf8),
                                   "Echo must preserve the exact immutable native-derived representation")
                    if entry.result.output.utf16.count > 9000 {
                        try validatePreview(text, original: entry.result.output)
                    } else {
                        XCTAssertEqual(Data(text.utf8), Data(entry.result.output.utf8), "Small failures remain exact native receipt text")
                    }
                    continue
                }
                let blocks = try XCTUnwrap(result["content"] as? [[String: String]])
                XCTAssertTrue(blocks.allSatisfy { $0["type"] == "text" })
                if entry.call.toolName == "readFile" {
                    XCTAssertEqual(blocks.count, 2)
                    let receipt = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(entry.result.output.utf8)) as? [String: Any])
                    let text = try XCTUnwrap(receipt["text"] as? String)
                    let metadata = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(try XCTUnwrap(blocks.first?["text"]).utf8)) as? [String: Any])
                    XCTAssertEqual(metadata["path"] as? String, "marker.txt")
                    XCTAssertEqual(metadata["byteCount"] as? Int, text.utf8.count)
                    XCTAssertEqual(metadata["sha256"] as? String, SHA256.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined())
                    XCTAssertEqual(Data(try XCTUnwrap(blocks.last?["text"]).utf8), Data(text.utf8))
                } else {
                    XCTAssertEqual(blocks.count, 1)
                    XCTAssertEqual(Data(try XCTUnwrap(blocks.first?["text"]).utf8), Data(entry.result.output.utf8),
                                   "Exact native receipt must survive every cumulative CLI continuation")
                }
            }
        }
    }

    /// Independent semantic checks against the retained original receipt, in
    /// addition to exact-byte comparison with production projection construction.
    private func validatePreview(_ text: String, original: String) throws {
        XCTAssertLessThanOrEqual(text.utf16.count, 9000)
        let summary = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any])
        let receipt = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(original.utf8)) as? [String: Any])
        let extra: Set<String> = ["representation", "version", "nativeSuccess", "sourceReceiptUTF8Bytes", "sourceReceiptSHA256", "outputPreview", "notice"]
        XCTAssertEqual(Set(summary.keys), Set(receipt.keys).subtracting(["output"]).union(extra))
        XCTAssertEqual(summary["representation"] as? String, "fusion.commandFailurePreview")
        XCTAssertEqual(summary["version"] as? Int, 1)
        XCTAssertEqual(summary["nativeSuccess"] as? Bool, false)
        for (key, value) in receipt where key != "output" {
            if let value = value as? String {
                XCTAssertEqual(Data(try XCTUnwrap(summary[key] as? String).utf8), Data(value.utf8), "Original field \(key) changed")
            } else {
                XCTAssertEqual(summary[key] as? NSNumber, value as? NSNumber, "Original field \(key) changed")
            }
        }
        let source = Data(original.utf8)
        XCTAssertEqual(summary["sourceReceiptUTF8Bytes"] as? Int, source.count)
        XCTAssertEqual(summary["sourceReceiptSHA256"] as? String, Self.hash(source))
        let notice = try XCTUnwrap(summary["notice"] as? String).lowercased()
        XCTAssertTrue(notice.contains("omitted") && notice.contains("latest"))
        let preview = try XCTUnwrap(summary["outputPreview"] as? [String: Any])
        XCTAssertEqual(Set(preview.keys), ["prefix", "suffix", "capturedUTF8Bytes", "includedUTF8Bytes", "omittedUTF8Bytes", "capturedSHA256", "previewTruncated"])
        let captured = Data(try XCTUnwrap(receipt["output"] as? String).utf8)
        let prefix = Data(try XCTUnwrap(preview["prefix"] as? String).utf8)
        let suffix = Data(try XCTUnwrap(preview["suffix"] as? String).utf8)
        XCTAssertFalse(prefix.isEmpty); XCTAssertFalse(suffix.isEmpty)
        XCTAssertTrue(captured.starts(with: prefix))
        XCTAssertEqual(Data(captured.suffix(suffix.count)), suffix)
        XCTAssertLessThanOrEqual(prefix.count + suffix.count, captured.count, "Samples must not overlap")
        XCTAssertEqual(preview["capturedUTF8Bytes"] as? Int, captured.count)
        XCTAssertEqual(preview["includedUTF8Bytes"] as? Int, prefix.count + suffix.count)
        XCTAssertEqual(preview["omittedUTF8Bytes"] as? Int, captured.count - prefix.count - suffix.count)
        XCTAssertGreaterThan(captured.count - prefix.count - suffix.count, 0)
        XCTAssertEqual(preview["capturedSHA256"] as? String, Self.hash(captured))
        XCTAssertEqual(preview["previewTruncated"] as? Bool, true)
    }
    private static func hash(_ value: Data) -> String {
        SHA256.hash(data: value).map { String(format: "%02x", $0) }.joined()
    }

    static let fullOutputLimit = Data(String(repeating: "abcdefghijklmnopqrstuvwxyz0123456789", count: 1821).utf8.prefix(65536))
    private static let marker = "native-command-café-🌱\n"
    private static let commands = [
        "printf 'native-command-café-🌱\\n' > marker.txt; cat marker.txt",
        "printf nonzero-output; exit 7",
        "printf timeout-output; sleep 30",
        "i=0; while [ $i -lt 2000 ]; do printf 0123456789; i=$((i + 1)); done; exit 7",
        "while :; do printf 'abcdefghijklmnopqrstuvwxyz0123456789'; done",
    ]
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

private struct CommandAppRejectingRuntime: NativeChatRuntime {
    func events(for request: NativeRuntimeGenerateRequest) -> AsyncThrowingStream<NativeRuntimeEvent, Error> {
        XCTFail("Claude composition must not fall back to the local runtime")
        return AsyncThrowingStream { $0.finish(throwing: NativeRuntimeError.unsafeCapabilities) }
    }
    func cancel(requestID: String) async { XCTFail("Cancellation must reach the captured Claude runtime") }
}

/// Deliberate test-only discovery seam; execution and drain use the real owner.
private struct CommandAppAccount: NativeClaudeAccountConnecting {
    let client: NativeClaudeAccountClient
    var supportsWorkspaceReads: Bool { client.supportsWorkspaceReads }
    var supportsWorkspaceMutations: Bool { client.supportsWorkspaceMutations }
    var supportsWorkspaceCommands: Bool { client.supportsWorkspaceCommands }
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

private actor CommandAppProfile: NativeDeviceProfileProviding {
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

private final class CommandAppReceipts: @unchecked Sendable {
    struct Entry { let call: NativeWorkspaceToolCall; let result: NativeWorkspaceToolResult }
    private let lock = NSLock()
    private var storage: [Entry] = []
    var values: [Entry] { lock.withLock { storage } }
    func capture(_ call: NativeWorkspaceToolCall, _ result: NativeWorkspaceToolResult) {
        lock.withLock { storage.append(.init(call: call, result: result)) }
    }
}
