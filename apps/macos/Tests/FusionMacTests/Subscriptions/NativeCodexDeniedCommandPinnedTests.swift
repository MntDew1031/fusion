import Foundation
import FusionCore
import XCTest
@testable import FusionMac

/// Real pinned CLI, native review and shared publisher; only the model is synthetic.
/// The isolated fixture fixes its wire model to gpt-5.4 and does not prove account UI reuse.
@MainActor
final class NativeCodexDeniedCommandPinnedTests: XCTestCase {
    func testDeclinedNativeCommandReturnsExactReceiptAndSettlesPinnedTurn() async throws {
        guard ProcessInfo.processInfo.environment["FUSION_CODEX_PINNED_WORKSPACE_FIXTURE"] == "1" else {
            throw XCTSkip("Opt-in declared Codex / synthetic loopback; no saved account or live inference")
        }
        let root = URL(fileURLWithPath: "/private/tmp/fusion-codex-denied-command-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false,
                                               attributes: [.posixPermissions: 0o700])
        let project = root.appendingPathComponent("project")
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: false)
        let target = project.appendingPathComponent("denied.txt")
        print("Codex denied command evidence: \(root.path)")
        try Self.server.write(to: root.appendingPathComponent("server.py"), atomically: true, encoding: .utf8)
        let server = Process()
        server.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        server.arguments = [root.appendingPathComponent("server.py").path]
        server.environment = ["PATH": "/usr/bin:/bin"]
        server.currentDirectoryURL = root
        server.standardOutput = FileHandle.nullDevice
        let errorURL = root.appendingPathComponent("server-stderr.txt")
        try Data().write(to: errorURL)
        let serverError = try FileHandle(forWritingTo: errorURL)
        defer { try? serverError.close() }
        server.standardError = serverError
        let serverOwner = try NativeCodexFixtureServer.start(server, test: self)
        try await wait { FileManager.default.fileExists(atPath: root.appendingPathComponent("port").path) }
        let port = try XCTUnwrap(Int(String(contentsOf: root.appendingPathComponent("port"), encoding: .utf8)))
        let access = NativeAgentWorkspaceAccessStore()
        let capture = DeniedCommandPinnedCapture()
        var acquisitions = 0
        access.acquireCommandLease = { _ in
            acquisitions += 1
            return NativeAgentEditorMutationLease {}
        }
        let host = try NativeAgentWorkspaceHost(rootURL: project, allowsEditing: true)
        let commands = try NativeAgentCommandHost(rootURL: project, grantID: host.grantID)
        let selection = ProjectSelectionContext(requestID: UUID(), windowID: UUID(), profileID: LocalProfileID(),
            grantID: ProjectGrantID(), grantRevision: 1, rootIdentity: host.rootIdentity,
            displayName: host.displayName, persistence: .sessionOnly)
        await access.replaceHost(host, selection: selection, commands: commands)
        access.requireApprovalForSession()
        defer { access.disconnect() }
        let original = try XCTUnwrap(access.binding(selection: selection, isCurrent: { true }))
        let workspace = original.observingResults { capture.receipt($0, $1) }
        let binding = NativeSubscriptionRunBinding(requestID: UUID().uuidString,
            subscriptionConnectionID: UUID().uuidString, workspace: workspace, isCurrent: { true })
        let client = try NativeCodexWorkspaceClient.isolatedFixture(stateRoot: root.appendingPathComponent("state"),
            projectRoot: project, port: port, binding: binding,
            profile: .init(verifiedVersion: NativeCodexProtocol.supportedVersion, maximumCalls: 1, workspaceCapability: .reviewedCommands),
            capture: { try capture.stdout($0) })
        var completion: Result<NativeCodexWorkspaceClient.Outcome, Error>?
        let run = Task {
            do {
                completion = .success(try await client.run(model: "gpt-5.4",
                    prompt: "Request the fixture command and handle its native decline.", remaining: .seconds(40)))
            } catch { completion = .failure(error) }
        }
        var declined = false
        do {
            try await wait(seconds: 30) { access.pendingCommandReview != nil || completion != nil }
            let review = try XCTUnwrap(access.pendingCommandReview, "Run ended before native review: \(String(describing: completion))")
            try require(!FileManager.default.fileExists(atPath: target.path), "Command must not execute before review")
            access.resolveReview(id: review.id, approved: false)
            declined = true
            try await wait(seconds: 45) { completion != nil }
            await run.value
            let outcome = try XCTUnwrap(completion).get()
            let drained = await client.finishAndDrain()
            let serverDrained = await serverOwner.stopAndDrain()
            try capture.save(root: root, passed: true, error: nil, declined: declined,
                drained: drained, serverDrained: serverDrained, targetExists: FileManager.default.fileExists(atPath: target.path),
                acquisitions: acquisitions)
            try require(drained && serverDrained, "Exact owned vendor and server processes must settle")
            try require(outcome.text == "Command decline handled." && outcome.calls == 1, "Final synthetic reply must follow one native denial")
            try require(!FileManager.default.fileExists(atPath: target.path) && acquisitions == 0, "Decline must launch no command or editor lease")
            try require(access.pendingCommandReview == nil && !access.isApplying, "Native review must settle")
            let receipts = capture.receipts
            try require(receipts.count == 1 && receipts[0].name == "runCommand" && !receipts[0].success,
                        "Exactly one failed native command receipt must be produced")
            let lines = try Data(contentsOf: root.appendingPathComponent("requests.jsonl")).split(separator: 10)
            try require(lines.count == 2, "The model must receive precisely one command continuation")
            let second = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(lines[1])) as? [String: Any])
            let outputs = (second["input"] as? [[String: Any]] ?? []).filter { $0["type"] as? String == "function_call_output" }
            try require(outputs.count == 1 && outputs[0]["call_id"] as? String == "call_denied"
                && Data((outputs[0]["output"] as? String ?? "").utf8) == receipts[0].bytes,
                "Pinned continuation must preserve the exact native denial and call ID")
            let frames = try capture.bytes.split(separator: 10).map { try JSONSerialization.jsonObject(with: Data($0)) }
            let completed = frames.compactMap { $0 as? [String: Any] }.filter { $0["method"] as? String == "item/completed" }
                .compactMap { ($0["params"] as? [String: Any])?["item"] as? [String: Any] }
                .filter { $0["type"] as? String == "dynamicToolCall" }
            try require(completed.count == 1 && completed[0]["id"] as? String == "call_denied"
                && completed[0]["status"] as? String == "failed" && completed[0]["success"] as? Bool == false,
                "Pinned failed completion schema must be captured exactly")
        } catch {
            access.resolveReview(approved: false)
            run.cancel()
            let drained = await client.cancelAndDrain()
            await run.value
            let serverDrained = await serverOwner.stopAndDrain()
            try? capture.save(root: root, passed: false, error: String(describing: error), declined: declined,
                drained: drained, serverDrained: serverDrained, targetExists: FileManager.default.fileExists(atPath: target.path),
                acquisitions: acquisitions)
            XCTAssertTrue(drained && serverDrained, "Failed fixture must drain both exact owned subprocesses")
            XCTAssertFalse(FileManager.default.fileExists(atPath: target.path), "Declined command wrote its target")
            throw error
        }
    }

    private func wait(seconds: Int = 10, _ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(seconds))
        while ContinuousClock.now < deadline {
            if condition() { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        throw NativeRuntimeError.timedOut
    }
    private func require(_ value: Bool, _ message: String) throws {
        guard value else { XCTFail(message); throw NativeCodexTransportError.unexpectedResponse }
    }
    private static let server = #"""
import json,http.server,pathlib,time
sequence=0
class H(http.server.BaseHTTPRequestHandler):
 def log_message(self,*args):pass
 def setup(self):
  super().setup();self.connection.settimeout(3)
 def do_POST(self):
  global sequence
  n=int(self.headers['Content-Length']);assert 0<n<=16777216
  raw=self.rfile.read(n);assert len(raw)==n
  q=json.loads(raw);sequence+=1
  with open('requests.jsonl','ab') as f:f.write(raw+b'\n')
  assert sequence<=2 and q['model']=='gpt-5.4'
  outputs=[i for i in q['input'] if i.get('type')=='function_call_output']
  if sequence==1:
   assert not outputs
   item={'id':'function_denied','type':'function_call','call_id':'call_denied','name':'fusion_runCommand','arguments':json.dumps({'path':'.','command':'printf should-not-exist > denied.txt','timeoutSeconds':10})};events=[]
  else:
   assert len(outputs)==1 and outputs[0]['call_id']=='call_denied'
   assert outputs[0]['output']=='The command was declined. No command was launched.'
   text='Command decline handled.'
   item={'id':'final','type':'message','role':'assistant','status':'completed','content':[{'type':'output_text','text':text,'annotations':[]}]}
   events=[{'type':'response.output_item.added','output_index':0,'item':dict(item,status='in_progress',content=[])},{'type':'response.output_text.delta','item_id':item['id'],'output_index':0,'content_index':0,'delta':text}]
  response={'id':'response_'+str(sequence),'object':'response','status':'completed','output':[item],'usage':{'input_tokens':1,'output_tokens':2,'total_tokens':3}}
  events=[{'type':'response.created','response':dict(response,status='in_progress',output=[])}]+events+[{'type':'response.output_item.done','output_index':0,'item':item},{'type':'response.completed','response':response}]
  body=''.join('data: '+json.dumps(e)+'\n\n' for e in events).encode()
  self.send_response(200);self.send_header('Content-Type','text/event-stream');self.send_header('Content-Length',str(len(body)));self.end_headers();self.wfile.write(body)
s=http.server.HTTPServer(('127.0.0.1',0),H);s.timeout=1
pathlib.Path('port').write_text(str(s.server_port))
deadline=time.monotonic()+100
while time.monotonic()<deadline:s.handle_request()
s.server_close()
"""#
}

private final class DeniedCommandPinnedCapture: @unchecked Sendable {
    struct Receipt { let name: String; let success: Bool; let bytes: Data }
    private let lock = NSLock()
    private var captured = Data()
    private var native: [Receipt] = []
    var bytes: Data { lock.withLock { captured } }
    var receipts: [Receipt] { lock.withLock { native } }
    func stdout(_ data: Data) throws {
        try lock.withLock {
            guard captured.count + data.count <= 4_194_304 else { throw NativeSubscriptionToolError.limit }
            captured.append(data)
        }
    }
    func receipt(_ call: NativeWorkspaceToolCall, _ result: NativeWorkspaceToolResult) {
        lock.withLock { native.append(.init(name: call.toolName, success: result.success, bytes: Data(result.output.utf8))) }
    }
    func save(root: URL, passed: Bool, error: String?, declined: Bool, drained: Bool,
              serverDrained: Bool, targetExists: Bool, acquisitions: Int) throws {
        try bytes.write(to: root.appendingPathComponent("vendor-stdout.jsonl"))
        try JSONSerialization.data(withJSONObject: receipts.map {
            ["name": $0.name, "success": $0.success, "output": String(decoding: $0.bytes, as: UTF8.self)] as [String: Any]
        }, options: [.sortedKeys]).write(to: root.appendingPathComponent("native-receipts.json"))
        try JSONSerialization.data(withJSONObject: ["passed": passed, "error": error as Any? ?? NSNull(), "declined": declined,
            "vendorDrained": drained, "serverDrained": serverDrained, "targetExists": targetExists,
            "editorLeaseAcquisitions": acquisitions, "pinnedVersion": NativeCodexProtocol.supportedVersion, "syntheticWireModel": "gpt-5.4",
            "boundary": "Real native review, publisher and pinned subprocess; fresh private state and synthetic loopback model"],
            options: [.sortedKeys]).write(to: root.appendingPathComponent("result.json"))
    }
}
