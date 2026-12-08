import Foundation
import FusionCore
import XCTest
@testable import FusionMac

@MainActor
final class NativeCodexReviewedCommandPinnedTests: XCTestCase {
    func testRealAccountOwnedCommandsReviewExecutionTimingAndExactReceipts() async throws {
        guard ProcessInfo.processInfo.environment["FUSION_CODEX_PINNED_WORKSPACE_FIXTURE"] == "1" else {
            throw XCTSkip("Opt-in pinned Codex and loopback synthetic responses; no real authentication")
        }
        let root = URL(fileURLWithPath: "/private/tmp/fusion-codex-reviewed-commands-" + UUID().uuidString)
        let project = root.appendingPathComponent("project")
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
        try Self.server.write(to: root.appendingPathComponent("server.py"), atomically: true, encoding: .utf8)
        let server = Process(); server.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        server.arguments = [root.appendingPathComponent("server.py").path]; server.environment = ["PATH": "/usr/bin:/bin"]
        server.currentDirectoryURL = root; server.standardOutput = FileHandle.nullDevice; server.standardError = FileHandle.nullDevice
        try NativeCodexFixtureServer.start(server, test: self)
        try await wait { FileManager.default.fileExists(atPath: root.appendingPathComponent("port").path) }
        let port = try XCTUnwrap(Int(String(contentsOf: root.appendingPathComponent("port"), encoding: .utf8)))
        let prepared = try NativeCodexAccountLaunch.prepare(stateRoot: root.appendingPathComponent("state"), forbiddenRoots: [project])
        let launch = NativeCodexAccountLaunch(arguments: prepared.arguments + ["-c", "model_provider=\"fusion_fixture\"", "-c",
            "model_providers.fusion_fixture={name=\"Fusion fixture\",base_url=\"http://127.0.0.1:\(port)/v1\",wire_api=\"responses\",requires_openai_auth=false,supports_websockets=false}"],
            directory: prepared.directory, environment: prepared.environment, lease: prepared.lease)
        let account = NativeCodexAccountClient(launch: launch, transportFactory: { CommandFreshAccountTransport() }, workspaceCapability: .reviewedCommands)
        let store = NativeCodexSubscriptionStore(factory: { account }, openBrowser: { _ in XCTFail("No sign-in allowed"); return false })
        let access = NativeAgentWorkspaceAccessStore(), receipts = CommandPinnedReceipts()
        var releases = 0
        access.acquireCommandLease = { _ in NativeAgentEditorMutationLease { releases += 1 } }
        let host = try NativeAgentWorkspaceHost(rootURL: project, allowsEditing: true)
        let commands = try NativeAgentCommandHost(rootURL: project, grantID: host.grantID)
        let selection = ProjectSelectionContext(requestID: UUID(), windowID: UUID(), profileID: LocalProfileID(), grantID: ProjectGrantID(),
            grantRevision: 1, rootIdentity: host.rootIdentity, displayName: host.displayName, persistence: .sessionOnly)
        await access.replaceHost(host, selection: selection, commands: commands)
        access.requireApprovalForSession()
        do {
            store.reconnectSavedAccount()
            try await wait { store.isConnected || (!store.isConnecting && store.state != .disconnected) }
            try require(store.isConnected && store.workspaceCommandsAvailable, "Explicit command-capable account must connect")
            store.loadModels(); try await wait { !store.loadingModels }
            let model = try XCTUnwrap(store.models.first { $0.model == "gpt-5.6-luna" })
            let provider = NativeLocalModelProvider(kind: .codex, providerId: "codex", modelId: model.id, baseUrl: "")
            let pane = NativeChatPaneStore(paneID: UUID(), runtime: store.makeChatRuntime(), provider: provider,
                configuration: { NativeModelConfiguration(provider: provider, subscriptionConnectionID: store.chatAdmissionID,
                    supportsSubscriptionWorkspaceReads: store.workspaceReadsAvailable,
                    supportsSubscriptionWorkspaceMutations: store.workspaceMutationsAvailable,
                    supportsSubscriptionWorkspaceCommands: store.workspaceCommandsAvailable) },
                workspaceBinding: {
                    try XCTUnwrap(access.binding(selection: selection, isCurrent: { true })).observingResults { receipts.capture($0, $1) }
                })
            pane.draft = "Execute the two reviewed fixture commands."
            try require(pane.send(timeout: .seconds(5)), "Command run must be admitted")
            for index in 0..<2 {
                try await wait(seconds: 45) { access.pendingCommandReview != nil || !pane.isRunning }
                let review = try XCTUnwrap(access.pendingCommandReview, pane.errorMessage ?? "No command review")
                if index == 0 {
                    try require(!FileManager.default.fileExists(atPath: project.appendingPathComponent("result.txt").path), "Review must not execute early")
                    try await Task.sleep(for: .seconds(6))
                    try require(pane.isRunning && access.pendingCommandReview?.id == review.id, "Review must outlive five-second generation deadline")
                } else {
                    try require(try String(contentsOf: project.appendingPathComponent("result.txt"), encoding: .utf8) == "first", "First command must settle before next review")
                }
                access.resolveReview(id: review.id, approved: true)
                if index == 0 {
                    try await wait { FileManager.default.fileExists(atPath: project.appendingPathComponent("result.txt").path) }
                    try await Task.sleep(for: .seconds(6))
                    try require(pane.isRunning && access.isApplying, "Execution must outlive remaining generation interval")
                    try Data().write(to: project.appendingPathComponent("continue"))
                }
            }
            try await wait(seconds: 45) { !pane.isRunning }
            try require(pane.errorMessage == nil, "Pinned command failed: \(pane.errorMessage ?? "unknown")")
            try require(pane.messages.last?.content == "Two native commands verified.", "Final reply must follow both native receipts")
            try require(try String(contentsOf: project.appendingPathComponent("result.txt"), encoding: .utf8) == "first-second", "Actual command file contents differ")
            try require(releases == 2 && !access.isApplying, "Both editor leases must release")
            try await wait { store.activeChatRequestID == nil }
            pane.draft = "Follow-up verifies the original account lease was returned."
            try require(pane.send(), "Next turn must reacquire original account lease")
            try await wait(seconds: 45) { !pane.isRunning }
            try require(pane.errorMessage == nil && pane.messages.last?.content == "Account reused.", "Next account-owned turn failed")
            let lines = try Data(contentsOf: root.appendingPathComponent("requests.jsonl")).split(separator: 10)
            try require(lines.count == 4, "Expected two tool continuations and one subsequent turn")
            var outputs: [String: Data] = [:]
            for line in lines {
                let request = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(line)) as? [String: Any])
                try require(request["model"] as? String == model.model, "Selected wire model changed")
                let tools = try NativeCodexCapturedTools.read(request); try NativeCodexCapturedTools.validateDirectNamespaces(tools)
                let fusion = try XCTUnwrap(tools.first { $0["name"] as? String == "fusion" })
                let actual = try XCTUnwrap(fusion["tools"] as? [[String: Any]]).compactMap { $0["name"] as? String }
                let expected = (NativeSubscriptionToolCatalog.readNames + NativeSubscriptionToolCatalog.mutationNames + ["runCommand"]).map { "fusion_" + $0 }
                try require(actual.count == expected.count && Set(actual) == Set(expected), "Unexpected native capability intersection")
                for item in request["input"] as? [[String: Any]] ?? [] where item["type"] as? String == "function_call_output" {
                    let id = try XCTUnwrap(item["call_id"] as? String), bytes = Data(try XCTUnwrap(item["output"] as? String).utf8)
                    if let previous = outputs[id] { try require(previous == bytes, "Historical receipt changed") }
                    outputs[id] = bytes
                }
            }
            let native = receipts.values
            try require(native.count == 2 && outputs.count == 2, "Exactly two native commands must execute")
            for index in 0..<2 {
                try require(native[index].name == "runCommand" && native[index].success && native[index].bytes == outputs["call_\(index)"], "Model receipt differs from exact native result")
            }
            access.disconnect(); await store.disconnect()
            try require(!store.cleanupIncomplete, "Original account must drain fully")
            try JSONSerialization.data(withJSONObject: ["passed": true, "commands": 2, "requests": lines.count,
                "selectedWireModel": model.model, "nativeLeaseReleases": releases, "generationSeconds": 5,
                "reviewHeldSeconds": 6, "executionHeldSeconds": 6,
                "boundary": "Real pinned account/adapter/catalog and native review/worker; fresh nil-account checked before synthetic metadata; synthetic loopback model responses"], options: [.sortedKeys]).write(to: root.appendingPathComponent("result.json"))
            print("Codex reviewed command evidence: \(root.path)")
        } catch {
            access.resolveReview(approved: false); access.disconnect(); await store.disconnect()
            print("Codex reviewed command failed evidence: \(root.path)")
            throw error
        }
    }
    private func wait(seconds: Int = 10, _ condition: () async -> Bool) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(seconds))
        while ContinuousClock.now < deadline { if await condition() { return }; try await Task.sleep(for: .milliseconds(5)) }
        throw NativeRuntimeError.timedOut
    }
    private func require(_ value: Bool, _ message: String) throws {
        guard value else { XCTFail(message); throw NativeCodexTransportError.unexpectedResponse }
    }
    private static let server = #"""
import json,http.server,pathlib
sequence=0
commands=['printf first > result.txt; while [ ! -e continue ]; do sleep 0.1; done; cat result.txt','printf -- -second >> result.txt; cat result.txt']
class H(http.server.BaseHTTPRequestHandler):
 def log_message(self,*args):pass
 def do_POST(self):
  global sequence
  n=int(self.headers['Content-Length']);assert 0<n<=16777216
  raw=self.rfile.read(n);q=json.loads(raw);sequence+=1;assert sequence<=4
  with open('requests.jsonl','ab') as f:f.write(raw+b'\n')
  follow='Follow-up verifies' in json.dumps(q['input'])
  index=len([i for i in q['input'] if i.get('type')=='function_call_output'])
  if not follow and index<2:
   item={'id':'function_'+str(sequence),'type':'function_call','call_id':'call_'+str(index),'name':'fusion_runCommand','namespace':'fusion','arguments':json.dumps({'path':'.','command':commands[index],'timeoutSeconds':20})};events=[]
  else:
   text='Account reused.' if follow else 'Two native commands verified.'
   item={'id':'final','type':'message','role':'assistant','status':'completed','content':[{'type':'output_text','text':text,'annotations':[]}]}
   events=[{'type':'response.output_item.added','output_index':0,'item':dict(item,status='in_progress',content=[])},{'type':'response.output_text.delta','item_id':item['id'],'output_index':0,'content_index':0,'delta':text}]
  response={'id':'response_'+str(sequence),'object':'response','status':'completed','output':[item],'usage':{'input_tokens':1,'output_tokens':2,'total_tokens':3}}
  events=[{'type':'response.created','response':dict(response,status='in_progress',output=[])}]+events+[{'type':'response.output_item.done','output_index':0,'item':item},{'type':'response.completed','response':response}]
  body=''.join('data: '+json.dumps(e)+'\n\n' for e in events).encode()
  self.send_response(200);self.send_header('Content-Type','text/event-stream');self.send_header('Content-Length',str(len(body)));self.end_headers();self.wfile.write(body)
s=http.server.HTTPServer(('127.0.0.1',0),H);pathlib.Path('port').write_text(str(s.server_port));s.serve_forever()
"""#
}

private final class CommandPinnedReceipts: @unchecked Sendable {
    struct Entry { let name: String; let success: Bool; let bytes: Data }
    private let lock = NSLock()
    private var entries: [Entry] = []
    var values: [Entry] { lock.withLock { entries } }
    func capture(_ call: NativeWorkspaceToolCall, _ result: NativeWorkspaceToolResult) {
        lock.withLock { entries.append(.init(name: call.toolName, success: result.success, bytes: Data(result.output.utf8))) }
    }
}

private actor CommandFreshAccountTransport: NativeCodexAccountTransporting {
    let actual = NativeCodexOwnedAccountTransport()
    func prepare(launch: NativeCodexAccountLaunch) async throws { try await actual.prepare(launch: launch) }
    func events() async -> AsyncStream<NativeCodexAccountEvent> { await actual.events() }
    func request(_ request: NativeCodexProtocol.Request, timeout: Duration) async throws -> Data {
        switch request { case .accountRead, .models: break; default: throw NativeCodexTransportError.invalidRequest }
        let result = try await actual.request(request, timeout: timeout)
        switch request {
        case .accountRead:
            guard try NativeCodexAccountSummary.parse(result) == nil else { throw NativeCodexTransportError.invalidRequest }
            return Data(#"{"account":{"type":"chatgpt","planType":"pro"}}"#.utf8)
        case .models: return result
        default: throw NativeCodexTransportError.invalidRequest
        }
    }
    func textEvents(model: String, reasoningEffort: String? = nil, transcript: String, timeout: Duration,
                    admission: NativeCodexAccountTextAdmission) async throws -> AsyncThrowingStream<NativeCodexTextEvent, Error> {
        throw NativeCodexTransportError.invalidRequest
    }
    func cancelAndDrain() async -> Bool { await actual.cancelAndDrain() }
    var cleanupState: NativeRuntimeCleanupState { get async { await actual.cleanupState } }
    func cancelAndDrainState() async -> NativeRuntimeCleanupState { await actual.cancelAndDrainState() }
}
