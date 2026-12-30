import Foundation
import FusionCore
import XCTest
@testable import FusionMac

/// Skill loads through the real supervisor, with a small program in place of the runtime.
final class NativeSkillLoadTransportTests: XCTestCase {
    func testALongSkillArrivesWholeAndFourLoadsLeaveTheExtensionCallsAlone() async throws {
        let text = String(repeating: "日", count: 40_000)
        let (events, received, error) = try await run(loads: 4, text: text)
        XCTAssertNil(error)
        XCTAssertEqual(received.count, 4)
        XCTAssertTrue(received.allSatisfy { $0["success"] as? Bool == true && $0["output"] as? String == text })
        XCTAssertEqual(events.compactMap { event -> String? in
            if case .toolActivity(let name, let path) = event { name + " " + path } else { nil }
        }, Array(repeating: "useSkill house-tone", count: 4))
    }

    func testAFifthLoadEndsTheRun() async throws {
        // The runtime answers a fifth load by itself. One that arrives here did not come from it.
        let (_, _, error) = try await run(loads: 5, text: "Short")
        XCTAssertEqual(error as? NativeRuntimeError, .unsafeCapabilities)
    }

    func testAnUnknownSkillEndsTheRun() async throws {
        let (_, received, error) = try await run(loads: 1, text: "Short", asking: "other")
        XCTAssertEqual(error as? NativeRuntimeError, .unsafeCapabilities)
        XCTAssertTrue(received.isEmpty)
    }

    private func run(loads: Int, text: String, asking name: String = "house-tone") async throws
        -> ([NativeRuntimeEvent], [[String: Any]], Error?) {
        let directory = URL(fileURLWithPath: "/private/tmp", isDirectory: true).appendingPathComponent("fusion-skill-load-\(UUID())")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        let script = directory.appendingPathComponent("child.py")
        try Data(Self.source.utf8).write(to: script)
        let configuration = NativeExtensionConfiguration(grantId: UUID(), skills: [], tools: [],
            loadable: [.init(id: UUID(), name: "house-tone", description: "Any text")])
        let binding = NativeExtensionRunBinding(configuration: configuration, execute: { _ in .init(success: true, output: text) },
            recordDelivery: { _ in }, isCurrent: { true })
        let request = try NativeRuntimeGenerateRequest(prompt: "Write", provider: .developerDefault, timeout: .seconds(8), extensionBinding: binding)
        let supervisor = NativeRuntimeProcessSupervisor(locator: StaticNativeRuntimeExecutableLocator(location: .init(
            executableURL: URL(fileURLWithPath: "/usr/bin/python3"), arguments: [script.path, directory.path, String(loads), name])))
        let prepared = try supervisor.prepareRun(for: request, toolHandler: nil, subscriptionBinding: nil, workspaceBinding: nil)
        var events: [NativeRuntimeEvent] = [], failure: Error?
        do { for try await event in prepared.events() { events.append(event) } } catch { failure = error }
        for _ in 0..<100 where !prepared.acknowledgeCleanup() {
            if await prepared.cleanup(.finish) == .settled { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertTrue(prepared.acknowledgeCleanup())
        let log = (try? String(contentsOf: directory.appendingPathComponent("received.jsonl"), encoding: .utf8)) ?? ""
        let received = try log.split(separator: "\n").map {
            try XCTUnwrap(JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: Any])
        }
        return (events, received, failure)
    }

    private static let source = #"""
import base64, hashlib, hmac, json, os, signal, sys, uuid

signal.alarm(12)
root = sys.argv[1]
protocol, version = "fusion.native-runtime", 3
def b64(value): return base64.urlsafe_b64encode(value).decode().rstrip("=")
def unb64(value): return base64.urlsafe_b64decode(value + "=" * ((4 - len(value) % 4) % 4))
def digest(key, value): return hmac.new(key, value.encode(), hashlib.sha256).digest()
def emit(value):
    sys.stdout.write(json.dumps(value, separators=(",", ":")) + "\n")
    sys.stdout.flush()
secret = unb64(os.environ.pop("FUSION_NATIVE_RUNTIME_BOOTSTRAP_SECRET"))
child_nonce = b64(bytes(range(32)))
emit({"protocol": protocol, "version": version, "type": "challenge", "algorithm": "HMAC-SHA256", "childNonce": child_nonce})
auth = json.loads(sys.stdin.readline())
client_nonce = auth["clientNonce"]
assert auth["type"] == "authenticate"
assert hmac.compare_digest(auth["proof"], b64(digest(secret, f"{protocol}|{version}|client-auth|{auth['requestId']}|{child_nonce}|{client_nonce}")))
prk = hmac.new(f"{child_nonce}|{client_nonce}".encode(), secret, hashlib.sha256).digest()
key = hmac.new(prk, f"{protocol}|{version}|session-key".encode() + b"\x01", hashlib.sha256).digest()
session = b64(digest(key, f"{protocol}|{version}|session-id"))
sent = 0
received = 0
def send(payload):
    global sent
    sent += 1
    encoded = b64(json.dumps(payload, separators=(",", ":")).encode())
    emit({"protocol": protocol, "version": version, "type": "response", "sessionId": session,
        "sequence": sent, "payload": encoded,
        "mac": b64(digest(key, f"{protocol}|{version}|response|{session}|{sent}|{encoded}"))})
def receive():
    global received
    frame = json.loads(sys.stdin.readline())
    received += 1
    assert frame["type"] == "request" and frame["sessionId"] == session and frame["sequence"] == received
    assert hmac.compare_digest(frame["mac"], b64(digest(key, f"{protocol}|{version}|request|{session}|{received}|{frame['payload']}")))
    return json.loads(unb64(frame["payload"]))
capabilities = {"generate": True, "cancel": True, "tools": True, "filesystem": False,
    "toolNames": ["proposeNativeFile"],
    "fileProposals": {"version": 1, "modes": ["create", "replace"], "maximumTextUTF8Bytes": 16384, "maximumProposalsPerTurn": 1},
    "workspaceTools": {"version": 6, "maximumFileUTF8Bytes": 262144, "maximumFragmentUTF8Bytes": 16384,
        "maximumReadContextUTF8BytesPerTurn": 1048576, "maximumResultUTF8BytesPerTurn": 8388608,
        "maximumFrameBytes": 4194304, "approvalToolNames": ["createFile", "replaceFile", "editFile", "createDirectory", "movePath", "trashPath", "runCommand"],
        "toolNames": ["listDirectory", "readFile", "readFileRange", "searchFiles", "createFile", "replaceFile", "editFile", "createDirectory", "movePath", "trashPath", "runCommand"],
        "maximumResultUTF8Bytes": 2097152, "maximumCallsPerTurn": 96, "maximumApprovalWaitMs": 600000, "maximumExecutionWaitMs": 605000},
    "extensionTools": {"version": 1, "maximumCallsPerTurn": 8, "maximumResultUTF8Bytes": 16384}}
send({"type": "ready", "requestId": auth["requestId"], "sessionId": session, "capabilities": capabilities})
request = receive()
extensions = request["extensions"]
assert "instructions" not in extensions["loadable"][0]
send({"type": "accepted", "requestId": request["requestId"]})
for _ in range(int(sys.argv[2])):
    send({"type": "extension-tool-call", "requestId": request["requestId"], "callId": str(uuid.uuid4()),
        "grantId": extensions["grantId"], "serverId": extensions["grantId"], "toolName": "useSkill", "arguments": {"name": sys.argv[3]}})
    result = receive()
    with open(os.path.join(root, "received.jsonl"), "a") as output:
        output.write(json.dumps(result) + "\n")
send({"type": "result", "requestId": request["requestId"], "text": "done", "finishReason": "stop"})
"""#
}
