import CryptoKit
import Foundation
import XCTest
@testable import FusionMac

/// Opt-in protocol fixture, not the production Claude stream/admission adapter.
/// Python serves scripted Anthropic SSE only; Swift owns every native read and
/// every exact callback reply sent to the unchanged vendor process.
final class NativeClaudeNativeTransferTests: XCTestCase {
    func testActualNativeReadsAndSwiftRepliesReachPinnedVendorModelRequests() async throws {
        guard ProcessInfo.processInfo.environment["FUSION_CLAUDE_NATIVE_TRANSFER"] == "1" else {
            throw XCTSkip("Opt in to the isolated pinned-CLI loopback fixture.")
        }
        let root = URL(fileURLWithPath: "/private/tmp/FusionClaudeNativeTransfer-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        print("CLAUDE_NATIVE_TRANSFER_ARTIFACT=" + root.path)
        let control = String(repeating: "\u{1}", count: 262144)
        let unicode = String(repeating: "😀é\"\\", count: 262144 / 8)
        for (name, text, calls) in [("control-four", control, 4), ("unicode-four", unicode, 4)] {
            try await run(root: root.appendingPathComponent(name), text: text, calls: calls)
        }
    }

    private func run(root: URL, text: String, calls: Int) async throws {
        let fm = FileManager.default
        let state = root.appendingPathComponent("runtime"), workspace = root.appendingPathComponent("workspace")
        try fm.createDirectory(at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        try fm.createDirectory(at: workspace, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        let raw = Data(text.utf8); XCTAssertEqual(raw.count, 262144)
        try raw.write(to: workspace.appendingPathComponent("fixture.txt"))
        let launch = try NativeClaudeLegacyPinnedFixture.prepare(stateRoot: state)
        let profile = NativeClaudeAccountLaunch.profile.replacingOccurrences(of: "(allow network-outbound (remote ip \"*:*\"))", with: "(allow network-outbound (remote ip \"localhost:*\"))")
        XCTAssertNotEqual(profile, NativeClaudeAccountLaunch.profile)
        let profileURL = state.appendingPathComponent("fixture.sb"); try Data(profile.utf8).write(to: profileURL)
        let settings = state.appendingPathComponent("bridge-settings.json")
        try Data(#"{"disableAllHooks":true,"autoMemoryEnabled":false}"#.utf8).write(to: settings)
        let script = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("script/fixtures/claude_native_transfer_server.py")
        guard fm.fileExists(atPath: script.path) else { throw FixtureError.failed("missing-server-script") }
        let serverErrorURL = root.appendingPathComponent("server-stderr.txt")
        try Data().write(to: serverErrorURL); let serverError = try FileHandle(forWritingTo: serverErrorURL)
        defer { try? serverError.close() }
        let server = Process(); server.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        server.arguments = [script.path, root.path, String(calls)]; server.currentDirectoryURL = root
        server.environment = ["PATH":"/usr/bin:/bin", "HOME":root.path, "TMPDIR":root.path, "LANG":"en_US.UTF-8"]
        server.standardOutput = FileHandle.nullDevice; server.standardError = serverError
        try server.run()
        defer {
            try? Data().write(to: root.appendingPathComponent("stop-server"))
            if server.isRunning { server.terminate() }
        }
        let startup = ContinuousClock.now.advanced(by: .seconds(5))
        let portURL = root.appendingPathComponent("port")
        while !fm.fileExists(atPath: portURL.path) {
            guard server.isRunning, ContinuousClock.now < startup else { throw FixtureError.failed("server-start") }
            try await Task.sleep(for: .milliseconds(10))
        }
        let port = try String(contentsOf: portURL, encoding: .utf8)
        guard let portNumber = Int(port), (1...65535).contains(portNumber) else { throw FixtureError.failed("server-port") }
        let vendor = NativeClaudeLegacyPinnedFixture.executable
        let args = ["ANTHROPIC_API_KEY=fixture-not-a-real-key", "ANTHROPIC_BASE_URL=http://127.0.0.1:" + port,
                    "/usr/bin/sandbox-exec", "-D", "RUNTIME="+state.path, "-D", "EXECUTABLE="+vendor.path,
                    "-f", profileURL.path, vendor.path,
                    "--print", "--input-format", "stream-json", "--output-format", "stream-json", "--verbose",
                    "--include-partial-messages", "--no-session-persistence", "--tools", "",
                    "--allowedTools", "mcp__fusion__readFile", "--disable-slash-commands", "--permission-mode", "dontAsk",
                    "--strict-mcp-config", "--mcp-config", #"{"mcpServers":{}}"#, "--setting-sources", "",
                    "--settings", settings.path, "--model", "default", "--system-prompt", "Read only through fusion readFile."]
        var environment = launch.environment
        environment["CLAUDE_CODE_TMPDIR"] = state.appendingPathComponent("tmp").path
        environment["CLAUDE_CODE_ENTRYPOINT"] = "sdk-ts"; environment["CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC"] = "1"
        environment["CLAUDE_CODE_MAX_OUTPUT_TOKENS"] = "128"
        // env supplies only fixed fake-provider values for this test. Production
        // process environment admission remains unchanged and excludes them.
        try json(["executable":"/usr/bin/env", "arguments":args, "environment":environment, "directory":launch.directory.path,
                  "vendorVersion":NativeClaudeLegacyPinnedFixture.version,
                  "vendorSHA256":NativeClaudeLegacyPinnedFixture.expectedSHA256])
            .write(to: root.appendingPathComponent("launch.json"))
        let child = try NativeClaudeAccountProcess(executable: URL(fileURLWithPath: "/usr/bin/env"), arguments: args,
            directory: launch.directory, environment: environment, lifetime: launch.lease)
        defer { child.stop() }
        let writes = WireWriter(child: child)
        let host = try NativeAgentWorkspaceHost(rootURL: workspace)
        let configuration = try NativeWorkspaceConfiguration(grantID: host.grantID, tools: ["readFile"])
        let receipts = Receipts()
        let binding = try NativeWorkspaceRunBinding(configuration: configuration) { call, _ in
            let result = await host.execute(call); receipts.append(result.output); return result
        }
        let scope = NativeSubscriptionVendorScope.claude(session: UUID())
        let capability = try NativeSubscriptionReadCapability(provider: .claude, verifiedVersion: NativeClaudeLegacyPinnedFixture.version,
            transfer: .init(frameBytes: 4_194_304, replyBytesPerTurn: 16_777_216, maximumProjectedTextUTF16Units: 500000))
        let session = try NativeSubscriptionToolSession(binding: .init(requestID: "native-transfer", subscriptionConnectionID: UUID().uuidString,
            workspace: binding, isCurrent: { true }), scope: scope, capability: capability,
            publisher: .init(prepare: { identity, projection in try NativeSubscriptionPreparedReply.encode(identity: identity, projection: projection) },
                publish: { reply, admission in try writes.publish(reply.bytes, admission: admission) },
                cancelAndDrain: { await child.drain() }), deadline: .init(remaining: .seconds(60)))
        var incoming = Data(), pending = Data(), nativeSession: String?, assistant: [String:Any]?
        var accepted = false, initialized = false, callbackCount = 0, echoCount = 0, terminalCount = 0, eof = false
        var finalText = "", streamedFinal = "", maxFrame = 0
        var streamMessageID = "", streamToolID = "", streamToolName = "", streamInput = "", streamStopped = false
        let deadline = ContinuousClock.now.advanced(by: .seconds(60))
        defer {
            try? incoming.write(to: root.appendingPathComponent("stdout.jsonl"))
            try? writes.bytes.write(to: root.appendingPathComponent("stdin.jsonl"))
        }
        do {
            try writes.send(["type":"control_request", "request_id":"fixture-initialize", "request":["subtype":"initialize", "hooks":[:], "sdkMcpServers":["fusion"], "agents":[:]]])
            while !eof {
                guard ContinuousClock.now < deadline else { throw FixtureError.failed("deadline") }
                guard let chunk = try child.readAvailable() else { eof = true; break }
                if chunk.isEmpty { try await Task.sleep(for: .milliseconds(2)); continue }
                incoming.append(chunk); pending.append(chunk)
                guard incoming.count <= 16_777_216 else { throw FixtureError.failed("incoming-budget") }
                while let newline = pending.firstIndex(of: 10) {
                    let line = Data(pending[..<newline]); pending.removeSubrange(...newline)
                    maxFrame = max(maxFrame, line.count+1)
                    guard line.count+1 <= 4_194_304 else { throw FixtureError.failed("frame-budget") }
                    try NativeSubscriptionStrictJSON.validate(line)
                    let frame = try object(line)
                    if let value = frame["session_id"] as? String {
                        if let nativeSession { guard Data(value.utf8) == Data(nativeSession.utf8) else { throw FixtureError.failed("session") } }
                        else { nativeSession = value }
                    }
                    switch frame["type"] as? String {
                    case "control_response":
                        let response = try dict(frame["response"])
                        guard !accepted, response["request_id"] as? String == "fixture-initialize", response["subtype"] as? String == "success" else { throw FixtureError.failed("init-response") }
                        accepted = true
                        try writes.send(["type":"user", "message":["role":"user", "content":"Read fixture.txt four times through fusion, then finish."], "session_id":"", "parent_tool_use_id":NSNull()])
                    case "control_request":
                        guard terminalCount == 0 else { throw FixtureError.failed("post-terminal-call") }
                        let request = try dict(frame["request"]), message = try dict(request["message"])
                        guard request["subtype"] as? String == "mcp_message", request["server_name"] as? String == "fusion",
                              let outer = frame["request_id"] as? String else { throw FixtureError.failed("foreign-control") }
                        let method = message["method"] as? String
                        if method == "initialize" {
                            guard !initialized else { throw FixtureError.failed("duplicate-initialize") }; initialized = true
                            let params = try dict(message["params"])
                            guard params["protocolVersion"] as? String == "2025-11-25" else { throw FixtureError.failed("mcp-version") }
                            try writes.respond(outer, ["jsonrpc":"2.0", "id":try XCTUnwrap(message["id"]), "result":["protocolVersion":"2025-11-25", "capabilities":["tools":[:]], "serverInfo":["name":"fusion", "version":"fixture-1"]]])
                        } else if method == "notifications/initialized" {
                            try writes.respond(outer, [:])
                        } else if method == "tools/list" {
                            guard initialized else { throw FixtureError.failed("mcp-order") }
                            let tool: [String:Any] = ["name":"readFile", "description":"Read the selected native file.", "_meta":["anthropic/maxResultSizeChars":500000], "inputSchema":["type":"object", "properties":["path":["type":"string", "enum":["fixture.txt"]]], "required":["path"], "additionalProperties":false]]
                            try writes.respond(outer, ["jsonrpc":"2.0", "id":try XCTUnwrap(message["id"]), "result":["tools":[tool]]])
                        } else if method == "tools/call" {
                            guard accepted, initialized, nativeSession != nil, callbackCount < calls, echoCount == callbackCount,
                                  let assistant, let messageID = assistant["id"] as? String,
                                  let blocks = assistant["content"] as? [[String:Any]], blocks.count == 1,
                                  blocks[0]["type"] as? String == "tool_use", blocks[0]["name"] as? String == "mcp__fusion__readFile",
                                  let toolUse = blocks[0]["id"] as? String,
                                  blocks[0]["input"] as? [String:String] == ["path":"fixture.txt"] else { throw FixtureError.failed("stream-association") }
                            let call = try NativeClaudeWorkspaceCall.decode(line, scope: scope, messageID: .init(messageID), toolUseID: .init(toolUse),
                                expectedNativeToolName: "readFile", catalog: .init(configuration: configuration))
                            guard try JSONDecoder().decode([String:String].self, from: call.argumentsJSON) == ["path":"fixture.txt"] else { throw FixtureError.failed("argument-mismatch") }
                            guard streamStopped, Data(messageID.utf8) == Data(streamMessageID.utf8),
                                  Data(toolUse.utf8) == Data(streamToolID.utf8), streamToolName == "mcp__fusion__readFile",
                                  Data(messageID.utf8) == Data("msg_native_\(callbackCount+1)".utf8),
                                  Data(toolUse.utf8) == Data("toolu_native_\(callbackCount+1)".utf8),
                                  try JSONDecoder().decode([String:String].self, from: Data(streamInput.utf8)) == ["path":"fixture.txt"] else { throw FixtureError.failed("stream-delta-association") }
                            try await session.submit(call); callbackCount += 1
                        } else { throw FixtureError.failed("mcp-method") }
                    case "assistant":
                        let value = try dict(frame["message"]); assistant = value
                        if let content = value["content"] as? [[String:Any]], content.count == 1, content[0]["type"] as? String == "text" {
                            finalText = try XCTUnwrap(content[0]["text"] as? String)
                        }
                    case "stream_event":
                        let event = try dict(frame["event"])
                        if event["type"] as? String == "message_start" {
                            streamMessageID = try XCTUnwrap(try dict(event["message"])["id"] as? String)
                            streamToolID = ""; streamToolName = ""; streamInput = ""; streamStopped = false
                        }
                        if event["type"] as? String == "content_block_start", let block = event["content_block"] as? [String:Any], block["type"] as? String == "tool_use" {
                            streamToolID = try XCTUnwrap(block["id"] as? String); streamToolName = try XCTUnwrap(block["name"] as? String)
                        }
                        if event["type"] as? String == "message_stop" { streamStopped = true }
                        if event["type"] as? String == "content_block_delta", let delta = event["delta"] as? [String:Any], delta["type"] as? String == "input_json_delta" {
                            streamInput += try XCTUnwrap(delta["partial_json"] as? String)
                            guard streamInput.utf8.count <= 2_097_152 else { throw FixtureError.failed("argument-delta-budget") }
                        }
                        if event["type"] as? String == "content_block_delta", let delta = event["delta"] as? [String:Any], delta["type"] as? String == "text_delta" {
                            streamedFinal += try XCTUnwrap(delta["text"] as? String)
                        }
                    case "user":
                        guard echoCount < callbackCount else { throw FixtureError.failed("extra-echo") }
                        let value = try dict(frame["message"]), content = try XCTUnwrap(value["content"] as? [[String:Any]])
                        guard content.count == 1, content[0]["tool_use_id"] as? String == "toolu_native_\(echoCount+1)" else { throw FixtureError.failed("echo-identity") }
                        try verifyBlocks(frame["tool_use_result"], text: text)
                        try verifyReceipt(frame["tool_use_result"], receipt: receipts.values[echoCount])
                        echoCount += 1
                    case "result":
                        guard terminalCount == 0, callbackCount == calls, echoCount == calls,
                              frame["is_error"] as? Bool == false, frame["result"] as? String == "Native Swift transfer complete.",
                              finalText == "Native Swift transfer complete.", streamedFinal == finalText else { throw FixtureError.failed("terminal") }
                        terminalCount += 1; try child.closeInput()
                    case "system": break // Fixture records these; production ledger must admit exact subtypes.
                    default: throw FixtureError.failed("frame-kind")
                    }
                }
                guard pending.count <= 4_194_304 else { throw FixtureError.failed("pending-frame-budget") }
            }
            guard eof, pending.isEmpty, terminalCount == 1, !child.isStopping else { throw FixtureError.failed("eof") }
            while !child.hasExited, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
            guard child.exitCode == 0 else { throw FixtureError.failed("exit") }
            try await session.finishVendorTurn()
            let ledger = await session.ledger
            XCTAssertEqual(ledger.readBytes, raw.count*calls); XCTAssertEqual(receipts.values.count, calls)
            XCTAssertEqual(ledger.resultBytes, receipts.values.reduce(0) { $0+$1.utf8.count })
            let requestRecords = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: root.appendingPathComponent("requests.json"))) as? [[String:Any]])
            let models = requestRecords.filter { !(($0["path"] as? String ?? "").contains("count_tokens")) }
            XCTAssertEqual(models.count, calls+1)
            for (index,record) in models.enumerated() {
                let body = try object(Data(contentsOf: root.appendingPathComponent(try XCTUnwrap(record["file"] as? String))))
                let tools = try XCTUnwrap(body["tools"] as? [[String:Any]])
                XCTAssertEqual(tools.compactMap { $0["name"] as? String }, ["mcp__fusion__readFile"])
                let messages = try XCTUnwrap(body["messages"] as? [[String:Any]])
                let results = messages.flatMap { $0["content"] as? [[String:Any]] ?? [] }.filter { $0["type"] as? String == "tool_result" }
                XCTAssertEqual(results.count, index)
                for (n,result) in results.enumerated() {
                    XCTAssertEqual(result["tool_use_id"] as? String, "toolu_native_\(n+1)")
                    try verifyBlocks(result["content"], text: text)
                    try verifyReceipt(result["content"], receipt: receipts.values[n])
                }
            }
            try writes.bytes.write(to: root.appendingPathComponent("stdin.jsonl")); try incoming.write(to: root.appendingPathComponent("stdout.jsonl"))
            try json(["calls":callbackCount,"echoes":echoCount,"nativeReadBytes":ledger.readBytes,"nativeResultBytes":ledger.resultBytes,
                      "replyBytes":ledger.replyBytes,"stdinBytes":writes.bytes.count,"stdoutBytes":incoming.count,"maximumFrameIncludingLF":maxFrame,
                      "pendingBytes":pending.count,"exitCode":child.exitCode ?? -1,"modelRequests":models.count,"nativeSession":nativeSession ?? ""])
                .write(to: root.appendingPathComponent("result.json"))
            try json(receipts.values).write(to: root.appendingPathComponent("native-receipts.json"))
            let settled = await session.cancelAndDrain(); XCTAssertEqual(settled, .settled)
            try Data().write(to: root.appendingPathComponent("stop-server"))
            let serverDeadline = ContinuousClock.now.advanced(by: .seconds(2))
            while server.isRunning, ContinuousClock.now < serverDeadline { try await Task.sleep(for: .milliseconds(10)) }
            guard !server.isRunning, server.terminationStatus == 0 else { throw FixtureError.failed("server-exit") }
            print("CLAUDE_NATIVE_TRANSFER_PASSED="+root.path)
        } catch {
            session.cancelAdmission(); _ = await session.cancelAndDrain(); throw error
        }
    }
    private func verifyReceipt(_ value: Any?, receipt: String) throws {
        let blocks = try XCTUnwrap(value as? [[String:Any]])
        guard blocks.count == 2 else { throw FixtureError.failed("receipt-blocks") }
        let actual = try object(Data(receipt.utf8))
        let meta = try object(Data(try XCTUnwrap(blocks[0]["text"] as? String).utf8))
        for key in ["path", "sha256"] {
            XCTAssertEqual(Data(try XCTUnwrap(meta[key] as? String).utf8), Data(try XCTUnwrap(actual[key] as? String).utf8))
        }
        XCTAssertEqual(meta["byteCount"] as? Int, actual["byteCount"] as? Int)
        XCTAssertEqual(Data(try XCTUnwrap(blocks[1]["text"] as? String).utf8), Data(try XCTUnwrap(actual["text"] as? String).utf8))
    }
    private func verifyBlocks(_ value: Any?, text: String) throws {
        let blocks = try XCTUnwrap(value as? [[String:Any]])
        XCTAssertEqual(blocks.count, 2); guard blocks.count == 2 else { throw FixtureError.failed("blocks") }
        XCTAssertEqual(blocks.map { $0["type"] as? String }, ["text","text"])
        let meta = try object(Data(try XCTUnwrap(blocks[0]["text"] as? String).utf8))
        XCTAssertEqual(Set(meta.keys), ["path","byteCount","sha256"])
        XCTAssertEqual(meta["path"] as? String,"fixture.txt"); XCTAssertEqual(meta["byteCount"] as? Int,text.utf8.count)
        XCTAssertEqual(meta["sha256"] as? String,SHA256.hash(data:Data(text.utf8)).map { String(format:"%02x",$0) }.joined())
        XCTAssertEqual(Data(try XCTUnwrap(blocks[1]["text"] as? String).utf8),Data(text.utf8))
    }
    private func dict(_ value:Any?) throws -> [String:Any] { try XCTUnwrap(value as? [String:Any]) }
    private func object(_ data:Data) throws -> [String:Any] { try dict(JSONSerialization.jsonObject(with:data)) }
    private func json(_ value:Any) throws -> Data { try JSONSerialization.data(withJSONObject:value,options:[.sortedKeys,.withoutEscapingSlashes]) }
    private enum FixtureError:Error { case failed(String) }
    private final class Receipts:@unchecked Sendable {
        private let lock=NSLock(); private var stored=[String]()
        func append(_ value:String) { lock.withLock { stored.append(value) } }
        var values:[String] { lock.withLock { stored } }
    }
    private final class WireWriter:@unchecked Sendable {
        let child:NativeClaudeAccountProcess
        private let lock=NSLock(); private var stored=Data()
        init(child:NativeClaudeAccountProcess) { self.child=child }
        var bytes:Data { lock.withLock { stored } }
        func publish(_ data:Data,admission:NativeSubscriptionPublicationAdmission) throws {
            try lock.withLock { try admission.perform { try child.write(data) }; stored.append(data) }
        }
        func send(_ value:[String:Any]) throws {
            var data=try JSONSerialization.data(withJSONObject:value,options:[.sortedKeys,.withoutEscapingSlashes]);data.append(10)
            try lock.withLock { try child.write(data);stored.append(data) }
        }
        func respond(_ outer:String,_ message:[String:Any]) throws {
            try send(["type":"control_response","response":["subtype":"success","request_id":outer,"response":["mcp_response":message]]])
        }
    }
}
