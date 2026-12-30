import Darwin
import Foundation
import FusionCore
import XCTest
@testable import FusionMac

#if DEBUG
@MainActor
final class NativeRuntimeCommandCleanupTests: XCTestCase {
    func testRegisteredNativeCommandKeepsCleanupPendingUntilExactConfirmation() async throws {
        let workspace = try await RuntimeCommandWorkspaceFixture()
        let runtime = try RuntimeCommandPythonFixture()
        let control = NativeAgentCommandSettlementTestControl()
        await workspace.commands.setSettlementTestControl(control)
        let supervisor = NativeRuntimeProcessSupervisor(locator: runtime.locator)
        let request = try commandRequest(configuration: workspace.binding.configuration)
        let ticket = try supervisor.reserveRun(requestID: request.requestID)
        let stream = RuntimeCommandStreamProbe()
        let producer = Task {
            do {
                for try await event in supervisor.events(
                    for: request,
                    ticket: ticket,
                    toolHandler: nil,
                    workspaceBinding: workspace.binding
                ) {
                    await stream.record(event)
                }
                await stream.finish(error: nil)
            } catch {
                await stream.finish(error: error as? NativeRuntimeError)
            }
        }
        addTeardownBlock {
            control.releaseNativeSettlement()
            try? runtime.releaseChild()
            _ = await ticket.cleanup(.cancel)
            await producer.value
            _ = ticket.acknowledgeCleanup()
            await workspace.cleanUp()
            runtime.remove()
        }

        // The child records this only after receiving the authenticated native
        // tool result. The handler has therefore returned and registered its
        // real access settlement before cancellation begins.
        _ = try await runtime.waitForEvent(.toolResult)
        XCTAssertTrue(control.hasNativeSettlement)
        XCTAssertTrue(workspace.store.isApplying)
        XCTAssertEqual(workspace.releases, 0)

        let first = try await boundedCleanup(ticket, .cancel)
        XCTAssertEqual(first, .pending)
        XCTAssertTrue(control.cancellationRequested)
        try await stream.waitUntilFinished()
        await producer.value
        let streamError = await stream.error
        XCTAssertEqual(streamError, .cancelled)

        _ = try await runtime.waitForEvent(.term)
        try runtime.releaseChild()
        try await runtime.waitForLifetimeRelease()
        let childExitedCleanup = try await boundedCleanup(ticket, .cancel)
        XCTAssertEqual(childExitedCleanup, .pending)
        XCTAssertTrue(workspace.store.isApplying)

        control.releaseNativeSettlement()
        try await waitForCleanup(ticket, .cancel, expected: .settled)
        XCTAssertFalse(workspace.store.isApplying)
        XCTAssertEqual(workspace.releases, 1)
        XCTAssertTrue(ticket.acknowledgeCleanup())
        try runtime.assertReaped()
    }

    func testExecutedCommandWithoutNativeHandleFinishesUnknownInsteadOfSuccess() async throws {
        let runtime = try RuntimeCommandPythonFixture()
        let configuration = try NativeWorkspaceConfiguration(
            grantID: "99999999-8888-7777-6666-555555555555",
            tools: ["runCommand"]
        )
        let binding = try NativeWorkspaceRunBinding(configuration: configuration) { _, context in
            do {
                try await context.beginApproval()
                try await context.endApproval()
                try await context.beginExecution()
                try await context.endExecution()
                // Deliberately violates the native ownership contract: execution
                // was admitted, but no host-minted settlement is registered.
                return .init(success: false, output: "missing native settlement")
            } catch {
                return .init(success: false, output: "execution callback failed")
            }
        }
        let supervisor = NativeRuntimeProcessSupervisor(locator: runtime.locator)
        let request = try commandRequest(configuration: configuration)
        let ticket = try supervisor.reserveRun(requestID: request.requestID)
        let stream = RuntimeCommandStreamProbe()
        let producer = Task {
            do {
                for try await event in supervisor.events(
                    for: request,
                    ticket: ticket,
                    toolHandler: nil,
                    workspaceBinding: binding
                ) {
                    await stream.record(event)
                }
                await stream.finish(error: nil)
            } catch {
                await stream.finish(error: error as? NativeRuntimeError)
            }
        }
        addTeardownBlock {
            try? runtime.releaseChild()
            _ = await ticket.cleanup(.cancel)
            await producer.value
            runtime.remove()
        }

        _ = try await runtime.waitForEvent(.executionFinished)
        try await stream.waitUntilFinished()
        await producer.value
        let streamError = await stream.error
        XCTAssertEqual(streamError, .unsafeCapabilities)
        try await runtime.waitForLifetimeRelease()
        try await waitForCleanup(ticket, .finish, expected: .ownershipUnknown)
        XCTAssertFalse(ticket.acknowledgeCleanup())
        try runtime.assertReaped()
    }

    private func commandRequest(
        configuration: NativeWorkspaceConfiguration
    ) throws -> NativeRuntimeGenerateRequest {
        try NativeRuntimeGenerateRequest(
            requestID: "runtime-command-cleanup-" + UUID().uuidString.lowercased(),
            prompt: "Run the requested native command.",
            provider: .developerDefault,
            timeout: .seconds(10),
            workspace: configuration
        )
    }

    private func boundedCleanup(
        _ ticket: NativeRuntimeRunTicket,
        _ mode: NativeRuntimeCleanupMode
    ) async throws -> NativeRuntimeCleanupState {
        let completed = expectation(description: "bounded command cleanup snapshot returned")
        let observation = RuntimeCommandCleanupStateProbe()
        Task.detached {
            observation.set(await ticket.cleanup(mode))
            completed.fulfill()
        }
        await fulfillment(of: [completed], timeout: 2)
        guard let result = observation.value else {
            throw RuntimeCommandCleanupFailure.snapshotBlocked
        }
        return result
    }

    private func waitForCleanup(
        _ ticket: NativeRuntimeRunTicket,
        _ mode: NativeRuntimeCleanupMode,
        expected: NativeRuntimeCleanupState
    ) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while try await boundedCleanup(ticket, mode) != expected {
            guard ContinuousClock.now < deadline else {
                throw RuntimeCommandCleanupFailure.timedOut
            }
            await Task.yield()
        }
    }
}

@MainActor
private final class RuntimeCommandWorkspaceFixture {
    let root: URL
    let host: NativeAgentWorkspaceHost
    let commands: NativeAgentCommandHost
    let store: NativeAgentWorkspaceAccessStore
    let binding: NativeWorkspaceRunBinding
    private(set) var releases = 0

    init() async throws {
        // AgentWorkspaceRoot intentionally rejects symlinked absolute path
        // components. FileManager's macOS temporaryDirectory begins at /var,
        // whose root entry is a symlink, so use the canonical private path.
        root = URL(
            fileURLWithPath: "/private/tmp/FusionRuntimeCommandWorkspace-" + UUID().uuidString,
            isDirectory: true
        )
        try FileManager.default.createDirectory(
            at: root,
            withIntermediateDirectories: false,
            attributes: [.posixPermissions: 0o700]
        )
        host = try NativeAgentWorkspaceHost(rootURL: root, allowsEditing: true)
        commands = try NativeAgentCommandHost(rootURL: root, grantID: host.grantID)
        let settings = NativeAgentApprovalSettings()
        settings.setMode(.fullAccess)
        store = NativeAgentWorkspaceAccessStore(approvalSettings: settings)
        store.selectChatApprovalMode(.fullAccess)
        let selection = ProjectSelectionContext(
            requestID: UUID(),
            windowID: UUID(),
            profileID: LocalProfileID(),
            grantID: ProjectGrantID(),
            grantRevision: 1,
            rootIdentity: host.rootIdentity,
            displayName: host.displayName,
            persistence: .sessionOnly
        )
        await store.replaceHost(host, selection: selection, commands: commands)
        binding = try XCTUnwrap(
            store.binding(selection: selection, isCurrent: { true })
        )
        store.acquireCommandLease = { [weak self] _ in
            NativeAgentEditorMutationLease { self?.releases += 1 }
        }
    }

    func cleanUp() {
        store.disconnect()
        try? FileManager.default.removeItem(at: root)
    }
}

private actor RuntimeCommandStreamProbe {
    private(set) var events: [NativeRuntimeEvent] = []
    private(set) var error: NativeRuntimeError?
    private var finished = false

    func record(_ event: NativeRuntimeEvent) { events.append(event) }
    func finish(error: NativeRuntimeError?) {
        self.error = error
        finished = true
    }
    func waitUntilFinished() async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while !finished {
            guard ContinuousClock.now < deadline else {
                throw RuntimeCommandCleanupFailure.timedOut
            }
            await Task.yield()
        }
    }
}

private struct RuntimeCommandPythonFixture: Sendable {
    enum Event: String {
        case launched
        case toolResult = "tool-result"
        case executionFinished = "execution-finished"
        case term
    }

    let directory: URL
    let script: URL
    let marker: URL

    init() throws {
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("fusion-runtime-command-child-" + UUID().uuidString)
        script = directory.appendingPathComponent("fixture.py")
        marker = directory.appendingPathComponent("event")
        try FileManager.default.createDirectory(
            at: directory,
            withIntermediateDirectories: false,
            attributes: [.posixPermissions: 0o700]
        )
        try Data(Self.source.utf8).write(to: script, options: .atomic)
    }

    var locator: StaticNativeRuntimeExecutableLocator {
        StaticNativeRuntimeExecutableLocator(location: .init(
            executableURL: URL(fileURLWithPath: "/usr/bin/python3"),
            arguments: [script.path, marker.path]
        ))
    }

    func waitForEvent(_ event: Event) async throws -> String {
        let url = eventURL(event)
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while !FileManager.default.fileExists(atPath: url.path) {
            guard ContinuousClock.now < deadline else {
                throw RuntimeCommandCleanupFailure.timedOut
            }
            await Task.yield()
        }
        return try String(contentsOf: url, encoding: .utf8)
    }

    func releaseChild() throws {
        let url = URL(fileURLWithPath: marker.path + ".release-child")
        if !FileManager.default.fileExists(atPath: url.path) {
            try Data().write(to: url, options: .atomic)
        }
    }

    func waitForLifetimeRelease() async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(12))
        while !(try lifetimeReleased()) {
            guard ContinuousClock.now < deadline else {
                throw RuntimeCommandCleanupFailure.timedOut
            }
            await Task.yield()
        }
    }

    func assertReaped() throws {
        let value = try String(contentsOf: eventURL(.launched), encoding: .utf8)
        let pid = try XCTUnwrap(pid_t(value))
        var status: Int32 = 0
        errno = 0
        XCTAssertEqual(Darwin.waitpid(pid, &status, WNOHANG), -1)
        XCTAssertEqual(errno, ECHILD)
    }

    func remove() { try? FileManager.default.removeItem(at: directory) }

    private func eventURL(_ event: Event) -> URL {
        URL(fileURLWithPath: marker.path + "." + event.rawValue)
    }

    private func lifetimeReleased() throws -> Bool {
        let descriptor = Darwin.open(marker.path + ".lifetime", O_RDWR)
        guard descriptor >= 0 else {
            if errno == ENOENT { return false }
            throw RuntimeCommandCleanupFailure.system(errno)
        }
        defer { Darwin.close(descriptor) }
        if flock(descriptor, LOCK_EX | LOCK_NB) == 0 {
            _ = flock(descriptor, LOCK_UN)
            return true
        }
        if errno == EWOULDBLOCK { return false }
        throw RuntimeCommandCleanupFailure.system(errno)
    }

    private static let source = #"""
import base64, fcntl, hashlib, hmac, json, os, signal, sys, time

marker = sys.argv[1]
signal.alarm(15)

def mark(name, value="1"):
    path = marker + "." + name
    if os.path.exists(path):
        return
    temporary = path + ".tmp-" + str(os.getpid()) + "-" + str(time.monotonic_ns())
    with open(temporary, "x") as receipt:
        receipt.write(str(value))
        receipt.flush()
        os.fsync(receipt.fileno())
    os.replace(temporary, path)

mark("launched", os.getpid())
lifetime = open(marker + ".lifetime", "x+")
fcntl.flock(lifetime.fileno(), fcntl.LOCK_EX | fcntl.LOCK_NB)

def on_term(_signal, _frame):
    mark("term")

signal.signal(signal.SIGTERM, on_term)
PROTOCOL = "fusion.native-runtime"
VERSION = 3
CALL_ID = "11111111-2222-3333-4444-555555555555"

def emit(value):
    sys.stdout.write(json.dumps(value, separators=(",", ":")) + "\n")
    sys.stdout.flush()

def b64(value):
    return base64.urlsafe_b64encode(value).decode("ascii").rstrip("=")

def unb64(value):
    return base64.urlsafe_b64decode(value + "=" * ((4 - len(value) % 4) % 4))

def digest(key, value):
    return hmac.new(key, value.encode("utf-8"), hashlib.sha256).digest()

def base(kind):
    return {"protocol":PROTOCOL,"version":VERSION,"type":kind}

def response(payload, sequence, session_id, session_key):
    encoded = b64(json.dumps(payload, separators=(",", ":")).encode("utf-8"))
    material = f"{PROTOCOL}|{VERSION}|response|{session_id}|{sequence}|{encoded}"
    return {**base("response"), "sessionId":session_id, "sequence":sequence,
            "payload":encoded, "mac":b64(digest(session_key, material))}

def read_request(sequence, session_id, session_key):
    line = sys.stdin.readline()
    if not line:
        os._exit(20)
    outer = json.loads(line)
    material = f"{PROTOCOL}|{VERSION}|request|{session_id}|{sequence}|{outer['payload']}"
    if (outer.get("protocol") != PROTOCOL or outer.get("version") != VERSION or
        outer.get("type") != "request" or outer.get("sessionId") != session_id or
        outer.get("sequence") != sequence or
        not hmac.compare_digest(outer["mac"], b64(digest(session_key, material)))):
        os._exit(21)
    return json.loads(unb64(outer["payload"]).decode("utf-8"))

secret = unb64(os.environ.pop("FUSION_NATIVE_RUNTIME_BOOTSTRAP_SECRET"))
child_nonce = b64(bytes(range(32)))
emit({**base("challenge"), "algorithm":"HMAC-SHA256", "childNonce":child_nonce})
auth = json.loads(sys.stdin.readline())
client_nonce = auth["clientNonce"]
proof = f"{PROTOCOL}|{VERSION}|client-auth|{auth['requestId']}|{child_nonce}|{client_nonce}"
if not hmac.compare_digest(auth["proof"], b64(digest(secret, proof))):
    os._exit(22)
salt = f"{child_nonce}|{client_nonce}".encode("utf-8")
info = f"{PROTOCOL}|{VERSION}|session-key".encode("utf-8")
prk = hmac.new(salt, secret, hashlib.sha256).digest()
session_key = hmac.new(prk, info + b"\x01", hashlib.sha256).digest()
session_id = b64(digest(session_key, f"{PROTOCOL}|{VERSION}|session-id"))
tools = ["listDirectory","readFile","readFileRange","searchFiles","createFile","replaceFile","editFile","createDirectory","movePath","trashPath","runCommand"]
ready = {"type":"ready", "requestId":auth["requestId"], "sessionId":session_id,
         "capabilities":{"generate":True,"cancel":True,"tools":True,"filesystem":False,
             "toolNames":["proposeNativeFile"],
             "fileProposals":{"version":1,"modes":["create","replace"],"maximumTextUTF8Bytes":16384,"maximumProposalsPerTurn":1},
             "workspaceTools":{"version":6,"maximumFileUTF8Bytes":262144,"maximumFragmentUTF8Bytes":16384,"maximumReadContextUTF8BytesPerTurn":1048576,"maximumResultUTF8BytesPerTurn":8388608,"maximumFrameBytes":4194304,"approvalToolNames":["createFile","replaceFile","editFile","createDirectory","movePath","trashPath","runCommand"],"toolNames":tools,"maximumResultUTF8Bytes":2097152,"maximumCallsPerTurn":96,"maximumApprovalWaitMs":600000,"maximumExecutionWaitMs":605000}},
         "limits":{"maxFrameBytes":65536}}
emit(response(ready, 1, session_id, session_key))
request = read_request(1, session_id, session_key)
request_id = request["requestId"]
grant_id = request["workspace"]["grantId"]
emit(response({"type":"accepted", "requestId":request_id}, 2, session_id, session_key))
call = {"type":"tool-call", "requestId":request_id, "callId":CALL_ID,
        "grantId":grant_id, "toolName":"runCommand",
        "arguments":{"path":".","command":"printf local-command","timeoutSeconds":30}}
emit(response(call, 3, session_id, session_key))

expected = [
    (2, "tool-approval", "waiting"),
    (3, "tool-approval", "resumed"),
    (4, "tool-execution", "started"),
    (5, "tool-execution", "finished"),
]
for sequence, kind, state in expected:
    phase = read_request(sequence, session_id, session_key)
    wanted = {"type":kind,"requestId":request_id,"callId":CALL_ID,
              "grantId":grant_id,"state":state}
    if phase != wanted:
        os._exit(30 + sequence)
mark("execution-finished")
result = read_request(6, session_id, session_key)
if (result.get("type") != "tool-result" or result.get("callId") != CALL_ID or
    result.get("success") != True):
    os._exit(40)
try:
    receipt = json.loads(result["output"])
except (KeyError, TypeError, json.JSONDecodeError):
    os._exit(41)
if (receipt.get("status") != "completed" or receipt.get("launched") != True or
    receipt.get("exitCode") != 0 or receipt.get("output") != "local-command" or
    receipt.get("cleanupIncomplete") != False):
    os._exit(42)
mark("tool-result")
while not os.path.exists(marker + ".release-child"):
    time.sleep(0.002)
os._exit(0)
"""#
}

private final class RuntimeCommandCleanupStateProbe: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: NativeRuntimeCleanupState?
    var value: NativeRuntimeCleanupState? { lock.withLock { stored } }
    func set(_ value: NativeRuntimeCleanupState) { lock.withLock { stored = value } }
}

private enum RuntimeCommandCleanupFailure: Error {
    case snapshotBlocked
    case timedOut
    case system(Int32)
}
#endif
