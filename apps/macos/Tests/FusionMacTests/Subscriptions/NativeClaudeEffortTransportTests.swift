import Foundation
import XCTest
@testable import FusionMac

/// An isolated Python peer records only fixture input and argv. No account or vendor is used.
@MainActor final class NativeClaudeEffortTransportTests: XCTestCase {
    func testPreparedAndLegacyTextCaptureEffortAndRefuseStaleSessionBeforeInput() async throws {
        for prepared in [false, true] {
            for effort: String? in [nil, "xhigh"] {
                try await checkRoute(workspace: false, prepared: prepared, effort: effort, reported: "xhigh", sendsInput: true)
            }
            try await checkRoute(workspace: false, prepared: prepared, effort: "xhigh", reported: "high", sendsInput: false)
        }
    }

    func testPreparedAndLegacyWorkspaceCaptureEffortAndRefuseStaleSessionBeforeInput() async throws {
        for prepared in [false, true] {
            for effort: String? in [nil, "xhigh"] {
                try await checkRoute(workspace: true, prepared: prepared, effort: effort, reported: "xhigh", sendsInput: true)
            }
            try await checkRoute(workspace: true, prepared: prepared, effort: "xhigh", reported: "high", sendsInput: false)
        }
    }

    /// The Claude half of the captured-stderr column of the 57B2 secret table. The
    /// real account client launches a fake child that writes the synthetic secret to
    /// its stderr, then ends the way each case does. The child's terminal frames are
    /// simplified; the stderr path is the production one for every case.
    func testSecretTableClaudeRouteStderrForSevenCases() async throws {
        let markers = ["SYNTHETIC_SECRET", "fake-token", "fake-cookie", "Bearer fake", "Authorization", "account@example.invalid"]
        let cases: [(label: String, ending: String)] = [
            ("signed out", "frame"), ("usage limit", "frame"), ("unknown model", "frame"), ("unclassified failure", "frame"),
            ("child exit", "exit"), ("dropped connection", "end"), ("malformed event", "frame"),
        ]
        for (label, ending) in cases {
            let root = URL(fileURLWithPath: "/private/tmp/FusionClaudeSecret-" + UUID().uuidString)
            let base = try NativeClaudeAccountLaunch.prepareVerifiedState(stateRoot: root)
            let script = root.appendingPathComponent("peer.py")
            try Data(Self.secretPeer.utf8).write(to: script)
            let profile = "(version 1)(allow default)(deny network*)(deny file-write*)(allow file-write* (subpath \"" + root.path + "\") (literal \"/dev/null\"))"
            let launch = NativeClaudeAccountLaunch(directory: base.directory, environment: base.environment,
                prefixArguments: ["-p", profile, "/usr/bin/python3", script.path, root.path, ending], lease: base.lease)
            let client = NativeClaudeAccountClient(launch: launch, workspaceCapability: .reviewedCommands)
            var thrown: Error?
            let captured = try await SubscriptionSecretCapture.standardError {
                let request = try NativeRuntimeGenerateRequest(prompt: "fixture only",
                    provider: .init(kind: .claude, providerId: "claude", modelId: "sonnet", baseUrl: ""),
                    timeout: .seconds(5), subscriptionConnectionID: UUID().uuidString)
                do { try await client.generateText(request) { _ in } } catch { thrown = error }
                _ = await client.disconnectState()
            }
            defer { try? FileManager.default.removeItem(at: root) }
            let error = try XCTUnwrap(thrown, label)
            XCTAssertTrue(FileManager.default.fileExists(atPath: root.appendingPathComponent("stderr-written").path),
                          "The fake child must actually have written its secret to stderr: " + label)
            // 57B3: the ending decides the code. The frame ending is a malformed frame for every
            // case here; the realistic per-case endings are in NativeClaudeProtocolProfileTests.
            let expected = ["exit": "claude-text-process-exit", "end": "claude-text-missing-result"][ending]
            if let expected {
                XCTAssertEqual(error as? NativeRuntimeError, .runtimeFailure(code: expected, message: ""), label)
            } else {
                // An unrecognized frame is refused by the pinned protocol check.
                guard case .claudeTextProtocolRejected(let rejection)? = error as? NativeRuntimeError else {
                    XCTFail("\(label): expected the protocol rejection, got \(error)"); continue
                }
                print("SECRET-TABLE-CODE route=claude case=\"\(label)\" ending=\(ending) rejection=\(rejection)")
            }
            let decoded = String(describing: error) + String(reflecting: error) + error.localizedDescription
            let stderrClean = !markers.contains(where: captured.contains)
            XCTAssertTrue(stderrClean, "captured stderr: " + label)
            XCTAssertFalse(markers.contains(where: decoded.contains), "decoded failure: " + label)
            print("SECRET-TABLE route=claude case=\"\(label)\" stderr=\(stderrClean ? "clean" : "LEAK") ending=\(ending)")
        }
    }

    private static let secretPeer = #"""
import json, os, sys
root, ending = sys.argv[1:3]
secret = 'SYNTHETIC_SECRET token=fake-token Cookie: fake-cookie Authorization: Bearer fake account@example.invalid'
print(secret, file=sys.stderr, flush=True)
open(os.path.join(root, 'stderr-written'), 'w').close()
initialize = json.loads(sys.stdin.readline())
print(json.dumps({'type': 'control_response', 'response': {
    'subtype': 'success', 'request_id': initialize['request_id'], 'response': {
        'commands': [], 'models': [{'value': 'sonnet', 'supportsEffort': True, 'supportedEffortLevels': ['high']}]}}}), flush=True)
sys.stdin.readline()
print(secret, file=sys.stderr, flush=True)
if ending == 'exit': sys.exit(7)
if ending == 'frame': print(json.dumps({'type': 'SYNTHETIC_SECRET', 'token': secret}), flush=True)
sys.exit(0)
"""#

    private func checkRoute(workspace: Bool, prepared: Bool, effort: String?, reported: String, sendsInput: Bool) async throws {
        let root = URL(fileURLWithPath: "/private/tmp/FusionClaudeEffort-" + UUID().uuidString)
        let base = try NativeClaudeAccountLaunch.prepareVerifiedState(stateRoot: root)
        let script = root.appendingPathComponent("peer.py")
        try Data(Self.peer.utf8).write(to: script)
        let profile = "(version 1)(allow default)(deny network*)(deny file-write*)(allow file-write* (subpath \"" + root.path + "\") (literal \"/dev/null\"))"
        let launch = NativeClaudeAccountLaunch(directory: base.directory, environment: base.environment,
            prefixArguments: ["-p", profile, "/usr/bin/python3", script.path, root.path, reported], lease: base.lease)
        let client = NativeClaudeAccountClient(launch: launch, workspaceCapability: .reviewedCommands)
        do {
            // Mutating a caller variable after reservation must not change this captured request.
            var chosenEffort = effort
            let request = try NativeRuntimeGenerateRequest(prompt: "fixture only",
                provider: .init(kind: .claude, providerId: "claude", modelId: "sonnet", baseUrl: ""),
                timeout: .seconds(5), subscriptionConnectionID: UUID().uuidString, reasoningEffort: chosenEffort)
            let names = NativeSubscriptionToolCatalog.readNames + NativeSubscriptionToolCatalog.mutationNames + NativeSubscriptionToolCatalog.commandNames
            let configuration = try NativeWorkspaceConfiguration(grantID: UUID().uuidString.lowercased(), tools: names)
            let native = try NativeWorkspaceRunBinding(configuration: configuration) { _, _ in
                XCTFail("Effort validation must not invoke any tool")
                return .init(success: false, output: "unused")
            }
            let binding = NativeSubscriptionRunBinding(requestID: request.requestID,
                subscriptionConnectionID: try XCTUnwrap(request.subscriptionConnectionID), workspace: native, isCurrent: { true })
            let failure: Error
            if workspace, prepared {
                let reservation = try await client.reserveWorkspace(request, binding: binding)
                chosenEffort = "low"
                do { try await reservation.run { _ in }; XCTFail("Fixture must refuse after input"); failure = NativeRuntimeError.timedOut }
                catch { failure = error }
                let state = await reservation.cleanup(.cancel)
                XCTAssertEqual(state, .settled)
                let acknowledged = await reservation.acknowledge()
                XCTAssertTrue(acknowledged)
            } else if workspace {
                chosenEffort = "low"
                do { try await client.generateWorkspace(request, binding: binding) { _ in }; XCTFail("Fixture must refuse after input"); failure = NativeRuntimeError.timedOut }
                catch { failure = error }
            } else if prepared {
                let reservation = try await client.reserveText(request)
                chosenEffort = "low"
                do { try await reservation.run { _ in }; XCTFail("Fixture must refuse after input"); failure = NativeRuntimeError.timedOut }
                catch { failure = error }
                let state = await reservation.cleanup(.cancel)
                XCTAssertEqual(state, .settled)
                let acknowledged = await reservation.acknowledge()
                XCTAssertTrue(acknowledged)
            } else {
                chosenEffort = "low"
                do { try await client.generateText(request) { _ in }; XCTFail("Fixture must refuse after input"); failure = NativeRuntimeError.timedOut }
                catch { failure = error }
            }
            XCTAssertEqual(chosenEffort, "low")
            XCTAssertNotEqual(failure as? NativeRuntimeError, .timedOut)
            XCTAssertNotEqual(failure as? NativeClaudeAccountError, .cleanupIncomplete)
            if !sendsInput {
                guard case .some(.invalidRequest) = failure as? NativeRuntimeError else { throw failure }
            }
            let args = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: root.appendingPathComponent("argv.json"))) as? [String])
            if let effort {
                XCTAssertEqual(args.filter { $0 == "--effort" }.count, 1)
                XCTAssertEqual(args[try XCTUnwrap(args.firstIndex(of: "--effort")) + 1], effort)
            } else { XCTAssertFalse(args.contains("--effort")) }
            for (flag, value) in [("--tools", ""), ("--permission-mode", "dontAsk"),
                                  ("--setting-sources", ""), ("--mcp-config", #"{"mcpServers":{}}"#)] {
                XCTAssertEqual(args[try XCTUnwrap(args.firstIndex(of: flag)) + 1], value)
            }
            XCTAssertTrue(args.contains("--no-session-persistence"))
            XCTAssertTrue(args.contains("--strict-mcp-config"))
            XCTAssertTrue(args.contains("--disable-slash-commands"))
            if workspace {
                let start = try XCTUnwrap(args.firstIndex(of: "--allowedTools")) + 1
                let end = try XCTUnwrap(args.firstIndex(of: "--disable-slash-commands"))
                XCTAssertEqual(Array(args[start..<end]), names.map { "mcp__fusion__" + $0 })
            } else { XCTAssertFalse(args.contains("--allowedTools")) }
            let initialize = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: root.appendingPathComponent("initialize.json"))) as? [String: Any])
            XCTAssertEqual(initialize["type"] as? String, "control_request")
            XCTAssertEqual(FileManager.default.fileExists(atPath: root.appendingPathComponent("input.json").path), sendsInput)
            if sendsInput {
                let input = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: root.appendingPathComponent("input.json"))) as? [String: Any])
                XCTAssertEqual(input["type"] as? String, "user")
            }
            let accountOperation = await client.accountOperation
            let workspaceOperation = await client.workspaceOperation
            XCTAssertNil(accountOperation)
            XCTAssertNil(workspaceOperation)
            XCTAssertTrue(base.lease.isHeld)
            let state = await client.disconnectState()
            XCTAssertEqual(state, .settled)
            XCTAssertFalse(base.lease.isHeld)
            let leftovers = try FileManager.default.contentsOfDirectory(atPath: launch.directory.path)
            XCTAssertFalse(leftovers.contains { $0.hasPrefix("fusion-text-") || $0.hasPrefix("fusion-workspace-") })
            try FileManager.default.removeItem(at: root)
        } catch {
            _ = await client.disconnectState()
            try? FileManager.default.removeItem(at: root)
            throw error
        }
    }

    private static let peer = #"""
import json, os, sys
root, reported = sys.argv[1:3]
def record(name, value):
    with open(os.path.join(root, name + '.json'), 'w') as file:
        json.dump(value, file)
record('argv', sys.argv[3:])
initialize = json.loads(sys.stdin.readline())
record('initialize', initialize)
print(json.dumps({'type': 'control_response', 'response': {
    'subtype': 'success', 'request_id': initialize['request_id'], 'response': {
        'commands': [], 'models': [
            {'value': 'sonnet', 'supportsEffort': True, 'supportedEffortLevels': [reported]},
            {'value': 'default', 'supportsEffort': True, 'supportedEffortLevels': ['xhigh']}]}}}), flush=True)
line = sys.stdin.readline()
if line:
    record('input', json.loads(line))
    print(json.dumps({'type': 'fixture-stop'}), flush=True)
"""#
}
