import Darwin
import Foundation
import XCTest
@testable import FusionMac

final class NativeCodexConnectionTaskOwnershipTests: XCTestCase {
    func testGenericWriterDeadlineAndControllerRootsHoldConnectionCleanup() async throws {
        let roles: [NativeCodexConnectionTaskRole] = [.writer(2), .rpcDeadline(2), .controller]
        for role in roles {
            let fixture = try CodexConnectionFixture(mode: .stable)
            let gate = CodexConnectionRoleGate { $0 == role }
            let client = NativeCodexAppServerClient(connectionTaskDidReturnBody: { await gate.holdFirstMatch($0) })
            addTeardownBlock {
                await gate.release()
                await client.cancel()
                fixture.remove()
            }
            try await fixture.start(client)
            _ = try await client.request(.initialize)

            if role != .controller {
                let response = try await client.request(.models())
                XCTAssertEqual(String(decoding: response, as: UTF8.self), #"{"data":[]}"#)
                await fulfillment(of: [gate.entered], timeout: 2)
            }

            let returned = ConnectionBoolProbe()
            let cancellation = Task {
                await client.cancel()
                returned.mark()
            }
            if role == .controller { await fulfillment(of: [gate.entered], timeout: 2) }
            _ = try await fixture.waitForMarker("term")
            XCTAssertFalse(returned.value, "Cancel returned before retained connection role \(role)")
            let whileHeld = await client.cleanupState
            XCTAssertEqual(whileHeld, .pending)
            let readDisposition = await client.readDisposition
            XCTAssertEqual(readDisposition, .abandoned)
            let stoppedWhileHeld = await client.isStopped
            XCTAssertFalse(stoppedWhileHeld)

            await gate.release()
            await cancellation.value
            XCTAssertTrue(returned.value)
            try await waitUntil("released connection role did not settle cleanup") {
                await client.cleanupState == .settled
            }
            let settled = await client.cleanupState
            XCTAssertEqual(settled, .settled)
            let stopped = await client.isStopped
            XCTAssertTrue(stopped)
        }
    }

    func testInitializedWriteRootRetainsCleanupAfterChildReceivedNotification() async throws {
        let fixture = try CodexConnectionFixture(mode: .stable)
        let gate = CodexConnectionRoleGate { $0 == .initialized }
        let client = NativeCodexAppServerClient(connectionTaskDidReturnBody: { await gate.holdFirstMatch($0) })
        addTeardownBlock {
            await gate.release()
            await client.cancel()
            fixture.remove()
        }
        try await fixture.start(client)
        let initialization = Task { try await client.request(.initialize) }
        await fulfillment(of: [gate.entered], timeout: 2)
        let marker = try await fixture.waitForMarker("initialized")
        XCTAssertEqual(marker, "1")

        let returned = ConnectionBoolProbe()
        let cancellation = Task { await client.cancel(); returned.mark() }
        _ = try await fixture.waitForMarker("term")
        XCTAssertFalse(returned.value)
        let heldState = await client.cleanupState
        XCTAssertEqual(heldState, .pending)
        let readDisposition = await client.readDisposition
        XCTAssertEqual(readDisposition, .abandoned)
        XCTAssertFalse(fixture.methods.contains("model/list"))

        await gate.release()
        _ = await initialization.result
        await cancellation.value
        try await waitUntil("initialized root cleanup did not settle") {
            await client.cleanupState == .settled
        }
        let settledState = await client.cleanupState
        XCTAssertEqual(settledState, .settled)
    }

    func testDenialWriteRootIsJoinedAfterExactResponseReachedChild() async throws {
        let fixture = try CodexConnectionFixture(mode: .denial)
        let gate = CodexConnectionRoleGate { $0 == .denial(1) }
        let client = NativeCodexAppServerClient(connectionTaskDidReturnBody: { await gate.holdFirstMatch($0) })
        addTeardownBlock {
            await gate.release()
            await client.cancel()
            fixture.remove()
        }
        try await fixture.start(client)
        _ = try await client.request(.initialize)
        await fulfillment(of: [gate.entered], timeout: 2)
        let denial = try await fixture.waitForMarker("denial-received")
        XCTAssertEqual(denial, "900")

        let returned = ConnectionBoolProbe()
        let cancellation = Task { await client.cancel(); returned.mark() }
        _ = try await fixture.waitForMarker("term")
        XCTAssertFalse(returned.value)
        let heldState = await client.cleanupState
        XCTAssertEqual(heldState, .pending)
        let readDisposition = await client.readDisposition
        XCTAssertEqual(readDisposition, .abandoned)

        await gate.release()
        await cancellation.value
        try await waitUntil("denial root cleanup did not settle") {
            await client.cleanupState == .settled
        }
        let settledState = await client.cleanupState
        XCTAssertEqual(settledState, .settled)
    }

    func testNaturalEOFFinalAccountNotificationPrecedesReaderRetirement() async throws {
        let fixture = try CodexConnectionFixture(mode: .naturalEOF)
        let gate = CodexConnectionRoleGate { $0 == .reader }
        let client = NativeCodexAppServerClient(
            allowAccountOperations: true,
            connectionTaskDidReturnBody: { await gate.holdFirstMatch($0) }
        )
        addTeardownBlock {
            await gate.release()
            await client.cancel()
            fixture.remove()
        }
        let stream = await client.accountEvents()
        let observed = Task {
            var iterator = stream.makeAsyncIterator()
            return await iterator.next()
        }
        try await fixture.start(client)
        let initialization = Task { try await client.request(.initialize) }
        let marker = try await fixture.waitForMarker("final-output")
        XCTAssertEqual(marker, "account/updated")
        let event = await observed.value
        XCTAssertEqual(event, .accountChanged)
        await fulfillment(of: [gate.entered], timeout: 2)
        _ = await initialization.result

        let returned = ConnectionBoolProbe()
        let cancellation = Task { await client.cancel(); returned.mark() }
        XCTAssertFalse(returned.value)
        let heldState = await client.cleanupState
        XCTAssertEqual(heldState, .pending)
        let readDisposition = await client.readDisposition
        XCTAssertEqual(readDisposition, .validatedEOF)
        XCTAssertFalse(fixture.hasMarker("term"), "Natural EOF was relabelled as a signalled shutdown")

        await gate.release()
        await cancellation.value
        try await waitUntil("natural EOF reader cleanup did not settle") {
            await client.cleanupState == .settled
        }
        let settledState = await client.cleanupState
        XCTAssertEqual(settledState, .settled)
        XCTAssertFalse(fixture.hasMarker("term"))
    }

    func testPendingWaitObservationSettlesThroughSameOwnerAfterGateOpens() async throws {
        let fixture = try CodexConnectionFixture(mode: .naturalEOF)
        let wait = CodexConnectionWaitGate()
        let client = NativeCodexAppServerClient(allowAccountOperations: true)
        addTeardownBlock {
            wait.allow()
            await client.cancel()
            fixture.remove()
        }
        let stream = await client.accountEvents()
        let observed = Task {
            var iterator = stream.makeAsyncIterator()
            return await iterator.next()
        }
        try await fixture.start(client, waitForChild: { pid, status, options in
            wait.observe(pid: pid, status: status, options: options)
        })
        let initialization = Task { try await client.request(.initialize) }
        _ = try await fixture.waitForMarker("final-output")
        let observedEvent = await observed.value
        XCTAssertEqual(observedEvent, .accountChanged)
        _ = await initialization.result
        // Notification delivery precedes the reader's next EOF observation.
        // Keep waitpid held, but establish natural EOF before requesting Stop.
        try await waitUntil("reader did not validate natural EOF before cancellation") {
            await client.readDisposition == .validatedEOF
        }
        await client.cancel()

        let pendingState = await client.cleanupState
        let stoppedBeforeRelease = await client.isStopped
        let disposition = await client.readDisposition
        XCTAssertEqual(pendingState, .pending)
        XCTAssertFalse(stoppedBeforeRelease)
        XCTAssertEqual(disposition, .validatedEOF)
        let callsBeforeRelease = wait.calls
        XCTAssertGreaterThan(callsBeforeRelease, 0)

        wait.allow()
        try await waitUntil("retained cleanup owner did not observe the released child") {
            await client.cleanupState == .settled
        }
        await client.cancel()
        let settledState = await client.cleanupState
        let stopped = await client.isStopped
        XCTAssertEqual(settledState, .settled)
        XCTAssertTrue(stopped)
        XCTAssertGreaterThan(wait.calls, callsBeforeRelease)
    }

    func testUncertainSpawnDescriptorCloseIsStickyAndNeverRetried() async throws {
        let fixture = try CodexConnectionFixture(mode: .stable)
        let closes = CodexDescriptorCloseProbe()
        let wait = CodexConnectionWaitGate()
        let client = NativeCodexAppServerClient()
        addTeardownBlock {
            wait.allow()
            await client.cancel()
            fixture.remove()
        }
        try await fixture.start(
            client,
            waitForChild: { pid, status, options in wait.observe(pid: pid, status: status, options: options) },
            closeSpawnDescriptor: { closes.close($0) }
        )
        XCTAssertEqual(closes.uniqueCount, 2)
        XCTAssertEqual(closes.repeatCount, 0)

        await client.cancel()
        try await waitUntil("uncertain spawn descriptor was not classified") {
            await client.cleanupState == .ownershipUnknown
        }
        let initialState = await client.cleanupState
        let initialStopped = await client.isStopped
        XCTAssertEqual(initialState, .ownershipUnknown)
        XCTAssertFalse(initialStopped)
        let calls = closes.callCount
        let disposition = await client.readDisposition
        XCTAssertEqual(disposition, .abandoned)
        let waitCallsBeforeRelease = wait.calls

        wait.allow()
        try await waitUntil("independent process owner did not reap the quarantined-descriptor child") {
            wait.reaped
        }
        XCTAssertTrue(wait.reaped, "Cleanup-state reads must not be required to drive waitpid")
        let repeatedState = await client.cleanupState
        XCTAssertEqual(repeatedState, .ownershipUnknown)
        XCTAssertEqual(closes.callCount, calls)
        XCTAssertEqual(closes.repeatCount, 0)
        XCTAssertGreaterThan(wait.calls, waitCallsBeforeRelease)
    }

    func testTextJoinRootDoesNotBlockBusinessSuccessButRetainsConnectionCleanup() async throws {
        let fixture = try CodexConnectionFixture(mode: .text)
        let gate = CodexConnectionRoleGate {
            if case .textJoin = $0 { return true }
            return false
        }
        let client = NativeCodexAppServerClient(
            allowTextOperations: true,
            connectionTaskDidReturnBody: { await gate.holdFirstMatch($0) }
        )
        addTeardownBlock {
            await gate.release()
            await client.cancel()
            fixture.remove()
        }
        try await fixture.start(client)
        _ = try await client.request(.initialize)

        var first = [NativeCodexTextEvent]()
        for try await event in try await client.textEvents(model: "model-a", transcript: "[]", timeout: .seconds(5)) {
            first.append(event)
        }
        XCTAssertEqual(first, expectedText)
        await fulfillment(of: [gate.entered], timeout: 2)

        var successor = [NativeCodexTextEvent]()
        for try await event in try await client.textEvents(model: "model-a", transcript: "[]", timeout: .seconds(5)) {
            successor.append(event)
        }
        XCTAssertEqual(successor, expectedText)

        let returned = ConnectionBoolProbe()
        let cancellation = Task { await client.cancel(); returned.mark() }
        _ = try await fixture.waitForMarker("term")
        XCTAssertFalse(returned.value)
        let heldState = await client.cleanupState
        XCTAssertEqual(heldState, .pending)
        let readDisposition = await client.readDisposition
        XCTAssertEqual(readDisposition, .abandoned)

        await gate.release()
        await cancellation.value
        try await waitUntil("text join cleanup did not settle") {
            await client.cleanupState == .settled
        }
        let settledState = await client.cleanupState
        XCTAssertEqual(settledState, .settled)
    }

    private var expectedText: [NativeCodexTextEvent] {
        [.accepted, .delta("Hello connection"), .completed("Hello connection")]
    }

    private func waitUntil(_ message: String, _ predicate: () async -> Bool) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(4))
        while !(await predicate()) {
            guard ContinuousClock.now < deadline else {
                XCTFail(message)
                throw NativeCodexTransportError.timedOut
            }
            try await Task.sleep(for: .milliseconds(5))
        }
    }
}

private actor CodexConnectionGate {
    private var open = false
    private var waiters = [CheckedContinuation<Void, Never>]()
    func wait() async {
        if !open { await withCheckedContinuation { waiters.append($0) } }
    }
    func release() {
        open = true
        waiters.forEach { $0.resume() }
        waiters.removeAll()
    }
}

private final class CodexConnectionRoleGate: @unchecked Sendable {
    let entered = XCTestExpectation(description: "connection role reached post-body gate")
    private let matches: @Sendable (NativeCodexConnectionTaskRole) -> Bool
    private let gate = CodexConnectionGate()
    private let lock = NSLock()
    private var captured: NativeCodexConnectionTaskRole?
    init(matches: @escaping @Sendable (NativeCodexConnectionTaskRole) -> Bool) { self.matches = matches }
    func holdFirstMatch(_ role: NativeCodexConnectionTaskRole) async {
        guard matches(role) else { return }
        let first = lock.withLock {
            guard captured == nil else { return false }
            captured = role
            return true
        }
        guard first else { return }
        entered.fulfill()
        await gate.wait()
    }
    func release() async { await gate.release() }
}

private final class ConnectionBoolProbe: @unchecked Sendable {
    private let lock = NSLock()
    private var returned = false
    var value: Bool { lock.withLock { returned } }
    func mark() { lock.withLock { returned = true } }
}

private final class CodexConnectionWaitGate: @unchecked Sendable {
    private let lock = NSLock()
    private var allowed = false
    private var callCount = 0
    private var didReap = false
    var calls: Int { lock.withLock { callCount } }
    var reaped: Bool { lock.withLock { didReap } }
    func allow() { lock.withLock { allowed = true } }
    func observe(pid: pid_t, status: UnsafeMutablePointer<Int32>, options: Int32) -> pid_t {
        let mayWait = lock.withLock {
            callCount += 1
            return allowed
        }
        guard mayWait else { return 0 }
        let result = Darwin.waitpid(pid, status, options)
        if result == pid { lock.withLock { didReap = true } }
        return result
    }
}

private final class CodexDescriptorCloseProbe: @unchecked Sendable {
    private let lock = NSLock()
    private var descriptors = Set<Int32>()
    private var calls = 0
    private var repeats = 0
    var uniqueCount: Int { lock.withLock { descriptors.count } }
    var callCount: Int { lock.withLock { calls } }
    var repeatCount: Int { lock.withLock { repeats } }
    func close(_ descriptor: Int32) -> Int32 {
        let ordinal = lock.withLock { () -> Int in
            calls += 1
            if !descriptors.insert(descriptor).inserted { repeats += 1 }
            return calls
        }
        let result = Darwin.close(descriptor)
        if ordinal == 1 {
            errno = EINTR
            return -1
        }
        return result
    }
}

private struct CodexConnectionFixture {
    enum Mode: String { case stable, denial, naturalEOF = "natural-eof", text }
    let directory: URL
    let script: URL
    let mode: Mode

    init(mode: Mode) throws {
        self.mode = mode
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("fusion-codex-connection-\(UUID())", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        script = directory.appendingPathComponent("fixture.py")
        try Self.source.write(to: script, atomically: true, encoding: .utf8)
    }

    func start(_ client: NativeCodexAppServerClient,
               waitForChild: @escaping NativeCodexChildProcess.WaitForChild = { Darwin.waitpid($0, $1, $2) },
               closeSpawnDescriptor: @escaping @Sendable (Int32) -> Int32 = { Darwin.close($0) }) async throws {
        try await client.start(
            executable: URL(fileURLWithPath: "/usr/bin/python3"),
            arguments: [script.path, mode.rawValue],
            directory: directory,
            version: NativeCodexProtocol.supportedVersion,
            waitForChild: waitForChild,
            closeSpawnDescriptor: closeSpawnDescriptor
        )
    }

    var methods: String {
        (try? String(contentsOf: directory.appendingPathComponent("methods"), encoding: .utf8)) ?? ""
    }
    func hasMarker(_ name: String) -> Bool {
        FileManager.default.fileExists(atPath: directory.appendingPathComponent(name).path)
    }
    func waitForMarker(_ name: String) async throws -> String {
        let url = directory.appendingPathComponent(name)
        let deadline = ContinuousClock.now.advanced(by: .seconds(4))
        while ContinuousClock.now < deadline {
            if let value = try? String(contentsOf: url, encoding: .utf8), !value.isEmpty { return value }
            try await Task.sleep(for: .milliseconds(5))
        }
        throw NativeCodexTransportError.timedOut
    }
    func remove() { try? FileManager.default.removeItem(at: directory) }

    private static let source = #"""
import json,os,signal,sys

mode=sys.argv[1]
count=0

def atomic(name,value):
 path=os.path.join(os.getcwd(),name);temporary=path+'.tmp'
 with open(temporary,'x') as receipt:
  receipt.write(str(value));receipt.flush();os.fsync(receipt.fileno())
 os.replace(temporary,path)

def emit(value):
 sys.stdout.write(json.dumps(value,separators=(',',':'))+'\n');sys.stdout.flush()

def note(method,params):emit({'method':method,'params':params})

signal.pthread_sigmask(signal.SIG_UNBLOCK,{signal.SIGTERM})
def terminate(signum,frame):
 if not os.path.exists('term'):atomic('term',1)
 sys.exit(0)
signal.signal(signal.SIGTERM,terminate)
signal.alarm(30)
atomic('pid',os.getpid())

for line in sys.stdin:
 request=json.loads(line);method=request.get('method')
 with open('methods','a') as methods:
  methods.write(str(method)+'\n');methods.flush();os.fsync(methods.fileno())
 if method=='initialized':
  atomic('initialized',1)
  if mode=='denial':
   emit({'id':900,'method':'item/tool/call','params':{}})
  elif mode=='natural-eof':
   atomic('final-output','account/updated')
   emit({'method':'account/updated','params':{'authMode':None,'planType':None}})
   os._exit(0)
  continue
 identifier=request.get('id')
 if method=='initialize':
  emit({'id':identifier,'result':{'codexHome':'/fake','platformFamily':'unix','platformOs':'macos','userAgent':'fixture'}})
 elif method=='model/list':emit({'id':identifier,'result':{'data':[]}})
 elif method=='thread/start':
  count+=1;thread='t'+str(count);turn='u'+str(count)
  emit({'id':identifier,'result':{'thread':{'id':thread,'ephemeral':True},'model':'model-a','approvalPolicy':'never','runtimeWorkspaceRoots':[],'sandbox':{'type':'readOnly','networkAccess':False}}})
  note('thread/started',{'thread':{'id':thread}})
 elif method=='turn/start':
  params={'threadId':thread,'turnId':turn};item={'type':'agentMessage','id':'m','text':'Hello connection'}
  frames=[
   {'id':identifier,'result':{'turn':{'id':turn,'status':'inProgress'}}},
   {'method':'turn/started','params':dict(params,turn={'id':turn,'status':'inProgress'})},
   {'method':'item/started','params':dict(params,item={'type':'agentMessage','id':'m','text':''})},
   {'method':'item/agentMessage/delta','params':dict(params,itemId='m',delta='Hello connection')},
   {'method':'item/completed','params':dict(params,item=item)},
   {'method':'turn/completed','params':dict(params,turn={'id':turn,'status':'completed','items':[item]})}]
  sys.stdout.write('\n'.join(json.dumps(frame,separators=(',',':')) for frame in frames)+'\n');sys.stdout.flush()
 elif method=='thread/unsubscribe':emit({'id':identifier,'result':{'status':'unsubscribed'}})
 elif identifier==900:
  atomic('denial-received',identifier)
"""#
}
