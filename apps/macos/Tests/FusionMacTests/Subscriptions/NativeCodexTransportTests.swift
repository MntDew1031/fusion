import Foundation
import Darwin
import XCTest
@testable import FusionMac

final class NativeCodexTransportTests: XCTestCase {
    func testAdditiveEnvelopePreservesRequestAndReplyClassification() throws {
        let display = Data(#"{"method":"display/futureNotice","params":{"threadId":"thread","turnId":"turn"},"extra":true}"#.utf8)
        XCTAssertNoThrow(try NativeCodexProtocol.decode(display))
        for raw in [
            #"{"id":1,"method":"item/tool/call","params":{},"extra":true}"#,
            #"{"id":1,"method":"approval/future","params":{},"extra":true}"#,
            #"{"id":1,"result":{},"extra":true}"#,
            #"{"method":"turn/completed","params":{},"extra":true}"#
        ] {
            XCTAssertNoThrow(try NativeCodexProtocol.decode(Data(raw.utf8), acceptsAdditiveFields: true))
        }
    }

    func testFragmentationUnicodeAndCombinedLines() throws {
        let one = Data("{\"id\":1,\"result\":{\"text\":\"😀\\n日\"}}\n".utf8)
        var parser = NativeCodexLineDecoder(), lines: [Data] = []
        for byte in one + one { lines += try parser.append(Data([byte])) }
        XCTAssertEqual(lines.count, 2)
        guard case .response(let id, _, false) = try NativeCodexProtocol.decode(lines[0]) else { return XCTFail() }
        XCTAssertEqual(id, 1); try parser.finish()
    }
    func testFrameLimitAndTruncation() throws {
        var parser = NativeCodexLineDecoder()
        _ = try parser.append(Data(repeating: 32, count: NativeCodexProtocol.maximumFrameBytes))
        XCTAssertThrowsError(try parser.append(Data([32]))) { XCTAssertEqual($0 as? NativeCodexTransportError, .oversizedFrame) }
        var partial = NativeCodexLineDecoder(); _ = try partial.append(Data("{\"id\":".utf8))
        XCTAssertThrowsError(try partial.finish())
    }
    func testMalformedAndAmbiguousIDsAreRejected() {
        for text in ["{\"id\":true,\"result\":{}}", "{\"id\":1.5,\"result\":{}}", "{\"id\":\"1\",\"result\":{}}",
                     "{\"id\":1,\"result\":{},\"error\":{}}", "[]", "null", "{\"id\":1,\"id\":2,\"result\":{}}", "{\"id\":1,\"result\":{\"a\":1,\"a\":2}}"] {
            XCTAssertThrowsError(try NativeCodexProtocol.decode(Data(text.utf8)), text)
        }
    }
    func testAccountCallsAreOptInAndGenerationAlwaysFailsBeforeLaunch() async throws {
        let client = NativeCodexAppServerClient()
        for request in [NativeCodexProtocol.Request.accountRead, .loginChatGPT] {
            do { _ = try await client.request(request); XCTFail() }
            catch { XCTAssertEqual(error as? NativeCodexTransportError, .accountOperationsDisabled) }
        }
        for request in [NativeCodexProtocol.Request.startThread, .startTurn(threadID: "t", prompt: "must not run"),
                        .interrupt(threadID: "t", turnID: "u")] {
            do { _ = try await client.request(request); XCTFail() }
            catch { XCTAssertEqual(error as? NativeCodexTransportError, .capabilityNotAdmitted) }
        }
    }
    func testFakeChildInitializeThenExplicitModels() async throws {
        let fixture = try FakeCodex(mode: "success"); defer { fixture.remove() }
        let client = NativeCodexAppServerClient()
        try await fixture.start(client)
        _ = try await client.request(.initialize)
        let response = try await client.request(.models())
        XCTAssertEqual(String(decoding: response, as: UTF8.self), "{\"data\":[]}")
        await client.cancel()
        XCTAssertTrue(fixture.logged.contains("initialized"))
        XCTAssertFalse(fixture.logged.contains("account/"))
        XCTAssertFalse(fixture.logged.contains("turn/start"))
    }
    func testPinnedStartupNotificationCanShareInitializeResponseBatch() async throws {
        let fixture = try FakeCodex(mode: "startup"); defer { fixture.remove() }
        let client = NativeCodexAppServerClient(); try await fixture.start(client)
        _ = try await client.request(.initialize)
        _ = try await client.request(.models())
        let methods = await client.receivedNotificationMethods
        XCTAssertEqual(methods, ["remoteControl/status/changed"])
        await client.cancel()
    }
    func testMalformedInitializeCannotAdmitFollowingStartupNotification() async throws {
        let fixture = try FakeCodex(mode: "startupInvalid"); defer { fixture.remove() }
        let client = NativeCodexAppServerClient(); try await fixture.start(client)
        do { _ = try await client.request(.initialize); XCTFail() }
        catch { XCTAssertEqual(error as? NativeCodexTransportError, .malformedFrame) }
        let methods = await client.receivedNotificationMethods
        XCTAssertTrue(methods.isEmpty)
        await client.cancel()
    }
    func testNotificationTimestampIsDisplayOnlyWhileRequestsAndRemoteControlStayStrict() throws {
        for timestamp in ["true", "1.5", "\"123\"", "9223372036854775808"] {
            XCTAssertNoThrow(try NativeCodexProtocol.decode(Data(("{\"method\":\"account/updated\",\"params\":{},\"emittedAtMs\":" + timestamp + "}").utf8)))
        }
        XCTAssertNoThrow(try NativeCodexProtocol.decode(Data(#"{"id":1,"method":"x","params":{},"emittedAtMs":123}"#.utf8)))
        XCTAssertThrowsError(try NativeCodexProtocol.validateDisabledRemoteControl(Data(#"{"params":{"status":"connected","serverName":"fake","installationId":"fake"}}"#.utf8)))
    }
    func testForeignAndReplayedResponsesFailClosed() async throws {
        for mode in ["foreign", "duplicate", "truncated"] {
            let fixture = try FakeCodex(mode: mode); defer { fixture.remove() }
            let client = NativeCodexAppServerClient(); try await fixture.start(client)
            do { _ = try await client.request(.initialize); XCTFail(mode) }
            catch { XCTAssertTrue([.unexpectedResponse, .malformedFrame, .cancelled].contains(error as? NativeCodexTransportError), mode) }
            await client.cancel()
        }
    }
    func testBuiltinAndDynamicRequestsAreDeniedWithExactServerID() async throws {
        let fixture = try FakeCodex(mode: "denial"); defer { fixture.remove() }
        let client = NativeCodexAppServerClient(); try await fixture.start(client)
        _ = try await client.request(.initialize)
        _ = try await client.request(.models())
        await client.cancel()
        let rows = fixture.logged.split(separator: "\n").compactMap { try? JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: Any] }
        let denied = rows.filter { $0["error"] != nil || ($0["result"] as? [String: Any])?["success"] as? Bool == false }
        XCTAssertEqual(denied.count, 2)
        XCTAssertEqual(denied[0]["id"] as? String, "builtin-1")
        XCTAssertEqual(denied[1]["id"] as? Int, 900)
    }
    func testUnknownApprovalAndExecuteRequestsAreDeniedAndDiagnosed() async throws {
        let fixture = try FakeCodex(mode: "unknown-denial"); defer { fixture.remove() }
        let client = NativeCodexAppServerClient(); try await fixture.start(client)
        _ = try await client.request(.initialize)
        _ = try await client.request(.models())
        await client.cancel()
        let rows = fixture.logged.split(separator: "\n").compactMap {
            try? JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: Any]
        }
        let denied = rows.filter { $0["error"] != nil }
        XCTAssertEqual(denied.count, 2)
        XCTAssertEqual(denied.first?["id"] as? String, "unknown-approval")
        XCTAssertEqual(denied.last?["id"] as? Int, 901)
        let diagnostics = NativeCLIDisplayDiagnostics.shared.records.filter { $0.refusedRequest }.suffix(2)
        XCTAssertEqual(diagnostics.count, 2)
        XCTAssertTrue(diagnostics.allSatisfy { $0.vendor == .codex && $0.refusedRequest })
        XCTAssertTrue(diagnostics.allSatisfy { !$0.summary.contains("PRIVATE") })
        XCTAssertFalse(fixture.logged.contains("PRIVATE"))
    }

    func testTimeoutTerminatesUnresponsiveChildAndRejectsLaterRequests() async throws {
        let fixture = try FakeCodex(mode: "hang"); defer { fixture.remove() }
        let client = NativeCodexAppServerClient(); try await fixture.start(client)
        do { _ = try await client.request(.initialize, timeout: .milliseconds(50)); XCTFail() }
        catch { XCTAssertEqual(error as? NativeCodexTransportError, .timedOut) }
        await client.cancel()
        let stopped = await client.isStopped
        XCTAssertTrue(stopped)
        do { _ = try await client.request(.models()); XCTFail() }
        catch { XCTAssertEqual(error as? NativeCodexTransportError, .notStarted) }
    }
    func testDroppedIdleClientStopsAndReapsItsChild() async throws {
        let fixture = try FakeCodex(mode: "hang"); defer { fixture.remove() }
        var client: NativeCodexAppServerClient? = NativeCodexAppServerClient()
        try await fixture.start(client!)
        for _ in 0..<100 {
            if FileManager.default.fileExists(atPath: fixture.directory.appendingPathComponent("pid").path) { break }
            try await Task.sleep(for: .milliseconds(5))
        }
        let pid = try XCTUnwrap(Int32(String(contentsOf: fixture.directory.appendingPathComponent("pid"), encoding: .utf8)))
        weak var released = client
        client = nil
        for _ in 0..<400 {
            if released == nil && Darwin.kill(pid, 0) != 0 && errno == ESRCH { return }
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTFail("Dropped idle client left its child or owner alive")
    }
    func testImmediatePostInitializeNotificationIsAccepted() async throws {
        for _ in 0..<8 {
            let fixture = try FakeCodex(mode: "immediate"); defer { fixture.remove() }
            let client = NativeCodexAppServerClient(); try await fixture.start(client)
            _ = try await client.request(.initialize)
            _ = try await client.request(.models())
            let events = await client.receivedNotificationMethods
            XCTAssertEqual(events, ["account/updated"])
            await client.cancel()
        }
    }

    func testAggregateOutputLimitStopsFloodingChild() async throws {
        let fixture = try FakeCodex(mode: "flood"); defer { fixture.remove() }
        let client = NativeCodexAppServerClient(); try await fixture.start(client)
        _ = try await client.request(.initialize)
        do { _ = try await client.request(.models(), timeout: .seconds(30)); XCTFail() }
        catch { XCTAssertEqual(error as? NativeCodexTransportError, .outputLimit) }
        await client.cancel()
        let stopped = await client.isStopped; XCTAssertTrue(stopped)
    }
    func testInputBoundsAndNestedJSONLimits() throws {
        XCTAssertThrowsError(try NativeCodexProtocol.Request.startTurn(threadID: "t", prompt: String(repeating: "x", count: 65_537)).envelope(id: 1))
        let deep = "{\"id\":1,\"result\":" + String(repeating: "[", count: 66) + "0" + String(repeating: "]", count: 66) + "}"
        XCTAssertThrowsError(try NativeCodexProtocol.decode(Data(deep.utf8)))
        let invalidUTF8 = Data([123, 34, 255, 34, 58, 49, 125])
        XCTAssertThrowsError(try NativeCodexProtocol.decode(invalidUTF8))
    }

    func testTaskCancellationDrainsPendingContinuation() async throws {
        let fixture = try FakeCodex(mode: "hang"); defer { fixture.remove() }
        let client = NativeCodexAppServerClient(); try await fixture.start(client)
        let task = Task { try await client.request(.initialize) }
        try await Task.sleep(for: .milliseconds(30)); task.cancel()
        do { _ = try await task.value; XCTFail() }
        catch { XCTAssertEqual(error as? NativeCodexTransportError, .cancelled) }
        await client.cancel()
        let stopped = await client.isStopped
        XCTAssertTrue(stopped)
    }
}

private struct FakeCodex {
    let directory: URL
    let script: URL
    init(mode: String) throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("fusion-fake-codex-\(UUID())")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        script = directory.appendingPathComponent("fake.py")
        let source = #"""
import sys,json,time,signal,os
with open('pid','w') as f: f.write(str(os.getpid()))
mode=sys.argv[1]
def take():
 line=sys.stdin.readline()
 if not line: sys.exit(0)
 with open('wire.log','a') as f: f.write(line)
 return json.loads(line)
def send(v):
 data=json.dumps(v,separators=(',',':'))+'\n'
 sys.stdout.write(data);sys.stdout.flush()
r=take()
if mode=='hang':
 signal.signal(signal.SIGTERM,signal.SIG_IGN)
 time.sleep(30)
if mode=='foreign': send({'id':r['id']+1,'result':{}})
elif mode=='duplicate':
 sys.stdout.write(json.dumps({'id':r['id'],'result':{}})+'\n'+json.dumps({'id':r['id'],'result':{}})+'\n');sys.stdout.flush()
elif mode=='truncated': sys.stdout.write('{"id":');sys.stdout.flush();sys.exit(0)
else:
 if mode=='unknown-denial':
  send({'id':'unknown-approval','method':'/PRIVATE_APPROVAL','params':{'PRIVATE_KEY':'PRIVATE_VALUE'}});take()
  send({'id':901,'method':'/PRIVATE_EXECUTE','params':{'PRIVATE_KEY':'PRIVATE_VALUE'}});take()
 if mode=='denial':
  send({'id':'builtin-1','method':'item/fileChange/requestApproval','params':{}});take()
  send({'id':900,'method':'item/tool/call','params':{}});take()
 response={'id':r['id'],'result':{'userAgent':'fake','codexHome':'/tmp/fake','platformFamily':'unix','platformOs':'macos'}}
 if mode in ['startup','startupInvalid']:
  if mode=='startupInvalid': response['result']=[]
  status={'method':'remoteControl/status/changed','params':{'status':'disabled','serverName':'fixture','installationId':'fixture-id','environmentId':None},'emittedAtMs':1788656301077}
  sys.stdout.write(json.dumps(response)+'\n'+json.dumps(status)+'\n');sys.stdout.flush()
 else: send(response)
 take()
 if mode=='immediate': send({'method':'account/updated','params':{'authMode':None,'planType':None}})
 r=take()
 if mode=='flood':
  for _ in range(9): send({'method':'account/updated','params':{'padding':'x'*(2*1024*1024)}})
 else: send({'id':r['id'],'result':{'data':[]}})
time.sleep(30)
"""#
        try source.write(to: script, atomically: true, encoding: .utf8)
        try mode.write(to: directory.appendingPathComponent("mode"), atomically: true, encoding: .utf8)
    }
    func start(_ client: NativeCodexAppServerClient) async throws {
        let mode = try String(contentsOf: directory.appendingPathComponent("mode"), encoding: .utf8)
        try await client.start(executable: URL(fileURLWithPath: "/usr/bin/python3"), arguments: [script.path, mode],
                               directory: directory, version: NativeCodexProtocol.supportedVersion)
    }
    var logged: String { (try? String(contentsOf: directory.appendingPathComponent("wire.log"), encoding: .utf8)) ?? "" }
    func remove() { try? FileManager.default.removeItem(at: directory) }
}
