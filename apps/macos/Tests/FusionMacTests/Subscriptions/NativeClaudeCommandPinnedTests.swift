import CryptoKit
import Foundation
import FusionCore
import XCTest
@testable import FusionMac

/// Unchanged pinned CLI -> loopback fixture -> original native access binding
/// -> real offline command worker. No provider credentials or live model calls.
@MainActor final class NativeClaudeCommandPinnedTests: XCTestCase {
    func testPinnedReviewedCommandsPreserveNativeFailureReceiptsBeyondGenerationReview() async throws {
        try await exercise(mode: .reviewChanges)
    }
    func testPinnedFullAccessCommandsPreserveSameNativeReceiptsAndAccountReuse() async throws {
        try await exercise(mode: .fullAccess)
    }
    func testPinnedDeclinedCommandNeverLaunchesAndPublishesExactRefusal() async throws {
        try await exercise(mode: .reviewChanges, declined: true)
    }

    private func exercise(mode: NativeAgentApprovalMode, declined: Bool = false) async throws {
        guard ProcessInfo.processInfo.environment["FUSION_CLAUDE_PINNED_COMPATIBILITY"] == "1" else {
            throw XCTSkip("Opt-in pinned Claude with disposable state and loopback model")
        }
        let fm = FileManager.default
        let root = URL(fileURLWithPath: "/private/tmp/FusionClaudeCommandPinned-" + UUID().uuidString)
        let project = root.appendingPathComponent("project"), runtime = root.appendingPathComponent("runtime")
        try fm.createDirectory(at: project, withIntermediateDirectories: true)
        let base = try NativeClaudeLegacyPinnedFixture.prepare(stateRoot: runtime)
        let script = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("Fixtures/claude_command_pinned_server.py")
        let server = Process()
        server.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        server.arguments = [script.path, root.path, declined ? "decline" : "commands"]
        server.environment = ["PATH": "/usr/bin:/bin", "HOME": root.path, "TMPDIR": root.path, "LANG": "en_US.UTF-8"]
        server.currentDirectoryURL = root
        server.standardOutput = FileHandle.nullDevice
        server.standardError = FileHandle.nullDevice
        try server.run()
        defer { if server.isRunning { server.terminate() } }
        try await wait { fm.fileExists(atPath: root.appendingPathComponent("port").path) || !server.isRunning }
        let port = try XCTUnwrap(Int(String(contentsOf: root.appendingPathComponent("port"), encoding: .utf8)))
        guard (1...65535).contains(port) else { throw NativeRuntimeError.unsafeCapabilities }
        let loopback = NativeClaudeAccountLaunch.profile.replacingOccurrences(
            of: "(allow network-outbound (remote ip \"*:*\"))", with: "(allow network-outbound (remote ip \"localhost:*\"))")
        guard loopback != NativeClaudeAccountLaunch.profile else { throw NativeRuntimeError.unsafeCapabilities }
        let vendor = NativeClaudeLegacyPinnedFixture.executable
        let launch = NativeClaudeAccountLaunch(directory: base.directory, environment: base.environment,
            prefixArguments: ["-D", "RUNTIME=" + runtime.path, "-D", "EXECUTABLE=" + vendor.path,
                "-p", loopback + "\n(allow process-exec (literal \"/usr/bin/env\"))\n", "/usr/bin/env",
                "ANTHROPIC_API_KEY=fixture-not-a-real-key", "ANTHROPIC_BASE_URL=http://127.0.0.1:\(port)", vendor.path],
            lease: base.lease, protocolProfile: .pinned2_1_133)
        let client = NativeClaudeAccountClient(launch: launch, workspaceCapability: .reviewedCommands)
        let settings = NativeAgentApprovalSettings(); settings.setMode(mode)
        let access = NativeAgentWorkspaceAccessStore(approvalSettings: settings)
        var releases = 0
        access.acquireCommandLease = { _ in NativeAgentEditorMutationLease { releases += 1 } }
        let host = try NativeAgentWorkspaceHost(rootURL: project, allowsEditing: true)
        let commands = try NativeAgentCommandHost(rootURL: project, grantID: host.grantID)
        let selection = ProjectSelectionContext(requestID: UUID(), windowID: UUID(), profileID: LocalProfileID(), grantID: ProjectGrantID(),
            grantRevision: 1, rootIdentity: host.rootIdentity, displayName: host.displayName, persistence: .sessionOnly)
        await access.replaceHost(host, selection: selection, commands: commands)
        if mode == .reviewChanges { access.requireApprovalForSession() }
        let receipts = ClaudePinnedCommandReceipts()
        let original = try XCTUnwrap(access.binding(selection: selection, isCurrent: { true }))
        let observed = original.observingResults { call, result in receipts.capture(call, result) }
        let connection = UUID().uuidString
        let request = try NativeRuntimeGenerateRequest(prompt: "Execute the native command fixture", provider: .init(kind: .claude,
            providerId: "claude", modelId: "default", baseUrl: ""), timeout: .seconds(10), maximumOutputTokens: 1024,
            subscriptionConnectionID: connection)
        let binding = NativeSubscriptionRunBinding(requestID: request.requestID, subscriptionConnectionID: connection,
            workspace: observed, isCurrent: { original.publicationFence.authorize(grantID: original.configuration.grantId) })
        let events = ClaudePinnedCommandEvents()
        let task = Task {
            defer { events.finish() }
            try await client.generateWorkspace(request, binding: binding) { events.append($0) }
        }
        do {
            if mode == .reviewChanges {
                let expected = declined ? ["printf forbidden > forbidden.txt"] : Self.commands
                for (index, command) in expected.enumerated() {
                    try await wait { access.pendingCommandReview != nil || events.finished }
                    if events.finished { try await task.value }
                    let review = try XCTUnwrap(access.pendingCommandReview)
                    XCTAssertEqual(Data(review.command.utf8), Data(command.utf8))
                    XCTAssertEqual(review.workingDirectory, ".")
                    XCTAssertEqual(review.timeoutSeconds, declined ? 30 : [5, 30, 1, 5, 5][index])
                    if index == 0 {
                        XCTAssertEqual(releases, 0)
                        XCTAssertFalse(fm.fileExists(atPath: project.appendingPathComponent(declined ? "forbidden.txt" : "marker.txt").path))
                        if !declined {
                            try await Task.sleep(for: request.timeout + .seconds(1))
                            XCTAssertFalse(events.finished)
                            XCTAssertEqual(access.pendingCommandReview?.id, review.id)
                            XCTAssertTrue(original.publicationFence.authorize(grantID: original.configuration.grantId))
                        }
                    } else {
                        // The prior command has physically settled before the
                        // next command can obtain review or an editor hold.
                        XCTAssertEqual(releases, index)
                        XCTAssertFalse(access.isApplying)
                        XCTAssertEqual(try Data(contentsOf: project.appendingPathComponent("marker.txt")), Data(Self.marker.utf8))
                    }
                    access.resolveReview(id: review.id, approved: !declined)
                }
            }
            try await task.value
            XCTAssertNil(access.pendingCommandReview); XCTAssertFalse(access.isApplying)
            XCTAssertEqual(releases, declined ? 0 : 5)
            XCTAssertEqual(events.values.last, .completed(text: declined ? "Command declined without execution." : "Native commands verified.",
                                                         finishReason: "stop", usage: nil))
            let native = receipts.values
            XCTAssertEqual(native.count, declined ? 1 : 6)
            if declined {
                XCTAssertFalse(fm.fileExists(atPath: project.appendingPathComponent("forbidden.txt").path))
                XCTAssertFalse(try XCTUnwrap(native.first).result.success)
                XCTAssertEqual(try XCTUnwrap(native.first).result.output, "The command was declined. No command was launched.")
            } else {
                XCTAssertEqual(try Data(contentsOf: project.appendingPathComponent("marker.txt")), Data(Self.marker.utf8))
                try validateNativeReceipts(native)
                XCTAssertEqual(Data(try XCTUnwrap(access.lastCommandOutput).utf8), Self.fullOutputLimit,
                               "Provider preview must not replace the full latest native command output")
            }
            for entry in native {
                XCTAssertEqual(entry.call.grantID, original.configuration.grantId)
                XCTAssertTrue(entry.result.publicationFence === original.publicationFence)
            }
            try validateCapturedRequests(root: root, native: native, binding: original, commandsExecuted: !declined)
            XCTAssertTrue(original.publicationFence.authorize(grantID: original.configuration.grantId))
            let active = await client.active
            XCTAssertNil(active)

            // A separate explicit turn must reacquire the same original account
            // after both vendor and native command ownership have settled.
            let followup = try NativeRuntimeGenerateRequest(prompt: "Verify original account reuse.", provider: request.provider,
                timeout: .seconds(10), maximumOutputTokens: 1024, subscriptionConnectionID: connection)
            let reused = ClaudePinnedCommandEvents()
            try await client.generateWorkspace(followup, binding: .init(requestID: followup.requestID,
                subscriptionConnectionID: connection, workspace: observed,
                isCurrent: { original.publicationFence.authorize(grantID: original.configuration.grantId) })) { reused.append($0) }
            XCTAssertEqual(reused.values.last, .completed(text: "Account reused.", finishReason: "stop", usage: nil))
            XCTAssertEqual(receipts.values.count, native.count)
            XCTAssertEqual(releases, declined ? 0 : 5)
            if !declined { XCTAssertEqual(Data(try XCTUnwrap(access.lastCommandOutput).utf8), Self.fullOutputLimit) }
            XCTAssertFalse(fm.fileExists(atPath: root.appendingPathComponent("fixture-error.txt").path))
            print("CLAUDE_PINNED_COMMAND_ARTIFACT=\(root.path) mode=\(mode.rawValue) declined=\(declined)")
        } catch {
            task.cancel(); access.disconnect()
            _ = await client.disconnect(); _ = await task.result
            print("CLAUDE_PINNED_COMMAND_FAILED_ARTIFACT=\(root.path)")
            throw error
        }
        let drained = await client.disconnect(); XCTAssertTrue(drained)
        access.disconnect()
        try Data().write(to: root.appendingPathComponent("stop-server"))
    }

    private func validateNativeReceipts(_ native: [ClaudePinnedCommandReceipts.Entry]) throws {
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

    private func validateCapturedRequests(root: URL, native: [ClaudePinnedCommandReceipts.Entry], binding: NativeWorkspaceRunBinding, commandsExecuted: Bool) throws {
        let records = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: root.appendingPathComponent("requests.json"))) as? [[String: Any]])
        let messages = records.filter { !(($0["path"] as? String)?.contains("count_tokens") ?? true) }
        XCTAssertEqual(messages.count, native.count + 1)
        for (requestIndex, record) in messages.enumerated() {
            let file = try XCTUnwrap(record["file"] as? String)
            let body = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: root.appendingPathComponent(file))) as? [String: Any])
            let tools = try XCTUnwrap(body["tools"] as? [[String: Any]])
            let names = tools.compactMap { $0["name"] as? String }
            let expected = (NativeSubscriptionToolCatalog.readNames + NativeSubscriptionToolCatalog.mutationNames + ["runCommand"]).map { "mcp__fusion__" + $0 }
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

    private func wait(_ predicate: () -> Bool) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(30))
        while !predicate() {
            guard ContinuousClock.now < deadline else { throw NativeRuntimeError.timedOut }
            try await Task.sleep(for: .milliseconds(10))
        }
    }
    private static let fullOutputLimit = Data(String(repeating: "abcdefghijklmnopqrstuvwxyz0123456789", count: 1821).utf8.prefix(65536))
    private static let marker = "native-command-café-🌱\n"
    private static let commands = [
        "printf 'native-command-café-🌱\\n' > marker.txt; cat marker.txt",
        "printf nonzero-output; exit 7",
        "printf timeout-output; sleep 30",
        "i=0; while [ $i -lt 2000 ]; do printf 0123456789; i=$((i + 1)); done; exit 7",
        "while :; do printf 'abcdefghijklmnopqrstuvwxyz0123456789'; done",
    ]
}

private final class ClaudePinnedCommandReceipts: @unchecked Sendable {
    struct Entry { let call: NativeWorkspaceToolCall; let result: NativeWorkspaceToolResult }
    private let lock = NSLock()
    private var storage: [Entry] = []
    var values: [Entry] { lock.withLock { storage } }
    func capture(_ call: NativeWorkspaceToolCall, _ result: NativeWorkspaceToolResult) {
        lock.withLock { storage.append(.init(call: call, result: result)) }
    }
}
private final class ClaudePinnedCommandEvents: @unchecked Sendable {
    private let lock = NSLock()
    private var didFinish = false
    var finished: Bool { lock.withLock { didFinish } }
    func finish() { lock.withLock { didFinish = true } }
    private var storage: [NativeRuntimeEvent] = []
    var values: [NativeRuntimeEvent] { lock.withLock { storage } }
    func append(_ event: NativeRuntimeEvent) { lock.withLock { storage.append(event) } }
}
