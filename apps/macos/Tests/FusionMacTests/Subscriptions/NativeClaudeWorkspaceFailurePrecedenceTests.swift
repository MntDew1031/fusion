import Foundation
import XCTest
@testable import FusionMac

@MainActor
final class NativeClaudeWorkspaceFailurePrecedenceTests: XCTestCase {
    func testTransportFailureDuringCurrentnessAwaitRetainsOriginalTransferError() async throws {
        let error = try await interruptedCurrentness(.transportFailure)
        XCTAssertEqual(error as? NativeSubscriptionToolError, .transfer)
        XCTAssertEqual(NativeClaudeWorkspaceDiagnostic.code(for: error), "tool-transfer")
    }

    func testCancellationBeforeTransportFailureRemainsCancellation() async throws {
        let error = try await interruptedCurrentness(.cancelFirst)
        XCTAssertEqual(error as? NativeClaudeAccountError, .cancelled)
        XCTAssertEqual(NativeClaudeWorkspaceDiagnostic.code(for: error), "cancelled")
    }

    func testExternalFenceRevocationDuringCurrentnessAwaitRemainsFailClosed() async throws {
        let error = try await interruptedCurrentness(.revokeOnly)
        XCTAssertEqual(error as? NativeSubscriptionToolError, .stale)
    }

    func testSetupCurrentnessFailureRetainsStaleBeforeCleanupCancellation() async throws {
        let error = try await interruptedCurrentness(.setupStale)
        XCTAssertEqual(error as? NativeSubscriptionToolError, .stale)
        XCTAssertEqual(NativeClaudeWorkspaceDiagnostic.code(for: error), "tool-stale")
    }

    func testTransportFailureDuringSetupCurrentnessRetainsOriginalTransferError() async throws {
        let error = try await interruptedCurrentness(.setupTransportFailure)
        XCTAssertEqual(error as? NativeSubscriptionToolError, .transfer)
        XCTAssertEqual(NativeClaudeWorkspaceDiagnostic.code(for: error), "tool-transfer")
    }

    func testNativeCurrentnessFailureRetainsStaleBeforeRetirementCancellation() async throws {
        let directory = URL(fileURLWithPath: "/private/tmp/FusionClaudeNativeFailure-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false,
            attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: directory) }
        let gate = NativeFailureCurrentnessGate()
        try Data("Synthetic native read\n".utf8).write(to: directory.appendingPathComponent("sample.txt"))
        let host = try NativeAgentWorkspaceHost(rootURL: directory)
        let configuration = try NativeWorkspaceConfiguration(grantID: host.grantID,
            tools: NativeSubscriptionToolCatalog.readNames)
        let workspace = try NativeWorkspaceRunBinding(configuration: configuration) { call, _ in
            XCTAssertEqual(call.toolName, "readFile")
            await gate.handleRead()
            return await host.execute(call)
        }
        let connection = UUID().uuidString.lowercased()
        let binding = NativeSubscriptionRunBinding(requestID: "native-failure-precedence",
            subscriptionConnectionID: connection, workspace: workspace, isCurrent: { await gate.check() })
        let fixtureURL = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Fixtures/claude_workspace_run_fixture.py")
        let original = try String(contentsOf: fixtureURL, encoding: .utf8)
        let replyRead = "    reply = read_line()\n"
        XCTAssertEqual(original.components(separatedBy: replyRead).count, 2)
        // Reuse the real synthetic handshake/call; insert only an allowed quota
        // frame that holds the outer reader while the native handler returns.
        let script = original.replacingOccurrences(of: replyRead, with: #"""
            while not (ROOT / "emit-outer-frame").exists():
                time.sleep(0.002)
            send({"type": "rate_limit_event", "rate_limit_info": {"status": "allowed"},
                  "uuid": uuid(), "session_id": SESSION})
            reply = read_line()

        """#)
        let scriptURL = directory.appendingPathComponent("native-failure-fixture.py")
        try script.write(to: scriptURL, atomically: false, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: scriptURL.path)
        let process = try NativeClaudeAccountProcess(executable: URL(fileURLWithPath: "/usr/bin/python3"),
            arguments: [scriptURL.path, "pending-read", directory.path], directory: directory,
            environment: ["HOME": directory.path, "TMPDIR": directory.path,
                          "PATH": "/usr/bin:/bin", "LANG": "en_US.UTF-8"])
        let request = try NativeRuntimeGenerateRequest(requestID: "native-failure-precedence", prompt: "Read the synthetic fixture.",
            provider: .init(kind: .claude, providerId: "claude", modelId: "default", baseUrl: ""),
            timeout: .seconds(30), maximumOutputTokens: 256, subscriptionConnectionID: connection)
        let run = try NativeClaudeWorkspaceRun(process: process, request: request, binding: binding, onEvent: {
            if case .completed = $0 { XCTFail("A failed native read must not complete the run") }
        })
        let completion = FailureCompletionProbe()
        let task = Task { () -> Error? in
            let result: Error?
            do { _ = try await run.run(); result = nil }
            catch { result = error }
            completion.finish()
            return result
        }
        var phase = "native handler entry"
        do {
            try await waitUntil { await gate.handlerEntries == 1 }
            phase = "outer currentness suspension"
            await gate.armOuter()
            try Data().write(to: directory.appendingPathComponent("emit-outer-frame"))
            try await waitUntil { await gate.outerSuspended }
            XCTAssertTrue(workspace.publicationFence.authorize(grantID: configuration.grantId))
            await gate.releaseHandler()
            phase = "native currentness rejection"
            try await waitUntil { await gate.rejectedNative }
            phase = "native fence revocation"
            try await waitUntil { !workspace.publicationFence.authorize(grantID: configuration.grantId) }
            phase = "original process exit"
            try await waitUntil { process.hasExited }
            // Native failure already revoked/stopped the peer. This existing
            // join proves nativeTail recorded it before the outer check resumes.
            let drained = await run.cancelAndDrain()
            XCTAssertTrue(drained)
            await gate.releaseOuter()
            try await waitUntil { completion.finished }
            let result = await task.value
            let error = try XCTUnwrap(result)
            XCTAssertEqual(error as? NativeSubscriptionToolError, .stale)
            XCTAssertEqual(NativeClaudeWorkspaceDiagnostic.code(for: error), "tool-stale")
            let joins = await gate.handlerJoins
            XCTAssertEqual(joins, 1)
            let cleanup = await run.cleanupState
            XCTAssertEqual(cleanup, .settled)
            XCTAssertFalse(workspace.publicationFence.authorize(grantID: configuration.grantId))
            let captured = try String(contentsOf: directory.appendingPathComponent("stdin.jsonl"), encoding: .utf8)
            let publishedToolReply = captured.split(separator: "\n").contains { line in
                guard let object = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any],
                      let response = object["response"] as? [String: Any],
                      let nested = response["response"] as? [String: Any],
                      let mcp = nested["mcp_response"] as? [String: Any] else { return false }
                return mcp["id"] as? Int == 2 && mcp["result"] != nil
            }
            XCTAssertFalse(publishedToolReply)
        } catch {
            XCTFail("Native failure fixture stopped at " + phase)
            run.cancelAdmission()
            await gate.releaseHandler()
            await gate.releaseOuter()
            _ = await task.value
            _ = await run.cancelAndDrain()
            throw error
        }
    }

    private enum Interruption: Equatable { case transportFailure, cancelFirst, revokeOnly, setupStale, setupTransportFailure }

    private func interruptedCurrentness(_ interruption: Interruption) async throws -> Error {
        let directory = URL(fileURLWithPath: "/private/tmp/FusionClaudeFailurePrecedence-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false,
            attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: directory) }
        // Check 4 follows the successful setup input write; checks 1–3 are
        // initial admission, initial frame admission and dispatch admission.
        let gate = FailureCurrentnessGate(suspendAt: [.setupStale, .setupTransportFailure].contains(interruption) ? 4 : 2)
        let configuration = try NativeWorkspaceConfiguration(grantID: UUID().uuidString.lowercased(),
            tools: NativeSubscriptionToolCatalog.readNames)
        let workspace = try NativeWorkspaceRunBinding(configuration: configuration) { _, _ in
            XCTFail("A transport/admission failure must not dispatch a native tool")
            return .init(success: false, output: "Unexpected native dispatch")
        }
        let connection = UUID().uuidString.lowercased()
        let binding = NativeSubscriptionRunBinding(requestID: "failure-precedence",
            subscriptionConnectionID: connection, workspace: workspace, isCurrent: { await gate.check() })
        // The first frame is a valid initialization acknowledgement. The gate
        // suspends the run before parsing it; the reader remains independent.
        let script = #"""
        import json, os, pathlib, sys, time
        request = json.loads(sys.stdin.buffer.readline())
        response = {"type":"control_response", "response":{
            "subtype":"success", "request_id":request["request_id"], "response":{
                "commands":[], "agents":[], "output_style":"default",
                "available_output_styles":["default"],
                "models":[{"value":"default", "displayName":"Default"}], "account":{}, "pid":42}}}
        sys.stdout.write(json.dumps(response) + "\n")
        sys.stdout.flush()
        while not pathlib.Path("emit-overflow").exists():
            time.sleep(0.002)
        os.write(1, b'x' * 2048)
        while True:
            time.sleep(1)
        """#
        let process = try NativeClaudeAccountProcess(executable: URL(fileURLWithPath: "/usr/bin/python3"),
            arguments: ["-c", script], directory: directory,
            environment: ["HOME": directory.path, "TMPDIR": directory.path,
                          "PATH": "/usr/bin:/bin", "LANG": "en_US.UTF-8"])
        let request = try NativeRuntimeGenerateRequest(requestID: "failure-precedence", prompt: "Synthetic text only.",
            provider: .init(kind: .claude, providerId: "claude", modelId: "default", baseUrl: ""),
            timeout: .seconds(30), maximumOutputTokens: 256, subscriptionConnectionID: connection)
        var limits = NativeClaudeWorkspaceTransport.Limits.production
        limits.frameBytes = 1024
        let run = try NativeClaudeWorkspaceRun(process: process, request: request, binding: binding,
            transportLimits: limits, onEvent: { _ in XCTFail("No event may pass the suspended admission check") })
        let completion = FailureCompletionProbe()
        let task = Task { () -> Error? in
            let result: Error?
            do { _ = try await run.run(); result = nil }
            catch { result = error }
            completion.finish()
            return result
        }
        do {
            try await waitUntil { await gate.isSuspended }
            switch interruption {
            case .transportFailure, .setupTransportFailure:
                try Data().write(to: directory.appendingPathComponent("emit-overflow"))
                try await waitUntil { !workspace.publicationFence.authorize(grantID: configuration.grantId) }
                try await waitUntil { process.hasExited }
            case .cancelFirst:
                run.cancelAdmission()
                // Even bytes requested after cancellation cannot replace its
                // already-latched reason or revive this original process.
                try Data().write(to: directory.appendingPathComponent("emit-overflow"))
                try await waitUntil { process.hasExited }
            case .revokeOnly:
                workspace.publicationFence.revoke()
            case .setupStale:
                XCTAssertTrue(workspace.publicationFence.authorize(grantID: configuration.grantId),
                    "Setup currentness must fail before any transport cancellation")
                XCTAssertFalse(process.hasExited)
            }
            if interruption != .setupStale {
                XCTAssertFalse(workspace.publicationFence.authorize(grantID: configuration.grantId))
            }
            await gate.release(current: interruption != .setupStale)
            try await waitUntil { completion.finished }
            let result = await task.value
            let error = try XCTUnwrap(result, "A closed original admission unexpectedly completed")
            let drained = await run.cancelAndDrain()
            XCTAssertTrue(drained)
            let cleanup = await run.cleanupState
            XCTAssertEqual(cleanup, .settled)
            XCTAssertTrue(process.hasExited)
            XCTAssertFalse(workspace.publicationFence.authorize(grantID: configuration.grantId))
            return error
        } catch {
            run.cancelAdmission()
            await gate.release()
            _ = await task.value
            _ = await run.cancelAndDrain()
            throw error
        }
    }

    private func waitUntil(_ condition: () async -> Bool) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while !(await condition()) {
            guard ContinuousClock.now < deadline else { throw FailurePrecedenceTimeout.expired }
            try await Task.sleep(for: .milliseconds(2))
        }
    }
}

private enum FailurePrecedenceTimeout: Error { case expired }

private actor FailureCurrentnessGate {
    private let suspendAt: Int
    private var checks = 0
    private var current = true
    private var released = false
    private var waiter: CheckedContinuation<Void, Never>?
    var isSuspended: Bool { waiter != nil }

    init(suspendAt: Int) { self.suspendAt = suspendAt }

    func check() async -> Bool {
        checks += 1
        if checks == suspendAt, !released {
            await withCheckedContinuation { waiter = $0 }
        }
        return current
    }

    func release(current: Bool = true) {
        self.current = current
        released = true
        let pending = waiter
        waiter = nil
        pending?.resume()
    }
}

private final class FailureCompletionProbe: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false
    var finished: Bool { lock.withLock { value } }
    func finish() { lock.withLock { value = true } }
}

private actor NativeFailureCurrentnessGate {
    private(set) var handlerEntries = 0
    private(set) var handlerJoins = 0
    private(set) var rejectedNative = false
    private var handlerReleased = false
    private var outerReleased = false
    private var holdOuter = false
    private var handlerWaiter: CheckedContinuation<Void, Never>?
    private var outerWaiter: CheckedContinuation<Void, Never>?
    var outerSuspended: Bool { outerWaiter != nil }

    func handleRead() async {
        handlerEntries += 1
        if !handlerReleased { await withCheckedContinuation { handlerWaiter = $0 } }
        handlerJoins += 1
    }

    func armOuter() { holdOuter = true }

    func check() async -> Bool {
        if holdOuter {
            holdOuter = false
            if !outerReleased { await withCheckedContinuation { outerWaiter = $0 } }
            return true
        }
        if handlerJoins > 0 { rejectedNative = true; return false }
        return true
    }

    func releaseHandler() {
        handlerReleased = true
        let pending = handlerWaiter
        handlerWaiter = nil
        pending?.resume()
    }

    func releaseOuter() {
        outerReleased = true
        let pending = outerWaiter
        outerWaiter = nil
        pending?.resume()
    }
}
