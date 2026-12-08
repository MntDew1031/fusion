import CryptoKit
import Foundation
import FusionCore
import XCTest
@testable import FusionMac

@MainActor
final class NativeCodexPaneAccountCompositionTests: XCTestCase {
    /// Real pane/store, account owner/listener/lease, pinned account transports,
    /// production workspace factory, native host and model HTTP transport. Only
    /// connected-account metadata is synthetic: fresh account/read must first
    /// prove no account exists. No saved credentials or live inference are used.
    func testTwoPaneReadsThroughRealAccountLeaseAndPinnedWorkspace() async throws {
        try await runTwoPaneReads()
    }

    private func runTwoPaneReads() async throws {
        guard ProcessInfo.processInfo.environment["FUSION_CODEX_PINNED_WORKSPACE_FIXTURE"] == "1" else {
            throw XCTSkip("Opt-in composed pane/store/account/pinned workspace fixture; synthetic account metadata and loopback model responses")
        }
        let root = URL(fileURLWithPath: "/private/tmp/fusion-codex-pane-composition-" + UUID().uuidString)
        let project = root.appendingPathComponent("project")
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
        let source = Data("Composed source: café 😀.\n".utf8)
        try source.write(to: project.appendingPathComponent("fixture.txt"))
        let serverScript = root.appendingPathComponent("server.py")
        try Self.server.write(to: serverScript, atomically: true, encoding: .utf8)
        let server = Process()
        server.executableURL = URL(fileURLWithPath: "/usr/bin/python3"); server.arguments = [serverScript.path]
        server.environment = ["PATH": "/usr/bin:/bin"]; server.currentDirectoryURL = root
        server.standardOutput = FileHandle.nullDevice; server.standardError = FileHandle.nullDevice
        try NativeCodexFixtureServer.start(server, test: self)
        try await wait("Synthetic model server startup") { FileManager.default.fileExists(atPath: root.appendingPathComponent("port").path) }
        let port = try XCTUnwrap(Int(String(contentsOf: root.appendingPathComponent("port"), encoding: .utf8)))
        let prepared = try NativeCodexAccountLaunch.prepare(stateRoot: root.appendingPathComponent("state"), forbiddenRoots: [project])
        let launch = NativeCodexAccountLaunch(arguments: prepared.arguments + ["-c", "model_provider=\"fusion_fixture\"",
            "-c", "model_providers.fusion_fixture={name=\"Fusion fixture\",base_url=\"http://127.0.0.1:\(port)/v1\",wire_api=\"responses\",requires_openai_auth=false,supports_websockets=false}"],
            directory: prepared.directory, environment: prepared.environment, lease: prepared.lease)
        let metrics = CompositionMetrics()
        let account = NativeCodexAccountClient(launch: launch, transportFactory: { FreshAccountMetadataTransport(metrics: metrics) })
        // Default real workspace factory deliberately remains in use.
        let store = NativeCodexSubscriptionStore(factory: { account }, openBrowser: { _ in XCTFail("No browser or login is allowed"); return false })
        var fences = [NativeWorkspacePublicationFence]()
        do {
            store.reconnectSavedAccount()
            try await wait("Store must connect through synthetic metadata after real nil account/read") { store.isConnected || (!store.isConnecting && store.state != .disconnected) }
            try require(store.isConnected, "Store did not connect: \(store.state)")
            store.loadModels()
            try await wait("Actual pinned model/list must settle") { !store.loadingModels }
            let selected = try XCTUnwrap(store.models.first(where: { $0.model == "gpt-5.6-luna" }), "Fresh pinned model/list must expose an actual selectable catalog; no catalog is synthesized")
            let provider = NativeLocalModelProvider(kind: .codex, providerId: "codex", modelId: selected.id, baseUrl: "")
            let host = try NativeAgentWorkspaceHost(rootURL: project)
            let owner = LocalProfileID()
            let historyRoot = root.appendingPathComponent("history")
            let profile = CompositionProfile(owner)
            let library = NativeChatLibraryService(ownerID: owner, profile: profile,
                storage: NativeChatFolderThreadStorage(rootURL: historyRoot, owner: owner))
            await library.load()
            let thread = try await library.createThread()
            let selectedRuntime = CompositionPreparedRuntime(base: store.makeChatRuntime(), metrics: metrics)
            let router = NativeProviderRoutingRuntime(local: CompositionRejectingRuntime(),
                preparedSubscriptions: [.codex], resolve: { kind, _ in kind == .codex ? selectedRuntime : nil })
            let pane = NativeChatPaneStore(paneID: UUID(), runtime: router, provider: provider,
                configuration: { NativeModelConfiguration(provider: provider, subscriptionConnectionID: store.chatAdmissionID,
                    supportsSubscriptionWorkspaceReads: store.workspaceReadsAvailable) }, workspaceBinding: {
                    let workspace = try NativeWorkspaceRunBinding(configuration: NativeWorkspaceConfiguration(grantID: host.grantID,
                        tools: ["readFile"], projectName: "Composed project")) { call, _ in
                            let result = await host.execute(call)
                            metrics.receipt(result.output, success: result.success)
                            return result
                        }
                    fences.append(workspace.publicationFence)
                    return workspace
                }, library: library, requiresDurableLibrary: true)
            pane.select(threadID: thread.id)
            let expected = "Composed native read: " + String(decoding: source, as: UTF8.self)
            for turn in 1...2 {
                pane.draft = "Read fixture.txt through this project's native tool (turn \(turn))."
                try require(pane.send(), "Pane must admit read turn \(turn)")
                try await wait("Pane read \(turn) must settle", seconds: 45) { !pane.isRunning }
                try require(pane.errorMessage == nil, "Pane read failed: \(pane.errorMessage ?? "unknown")")
                let answers = pane.messages.filter { $0.role == .assistant }
                try require(answers.count == turn && answers.last?.content == expected, "Complete native result must reach pane transcript")
                try await wait("Store and library must settle original prepared ownership") {
                    store.activeChatRequestID == nil && library.canStartRun(threadID: thread.id)
                }
                let durable = NativeChatFolderStore(rootURL: historyRoot, ownerID: owner)
                let metadata = try await durable.metadata(threadID: thread.id)
                let page = try await durable.page(threadID: thread.id)
                let record = try NativeChatFolderThreadStorage.project(metadata, page.records)
                try require(record.messages.filter { $0.role == .assistant }.map(\.content) == Array(repeating: expected, count: turn),
                    "Each joined prepared answer must persist to the folder-backed library")
                try require(record.executions.count == turn && record.executions.allSatisfy { $0.status == .complete },
                    "Disk execution identities must complete exactly once")
                try require(record.responseStates.isEmpty, "Completed answers must not retain unfinished response snapshots")
                try require(store.isConnected && store.workspaceReadsAvailable, "Account must resume after exact workspace drain")
                try require(fences.count == turn && !fences[turn - 1].authorize(grantID: host.grantID), "Store/pane must revoke each finished original fence only after final delivery")
                try require(metrics.snapshot.receipts.count == turn, "Each request must perform a fresh native-host read")
            }
            try require(metrics.preparedRunCount == 2, "Both durable turns must use the actual prepared runtime entrypoint")
            let snapshot = metrics.snapshot
            try require(snapshot.prepares == 3 && snapshot.accountReads == 1 && snapshot.modelLists >= 3,
                "Initial account plus both resumed transports must initialize; model/list must revalidate each selected model")
            try require(snapshot.leases.allSatisfy { $0 == ObjectIdentifier(launch.lease) }, "All account transports must retain the same original private-state lock")
            try require(snapshot.receipts.allSatisfy { $0.success }, "All real native reads must succeed")
            let requestLines = try Data(contentsOf: root.appendingPathComponent("requests.jsonl")).split(separator: 10)
            try require(requestLines.count == 4, "Two fresh native read turns require two initial and two receipt-bearing requests")
            var delivered = [Data]()
            for line in requestLines {
                let request = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(line)) as? [String: Any])
                try require(request["model"] as? String == selected.model, "Selected catalog wire model must reach every actual model request unchanged")
                let tools = try NativeCodexCapturedTools.read(request)
                try NativeCodexCapturedTools.validateDirectNamespaces(tools)
                let fusion = try XCTUnwrap(tools.first { $0["type"] as? String == "namespace" && $0["name"] as? String == "fusion" })
                let nativeTools = try XCTUnwrap(fusion["tools"] as? [[String: Any]])
                try require(nativeTools.compactMap { $0["name"] as? String } == ["fusion_readFile"], "Only the current native read tool may be advertised in Fusion namespace")
                for output in request["input"] as? [[String: Any]] ?? [] where output["type"] as? String == "function_call_output" {
                    delivered.append(Data(try XCTUnwrap(output["output"] as? String).utf8))
                }
            }
            try require(delivered == snapshot.receipts.map { Data($0.output.utf8) }, "Both model-visible receipts must exactly match their real native host outputs")
            try require(try Data(contentsOf: project.appendingPathComponent("fixture.txt")) == source, "Source file must remain unchanged")
            await store.disconnect()
            try require(!store.cleanupIncomplete, "Final exact account cleanup must finish")
            try JSONSerialization.data(withJSONObject: ["passed": true, "turns": 2, "modelRequests": requestLines.count,
                "selectedModelID": selected.id, "selectedWireModel": selected.model, "nativeReceipts": delivered.count, "preparedRuns": metrics.preparedRunCount, "durableAnswers": 2, "storage": "folder",
                "actualAccountPreparations": snapshot.prepares, "actualNilAccountReads": snapshot.accountReads,
                "actualModelLists": snapshot.modelLists, "sameOriginalLease": true,
                "sourceSHA256": SHA256.hash(data: source).map { String(format: "%02x", $0) }.joined(),
                "fixtureBoundary": "Only account/read connected-plan metadata is synthesized after actual pinned response proves nil; catalog, owner, lease, workspace, native host, pane/store and HTTP transport are real; model responses are loopback synthetic"], options: [.sortedKeys])
                .write(to: root.appendingPathComponent("result.json"))
            print("Codex pane account composition evidence: \(root.path)")
        } catch {
            await store.disconnect()
            try? JSONSerialization.data(withJSONObject: ["passed": false, "state": String(describing: store.state),
                "cleanupIncomplete": store.cleanupIncomplete], options: [.sortedKeys]).write(to: root.appendingPathComponent("result.json"))
            print("Codex pane account composition failed: \(root.path)")
            throw error
        }
    }
    private func require(_ condition: Bool, _ message: String) throws {
        guard condition else { XCTFail(message); throw NativeCodexTransportError.unexpectedResponse }
    }
    private func wait(_ message: String, seconds: Int = 10, _ condition: () async -> Bool) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(seconds))
        while ContinuousClock.now < deadline { if await condition() { return }; try await Task.sleep(for: .milliseconds(5)) }
        XCTFail(message); throw NativeCodexTransportError.timedOut
    }
    private static let server = #"""
import json,http.server,pathlib
sequence=0;turn=0
class H(http.server.BaseHTTPRequestHandler):
 def log_message(self,*args):pass
 def do_POST(self):
  global sequence,turn
  n=int(self.headers['Content-Length']);assert 0<n<=1048576
  raw=self.rfile.read(n);q=json.loads(raw);sequence+=1;assert sequence<=4
  with open('requests.jsonl','ab') as f:f.write(raw+b'\n')
  receipts=[i for i in q['input'] if i.get('type')=='function_call_output']
  if not receipts:
   turn+=1;assert turn<=2
   item={'id':'function_'+str(turn),'type':'function_call','call_id':'call_'+str(turn),'name':'fusion_readFile','namespace':'fusion','arguments':json.dumps({'path':'fixture.txt'})};events=[]
  else:
   receipt=json.loads(receipts[-1]['output']);assert receipt['path']=='fixture.txt'
   text='Composed native read: '+receipt['text']
   item={'id':'final_'+str(turn),'type':'message','role':'assistant','status':'completed','content':[{'type':'output_text','text':text,'annotations':[]}]}
   events=[{'type':'response.output_item.added','output_index':0,'item':dict(item,status='in_progress',content=[])},{'type':'response.output_text.delta','item_id':item['id'],'output_index':0,'content_index':0,'delta':text}]
  response={'id':'response_'+str(sequence),'object':'response','status':'completed','output':[item],'usage':{'input_tokens':1,'output_tokens':2,'total_tokens':3}}
  events=[{'type':'response.created','response':dict(response,status='in_progress',output=[])}]+events+[{'type':'response.output_item.done','output_index':0,'item':item},{'type':'response.completed','response':response}]
  body=''.join('data: '+json.dumps(e)+'\n\n' for e in events).encode()
  self.send_response(200);self.send_header('Content-Type','text/event-stream');self.send_header('Content-Length',str(len(body)));self.end_headers();self.wfile.write(body)
s=http.server.HTTPServer(('127.0.0.1',0),H);pathlib.Path('port').write_text(str(s.server_port));s.serve_forever()
"""#
}

private actor FreshAccountMetadataTransport: NativeCodexAccountTransporting {
    private let actual = NativeCodexOwnedAccountTransport()
    private let metrics: CompositionMetrics
    init(metrics: CompositionMetrics) { self.metrics = metrics }
    func prepare(launch: NativeCodexAccountLaunch) async throws { try await actual.prepare(launch: launch); metrics.prepared(launch.lease) }
    func events() async -> AsyncStream<NativeCodexAccountEvent> { await actual.events() }
    func request(_ request: NativeCodexProtocol.Request, timeout: Duration) async throws -> Data {
        switch request { case .accountRead, .models: break; default: throw NativeCodexTransportError.invalidRequest }
        let result = try await actual.request(request, timeout: timeout)
        switch request {
        case .accountRead:
            guard try NativeCodexAccountSummary.parse(result) == nil else { throw NativeCodexTransportError.invalidRequest }
            metrics.nilAccountRead()
            // Sole authentication fixture boundary; no real account is used.
            return Data(#"{"account":{"type":"chatgpt","planType":"pro"}}"#.utf8)
        case .models: metrics.modelList(); return result
        default: throw NativeCodexTransportError.invalidRequest
        }
    }
    func textEvents(model: String, reasoningEffort: String? = nil, transcript: String, timeout: Duration,
                    admission: NativeCodexAccountTextAdmission) async throws -> AsyncThrowingStream<NativeCodexTextEvent, Error> {
        XCTFail("Project turns must use the actual workspace factory, not text-only transport")
        throw NativeCodexTransportError.invalidRequest
    }
    func cancelAndDrain() async -> Bool { await actual.cancelAndDrain() }
    var cleanupState: NativeRuntimeCleanupState { get async { await actual.cleanupState } }
    func cancelAndDrainState() async -> NativeRuntimeCleanupState { await actual.cancelAndDrainState() }
}
private final class CompositionMetrics: @unchecked Sendable {
    private let lock = NSLock()
    private var prepares = 0, accountReads = 0, modelLists = 0
    private var preparedRuns = 0
    func preparedRun() { lock.withLock { preparedRuns += 1 } }
    var preparedRunCount: Int { lock.withLock { preparedRuns } }
    private var leases = [ObjectIdentifier]()
    private var receipts = [(output: String, success: Bool)]()
    func prepared(_ lease: NativeCodexStateLease) { lock.withLock { prepares += 1; leases.append(ObjectIdentifier(lease)) } }
    func nilAccountRead() { lock.withLock { accountReads += 1 } }
    func modelList() { lock.withLock { modelLists += 1 } }
    func receipt(_ output: String, success: Bool) { lock.withLock { receipts.append((output, success)) } }
    var snapshot: (prepares: Int, accountReads: Int, modelLists: Int, leases: [ObjectIdentifier], receipts: [(output: String, success: Bool)]) {
        lock.withLock {
            (prepares: prepares, accountReads: accountReads, modelLists: modelLists,
             leases: leases, receipts: receipts)
        }
    }
}


private actor CompositionProfile: NativeDeviceProfileProviding {
    let owner: LocalProfileID
    private var sequence: UInt64 = 0
    init(_ owner: LocalProfileID) { self.owner = owner }
    func bootstrap() -> LocalProfileID { owner }
    func readChatMutationSequence(for ownerID: LocalProfileID) throws -> UInt64 {
        guard ownerID == owner else { throw NativeDeviceProfileError.ownerConflict }
        return sequence
    }
    func mintChatMutationID(for ownerID: LocalProfileID) throws -> NativeChatMutationID {
        guard ownerID == owner else { throw NativeDeviceProfileError.ownerConflict }
        sequence += 1
        return try .init(sequence: sequence)
    }
}

/// Observes dispatch without replacing or projecting the concrete cleanup receipt.
private struct CompositionPreparedRuntime: NativeChatRuntime {
    let base: any NativeChatRuntime
    let metrics: CompositionMetrics
    func supportsPreparedRuns(for request: NativeRuntimeGenerateRequest) -> Bool {
        base.supportsPreparedRuns(for: request)
    }
    func prepareRun(for request: NativeRuntimeGenerateRequest, toolHandler: NativeWorkspaceToolHandler?,
                    subscriptionBinding: NativeSubscriptionRunBinding?,
                    workspaceBinding: NativeWorkspaceRunBinding?) throws -> NativePreparedRuntimeRun {
        let run = try base.prepareRun(for: request, toolHandler: toolHandler,
            subscriptionBinding: subscriptionBinding, workspaceBinding: workspaceBinding)
        metrics.preparedRun()
        return run
    }
    func events(for request: NativeRuntimeGenerateRequest) -> AsyncThrowingStream<NativeRuntimeEvent, Error> {
        XCTFail("Durable pinned Codex turns must not use legacy events")
        return AsyncThrowingStream { $0.finish(throwing: NativeRuntimeError.unsafeCapabilities) }
    }
    func events(for request: NativeRuntimeGenerateRequest, toolHandler: NativeWorkspaceToolHandler?,
                subscriptionBinding: NativeSubscriptionRunBinding?, workspaceBinding: NativeWorkspaceRunBinding?) -> AsyncThrowingStream<NativeRuntimeEvent, Error> {
        events(for: request)
    }
    func cancel(requestID: String) async { await base.cancel(requestID: requestID) }
    func cleanup(requestID: String, mode: NativeRuntimeCleanupMode) async -> NativeRuntimeCleanupState {
        await base.cleanup(requestID: requestID, mode: mode)
    }
}

private struct CompositionRejectingRuntime: NativeChatRuntime {
    func events(for request: NativeRuntimeGenerateRequest) -> AsyncThrowingStream<NativeRuntimeEvent, Error> {
        XCTFail("Pinned Codex fixture must not fall back to local inference")
        return AsyncThrowingStream { $0.finish(throwing: NativeRuntimeError.unsafeCapabilities) }
    }
    func cancel(requestID: String) async { XCTFail("Local runtime is not used") }
}
