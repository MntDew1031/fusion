import CryptoKit
import Foundation
import FusionCore
import XCTest
@testable import FusionMac

/// Real account/run/pipe ownership and the production native review/writer.
/// Only the vendor peer is synthetic; no credentials or live inference are used.
@MainActor final class NativeClaudeMutationAccountCompositionTests: XCTestCase {
    func testNativeReviewBeyondOriginalDeadlinePublishesVerifiedReceiptAndFinalDelivery() async throws {
        try await exercise(mode: .reviewChanges)
    }

    func testFullAccessReviewsFileContentAndCommitsThroughAccountAndPipe() async throws {
        try await exercise(mode: .fullAccess)
    }

    private func exercise(mode: NativeAgentApprovalMode) async throws {
        let h = try await ClaudeMutationAccountHarness(mode: mode)
        let events = ClaudeMutationAccountEvents()
        let run = Task { try await h.client.generateWorkspace(h.request, binding: h.binding) { events.append($0) } }
        do {
            if mode == .fullAccess {
                try await run.value
                XCTAssertNil(h.store.pendingReview)
            } else {
                try await waitUntil { h.store.pendingReview != nil }
                let review = try XCTUnwrap(h.store.pendingReview)
                XCTAssertEqual(review.toolName, "createFile")
                XCTAssertFalse(FileManager.default.fileExists(atPath: h.target.path))
                XCTAssertTrue(h.binding.workspace.publicationFence.authorize(grantID: h.binding.workspace.configuration.grantId))
                if mode == .reviewChanges {
                    let operation = await h.client.workspaceOperation
                    let budget = try XCTUnwrap(operation?.budget)
                    let remaining = try budget.remainingGeneration()
                    // This is the actual native store's beginApproval callback, not
                    // direct test mutation of the budget. Exceed the entire original
                    // generation duration after review was displayed.
                    try await Task.sleep(for: h.request.timeout + .milliseconds(150))
                    XCTAssertEqual(try budget.remainingGeneration(), remaining)
                    XCTAssertFalse(FileManager.default.fileExists(atPath: h.target.path))
                    XCTAssertTrue(h.binding.workspace.publicationFence.authorize(grantID: h.binding.workspace.configuration.grantId))
                }
                h.store.resolveReview(id: review.id, approved: true)
                try await run.value
            }
            let text = "native Claude mutation 🌱\n"
            XCTAssertEqual(try Data(contentsOf: h.target), Data(text.utf8))
            XCTAssertNil(h.store.pendingReview)
            XCTAssertEqual(h.store.mutationStatus, "Saved and verified: created.txt")
            XCTAssertEqual(events.values.last, .completed(text: "Fresh native mutation completed.", finishReason: "stop", usage: nil))
            XCTAssertTrue(h.binding.workspace.publicationFence.authorize(grantID: h.binding.workspace.configuration.grantId))
            let active = await h.client.active
            let operation = await h.client.workspaceOperation
            XCTAssertNil(active); XCTAssertNil(operation)
            let captured = try String(contentsOf: h.root.appendingPathComponent("stdin.jsonl"), encoding: .utf8)
            let frames = try captured.split(separator: "\n").map { try JSONSerialization.jsonObject(with: Data($0.utf8)) as! [String: Any] }
            let reply = try XCTUnwrap(frames.first { ($0["response"] as? [String: Any])?["request_id"] as? String == "outer-call" })
            let response = try XCTUnwrap(reply["response"] as? [String: Any])
            let payload = try XCTUnwrap(response["response"] as? [String: Any])
            let mcp = try XCTUnwrap(payload["mcp_response"] as? [String: Any])
            let result = try XCTUnwrap(mcp["result"] as? [String: Any])
            XCTAssertEqual(result["isError"] as? Bool, false)
            let blocks = try XCTUnwrap(result["content"] as? [[String: String]])
            XCTAssertEqual(blocks.count, 1)
            let receipt = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(try XCTUnwrap(blocks.first?["text"]).utf8)) as? [String: Any])
            XCTAssertEqual(receipt["sha256"] as? String, SHA256.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined())
            XCTAssertEqual(receipt["byteCount"] as? Int, text.utf8.count)
            let recovery = try XCTUnwrap(receipt["recoveryPath"] as? String)
            XCTAssertTrue(FileManager.default.fileExists(atPath: h.project.appendingPathComponent(recovery).appendingPathComponent("verified.json").path))
            let drained = await h.client.disconnect()
            XCTAssertTrue(drained)
            h.store.disconnect()
            try FileManager.default.removeItem(at: h.root)
        } catch {
            run.cancel()
            h.store.disconnect()
            _ = await h.client.disconnect()
            _ = await run.result
            throw error
        }
    }

    private func waitUntil(_ predicate: () -> Bool) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while !predicate() {
            guard ContinuousClock.now < deadline else { throw NativeRuntimeError.timedOut }
            try await Task.sleep(for: .milliseconds(5))
        }
    }
}

@MainActor private final class ClaudeMutationAccountHarness {
    let root: URL
    let project: URL
    var target: URL { project.appendingPathComponent("created.txt") }
    let store: NativeAgentWorkspaceAccessStore
    let client: NativeClaudeAccountClient
    let request: NativeRuntimeGenerateRequest
    let binding: NativeSubscriptionRunBinding

    init(mode: NativeAgentApprovalMode) async throws {
        root = URL(fileURLWithPath: "/private/tmp/FusionClaudeMutationAccount-" + UUID().uuidString)
        let base = try NativeClaudeAccountLaunch.prepareVerifiedState(stateRoot: root)
        project = root.appendingPathComponent("project")
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: false)
        let original = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("Fixtures/claude_workspace_run_fixture.py")
        let script = root.appendingPathComponent("peer.py")
        try FileManager.default.copyItem(at: original, to: script)
        let profile = "(version 1)(allow default)(deny network*)(deny file-write*)(allow file-write* (subpath \"" + root.path + "\") (literal \"/dev/null\"))"
        let launch = NativeClaudeAccountLaunch(directory: base.directory, environment: base.environment,
            prefixArguments: ["-p", profile, "/usr/bin/python3", script.path, "mutation-success", root.path], lease: base.lease)
        client = NativeClaudeAccountClient(launch: launch, workspaceCapability: .reviewedMutations)
        let settings = NativeAgentApprovalSettings()
        settings.setMode(mode)
        store = NativeAgentWorkspaceAccessStore(approvalSettings: settings)
        store.acquireMutationLease = { _, _ in NativeAgentEditorMutationLease {} }
        let host = try NativeAgentWorkspaceHost(rootURL: project, allowsEditing: true)
        let selection = ProjectSelectionContext(requestID: UUID(), windowID: UUID(), profileID: LocalProfileID(), grantID: ProjectGrantID(),
            grantRevision: 1, rootIdentity: host.rootIdentity, displayName: host.displayName, persistence: .sessionOnly)
        await store.replaceHost(host, selection: selection)
        if mode == .reviewChanges { store.requireApprovalForSession() }
        let workspace = try XCTUnwrap(store.binding(selection: selection, isCurrent: { true }))
        request = try .init(requestID: "fixture-run", prompt: "Create the native test file", provider: .init(kind: .claude,
            providerId: "claude", modelId: "default", baseUrl: ""), timeout: .seconds(2),
            maximumOutputTokens: 256, subscriptionConnectionID: UUID().uuidString)
        binding = .init(requestID: request.requestID, subscriptionConnectionID: request.subscriptionConnectionID!,
            workspace: workspace, isCurrent: { workspace.publicationFence.authorize(grantID: workspace.configuration.grantId) })
    }
}

private final class ClaudeMutationAccountEvents: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [NativeRuntimeEvent] = []
    var values: [NativeRuntimeEvent] { lock.withLock { storage } }
    func append(_ event: NativeRuntimeEvent) { lock.withLock { storage.append(event) } }
}
