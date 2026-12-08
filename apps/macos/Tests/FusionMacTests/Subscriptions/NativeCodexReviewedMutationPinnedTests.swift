import CryptoKit
import Foundation
import FusionCore
import XCTest
@testable import FusionMac

@MainActor
final class NativeCodexReviewedMutationPinnedTests: XCTestCase {
    func testRealAccountOwnedFiveReviewsBoundaryFileAndOversizeRefusal() async throws {
        guard ProcessInfo.processInfo.environment["FUSION_CODEX_PINNED_WORKSPACE_FIXTURE"] == "1" else {
            throw XCTSkip("Opt-in pinned Codex, fresh account metadata and loopback model; no real authentication")
        }
        let root = URL(fileURLWithPath: "/private/tmp/fusion-codex-reviewed-mutations-" + UUID().uuidString)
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
        let account = NativeCodexAccountClient(launch: launch, transportFactory: { MutationFreshAccountTransport() }, workspaceCapability: .reviewedMutations)
        let store = NativeCodexSubscriptionStore(factory: { account }, openBrowser: { _ in XCTFail("No sign-in allowed"); return false })
        let access = NativeAgentWorkspaceAccessStore()
        let nativeReceipts = MutationPinnedReceipts()
        var releases = 0
        access.acquireMutationLease = { _, _ in NativeAgentEditorMutationLease { releases += 1 } }
        let host = try NativeAgentWorkspaceHost(rootURL: project, allowsEditing: true)
        let selection = ProjectSelectionContext(requestID: UUID(), windowID: UUID(), profileID: LocalProfileID(), grantID: ProjectGrantID(),
            grantRevision: 1, rootIdentity: host.rootIdentity, displayName: host.displayName, persistence: .sessionOnly)
        await access.replaceHost(host, selection: selection)
        access.requireApprovalForSession()
        do {
            store.reconnectSavedAccount()
            try await wait { store.isConnected || (!store.isConnecting && store.state != .disconnected) }
            try require(store.isConnected && store.workspaceMutationsAvailable, "Mutation-capable account must connect")
            store.loadModels(); try await wait { !store.loadingModels }
            let model = try XCTUnwrap(store.models.first { $0.model == "gpt-5.6-luna" })
            let provider = NativeLocalModelProvider(kind: .codex, providerId: "codex", modelId: model.id, baseUrl: "")
            let pane = NativeChatPaneStore(paneID: UUID(), runtime: store.makeChatRuntime(), provider: provider,
                configuration: { NativeModelConfiguration(provider: provider, subscriptionConnectionID: store.chatAdmissionID,
                    supportsSubscriptionWorkspaceReads: store.workspaceReadsAvailable, supportsSubscriptionWorkspaceMutations: store.workspaceMutationsAvailable) },
                workspaceBinding: {
                    let original = try XCTUnwrap(access.binding(selection: selection, isCurrent: { true }))
                    let observed = original.observingResults { call, result in nativeReceipts.capture(call, result) }
                    guard observed.publicationFence === original.publicationFence else { throw NativeSubscriptionToolError.invalidIdentity }
                    return observed
                })
            pane.draft = "Perform the five requested fixture mutations using native review."
            try require(pane.send(timeout: .seconds(5)), "Pane must admit native mutation run")
            let large = String(repeating: "é🌱\u{1}\n", count: 32768)
            try require(large.utf8.count == 262144, "Fixture must use exact native byte boundary")
            let changed = "replacement café 🌱\n", edited = "edited café 🌱\n"
            let names = ["createFile", "replaceFile", "editFile", "createDirectory", "movePath"]
            var approved = [String]()
            for (index, name) in names.enumerated() {
                try await wait(seconds: 45) { access.pendingReview != nil || !pane.isRunning }
                let review = try XCTUnwrap(access.pendingReview, pane.errorMessage ?? "No native review")
                try require(review.toolName == name, "Native review order must match actual vendor callback")
                if index == 0 {
                    try require(!FileManager.default.fileExists(atPath: project.appendingPathComponent("a.txt").path), "Preparation must not create file")
                    try require(Data(review.newText.utf8) == Data(large.utf8), "Full 256 KiB proposal must survive wire parsing losslessly")
                    // Deliberately cross the old immutable five-second client deadline
                    // while the exact native review, not vendor progress, owns the pause.
                    let heldAt = ContinuousClock.now
                    try await Task.sleep(for: .seconds(6))
                    try require(heldAt.duration(to: .now) >= .seconds(6), "Review hold must cross original generation timeout")
                    try require(pane.isRunning && access.pendingReview?.id == review.id, "Native review must remain alive beyond original generation deadline")
                } else if index <= 2 {
                    let expectedBefore = index == 1 ? large : changed
                    try require(try Data(contentsOf: project.appendingPathComponent("a.txt")) == Data(expectedBefore.utf8), "Previous native commit must be exact before next review")
                } else if index == 3 {
                    try require(try Data(contentsOf: project.appendingPathComponent("a.txt")) == Data(edited.utf8), "Unique edit must produce exact full contents")
                    try require(!FileManager.default.fileExists(atPath: project.appendingPathComponent("folder").path), "Directory review must not create path")
                } else {
                    try require(try FileManager.default.contentsOfDirectory(atPath: project.appendingPathComponent("folder").path).isEmpty, "Directory native commit must precede move review")
                    try require(!FileManager.default.fileExists(atPath: project.appendingPathComponent("folder/moved.txt").path), "Move review must not move early")
                }
                approved.append(name); access.resolveReview(id: review.id, approved: true)
            }
            try await wait(seconds: 45) { !pane.isRunning }
            try require(pane.errorMessage == nil, "Pinned mutation run failed: \(pane.errorMessage ?? "unknown")")
            try require(pane.messages.last?.content == "Five native mutations verified.", "Final reply must settle after native receipt continuation")
            try require(try Data(contentsOf: project.appendingPathComponent("folder/moved.txt")) == Data(edited.utf8), "Final moved bytes differ")
            try require(!FileManager.default.fileExists(atPath: project.appendingPathComponent("a.txt").path), "Native move must remove only source entry")
            try require(releases == 5 && !access.isApplying && access.pendingReview == nil, "All native review/commit leases must settle")
            try await wait { store.activeChatRequestID == nil }
            pane.draft = "overflow-probe: reject the too-large native proposal."
            try require(pane.send(), "Oversize refusal run must be admitted before untrusted argument validation")
            try await wait(seconds: 45) { !pane.isRunning || access.pendingReview != nil }
            try require(access.pendingReview == nil, "Oversize callback must never enter native review")
            try require(pane.errorMessage != nil, "Oversize callback must fail the affected run")
            try require(!FileManager.default.fileExists(atPath: project.appendingPathComponent("overflow.txt").path), "Oversize callback wrote a file")
            let lines = try Data(contentsOf: root.appendingPathComponent("requests.jsonl")).split(separator: 10)
            try require(lines.count == 7, "Five tool continuations plus overflow run require seven actual requests")
            var uniqueReceipts: [String: Data] = [:]
            for line in lines {
                let request = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(line)) as? [String: Any])
                try require(request["model"] as? String == model.model, "Selected catalog model changed")
                let tools = try NativeCodexCapturedTools.read(request); try NativeCodexCapturedTools.validateDirectNamespaces(tools)
                let fusion = try XCTUnwrap(tools.first { $0["type"] as? String == "namespace" && $0["name"] as? String == "fusion" })
                let native = try XCTUnwrap(fusion["tools"] as? [[String: Any]])
                let actualNames = native.compactMap { $0["name"] as? String }
                let expectedNames = (NativeSubscriptionToolCatalog.readNames + names).map { "fusion_" + $0 }
                // The pinned provider canonicalizes tool order alphabetically.
                try require(native.count == expectedNames.count && actualNames.count == expectedNames.count && Set(actualNames) == Set(expectedNames), "Exact native capability intersection must reach model")
                for item in request["input"] as? [[String: Any]] ?? [] where item["type"] as? String == "function_call_output" {
                    let id = try XCTUnwrap(item["call_id"] as? String)
                    let data = Data(try XCTUnwrap(item["output"] as? String).utf8)
                    if let previous = uniqueReceipts[id] { try require(previous == data, "Historical native receipt changed") }
                    uniqueReceipts[id] = data
                }
            }
            try require(uniqueReceipts.count == 5, "Only five actual native receipts may be model-visible")
            let observed = nativeReceipts.values
            try require(observed.count == 5, "Oversize callback must not reach native handler")
            let expectedTexts = [large, changed, edited, "", edited]
            for index in 0..<5 {
                let data = try XCTUnwrap(uniqueReceipts["call_" + String(index)])
                try require(observed[index].name == names[index] && observed[index].success && observed[index].bytes == data,
                    "Every model-visible receipt must preserve the exact actual native handler result bytes")
                let receipt = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
                if index != 3 {
                    try require(receipt["sha256"] as? String == Self.hash(expectedTexts[index]), "Model-visible native hash must match verified file bytes")
                    try require(receipt["byteCount"] as? Int == expectedTexts[index].utf8.count, "Model-visible native byte count differs")
                }
                let recovery = try XCTUnwrap(receipt["recoveryPath"] as? String)
                try require(FileManager.default.fileExists(atPath: project.appendingPathComponent(recovery + "/verified.json").path), "Model-visible receipt lacks actual native verified journal")
            }
            access.disconnect(); await store.disconnect()
            try require(!store.cleanupIncomplete, "Exact account lease must drain")
            try JSONSerialization.data(withJSONObject: ["passed": true, "approvedTools": approved, "modelRequests": lines.count,
                "modelVisibleNativeReceipts": uniqueReceipts.count, "exactNativeReceiptComparisons": observed.count, "acceptedFileBytes": large.utf8.count, "rejectedFileBytes": large.utf8.count + 1,
                "nativeLeaseReleases": releases, "selectedWireModel": model.model, "generationBudgetSeconds": 5, "nativeReviewHeldAtLeastSeconds": 6,
                "boundary": "Fresh real pinned account transport must prove nil account before metadata synthesis; production workspace factory, model catalog, native review/store/writer and HTTP requests are real; model responses synthetic"], options: [.sortedKeys]).write(to: root.appendingPathComponent("result.json"))
            print("Codex reviewed mutation evidence: \(root.path)")
        } catch {
            access.resolveReview(approved: false); access.disconnect(); await store.disconnect()
            try? JSONSerialization.data(withJSONObject: ["passed": false, "cleanupIncomplete": store.cleanupIncomplete]).write(to: root.appendingPathComponent("result.json"))
            print("Codex reviewed mutation failed evidence: \(root.path)")
            throw error
        }
    }
    private func wait(seconds: Int = 10, _ condition: () async -> Bool) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(seconds))
        while ContinuousClock.now < deadline { if await condition() { return }; try await Task.sleep(for: .milliseconds(5)) }
        throw NativeRuntimeError.timedOut
    }
    private func require(_ condition: Bool, _ message: String) throws {
        guard condition else { XCTFail(message); throw NativeCodexTransportError.unexpectedResponse }
    }
    private static func hash(_ text: String) -> String { SHA256.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined() }
    private static let server = #"""
import json,http.server,pathlib,hashlib
large='é🌱\x01\n'*32768
changed='replacement café 🌱\n'
def sha(text):return hashlib.sha256(text.encode()).hexdigest()
actions=[('createFile',{'path':'a.txt','text':large}),('replaceFile',{'path':'a.txt','text':changed,'expectedHash':sha(large)}),('editFile',{'path':'a.txt','oldText':'replacement','newText':'edited','expectedHash':sha(changed)}),('createDirectory',{'path':'folder'}),('movePath',{'path':'a.txt','destination':'folder/moved.txt'})]
sequence=0
class H(http.server.BaseHTTPRequestHandler):
 def log_message(self,*args):pass
 def do_POST(self):
  global sequence
  n=int(self.headers['Content-Length']);assert 0<n<=16777216
  raw=self.rfile.read(n);q=json.loads(raw);sequence+=1;assert sequence<=7
  with open('requests.jsonl','ab') as f:f.write(raw+b'\n')
  receipts=[i for i in q['input'] if i.get('type')=='function_call_output']
  overflow='overflow-probe' in json.dumps(q['input'])
  index=len(receipts)
  if overflow or index<5:
   name,args=('createFile',{'path':'overflow.txt','text':large+'x'}) if overflow else actions[index]
   item={'id':'function_'+str(sequence),'type':'function_call','call_id':'overflow' if overflow else 'call_'+str(index),'name':'fusion_'+name,'namespace':'fusion','arguments':json.dumps(args)};events=[]
  else:
   text='Five native mutations verified.'
   item={'id':'final','type':'message','role':'assistant','status':'completed','content':[{'type':'output_text','text':text,'annotations':[]}]}
   events=[{'type':'response.output_item.added','output_index':0,'item':dict(item,status='in_progress',content=[])},{'type':'response.output_text.delta','item_id':item['id'],'output_index':0,'content_index':0,'delta':text}]
  response={'id':'response_'+str(sequence),'object':'response','status':'completed','output':[item],'usage':{'input_tokens':1,'output_tokens':2,'total_tokens':3}}
  events=[{'type':'response.created','response':dict(response,status='in_progress',output=[])}]+events+[{'type':'response.output_item.done','output_index':0,'item':item},{'type':'response.completed','response':response}]
  body=''.join('data: '+json.dumps(e)+'\n\n' for e in events).encode()
  self.send_response(200);self.send_header('Content-Type','text/event-stream');self.send_header('Content-Length',str(len(body)));self.end_headers();self.wfile.write(body)
s=http.server.HTTPServer(('127.0.0.1',0),H);pathlib.Path('port').write_text(str(s.server_port));s.serve_forever()
"""#
}

private final class MutationPinnedReceipts: @unchecked Sendable {
    struct Entry { let name: String; let success: Bool; let bytes: Data }
    private let lock = NSLock()
    private var entries: [Entry] = []
    var values: [Entry] { lock.withLock { entries } }
    func capture(_ call: NativeWorkspaceToolCall, _ result: NativeWorkspaceToolResult) {
        lock.withLock { entries.append(.init(name: call.toolName, success: result.success, bytes: Data(result.output.utf8))) }
    }
}

private actor MutationFreshAccountTransport: NativeCodexAccountTransporting {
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
