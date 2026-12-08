import Foundation
import XCTest
@testable import FusionMac

/// Opt-in exact-client contract. The token and Responses endpoint are synthetic;
/// no saved account, browser, or external provider is involved.
final class NativeChatGPTCodexCompatibilityTests: XCTestCase {
    func testPinnedSIWCProviderUsesBearerHTTPAndOnlyNativeReadAuthority() async throws {
        try await verifyPinnedRequest(effort: nil)
    }

    func testPinnedSIWCUnknownModelPreservesExplicitReasoningAcrossToolFollowup() async throws {
        try await verifyPinnedRequest(effort: "high")
    }

    func testPinnedSIWCTextPreservesExplicitReasoningWithoutTools() async throws {
        try await verifyPinnedRequest(effort: "high", textOnly: true)
    }

    func testPinnedSIWCTextPreservesExplicitLowReasoningWithoutTools() async throws {
        try await verifyPinnedRequest(effort: "low", textOnly: true)
    }

    func testPinnedSIWCTextKeepsCatalogDefaultLowUnset() async throws {
        try await verifyPinnedRequest(effort: nil, textOnly: true)
    }

    func testPinnedSIWCTextCompletesWithModerationMetadata() async throws {
        try await verifyPinnedRequest(effort: "high", textOnly: true, moderationMetadata: true)
    }

    func testPinnedSIWCWorkspaceCompletesWithModerationMetadata() async throws {
        try await verifyPinnedRequest(effort: "high", moderationMetadata: true)
    }

    private func verifyPinnedRequest(effort: String?, textOnly: Bool = false, moderationMetadata: Bool = false) async throws {
        guard ProcessInfo.processInfo.environment["FUSION_CODEX_SIWC_COMPATIBILITY_FIXTURE"] == "1" else {
            throw XCTSkip("Opt in to the pinned SIWC dummy-token loopback fixture")
        }
        let root = try disposablePath("fusion-siwc-codex")
        let project = root.appendingPathComponent("project")
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
        try Data("Selected project fixture.\n".utf8).write(to: project.appendingPathComponent("fixture.txt"))
        print("SIWC synthetic fixture: \(root.path)")
        let script = root.appendingPathComponent("server.py")
        try Self.server.write(to: script, atomically: true, encoding: .utf8)
        let server = Process()
        server.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        server.arguments = [script.path] + (textOnly ? ["--text-only"] : []) + (moderationMetadata ? ["--moderation-metadata"] : [])
        server.currentDirectoryURL = root
        server.environment = ["PATH": "/usr/bin:/bin"]
        server.standardOutput = FileHandle.nullDevice
        server.standardError = FileHandle.nullDevice
        let serverOwner = try NativeCodexFixtureServer.start(server, test: self)
        let portFile = root.appendingPathComponent("port")
        let deadline = ContinuousClock.now.advanced(by: .seconds(10))
        while !FileManager.default.fileExists(atPath: portFile.path), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        let port = try XCTUnwrap(Int(String(contentsOf: portFile, encoding: .utf8)))

        let host = try NativeAgentWorkspaceHost(rootURL: project)
        let configuration = try NativeWorkspaceConfiguration(grantID: host.grantID,
            tools: ["listDirectory"], projectName: "SIWC fixture")
        let nativeCalls = NativeChatGPTFixtureCalls()
        let workspace = try NativeWorkspaceRunBinding(configuration: configuration) { call, _ in
            nativeCalls.record(call)
            return await host.execute(call)
        }
        addTeardownBlock { workspace.publicationFence.revoke() }
        let binding = NativeSubscriptionRunBinding(requestID: UUID().uuidString,
            subscriptionConnectionID: UUID().uuidString, workspace: workspace,
            isCurrent: { workspace.publicationFence.authorize(grantID: configuration.grantId) })
        let account = try NativeChatGPTSessionFixture(accessToken: "fusion-siwc-dummy-token")
        // This synthetic same-account catalog advertises low and high explicitly, so
        // the fixture exercises fresh capability admission before the child.
        let persistence = account.persistence, clock = account.clock
        let session = NativeChatGPTAccountSession(fixtureClient: account.client,
            catalog: NativeChatGPTCatalogClient(transport: NativeChatGPTCompatibilityCatalog()),
            persist: { try persistence.save($0) }, now: { clock.now() })
        _ = try await session.begin(account.attempt())
        _ = try await session.complete(callback: account.callback())
        let admission = try await session.prepareRun(modelID: "new-model", reasoningEffort: effort, minimumValidity: 30)
        XCTAssertEqual(admission.model.defaultReasoningEffort, "low")
        XCTAssertEqual(admission.reasoningEffort, effort)
        let credential = try await session.consumeLaunchCredential(admission)
        let prepared = try NativeCodexAccountLaunch.prepareChatGPT(stateRoot: root.appendingPathComponent("state"),
            credential: credential, forbiddenRoots: [project])
        var arguments = prepared.arguments
        let profileIndex = try XCTUnwrap(arguments.firstIndex(of: "-p")) + 1
        let original = arguments[profileIndex]
        let broad = #"(allow network-outbound (remote ip "*:*"))"#
        let dns = #"(allow network-outbound (literal "/private/var/run/mDNSResponder"))"#
        XCTAssertEqual(original.components(separatedBy: broad).count, 2)
        XCTAssertEqual(original.components(separatedBy: dns).count, 2)
        guard original.components(separatedBy: broad).count == 2,
              original.components(separatedBy: dns).count == 2 else { throw NativeCodexTransportError.invalidRequest }
        let portRule = "(allow network-outbound (remote tcp \"localhost:\(port)\"))"
        let restricted = original.replacingOccurrences(of: broad, with: portRule).replacingOccurrences(of: dns, with: "")
        XCTAssertEqual(restricted.components(separatedBy: "(allow network-outbound").count, 2)
        XCTAssertEqual(restricted.replacingOccurrences(of: portRule, with: broad), original.replacingOccurrences(of: dns, with: ""))
        guard restricted.components(separatedBy: "(allow network-outbound").count == 2,
              restricted.replacingOccurrences(of: portRule, with: broad) == original.replacingOccurrences(of: dns, with: "")
        else { throw NativeCodexTransportError.invalidRequest }
        arguments[profileIndex] = restricted
        let configIndex = try XCTUnwrap(arguments.firstIndex { $0.hasPrefix("model_providers.openai_chatgpt_plan=") })
        XCTAssertEqual(arguments[configIndex].components(separatedBy: "https://api.openai.com/v1").count, 2)
        guard arguments[configIndex].components(separatedBy: "https://api.openai.com/v1").count == 2 else {
            throw NativeCodexTransportError.invalidRequest
        }
        arguments[configIndex] = arguments[configIndex].replacingOccurrences(of: "https://api.openai.com/v1", with: "http://127.0.0.1:\(port)/v1")
        let launch = NativeCodexAccountLaunch(arguments: arguments, directory: prepared.directory,
            environment: prepared.environment, lease: prepared.lease, chatGPTCredential: prepared.chatGPTCredential,
            program: try XCTUnwrap(prepared.program))
        let model = admission.model.model
        if textOnly {
            // Same concrete text transport and launch handoff as NativeChatGPTTextChild.
            let client = NativeCodexAppServerClient(allowTextOperations: true)
            do {
                try await client.start(executable: URL(fileURLWithPath: "/usr/bin/sandbox-exec"),
                    arguments: launch.arguments, directory: launch.directory,
                    version: NativeCodexProtocol.supportedVersion, environment: launch.environment,
                    lifetime: launch.lease, chatGPTCredential: launch.chatGPTCredential, vendorProgram: launch.program)
                _ = try await client.request(.initialize)
                var events: [NativeCodexTextEvent] = []
                for try await event in try await client.textEvents(model: model, reasoningEffort: admission.reasoningEffort,
                    transcript: "Answer this text-only fixture directly.", timeout: .seconds(30)) {
                    events.append(event)
                }
                XCTAssertEqual(events, [.accepted, .delta("Synthetic SIWC complete."), .completed("Synthetic SIWC complete.")])
                await client.cancel()
                let settled = await client.cleanupState == .settled
                XCTAssertTrue(settled, "The pinned text child and reader must settle")
                await session.settle(admission.id, confirmed: settled)
            } catch {
                await client.cancel()
                let settled = await client.cleanupState == .settled
                XCTAssertTrue(settled, "Failed SIWC text fixture must settle its pinned child")
                await session.settle(admission.id, confirmed: settled)
                throw error
            }
        } else {
            let captureURL = root.appendingPathComponent("synthetic-client-frames.jsonl")
            try Data().write(to: captureURL)
            let capture = try FileHandle(forWritingTo: captureURL), captureLock = NSLock()
            defer { try? capture.close() }
            let client = try NativeCodexWorkspaceClient.accountOwned(binding: binding,
                onAccepted: {}, onDelta: { _ in }, capture: { bytes in
                    try captureLock.withLock { try capture.write(contentsOf: bytes) }
                })
            do {
                let outcome = try await client.runBorrowed(launch: launch, model: model, reasoningEffort: admission.reasoningEffort,
                    prompt: "List this selected project once, then answer.", remaining: .seconds(30))
                XCTAssertEqual(outcome.text, "Synthetic SIWC complete.")
                XCTAssertEqual(outcome.calls, 1)
                XCTAssertEqual(outcome.compactions, 0)
                if moderationMetadata {
                    let frames = try Data(contentsOf: captureURL)
                    XCTAssertNotNil(frames.range(of: Data("\"method\":\"turn/moderationMetadata\"".utf8)),
                                  "The pinned child must emit the metadata notification")
                }
                let settled = await client.finishAndDrain()
                XCTAssertTrue(settled, "The pinned child and native handler must settle")
                await session.settle(admission.id, confirmed: settled)
            } catch {
                let settled = await client.cancelAndDrain()
                XCTAssertTrue(settled, "Failed SIWC fixture must settle its pinned child")
                await session.settle(admission.id, confirmed: settled)
                throw error
            }
        }

        let serverSettled = await serverOwner.stopAndDrain()
        XCTAssertTrue(serverSettled, "Original loopback server must physically exit")
        let attempts = try Data(contentsOf: root.appendingPathComponent("attempts.jsonl")).split(separator: 10)
        XCTAssertEqual(attempts.count, textOnly ? 1 : 2)
        for line in attempts {
            let attempt = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(line)) as? [String: Any])
            XCTAssertEqual(attempt["method"] as? String, "POST")
            XCTAssertEqual(attempt["path"] as? String, "/v1/responses")
            XCTAssertEqual(attempt["status"] as? Int, 200)
        }
        let calls = nativeCalls.values
        XCTAssertEqual(calls.count, textOnly ? 0 : 1)
        if !textOnly {
            XCTAssertEqual(calls.first?.toolName, "listDirectory")
            XCTAssertEqual(calls.first?.arguments.path, ".")
            XCTAssertEqual(calls.first?.grantID, configuration.grantId)
        }
        let lines = try Data(contentsOf: root.appendingPathComponent("requests.jsonl")).split(separator: 10)
        XCTAssertEqual(lines.count, textOnly ? 1 : 2, "Text has one request; one native read has exactly one follow-up")
        if moderationMetadata {
            XCTAssertFalse(lines.contains { String(decoding: $0, as: UTF8.self).contains("fusion-synthetic-moderation-marker") },
                           "Moderation metadata must never become model input")
        }
        for line in lines {
            let capture = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(line)) as? [String: Any])
            XCTAssertEqual(capture["path"] as? String, "/v1/responses")
            XCTAssertEqual(capture["authorization"] as? String, "Bearer fusion-siwc-dummy-token")
            let request = try XCTUnwrap(capture["body"] as? [String: Any])
            XCTAssertEqual(request["model"] as? String, model)
            XCTAssertEqual(request["store"] as? Bool, false)
            XCTAssertEqual(request["stream"] as? Bool, true)
            if let effort {
                XCTAssertEqual((request["reasoning"] as? [String: Any])?["effort"] as? String, effort,
                               "RPC acceptance must not silently drop the chosen effort for an uncached model")
            }
            for field in ["max_output_tokens", "previous_response_id", "background", "conversation", "tool_search"] {
                XCTAssertNil(request[field], "SIWC disallows top-level \(field)")
            }
            let tools = try NativeCodexCapturedTools.read(request)
            if textOnly {
                XCTAssertTrue(tools.isEmpty, "Text must advertise no dynamic, native, or vendor tools")
                let input = try XCTUnwrap(request["input"] as? [[String: Any]])
                XCTAssertFalse(input.contains { ["function_call", "function_call_output"].contains($0["type"] as? String ?? "") })
                XCTAssertTrue(input.contains { item in
                    item["role"] as? String == "user" && (item["content"] as? [[String: Any]])?.contains {
                        $0["text"] as? String == "Answer this text-only fixture directly."
                    } == true
                })
                continue
            }
            XCTAssertEqual(tools.count, 1, "This unknown model must expose only Fusion's admitted namespace")
            let fusion = try XCTUnwrap(tools.first { $0["name"] as? String == "fusion" })
            XCTAssertEqual(fusion["type"] as? String, "namespace")
            let native = try XCTUnwrap(fusion["tools"] as? [[String: Any]])
            XCTAssertEqual(native.compactMap { $0["name"] as? String }, ["fusion_listDirectory"])
            XCTAssertEqual(native.first?["type"] as? String, "function")
        }
        if textOnly {
            XCTAssertEqual(try Data(contentsOf: project.appendingPathComponent("fixture.txt")),
                Data("Selected project fixture.\n".utf8))
            workspace.publicationFence.revoke()
            return
        }
        let secondLine = try XCTUnwrap(lines.dropFirst().first)
        let final = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(secondLine)) as? [String: Any])
        let body = try XCTUnwrap(final["body"] as? [String: Any])
        let input = try XCTUnwrap(body["input"] as? [[String: Any]])
        let firstCapture = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(try XCTUnwrap(lines.first))) as? [String: Any])
        let firstBody = try XCTUnwrap(firstCapture["body"] as? [String: Any])
        let firstInput = try XCTUnwrap(firstBody["input"] as? [[String: Any]])
        XCTAssertEqual(try JSONSerialization.data(withJSONObject: firstInput, options: .sortedKeys),
            try JSONSerialization.data(withJSONObject: Array(input.prefix(firstInput.count)), options: .sortedKeys))
        XCTAssertTrue(firstInput.contains { item in
            item["role"] as? String == "user" && (item["content"] as? [[String: Any]])?.contains {
                $0["text"] as? String == "List this selected project once, then answer."
            } == true
        })
        let wireCalls = input.filter { $0["type"] as? String == "function_call" }
        XCTAssertEqual(wireCalls.count, 1)
        XCTAssertEqual(wireCalls.first?["name"] as? String, "fusion_listDirectory")
        XCTAssertEqual(wireCalls.first?["call_id"] as? String, "siwc-call")
        let receipts = input.filter { $0["type"] as? String == "function_call_output" }
        XCTAssertEqual(receipts.count, 1)
        let receipt = try XCTUnwrap(receipts.first)
        XCTAssertEqual(receipt["call_id"] as? String, "siwc-call")
        let output = try XCTUnwrap((receipt["output"] as? String)?.data(using: .utf8))
        let result = try XCTUnwrap(JSONSerialization.jsonObject(with: output) as? [String: Any])
        XCTAssertEqual(result["path"] as? String, ".")
        XCTAssertEqual(result["totalEntries"] as? Int, 1)
        XCTAssertEqual(result["hasMore"] as? Bool, false)
        let entries = try XCTUnwrap(result["entries"] as? [[String: String]])
        XCTAssertEqual(entries, [["name": "fixture.txt", "path": "fixture.txt", "kind": "file"]])
        XCTAssertEqual(try Data(contentsOf: project.appendingPathComponent("fixture.txt")),
            Data("Selected project fixture.\n".utf8))
        workspace.publicationFence.revoke()
    }

    private static let server = #"""
import http.server,json,pathlib,sys,threading
text_only="--text-only" in sys.argv
moderation_metadata="--moderation-metadata" in sys.argv
count=0
class H(http.server.BaseHTTPRequestHandler):
 def log_message(self,*args):pass
 def log_request(self,code='-',size='-'):
  with open('attempts.jsonl','a') as output:
   output.write(json.dumps({'method':self.command,'path':self.path,'status':code})+'\n')
 def do_POST(self):
  global count
  n=int(self.headers['Content-Length']);assert 0<n<=16777216
  request=json.loads(self.rfile.read(n));count+=1
  with open('requests.jsonl','a') as output:
   output.write(json.dumps({'path':self.path,'authorization':self.headers.get('Authorization'),'body':request})+'\n')
  if count>(1 if text_only else 2):
   self.send_error(400);return
  if count==1 and not text_only:
   item={'id':'siwc-call','type':'function_call','namespace':'fusion','call_id':'siwc-call','name':'fusion_listDirectory','arguments':json.dumps({'path':'.'})}
   events=[]
  else:
   text='Synthetic SIWC complete.'
   item={'id':'siwc-final','type':'message','role':'assistant','status':'completed','content':[{'type':'output_text','text':text,'annotations':[]}]}
   events=[{'type':'response.output_item.added','output_index':0,'item':dict(item,status='in_progress',content=[])},
           {'type':'response.output_text.delta','item_id':item['id'],'output_index':0,'content_index':0,'delta':text}]
  response={'id':'siwc-response-'+str(count),'object':'response','status':'completed','output':[item],
            'usage':{'input_tokens':1,'output_tokens':2,'total_tokens':3}}
  metadata=[{'type':'response.metadata','metadata':{'openai_chatgpt_moderation_metadata':{'presentation':'fusion-synthetic-moderation-marker'}}}] if moderation_metadata and count==1 else []
  events=metadata+[{'type':'response.created','response':dict(response,status='in_progress',output=[])}]+events+[
          {'type':'response.output_item.done','output_index':0,'item':item},{'type':'response.completed','response':response}]
  data=''.join('data: '+json.dumps(event)+'\n\n' for event in events).encode()
  self.send_response(200);self.send_header('Content-Type','text/event-stream');self.send_header('Content-Length',str(len(data)))
  self.end_headers();self.wfile.write(data)
server=http.server.HTTPServer(('127.0.0.1',0),H)
pathlib.Path('port').write_text(str(server.server_port))
threading.Timer(45,server.shutdown).start()
server.serve_forever()
"""#
}

private final class NativeChatGPTFixtureCalls: @unchecked Sendable {
    private let lock = NSLock()
    private var recorded: [NativeWorkspaceToolCall] = []
    var values: [NativeWorkspaceToolCall] { lock.withLock { recorded } }
    func record(_ call: NativeWorkspaceToolCall) { lock.withLock { recorded.append(call) } }
}

/// Only catalog bytes are supplied here; OAuth remains the existing synthetic
/// session fixture and Responses remains the owned loopback server above.
private struct NativeChatGPTCompatibilityCatalog: NativeHTTPTransport {
    func send(_ request: URLRequest, maximumResponseBytes: Int) async throws -> NativeHTTPResult {
        guard request.url == NativeChatGPTCatalogClient.endpoint,
              request.value(forHTTPHeaderField: "Authorization") == "Bearer fusion-siwc-dummy-token" else {
            throw NativeChatGPTSessionError.invalidResponse
        }
        let data = Data(#"{"models":[{"slug":"new-model","display_name":"Synthetic model","visibility":"list","supported_reasoning_levels":[{"effort":"low","description":"Synthetic low"},{"effort":"high","description":"Synthetic high"}],"default_reasoning_level":"low"}]}"#.utf8)
        guard data.count <= maximumResponseBytes else { throw NativeChatGPTSessionError.invalidResponse }
        return NativeHTTPResult(statusCode: 200, url: NativeChatGPTCatalogClient.endpoint,
            mimeType: "application/json", data: data)
    }
}
