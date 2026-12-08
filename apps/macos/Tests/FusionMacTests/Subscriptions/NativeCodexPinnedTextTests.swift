import Foundation
import XCTest
@testable import FusionMac

final class NativeCodexPinnedTextTests: XCTestCase {
    /// Opt-in contract test: real pinned CLI, disposable private state, localhost
    /// fake Responses only. Never reads an account, starts login or calls a model.
    func testPinnedVendorUsesEmptyToolSetAndProductionTextLifecycle() async throws {
        guard ProcessInfo.processInfo.environment["FUSION_CODEX_PINNED_TEXT_FIXTURE"] == "1" else {
            throw XCTSkip("Set FUSION_CODEX_PINNED_TEXT_FIXTURE=1 for the isolated pinned vendor / fake-provider contract check")
        }
        let directory = URL(fileURLWithPath: "/private/tmp/fusion-pinned-text-\(UUID())")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let script = directory.appendingPathComponent("server.py")
        try Self.server.write(to: script, atomically: true, encoding: .utf8)
        let process = Process(); process.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        process.arguments = [script.path]; process.currentDirectoryURL = directory
        process.environment = ["PATH": "/usr/bin:/bin"]
        process.standardOutput = FileHandle.nullDevice; process.standardError = FileHandle.nullDevice
        try process.run()
        defer { process.terminate(); process.waitUntilExit() }
        let portFile = directory.appendingPathComponent("port")
        for _ in 0..<200 { if FileManager.default.fileExists(atPath: portFile.path) { break }; try await Task.sleep(for: .milliseconds(10)) }
        let port = try XCTUnwrap(Int(String(contentsOf: portFile, encoding: .utf8)))
        let launch = try NativeCodexAccountLaunch.prepare(stateRoot: directory.appendingPathComponent("state"))
        var args = launch.arguments
        for config in ["model_provider=\"fixture\"", "model_providers.fixture.name=\"Fixture\"",
                       "model_providers.fixture.base_url=\"http://127.0.0.1:\(port)/v1\"", "model_providers.fixture.wire_api=\"responses\"",
                       "model_providers.fixture.requires_openai_auth=false", "model_providers.fixture.supports_websockets=false"] {
            args += ["-c", config]
        }
        let client = NativeCodexAppServerClient(allowTextOperations: true)
        do {
            try await client.start(executable: URL(fileURLWithPath: "/usr/bin/sandbox-exec"), arguments: args,
                                   directory: launch.directory, version: NativeCodexProtocol.supportedVersion,
                                   environment: launch.environment, lifetime: launch.lease)
            _ = try await client.request(.initialize)
            for model in ["gpt-5.4", "fusion-unlisted-fixture"] {
                var values: [NativeCodexTextEvent] = []
                for try await event in try await client.textEvents(model: model, transcript: #"[{"role":"user","content":"Fixture only"}]"#, timeout: .seconds(10)) { values.append(event) }
                XCTAssertEqual(values, [.accepted, .delta("Synthetic hello"), .completed("Synthetic hello")])
            }
            let warnings = await client.discardedTextWarningCount
            XCTAssertGreaterThan(warnings, 0, "Pinned vendor must exercise documented warning handling")
            await client.cancel()
        } catch { await client.cancel(); throw error }
        let checks = try String(contentsOf: directory.appendingPathComponent("checks"), encoding: .utf8)
        XCTAssertEqual(checks.split(separator: "\n"), ["empty", "empty"])
    }
    private static let server = #"""
import json,http.server,pathlib
class H(http.server.BaseHTTPRequestHandler):
 def log_message(self,*args):pass
 def do_POST(self):
  q=json.loads(self.rfile.read(int(self.headers['Content-Length'])))
  with open('checks','a') as f:f.write(('empty' if q.get('tools')==[] else 'unexpected')+'\n')
  item={'id':'message-fixture','type':'message','role':'assistant','status':'completed','content':[{'type':'output_text','text':'Synthetic hello','annotations':[]}]}
  response={'id':'response-fixture','object':'response','status':'completed','output':[item],'usage':{'input_tokens':1,'output_tokens':2,'total_tokens':3}}
  events=[{'type':'response.created','response':dict(response,status='in_progress',output=[])},
          {'type':'response.output_item.added','output_index':0,'item':dict(item,status='in_progress',content=[])},
          {'type':'response.output_text.delta','item_id':item['id'],'output_index':0,'content_index':0,'delta':'Synthetic hello'},
          {'type':'response.output_item.done','output_index':0,'item':item}, {'type':'response.completed','response':response}]
  body=''.join('data: '+json.dumps(e)+'\n\n' for e in events).encode()
  self.send_response(200);self.send_header('Content-Type','text/event-stream');self.send_header('Content-Length',str(len(body)));self.end_headers();self.wfile.write(body)
s=http.server.HTTPServer(('127.0.0.1',0),H)
pathlib.Path('port').write_text(str(s.server_port))
s.serve_forever()
"""#
}
