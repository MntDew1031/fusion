import Darwin
import Foundation
import XCTest
@testable import FusionMac

@MainActor
final class NativeCodexAccountTextCompositionTests: XCTestCase {
    func testManagedPreparedTransportSendsItsImageAndDoesNotWriteRevokedMemory() async throws {
        let fixture = try NativeCodexAccountTextCompositionFixture()
        let owner = NativeCodexAccountClient(launch: fixture.launch,
            transportFactory: { NativeCodexOwnedAccountTransport() })
        addTeardownBlock {
            _ = await owner.disconnect()
            fixture.remove()
        }
        try await owner.prepare()
        let provider = NativeLocalModelProvider(kind: .codex, providerId: "codex", modelId: "fixture-choice", baseUrl: "")
        let connection = UUID().uuidString
        let image = try XCTUnwrap(Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR4nGP4z8DwHwAFAAH/iZk9HQAAAABJRU5ErkJggg=="))
        let request = try NativeRuntimeGenerateRequest(prompt: "Describe this fixture.",
            provider: provider, attachments: [.init(name: "fixture.png", mediaType: "image/png", bytes: image)],
            subscriptionConnectionID: connection)
        let imageRun = try await owner.preparedTextEvents(model: "fixture-model", reasoningEffort: nil,
            transcript: NativeCodexChatRuntime.transcript(request), timeout: .seconds(5),
            admission: .init(input: NativeSubscriptionAttachmentAdmission.codexInput(request)), dispatchEvidence: nil)
        var events: [NativeCodexTextEvent] = []
        for try await event in imageRun.events { events.append(event) }
        XCTAssertEqual(events, [.accepted, .delta("composition reply"), .completed("composition reply")])
        let imageObserved = try await fixture.waitForFile("image-observed")
        XCTAssertEqual(imageObserved, "True")
        let imageSettlement = await imageRun.waitForSettlement()
        XCTAssertEqual(imageSettlement, .settled)

        let publication = try NativeComposerMemoryPublication()
        let note = try NativeRuntimeGenerateRequest(prompt: "Use this fixture.",
            provider: provider, attachments: [.init(name: "fixture.md", mediaType: "text/markdown", bytes: Data("synthetic note".utf8))],
            attachmentPublication: publication, subscriptionConnectionID: connection)
        let noteTranscript = try NativeCodexChatRuntime.transcript(note)
        publication.revoke()
        let noteRun = try await owner.preparedTextEvents(model: "fixture-model", reasoningEffort: nil,
            transcript: noteTranscript, timeout: .seconds(5),
            admission: .init(input: NativeSubscriptionAttachmentAdmission.codexInput(note)), dispatchEvidence: nil)
        do {
            for try await _ in noteRun.events { XCTFail("Revoked Memory unexpectedly reached the child") }
            XCTFail("Expected revoked Memory cancellation")
        } catch {
            XCTAssertEqual(error as? NativeCodexTransportError, .cancelled)
        }
        _ = await noteRun.waitForSettlement()
        let disconnected = await owner.disconnect()
        XCTAssertTrue(disconnected)
        XCTAssertFalse(fixture.launch.lease.isHeld)
        XCTAssertEqual(try fixture.records().filter { $0.method == "turn/start" }.count, 1)
    }

    func testProductionOwnedTransportReusesOriginalChildAndLeaseAcrossTurnsThenCancellationDrainsIt() async throws {
        let fixture = try NativeCodexAccountTextCompositionFixture()
        let transport = NativeCodexOwnedAccountTransport()
        let factory = NativeCodexAccountTextTransportFactory(transport: transport)
        let owner = NativeCodexAccountClient(
            launch: fixture.launch,
            transportFactory: { factory.make() }
        )
        addTeardownBlock {
            _ = await owner.disconnect()
            fixture.remove()
        }

        try await owner.prepare()
        XCTAssertEqual(factory.count, 1)
        XCTAssertTrue(fixture.launch.lease.isHeld)
        XCTAssertFalse(try fixture.canAcquireLeaseLock())
        let models = try await owner.models()
        XCTAssertEqual(models, [.init(id: "fixture-choice", displayName: "Fixture", model: "fixture-model")])

        for turn in 1...2 {
            var events = [NativeCodexTextEvent]()
            for try await event in try await owner.textEvents(
                model: "fixture-model",
                transcript: #"[{"role":"user","content":"turn-\#(turn)"}]"#,
                timeout: .seconds(5)
            ) {
                events.append(event)
            }
            XCTAssertEqual(events, [.accepted, .delta("composition reply"), .completed("composition reply")])
            XCTAssertEqual(factory.count, 1, "A normal turn replaced the production account transport")
            XCTAssertTrue(fixture.launch.lease.isHeld)
            XCTAssertFalse(try fixture.canAcquireLeaseLock())
        }

        let pid = try await fixture.waitForPID()
        let completedRecords = try fixture.records()
        XCTAssertEqual(Set(completedRecords.map(\.pid)), [pid])
        XCTAssertEqual(completedRecords.filter { $0.method == "thread/start" }.count, 2)
        XCTAssertEqual(completedRecords.filter { $0.method == "thread/unsubscribe" }.count, 2)
        XCTAssertTrue(fixture.isRunning(pid))

        let cancelledStream = try await owner.textEvents(
            model: "fixture-model",
            transcript: #"[{"role":"user","content":"cancel-third"}]"#,
            timeout: .seconds(5)
        )
        let probe = NativeCodexAccountTextCompositionProbe()
        let accepted = expectation(description: "third turn accepted")
        let consumer = Task {
            do {
                for try await event in cancelledStream {
                    probe.record(event)
                    if event == .accepted { accepted.fulfill() }
                }
            } catch {
                probe.record(error: error)
            }
        }
        await fulfillment(of: [accepted], timeout: 3)
        _ = try await fixture.waitForFile("third-turn-held")
        consumer.cancel()
        await consumer.value

        let stopped = await owner.disconnect()
        XCTAssertTrue(stopped)
        XCTAssertFalse(probe.events.contains { if case .completed = $0 { return true }; return false })
        XCTAssertEqual(factory.count, 1, "Cancellation replaced the exact production transport")
        try await fixture.waitForTermination()
        XCTAssertFalse(fixture.isRunning(pid))
        XCTAssertFalse(fixture.launch.lease.isHeld)
        XCTAssertTrue(try fixture.canAcquireLeaseLock())
        XCTAssertEqual(Set(try fixture.records().map(\.pid)), [pid])
    }
}

private final class NativeCodexAccountTextTransportFactory: @unchecked Sendable {
    private let lock = NSLock()
    private let transport: NativeCodexOwnedAccountTransport
    private var creations = 0

    init(transport: NativeCodexOwnedAccountTransport) { self.transport = transport }
    var count: Int { lock.withLock { creations } }
    func make() -> any NativeCodexAccountTransporting {
        lock.withLock { creations += 1 }
        return transport
    }
}

private final class NativeCodexAccountTextCompositionProbe: @unchecked Sendable {
    private let lock = NSLock()
    private var values = [NativeCodexTextEvent]()
    private var terminalError: Error?

    var events: [NativeCodexTextEvent] { lock.withLock { values } }
    func record(_ event: NativeCodexTextEvent) { lock.withLock { values.append(event) } }
    func record(error: Error) { lock.withLock { terminalError = error } }
}

private struct NativeCodexAccountTextCompositionRecord {
    let pid: pid_t
    let method: String
}

private final class NativeCodexAccountTextCompositionFixture: @unchecked Sendable {
    let directory: URL
    let launch: NativeCodexAccountLaunch
    private let leaseFile: URL

    init() throws {
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("fusion-codex-account-text-composition-" + UUID().uuidString)
        try FileManager.default.createDirectory(
            at: directory,
            withIntermediateDirectories: false,
            attributes: [.posixPermissions: 0o700]
        )
        let script = directory.appendingPathComponent("app_server.py")
        try Self.source.write(to: script, atomically: true, encoding: .utf8)
        leaseFile = directory.appendingPathComponent("state.lock")
        let descriptor = Darwin.open(leaseFile.path, O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
        guard descriptor >= 0, flock(descriptor, LOCK_EX | LOCK_NB) == 0 else {
            if descriptor >= 0 { Darwin.close(descriptor) }
            throw NativeCodexTransportError.launchFailed
        }
        let lease = NativeCodexStateLease(descriptor)
        let profile = "(version 1)\n(allow default)\n(deny network*)"
        launch = NativeCodexAccountLaunch(
            arguments: ["-p", profile, "/usr/bin/python3", script.path],
            directory: directory,
            environment: [
                "HOME": directory.path,
                "TMPDIR": directory.path,
                "PATH": "/usr/bin:/bin",
                "LANG": "en_US.UTF-8",
            ],
            lease: lease
        )
    }

    func waitForPID() async throws -> pid_t {
        let text = try await waitForFile("pid")
        guard let pid = pid_t(text.trimmingCharacters(in: .whitespacesAndNewlines)) else {
            throw NativeCodexTransportError.malformedFrame
        }
        return pid
    }

    func waitForTermination() async throws {
        _ = try await waitForFile("terminated")
    }

    func records() throws -> [NativeCodexAccountTextCompositionRecord] {
        let data = try String(contentsOf: directory.appendingPathComponent("requests"), encoding: .utf8)
        return try data.split(separator: "\n").map { line in
            let fields = line.split(separator: " ", maxSplits: 1).map(String.init)
            guard fields.count == 2, let pid = pid_t(fields[0]) else {
                throw NativeCodexTransportError.malformedFrame
            }
            return .init(pid: pid, method: fields[1])
        }
    }

    func canAcquireLeaseLock() throws -> Bool {
        let descriptor = Darwin.open(leaseFile.path, O_RDWR | O_CLOEXEC)
        guard descriptor >= 0 else { throw NativeCodexTransportError.launchFailed }
        defer { Darwin.close(descriptor) }
        if flock(descriptor, LOCK_EX | LOCK_NB) == 0 {
            _ = flock(descriptor, LOCK_UN)
            return true
        }
        if errno == EWOULDBLOCK { return false }
        throw NativeCodexTransportError.launchFailed
    }

    func isRunning(_ pid: pid_t) -> Bool {
        if Darwin.kill(pid, 0) == 0 { return true }
        return errno != ESRCH
    }

    func remove() { try? FileManager.default.removeItem(at: directory) }

    func waitForFile(_ name: String) async throws -> String {
        let file = directory.appendingPathComponent(name)
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while true {
            if let value = try? String(contentsOf: file, encoding: .utf8) { return value }
            guard ContinuousClock.now < deadline else { throw NativeCodexTransportError.timedOut }
            try await Task.sleep(for: .milliseconds(5))
        }
    }

    private static let source = #"""
import json,os,signal,sys

turn_count=0

def atomic(name,value):
 path=os.path.join(os.getcwd(),name)
 temporary=path+'.tmp'
 with open(temporary,'w') as receipt:
  receipt.write(str(value));receipt.flush();os.fsync(receipt.fileno())
 os.replace(temporary,path)

def emit(value):
 print(json.dumps(value,separators=(',',':')),flush=True)

def note(method,params):
 emit({'method':method,'params':params})

signal.pthread_sigmask(signal.SIG_UNBLOCK,{signal.SIGTERM})
def terminate(signum,frame):
 atomic('terminated',1)
 sys.exit(0)
signal.signal(signal.SIGTERM,terminate)
signal.alarm(30)
atomic('pid',os.getpid())

for line in sys.stdin:
 request=json.loads(line)
 method=request.get('method')
 with open('requests','a') as records:
  records.write(str(os.getpid())+' '+str(method)+'\n');records.flush();os.fsync(records.fileno())
 if method=='initialized':
  continue
 identifier=request.get('id')
 if method=='initialize':
  emit({'id':identifier,'result':{'codexHome':'/fixture','platformFamily':'unix','platformOs':'macos','userAgent':'fixture'}})
 elif method=='model/list':
  emit({'id':identifier,'result':{'data':[{'id':'fixture-choice','displayName':'Fixture','model':'fixture-model'}]}})
 elif method=='thread/start':
  turn_count+=1
  thread='thread-'+str(turn_count)
  turn='turn-'+str(turn_count)
  emit({'id':identifier,'result':{'thread':{'id':thread,'ephemeral':True},'model':'fixture-model','approvalPolicy':'never','runtimeWorkspaceRoots':[],'sandbox':{'type':'readOnly','networkAccess':False}}})
  note('thread/started',{'thread':{'id':thread}})
 elif method=='turn/start':
  inputs=request.get('params',{}).get('input',[])
  if len(inputs)>1:
   png='iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR4nGP4z8DwHwAFAAH/iZk9HQAAAABJRU5ErkJggg=='
   atomic('image-observed',inputs[1]=={'type':'image','url':'data:image/png;base64,'+png})
  params={'threadId':thread,'turnId':turn}
  emit({'id':identifier,'result':{'turn':{'id':turn,'status':'inProgress'}}})
  note('turn/started',dict(params,turn={'id':turn,'status':'inProgress'}))
  if turn_count>=3:
   atomic('third-turn-held',1)
   continue
  item={'type':'agentMessage','id':'message-'+str(turn_count),'text':'composition reply'}
  note('item/started',dict(params,item={'type':'agentMessage','id':item['id'],'text':''}))
  note('item/agentMessage/delta',dict(params,itemId=item['id'],delta='composition reply'))
  note('item/completed',dict(params,item=item))
  note('turn/completed',dict(params,turn={'id':turn,'status':'completed','items':[item]}))
 elif method=='thread/unsubscribe':
  emit({'id':identifier,'result':{'status':'unsubscribed'}})
"""#
}
