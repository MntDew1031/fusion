import CryptoKit
import Foundation
import XCTest
@testable import FusionMac

final class NativeCodexWorkspacePinnedTests:XCTestCase{
    func testBorrowedOwnerDeliversAllFourNativeReadToolsAndKeepsFinalFence() async throws {
        try await runBorrowedFixture(count: 4)
    }
    func testTerraBorrowedOwnerExcludesVendorAgentsAndDeliversNativeReads() async throws {
        try await runBorrowedFixture(count: 4, model: "gpt-5.6-terra")
    }
    func testBorrowedOwnerCompletesTwentyFourMixedNativeCalls() async throws {
        try await runBorrowedFixture(count: 24)
    }
    func testBorrowedOwnerCombinesFullReadByteBudgetWithTwentyFourCalls() async throws {
        try await runBorrowedFixture(count: 24, mode: "budget")
    }
    private func runBorrowedFixture(count: Int, mode: String = "mixed", model: String = "gpt-5.6-luna") async throws {
        guard ProcessInfo.processInfo.environment["FUSION_CODEX_PINNED_WORKSPACE_FIXTURE"] == "1" else {
            throw XCTSkip("Opt-in real borrowed owner / pinned vendor / loopback provider fixture")
        }
        let root = URL(fileURLWithPath: "/private/tmp/fusion-swift-codex-borrowed-" + UUID().uuidString)
        let project = root.appendingPathComponent("project")
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
        let original = mode == "budget" ? Data(repeating: 1, count: 262144) : Data("First line.\nUnicode needle: café 😀.\nLast line.\n".utf8)
        try original.write(to: project.appendingPathComponent("fixture.txt"))
        let serverFile = root.appendingPathComponent("server.py")
        try Self.server.write(to: serverFile, atomically: true, encoding: .utf8)
        let server = Process()
        server.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        server.arguments = [serverFile.path, String(count), mode]
        server.currentDirectoryURL = root; server.environment = ["PATH": "/usr/bin:/bin"]
        server.standardOutput = FileHandle.nullDevice; server.standardError = FileHandle.nullDevice
        try NativeCodexFixtureServer.start(server, test: self)
        let portFile = root.appendingPathComponent("port")
        try await waitUntil("Loopback provider must start") { FileManager.default.fileExists(atPath: portFile.path) }
        let port = try XCTUnwrap(Int(String(contentsOf: portFile, encoding: .utf8)))
        let host = try NativeAgentWorkspaceHost(rootURL: project)
        let receipts = Capture(), events = Capture(), successes = Capture()
        let names = ["listDirectory", "readFile", "readFileRange", "searchFiles"]
        let configuration = try NativeWorkspaceConfiguration(grantID: host.grantID, tools: names, projectName: "Borrowed project")
        let workspace = try NativeWorkspaceRunBinding(configuration: configuration) { call, _ in
            let result = await host.execute(call)
            receipts.append(Data(result.output.utf8)); successes.append(Data([result.success ? 1 : 0]))
            return result
        }
        let binding = NativeSubscriptionRunBinding(requestID: UUID().uuidString,
            subscriptionConnectionID: UUID().uuidString, workspace: workspace,
            isCurrent: { workspace.publicationFence.authorize(grantID: configuration.grantId) })
        // Test-only provider substitution at the account launch boundary. The
        // production borrowed client receives and preserves this exact launch;
        // it never creates a fake provider or reads/copies a saved account.
        let prepared = try NativeCodexAccountLaunch.prepare(stateRoot: root.appendingPathComponent("state"), forbiddenRoots: [project])
        let launch = NativeCodexAccountLaunch(arguments: prepared.arguments + ["-c", "model_provider=\"fusion_fixture\"",
            "-c", "model_providers.fusion_fixture={name=\"Fusion fixture\",base_url=\"http://127.0.0.1:\(port)/v1\",wire_api=\"responses\",requires_openai_auth=false,supports_websockets=false}"],
            directory: prepared.directory, environment: prepared.environment, lease: prepared.lease)
        var client: NativeCodexWorkspaceClient? = try .accountOwned(binding: binding,
            onAccepted: { events.append(Data("accepted".utf8)) }, onDelta: { events.append(Data($0.utf8)) })
        let releasedClient = WeakClient(client)
        do {
            // Use the exact installed model metadata (CodeModeOnly), which must
            // expose Fusion tools directly even with the code host disabled.
            let outcome = try await client!.runBorrowed(launch: launch, model: model,
                prompt: "List this project, read fixture.txt, read its second line, and search for café.", remaining: .seconds(45))
            try require(outcome.text == "Native Swift fixture complete.", "Borrowed owner must deliver the final answer")
            try require(events.parts.first == Data("accepted".utf8), "Accepted must precede every delta")
            try require(events.parts.dropFirst().reduce(into: Data()) { $0.append($1) } == Data(outcome.text.utf8), "Deltas must equal final text")
            try require(outcome.calls == count && receipts.parts.count == count && successes.data == Data(repeating: 1, count: count), "Every mixed native operation must succeed")
            try require(await client!.finishAndDrain(), "Successful borrowed owner must already be drained")
            client = nil
            try await waitUntil("Real borrowed owner must be released after normal settlement") { releasedClient.value == nil }
            try require(workspace.publicationFence.authorize(grantID: configuration.grantId), "Normal owner/session destruction must preserve the fence until final delivery")
            let requests = try Data(contentsOf: root.appendingPathComponent("requests.jsonl"))
            let lines = requests.split(separator: 10)
            var delivered = Set<String>(), ordinaryRequests = 0
            for line in lines {
                let request = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(line)) as? [String: Any])
                try require(request["model"] as? String == model, "Selected wire model must be preserved")
                let tools = try NativeCodexCapturedTools.read(request)
                if !tools.isEmpty {
                    ordinaryRequests += 1
                    try NativeCodexCapturedTools.validateDirectNamespaces(tools)
                    let fusion = try XCTUnwrap(tools.first { $0["type"] as? String == "namespace" && $0["name"] as? String == "fusion" })
                    let nativeTools = try XCTUnwrap(fusion["tools"] as? [[String: Any]])
                    try require(Set(nativeTools.compactMap { $0["name"] as? String }) == Set(names.map { "fusion_" + $0 }), "The direct Fusion namespace must contain only the exact native tools")
                }
                for item in request["input"] as? [[String: Any]] ?? [] where item["type"] as? String == "function_call_output" {
                    let call = try XCTUnwrap(item["call_id"] as? String)
                    let index = try XCTUnwrap(Int(call.replacingOccurrences(of: "call_", with: ""))) - 1
                    try require(receipts.parts.indices.contains(index), "Receipt must identify a real native call")
                    let output = try XCTUnwrap(item["output"] as? String)
                    try require(Data(output.utf8) == receipts.parts[index], "Model-visible receipt must exactly equal native host output")
                    delivered.insert(call)
                }
            }
            try require(ordinaryRequests == count + 1, "Every native receipt must lead to the next model request")
            try require(delivered.count == count, "All native receipts must reach the pinned model transport")
            if mode == "budget" {
                try require(outcome.nativeLedger.readBytes == 1_048_576, "Four maximum control-character reads must consume exactly the full native read budget")
                try require(outcome.compactions > 0, "Full-byte-budget case must exercise actual vendor compaction")
            }
            try require(try Data(contentsOf: project.appendingPathComponent("fixture.txt")) == original, "Reads must preserve source bytes")
            workspace.publicationFence.revoke()
            try require(!workspace.publicationFence.authorize(grantID: configuration.grantId), "The final delivery owner can still revoke the original grant fence")
            try JSONSerialization.data(withJSONObject: ["passed": true, "calls": count, "model": model, "mode": mode,
                "modelVisibleReceipts": delivered.count, "incomingBytes": outcome.transport.incomingBytes,
                "compactions": outcome.compactions,
                "maximumFrameBytes": outcome.transport.maximumFrameBytes, "outgoingBytes": outcome.transport.outgoingBytes,
                "nativeReadBytes": outcome.nativeLedger.readBytes, "realOwnerReleased": true,
                "scope": "Real borrowed workspace owner and native host; synthetic loopback provider; no live account"], options: [.sortedKeys])
                .write(to: root.appendingPathComponent("result.json"))
            print("Codex borrowed workspace evidence: \(root.path)")
        } catch {
            _ = await client?.cancelAndDrain()
            try? JSONSerialization.data(withJSONObject: ["passed": false], options: [.sortedKeys]).write(to: root.appendingPathComponent("result.json"))
            print("Codex borrowed workspace failed: \(root.path)")
            throw error
        }
    }
    func testActualNativeFourWorstControlReadsReachPinnedModelAndCompaction()async throws{
        try await runFixture(text:String(repeating:"\u{1}",count:262144),count:4,mode:"read")
    }
    func testActualNativeUnicodeReadAndBuiltinDenial()async throws{
        try await runFixture(text:String(repeating:"😀é\"\\",count:32768),count:1,mode:"read")
        try await runFixture(text:"Synthetic private sentinel",count:1,mode:"builtin")
        try await runFixture(text:"Synthetic private sentinel",count:1,mode:"foreign")
    }
    func testCancellationAfterNativeReadDrainsWithoutPublishingReceipt() async throws {
        guard ProcessInfo.processInfo.environment["FUSION_CODEX_PINNED_WORKSPACE_FIXTURE"] == "1" else {
            throw XCTSkip("Opt-in pinned Codex cancellation / loopback fake provider fixture")
        }
        let root = URL(fileURLWithPath: "/private/tmp/fusion-swift-codex-cancellation-" + UUID().uuidString)
        let project = root.appendingPathComponent("project")
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
        let original = Data("Synthetic cancellation sentinel.\n".utf8)
        try original.write(to: project.appendingPathComponent("fixture.txt"))
        let serverFile = root.appendingPathComponent("server.py")
        try Self.server.write(to: serverFile, atomically: true, encoding: .utf8)
        let server = Process()
        server.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        server.arguments = [serverFile.path, "1", "read"]
        server.currentDirectoryURL = root
        server.environment = ["PATH": "/usr/bin:/bin"]
        server.standardOutput = FileHandle.nullDevice; server.standardError = FileHandle.nullDevice
        try NativeCodexFixtureServer.start(server, test: self)
        let portFile = root.appendingPathComponent("port")
        for _ in 0..<200 {
            if FileManager.default.fileExists(atPath: portFile.path) { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        let port = try XCTUnwrap(Int(String(contentsOf: portFile, encoding: .utf8)))
        let host = try NativeAgentWorkspaceHost(rootURL: project)
        let gate = HeldNativeResult(), stdout = Capture(), receipts = Capture(), drainState = Capture()
        let hostSuccess = Capture(), runState = Capture()
        let configuration = try NativeWorkspaceConfiguration(grantID: host.grantID, tools: ["readFile"])
        let workspace = try NativeWorkspaceRunBinding(configuration: configuration) { call, _ in
            let result = await host.execute(call)
            receipts.append(Data(result.output.utf8))
            hostSuccess.append(Data([result.success ? 1 : 0]))
            // Deliberately hold a completed native result across cancellation.
            // Cancellation may revoke publication, but must still drain this work.
            await gate.hold()
            return result
        }
        let binding = NativeSubscriptionRunBinding(requestID: UUID().uuidString,
            subscriptionConnectionID: UUID().uuidString, workspace: workspace, isCurrent: { true })
        let client = try NativeCodexWorkspaceClient.isolatedFixture(stateRoot: root.appendingPathComponent("state"),
            projectRoot: project, port: port, binding: binding,
            profile: .init(verifiedVersion: NativeCodexProtocol.supportedVersion, maximumCalls: 1), capture: { stdout.append($0) })
        let run = Task {
            do {
                _ = try await client.run(model: "gpt-5.4", prompt: "Read fixture.txt.", remaining: .seconds(20))
                runState.append(Data([1]))
            } catch { runState.append(Data([0])) }
        }
        do {
            try await waitUntil("The real pinned callback must reach the native host") { await gate.entered }
            try require(receipts.parts.count == 1 && hostSuccess.data == Data([1]), "Native read must succeed exactly once")
            let receipt = try JSONDecoder().decode(ReadReceipt.self, from: XCTUnwrap(receipts.parts.first))
            try require(receipt.path == "fixture.txt" && Data(receipt.text.utf8) == original && receipt.byteCount == original.count,
                        "The held result must contain the complete original file")
            let hash = SHA256.hash(data: original).map { String(format: "%02x", $0) }.joined()
            try require(receipt.sha256 == hash, "The held result hash must match the original file")
            run.cancel()
            try require(!workspace.publicationFence.authorize(grantID: workspace.publicationFence.grantID),
                        "Task cancellation must synchronously revoke the original fence")
            let drain = Task {
                let result = await client.cancelAndDrain()
                drainState.append(Data([result ? 1 : 0]))
                return result
            }
            // The handler observes cancellation only once native-session drain
            // actually cancels its owned task, not merely because time elapsed.
            try await waitUntil("Native drain must reach the held handler") { gate.cancellationObserved }
            try require(drainState.data.isEmpty, "Cleanup must not finish while the exact native handler is held")
            await gate.release()
            try await waitUntil("Run and cleanup must settle after the native handler is released", seconds: 5) {
                !drainState.data.isEmpty && !runState.data.isEmpty
            }
            let drained = await drain.value
            await run.value
            try require(drained, "Exact native work and direct vendor child must drain")
            try require(runState.data == Data([0]), "A cancelled read must not return a successful turn")
            let requests = try Data(contentsOf: root.appendingPathComponent("requests.jsonl"))
            let lines = requests.split(separator: 10)
            try require(lines.count == 1, "Revoked native content must not start a second model request")
            var modelReceiptCount = 0
            for line in lines {
                let request = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(line)) as? [String: Any])
                let input = try XCTUnwrap(request["input"] as? [[String: Any]])
                modelReceiptCount += input.filter { $0["type"] as? String == "function_call_output" }.count
            }
            try require(modelReceiptCount == 0, "No native receipt may reach a subsequent model request")
            try require(try Data(contentsOf: project.appendingPathComponent("fixture.txt")) == original, "Fixture file must remain unchanged")
            try stdout.data.write(to: root.appendingPathComponent("vendor-stdout.jsonl"))
            try JSONSerialization.data(withJSONObject: ["passed": true, "nativeReads": receipts.parts.count,
                "modelRequests": lines.count, "drained": drained, "modelVisibleReceipts": modelReceiptCount], options: [.sortedKeys])
                .write(to: root.appendingPathComponent("result.json"))
            print("Codex workspace cancellation evidence: \(root.path)")
        } catch {
            run.cancel(); client.cancelAdmission(); await gate.release()
            // A failed cleanup regression must not make the test harness join
            // indefinitely. Keep the exact owner in a cleanup task; record failure.
            Task { _ = await client.cancelAndDrain() }
            try? stdout.data.write(to: root.appendingPathComponent("vendor-stdout.jsonl"))
            try? JSONSerialization.data(withJSONObject: ["passed": false], options: [.sortedKeys])
                .write(to: root.appendingPathComponent("result.json"))
            print("Codex workspace cancellation failed: \(root.path)")
            throw error
        }
    }
    private func runFixture(text:String,count:Int,mode:String)async throws{
        guard ProcessInfo.processInfo.environment["FUSION_CODEX_PINNED_WORKSPACE_FIXTURE"]=="1" else{throw XCTSkip("Opt-in pinned Codex native read / loopback fake provider fixture")}
        let root=URL(fileURLWithPath:"/private/tmp/fusion-swift-codex-workspace-"+UUID().uuidString)
        try FileManager.default.createDirectory(at:root,withIntermediateDirectories:false)
        let project=root.appendingPathComponent("project");try FileManager.default.createDirectory(at:project,withIntermediateDirectories:false)
        try Data(text.utf8).write(to:project.appendingPathComponent("fixture.txt"))
        let serverFile=root.appendingPathComponent("server.py");try Self.server.write(to:serverFile,atomically:true,encoding:.utf8)
        let server=Process();server.executableURL=URL(fileURLWithPath:"/usr/bin/python3");server.arguments=[serverFile.path,String(count),mode];server.currentDirectoryURL=root
        server.environment=["PATH":"/usr/bin:/bin"];server.standardOutput=FileHandle.nullDevice;server.standardError=FileHandle.nullDevice
        try NativeCodexFixtureServer.start(server, test: self)
        let portFile=root.appendingPathComponent("port")
        for _ in 0..<200{if FileManager.default.fileExists(atPath:portFile.path){break};try await Task.sleep(for:.milliseconds(10))}
        let port=try XCTUnwrap(Int(String(contentsOf:portFile,encoding:.utf8)))
        let host=try NativeAgentWorkspaceHost(rootURL:project)
        let receipts=Capture();let stdout=Capture();let deltas=Capture()
        let config=try NativeWorkspaceConfiguration(grantID:host.grantID,tools:["readFile"])
        let workspace=try NativeWorkspaceRunBinding(configuration:config){call,context in
            let result=await host.execute(call)
            receipts.append(Data(result.output.utf8));return result
        }
        let binding=NativeSubscriptionRunBinding(requestID:UUID().uuidString,subscriptionConnectionID:UUID().uuidString,workspace:workspace,isCurrent:{true})
        let client=try NativeCodexWorkspaceClient.isolatedFixture(stateRoot:root.appendingPathComponent("state"),projectRoot:project,port:port,binding:binding,
            profile:.init(verifiedVersion:NativeCodexProtocol.supportedVersion,maximumCalls:count),capture:{stdout.append($0)},onDelta:{deltas.append(Data($0.utf8))})
        do{
            let outcome=try await client.run(model:"gpt-5.4",prompt:"Read the synthetic file through Fusion and reply.",remaining:.seconds(45))
            XCTAssertEqual(outcome.text,"Native Swift fixture complete.")
            XCTAssertEqual(deltas.data,Data(outcome.text.utf8))
            XCTAssertEqual(outcome.calls,mode=="read" ? count:0)
            XCTAssertEqual(receipts.parts.count,mode=="read" ? count:0)
            XCTAssertEqual(outcome.transport.incomingBytes,stdout.data.count)
            XCTAssertEqual(outcome.nativeLedger.readBytes,mode=="read" ? text.utf8.count*count:0)
            if mode=="read" && text.first=="\u{1}"{XCTAssertEqual(outcome.compactions,count)}
            let requests=try Data(contentsOf:root.appendingPathComponent("requests.jsonl"))
            var delivered=Set<String>();var normal=0
            for line in requests.split(separator:10){
                let q=try XCTUnwrap(JSONSerialization.jsonObject(with:Data(line)) as? [String:Any])
                let tools=try XCTUnwrap(q["tools"] as? [[String:Any]])
                if !tools.isEmpty{normal += 1;XCTAssertEqual(tools.compactMap{$0["name"] as? String},["fusion_readFile"])}
                for item in (q["input"] as? [[String:Any]] ?? []) where item["type"] as? String=="function_call_output"{
                    let call=try XCTUnwrap(item["call_id"] as? String)
                    if mode=="read"{
                        let index=try XCTUnwrap(Int(call.replacingOccurrences(of:"call_",with:"")))-1
                        let output=try XCTUnwrap(item["output"] as? String)
                        XCTAssertEqual(Data(output.utf8),receipts.parts[index]);delivered.insert(call)
                    }
                }
            }
            XCTAssertEqual(normal,count+1)
            if mode=="read"{XCTAssertEqual(delivered.count,count)}
            XCTAssertEqual(try Data(contentsOf:project.appendingPathComponent("fixture.txt")),Data(text.utf8))
            try stdout.data.write(to:root.appendingPathComponent("vendor-stdout.jsonl"))
            let lines=stdout.data.split(separator:10,omittingEmptySubsequences:false)
            XCTAssertEqual(lines.last,Data.SubSequence())
            XCTAssertEqual(lines.count-1,outcome.transport.frames)
            XCTAssertEqual(lines.dropLast().map{$0.count+1}.max(),outcome.transport.maximumFrameBytes)
            try JSONSerialization.data(withJSONObject:["passed":true,"mode":mode,"calls":outcome.calls,"compactions":outcome.compactions,"incomingBytes":outcome.transport.incomingBytes,"maximumFrameBytes":outcome.transport.maximumFrameBytes,"outgoingBytes":outcome.transport.outgoingBytes],options:[.sortedKeys]).write(to:root.appendingPathComponent("result.json"))
            print("Codex workspace fixture evidence: \(root.path)")
        }catch{
            _ = await client.cancelAndDrain();try? stdout.data.write(to:root.appendingPathComponent("vendor-stdout.jsonl"))
            print("Codex workspace fixture failed: \(root.path)");throw error
        }
    }
    private final class WeakClient: @unchecked Sendable {
        weak var value: NativeCodexWorkspaceClient?
        init(_ value: NativeCodexWorkspaceClient?) { self.value = value }
    }
    private final class Capture:@unchecked Sendable{
        private let lock=NSLock();private var values=[Data]()
        var parts:[Data]{lock.withLock{values}}
        var data:Data{lock.withLock{values.reduce(into:Data()){$0.append($1)}}}
        func append(_ data:Data){lock.withLock{values.append(data)}}
    }
    private actor HeldNativeResult {
        private nonisolated let cancellation = Capture()
        nonisolated var cancellationObserved: Bool { !cancellation.data.isEmpty }
        private(set) var entered = false
        private var released = false
        private var waiter: CheckedContinuation<Void, Never>?
        func hold() async {
            entered = true
            await withTaskCancellationHandler {
                if !released { await withCheckedContinuation { waiter = $0 } }
            } onCancel: { self.cancellation.append(Data([1])) }
        }
        func release() { released = true; waiter?.resume(); waiter = nil }
    }
    private struct ReadReceipt: Decodable {
        let path: String, text: String, sha256: String
        let byteCount: Int
    }
    private func require(_ condition: Bool, _ message: String, file: StaticString = #filePath, line: UInt = #line) throws {
        guard condition else {
            XCTFail(message, file: file, line: line)
            throw NativeSubscriptionToolError.invalidResult
        }
    }
    private func waitUntil(_ message: String, seconds: Int = 10,
                           condition: @Sendable () async -> Bool) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(seconds))
        while ContinuousClock.now < deadline {
            if await condition() { return }
            try await Task.sleep(for: .milliseconds(5))
        }
        try require(false, message)
    }
    private static let server=#"""
import json,http.server,pathlib,sys
count=int(sys.argv[1]);mode=sys.argv[2];ordinary=0;sequence=0
class H(http.server.BaseHTTPRequestHandler):
 def log_message(self,*args):pass
 def do_POST(self):
  global ordinary,sequence
  n=int(self.headers['Content-Length']);assert 0<n<=16777216
  raw=self.rfile.read(n);q=json.loads(raw);sequence+=1;assert sequence<=count*2+1
  with open('requests.jsonl','ab') as f:f.write(raw+b'\n')
  effective=q.get('tools',[t for x in q.get('input',[]) if x.get('type')=='additional_tools' for t in x['tools']])
  compact=effective==[]
  if not compact:ordinary+=1
  if not compact and ordinary<=count:
   if mode=='budget':
    name,args=('fusion_readFile',{'path':'fixture.txt'}) if ordinary<=4 else ('fusion_listDirectory',{'path':'.'})
   elif mode=='mixed':
    name,args=[('fusion_listDirectory',{'path':'.'}),('fusion_readFile',{'path':'fixture.txt'}),('fusion_readFileRange',{'path':'fixture.txt','startLine':2,'maxLines':1}),('fusion_searchFiles',{'path':'.','query':'café'})][(ordinary-1)%4]
   else:
    name={'read':'fusion_readFile','builtin':'exec_command','foreign':'foreign_readFile'}[mode]
    args={'path':'fixture.txt'} if mode!='builtin' else {'cmd':'echo UNADMITTED'}
   item={'id':'fc_'+str(ordinary),'type':'function_call','call_id':'call_'+str(ordinary),'name':name,'arguments':json.dumps(args)};events=[]
   if mode in ('mixed','budget'):item['namespace']='fusion'
  else:
   text='Compacted synthetic source; reread for exact bytes.' if compact else 'Native Swift fixture complete.'
   item={'id':'compact_'+str(sequence) if compact else 'final','type':'message','role':'assistant','status':'completed','content':[{'type':'output_text','text':text,'annotations':[]}]}
   events=[] if compact else [{'type':'response.output_item.added','output_index':0,'item':dict(item,status='in_progress',content=[])},{'type':'response.output_text.delta','item_id':item['id'],'output_index':0,'content_index':0,'delta':text}]
  response={'id':'response_'+str(sequence),'object':'response','status':'completed','output':[item],'usage':{'input_tokens':1,'output_tokens':2,'total_tokens':3}}
  events=[{'type':'response.created','response':dict(response,status='in_progress',output=[])}]+events+[{'type':'response.output_item.done','output_index':0,'item':item},{'type':'response.completed','response':response}]
  body=''.join('data: '+json.dumps(e)+'\n\n' for e in events).encode()
  self.send_response(200);self.send_header('Content-Type','text/event-stream');self.send_header('Content-Length',str(len(body)));self.end_headers();self.wfile.write(body)
s=http.server.HTTPServer(('127.0.0.1',0),H);pathlib.Path('port').write_text(str(s.server_port));s.serve_forever()
"""#
}

/// Pinned models may encode tool declarations in Responses additional_tools
/// input blocks instead of the top-level tools array. Inspect the effective set.
enum NativeCodexCapturedTools {
    static func read(_ request: [String: Any]) throws -> [[String: Any]] {
        let input = try XCTUnwrap(request["input"] as? [[String: Any]])
        let declarations = input.filter { $0["type"] as? String == "additional_tools" }
        if let tools = request["tools"] as? [[String: Any]] {
            guard declarations.isEmpty else { throw NativeSubscriptionToolError.invalidResult }
            return tools
        }
        guard declarations.count == 1 else { throw NativeSubscriptionToolError.invalidResult }
        return try XCTUnwrap(declarations[0]["tools"] as? [[String: Any]])
    }
    static func validateDirectNamespaces(_ tools: [[String: Any]]) throws {
        guard tools.count == 2, Set(tools.compactMap { $0["name"] as? String }) == ["functions", "fusion"],
              tools.allSatisfy({ $0["type"] as? String == "namespace" }),
              let functions = tools.first(where: { $0["name"] as? String == "functions" }),
              let hostTools = functions["tools"] as? [[String: Any]], hostTools.count == 2,
              hostTools.first(where: { $0["name"] as? String == "exec" })?["type"] as? String == "custom",
              hostTools.first(where: { $0["name"] as? String == "wait" })?["type"] as? String == "function" else {
            throw NativeSubscriptionToolError.invalidResult
        }
        // The vendor advertises these two CodeModeOnly entry points even when
        // its host is disabled. No shell, extra namespace or third tool is allowed.
    }
}
