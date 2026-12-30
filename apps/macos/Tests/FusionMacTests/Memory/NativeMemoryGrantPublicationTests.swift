import Foundation
import FusionCore
import XCTest
@testable import FusionMac

@MainActor final class NativeMemoryGrantPublicationTests: XCTestCase {
    func testReplacementAfterReadPublishesOnlyVaultChangedRefusal() async throws {
        try await checkRevocation(replace: true)
    }

    func testForgetAfterReadPublishesOnlyVaultChangedRefusal() async throws {
        try await checkRevocation(replace: false)
    }

    private func checkRevocation(replace: Bool) async throws {
        let fixture = try MemoryGrantChildFixture()
        let root = fixture.directory.appendingPathComponent("Vault", isDirectory: true)
        let replacement = fixture.directory.appendingPathComponent("Replacement", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        try FileManager.default.createDirectory(at: replacement, withIntermediateDirectories: false)
        let suite = "fusion.test.memory-grant." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock {
            defaults.removePersistentDomain(forName: suite)
            fixture.remove()
        }
        let profile = LocalProfileID()
        let bookmarks = NativeMemoryGalaxyBookmarks(defaults: defaults)
        let access = NativeMemoryVaultAccess(bookmarks: bookmarks)
        try await access.choose(root, profile: profile)
        let vault = try await access.vault(profile)
        _ = try await vault.save("shared/Secret.md", text: "OLD_GRANT_SYNTHETIC_CONTENT", expectedHash: nil)
        let entered = expectation(description: "native memory read completed")
        let gate = MemoryReadPublicationGate(entered: entered)
        let binding = try NativeMemoryRunBinding(profile: profile, record: XCTUnwrap(access.grant(profile)),
            destination: nil, workspaceKey: "", access: access, afterRead: { await gate.pause() })
        let request = try NativeRuntimeGenerateRequest(prompt: "Read synthetic note", provider: .developerDefault,
            timeout: .seconds(8), memory: binding.configuration, memoryBinding: binding)
        let supervisor = NativeRuntimeProcessSupervisor(locator: fixture.locator)
        let prepared = try supervisor.prepareRun(for: request, toolHandler: nil,
            subscriptionBinding: nil, workspaceBinding: nil)
        addTeardownBlock {
            for _ in 0..<100 where !prepared.acknowledgeCleanup() {
                if await prepared.cleanup(.finish) == .settled { break }
                try await Task.sleep(for: .milliseconds(10))
            }
            XCTAssertTrue(prepared.acknowledgeCleanup())
        }
        let delivery = Task { () throws -> [NativeRuntimeEvent] in
            var events: [NativeRuntimeEvent] = []
            for try await event in prepared.events() { events.append(event) }
            return events
        }
        await fulfillment(of: [entered], timeout: 5)
        if replace {
            _ = try await bookmarks.remember(replacement, profile: profile,
                intent: bookmarks.beginIntent(profile), writable: true)
        } else {
            bookmarks.forget(profile)
        }
        await gate.release()
        do {
            _ = try await delivery.value
            XCTFail("A forgotten or replaced vault must cancel this run.")
        } catch NativeRuntimeError.cancelled {
            // The child still received the fenced refusal before its terminal result was rejected.
        }
        let received = try fixture.receipt()
        XCTAssertEqual(received["type"] as? String, "memory-tool-result")
        XCTAssertEqual(received["success"] as? Bool, false)
        XCTAssertEqual(received["output"] as? String, "Memory vault changed. Retry this action.")
        XCTAssertFalse(String(describing: received).contains("OLD_GRANT_SYNTHETIC_CONTENT"))
    }
}

private actor MemoryReadPublicationGate {
    private let entered: XCTestExpectation
    private var released = false
    private var releaseWaiter: CheckedContinuation<Void, Never>?

    init(entered: XCTestExpectation) { self.entered = entered }

    func pause() async {
        entered.fulfill()
        if !released { await withCheckedContinuation { releaseWaiter = $0 } }
    }

    func release() {
        released = true
        releaseWaiter?.resume(); releaseWaiter = nil
    }
}

private struct MemoryGrantChildFixture: Sendable {
    let directory: URL
    private let script: URL

    init() throws {
        directory = URL(fileURLWithPath: "/private/tmp", isDirectory: true)
            .appendingPathComponent("fusion-memory-grant-\(UUID())")
        script = directory.appendingPathComponent("child.py")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        try Data(Self.source.utf8).write(to: script, options: .atomic)
    }

    var locator: StaticNativeRuntimeExecutableLocator {
        .init(location: .init(executableURL: URL(fileURLWithPath: "/usr/bin/python3"),
            arguments: [script.path, directory.path]))
    }

    func receipt() throws -> [String: Any] {
        try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: directory.appendingPathComponent("received.json"))) as? [String: Any])
    }

    func remove() { try? FileManager.default.removeItem(at: directory) }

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
    "memoryTools": {"version": 1, "toolNames": ["memory_inspect", "memory_read", "memory_write"], "maximumCallsPerTurn": 16}}
send({"type": "ready", "requestId": auth["requestId"], "sessionId": session, "capabilities": capabilities})
request = receive()
assert request["type"] == "generate"
memory = request["memory"]
send({"type": "accepted", "requestId": request["requestId"]})
call_id = str(uuid.uuid4())
send({"type": "memory-tool-call", "requestId": request["requestId"], "callId": call_id,
    "grantId": memory["grantId"], "toolName": "memory_read", "arguments": {"path": "shared/Secret.md"}})
result = receive()
with open(os.path.join(root, "received.json"), "x") as output:
    json.dump(result, output)
    output.flush()
    os.fsync(output.fileno())
send({"type": "result", "requestId": request["requestId"], "text": "done", "finishReason": "stop"})
"""#
}
