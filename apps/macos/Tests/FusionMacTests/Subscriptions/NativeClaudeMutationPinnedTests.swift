import CryptoKit
import Foundation
import FusionCore
import XCTest
@testable import FusionMac

/// The unchanged pinned CLI talks only to a loopback fixture with a dummy key.
/// Fusion's real native host owns all project mutations and recovery receipts.
@MainActor final class NativeClaudeMutationPinnedTests: XCTestCase {
    func testPinnedFiveReviewedChangesPreserveBoundaryFileAndNativeReceipts() async throws {
        try await exercise(mode: .reviewChanges)
    }
    func testPinnedFullAccessUsesSameFiveNativeOperations() async throws {
        try await exercise(mode: .fullAccess)
    }

    private func exercise(mode: NativeAgentApprovalMode) async throws {
        guard ProcessInfo.processInfo.environment["FUSION_CLAUDE_PINNED_COMPATIBILITY"] == "1" else {
            throw XCTSkip("Opt-in pinned Claude with disposable state and loopback model")
        }
        let fm = FileManager.default
        let root = URL(fileURLWithPath: "/private/tmp/FusionClaudeMutationPinned-" + UUID().uuidString)
        let project = root.appendingPathComponent("project"), runtime = root.appendingPathComponent("runtime")
        try fm.createDirectory(at: project, withIntermediateDirectories: true)
        let base = try NativeClaudeLegacyPinnedFixture.prepare(stateRoot: runtime)
        let script = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("Fixtures/claude_pinned_compatibility_server.py")
        let server = Process()
        server.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        server.arguments = [script.path, root.path, "mutations"]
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
        let client = NativeClaudeAccountClient(launch: launch, workspaceCapability: .reviewedMutations)
        let settings = NativeAgentApprovalSettings(); settings.setMode(mode)
        let access = NativeAgentWorkspaceAccessStore(approvalSettings: settings)
        var releases = 0
        access.acquireMutationLease = { _, _ in NativeAgentEditorMutationLease { releases += 1 } }
        let host = try NativeAgentWorkspaceHost(rootURL: project, allowsEditing: true)
        let selection = ProjectSelectionContext(requestID: UUID(), windowID: UUID(), profileID: LocalProfileID(), grantID: ProjectGrantID(),
            grantRevision: 1, rootIdentity: host.rootIdentity, displayName: host.displayName, persistence: .sessionOnly)
        await access.replaceHost(host, selection: selection)
        if mode == .reviewChanges { access.requireApprovalForSession() }
        let receipts = ClaudePinnedMutationReceipts()
        let original = try XCTUnwrap(access.binding(selection: selection, isCurrent: { true }))
        let observed = original.observingResults { call, result in receipts.capture(call, result) }
        let request = try NativeRuntimeGenerateRequest(prompt: "Perform the five native changes", provider: .init(kind: .claude,
            providerId: "claude", modelId: "default", baseUrl: ""), timeout: .seconds(10), maximumOutputTokens: 1024,
            subscriptionConnectionID: UUID().uuidString)
        let binding = NativeSubscriptionRunBinding(requestID: request.requestID, subscriptionConnectionID: request.subscriptionConnectionID!,
            workspace: observed, isCurrent: { original.publicationFence.authorize(grantID: original.configuration.grantId) })
        let events = ClaudePinnedMutationEvents()
        let task = Task {
            defer { events.finish() }
            try await client.generateWorkspace(request, binding: binding) { events.append($0) }
        }
        do {
            let names = NativeSubscriptionToolCatalog.mutationNames.filter { $0 != "trashPath" }
            let large = String(repeating: "é🌱\u{1}\n", count: 32768)
            XCTAssertEqual(large.utf8.count, 262144)
            if mode == .reviewChanges {
                for (index, name) in names.enumerated() {
                    try await wait { access.pendingReview != nil || events.finished }
                    if events.finished { try await task.value }
                    let review = try XCTUnwrap(access.pendingReview)
                    XCTAssertEqual(review.toolName, name)
                    if index == 0 {
                        XCTAssertEqual(Data(review.newText.utf8), Data(large.utf8))
                        XCTAssertFalse(fm.fileExists(atPath: project.appendingPathComponent("a.txt").path))
                        try await Task.sleep(for: request.timeout + .seconds(1))
                        XCTAssertEqual(access.pendingReview?.id, review.id)
                        XCTAssertTrue(original.publicationFence.authorize(grantID: original.configuration.grantId))
                    }
                    access.resolveReview(id: review.id, approved: true)
                }
            }
            try await task.value
            XCTAssertNil(access.pendingReview); XCTAssertFalse(access.isApplying)
            XCTAssertEqual(releases, 5)
            XCTAssertEqual(try Data(contentsOf: project.appendingPathComponent("folder/moved.txt")), Data("edited café 🌱\n".utf8))
            XCTAssertFalse(fm.fileExists(atPath: project.appendingPathComponent("a.txt").path))
            XCTAssertEqual(events.values.last, .completed(text: "Five native mutations verified.", finishReason: "stop", usage: nil))
            let records = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: root.appendingPathComponent("requests.json"))) as? [[String: Any]])
            let messages = records.filter { !(($0["path"] as? String)?.contains("count_tokens") ?? true) }
            XCTAssertEqual(messages.count, 6)
            let last = try XCTUnwrap(messages.last?["file"] as? String)
            let body = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: root.appendingPathComponent(last))) as? [String: Any])
            let transcript = try XCTUnwrap(body["messages"] as? [[String: Any]])
            let results = transcript.flatMap { $0["content"] as? [[String: Any]] ?? [] }.filter { $0["type"] as? String == "tool_result" }
            XCTAssertEqual(results.count, 5)
            XCTAssertEqual(receipts.values.count, 5)
            for (index, result) in results.enumerated() {
                let blocks = try XCTUnwrap(result["content"] as? [[String: String]])
                XCTAssertEqual(blocks.count, 1)
                XCTAssertEqual(Data(try XCTUnwrap(blocks.first?["text"]).utf8), receipts.values[index])
                let receipt = try XCTUnwrap(JSONSerialization.jsonObject(with: receipts.values[index]) as? [String: Any])
                let recovery = try XCTUnwrap(receipt["recoveryPath"] as? String)
                XCTAssertTrue(fm.fileExists(atPath: project.appendingPathComponent(recovery).appendingPathComponent("verified.json").path))
            }
            XCTAssertTrue(original.publicationFence.authorize(grantID: original.configuration.grantId))
            let active = await client.active
            XCTAssertNil(active)
            print("CLAUDE_PINNED_MUTATION_ARTIFACT=\(root.path) mode=\(mode.rawValue)")
        } catch {
            task.cancel(); access.disconnect()
            _ = await client.disconnect(); _ = await task.result
            throw error
        }
        let drained = await client.disconnect(); XCTAssertTrue(drained)
        access.disconnect()
        try Data().write(to: root.appendingPathComponent("stop-server"))
    }

    private func wait(_ predicate: () -> Bool) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(30))
        while !predicate() {
            guard ContinuousClock.now < deadline else { throw NativeRuntimeError.timedOut }
            try await Task.sleep(for: .milliseconds(10))
        }
    }
}

private final class ClaudePinnedMutationReceipts: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [Data] = []
    var values: [Data] { lock.withLock { storage } }
    func capture(_ call: NativeWorkspaceToolCall, _ result: NativeWorkspaceToolResult) {
        lock.withLock { storage.append(Data(result.output.utf8)) }
    }
}
private final class ClaudePinnedMutationEvents: @unchecked Sendable {
    private let lock = NSLock()
    private var didFinish = false
    var finished: Bool { lock.withLock { didFinish } }
    func finish() { lock.withLock { didFinish = true } }
    private var storage: [NativeRuntimeEvent] = []
    var values: [NativeRuntimeEvent] { lock.withLock { storage } }
    func append(_ event: NativeRuntimeEvent) { lock.withLock { storage.append(event) } }
}
