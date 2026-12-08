import Darwin
import Foundation
import XCTest
@testable import FusionMac

final class NativeCodexTextTaskOwnershipTests: XCTestCase {
    func testTextChildDispatchEvidenceMatchesActualRPCForLowHighAndDefault() async throws {
        let fixture = try NativeCodexOwnedTextFixture(mode: .success)
        let client = NativeCodexAppServerClient(allowTextOperations: true)
        addTeardownBlock {
            await client.cancel()
            defer { fixture.remove() }
            try await fixture.waitForChildLifetimeRelease()
        }
        try await fixture.start(client)
        _ = try await client.request(.initialize)
        for effort: String? in [nil, "low", "high"] {
            let request = try NativeRuntimeGenerateRequest(prompt: "PRIVATE_PROMPT",
                provider: .init(kind: .codex, providerId: "codex", modelId: "choice-a", baseUrl: ""),
                subscriptionConnectionID: UUID().uuidString, reasoningEffort: effort)
            let evidence = try XCTUnwrap(NativeSubscriptionDispatchRecord.capture(request))
            var events: [NativeCodexTextEvent] = []
            for try await event in try await client.textEvents(model: "model-a", reasoningEffort: effort,
                transcript: "[]", timeout: .seconds(5), dispatchEvidence: evidence) { events.append(event) }
            XCTAssertEqual(events, expectedText)
            XCTAssertEqual(evidence.snapshot.identity.selectedModel, .init("choice-a"))
            XCTAssertEqual(evidence.snapshot.serializedModel, .init("model-a"))
            XCTAssertEqual(evidence.snapshot.serializedEffort, .init(effort))
            XCTAssertEqual(evidence.snapshot.modelWrite, .completedLocally)
            XCTAssertEqual(evidence.snapshot.inputWrite, .completedLocally)
            XCTAssertFalse(evidence.snapshot.metadataInconsistent)
        }
    }
    private let ownedRoles: [NativeCodexTextTaskRole] = [
        .start,
        .turnDeadline,
        .unsubscribe,
        .controller,
        .writer(.threadStart),
        .writer(.turnStart),
        .writer(.unsubscribe),
        .rpcDeadline(.threadStart),
        .rpcDeadline(.turnStart),
        .rpcDeadline(.unsubscribe),
    ]

    func testEveryOwnedRoleHoldsCompletionAndAdmissionUntilItsRootReturns() async throws {
        for (index, role) in ownedRoles.enumerated() {
            let fixture = try NativeCodexOwnedTextFixture(mode: .success)
            let gate = NativeCodexOwnedTextRoleGate(target: role)
            let unsubscribeBodyReturned = NativeCodexOwnedTextRoleGate(target: .unsubscribe)
            unsubscribeBodyReturned.release()
            let roles = NativeCodexOwnedTextRoleProbe()
            let client = NativeCodexAppServerClient(
                allowTextOperations: true,
                textTaskDidReturnBody: { observed in
                    roles.record(observed)
                    // The hook runs after the unsubscribe body seals the success
                    // candidate. This open one-shot gate records that milestone
                    // without delaying the task being tested.
                    await unsubscribeBodyReturned.holdIfTarget(observed)
                    await gate.holdIfTarget(observed)
                }
            )
            addTeardownBlock {
                gate.release()
                try? fixture.releaseUnsubscribe()
                await client.cancel()
                defer { fixture.remove() }
                try await fixture.waitForChildLifetimeRelease()
            }

            try await fixture.start(client)
            _ = try await client.request(.initialize)
            let pid = try await fixture.waitForPID()
            let firstDone = expectation(description: "first text stream waited for \(role)")
            let first = NativeCodexOwnedTextStreamProbe()
            let producer = consume(
                try await client.textEvents(model: "model-a", transcript: "[]", timeout: .seconds(5)),
                into: first,
                completion: firstDone
            )

            await fulfillment(of: [gate.entered, unsubscribeBodyReturned.entered], timeout: 3)
            XCTAssertFalse(first.returned, "\(role) was dropped before its retained root returned")
            XCTAssertFalse(first.events.contains { if case .completed = $0 { return true }; return false },
                           "\(role) allowed completed output before its retained root returned")
            await assertBusy(client, role: role)

            gate.release()
            await fulfillment(of: [firstDone], timeout: 3)
            guard first.returned else { throw NativeCodexOwnedTextFixtureError.timedOut }
            await producer.value
            XCTAssertNil(first.error)
            XCTAssertEqual(first.events, expectedText)
            XCTAssertTrue(roles.values.contains(role))
            XCTAssertTrue(fixture.isChildRunning(pid), "\(role) completion stopped the persistent child")

            var second: [NativeCodexTextEvent] = []
            for try await event in try await client.textEvents(
                model: "model-a",
                transcript: "[{\"role\":\"user\",\"content\":\"second-\(index)\"}]",
                timeout: .seconds(5)
            ) {
                second.append(event)
            }
            XCTAssertEqual(second, expectedText)
            let secondPID = try await fixture.waitForPID()
            XCTAssertEqual(secondPID, pid)
            XCTAssertTrue(fixture.isChildRunning(pid))

            await client.cancel()
            let stopped = await client.isStopped
            XCTAssertTrue(stopped)
            try await fixture.waitForChildLifetimeRelease()
        }
    }

    func testHeldUnsubscribeResponseKeepsStreamAndAdmissionOpenUntilValidated() async throws {
        let fixture = try NativeCodexOwnedTextFixture(mode: .heldUnsubscribe)
        let client = NativeCodexAppServerClient(allowTextOperations: true)
        addTeardownBlock {
            try? fixture.releaseUnsubscribe()
            await client.cancel()
            defer { fixture.remove() }
            try await fixture.waitForChildLifetimeRelease()
        }
        try await fixture.start(client)
        _ = try await client.request(.initialize)
        let pid = try await fixture.waitForPID()
        let done = expectation(description: "held unsubscribe stream returned")
        let result = NativeCodexOwnedTextStreamProbe()
        let producer = consume(
            try await client.textEvents(model: "model-a", transcript: "[]", timeout: .seconds(5)),
            into: result,
            completion: done
        )

        let unsubscribeCount = try await fixture.waitForMarker("unsubscribe-received")
        XCTAssertEqual(unsubscribeCount, "1")
        XCTAssertFalse(result.returned)
        XCTAssertFalse(result.events.contains { if case .completed = $0 { return true }; return false },
                       "Completed output was published before unsubscribe validation")
        await assertBusy(client, role: .unsubscribe)

        try fixture.releaseUnsubscribe()
        await fulfillment(of: [done], timeout: 3)
        guard result.returned else { throw NativeCodexOwnedTextFixtureError.timedOut }
        await producer.value
        XCTAssertNil(result.error)
        XCTAssertEqual(result.events, expectedText)
        XCTAssertTrue(fixture.isChildRunning(pid))

        var successor: [NativeCodexTextEvent] = []
        for try await event in try await client.textEvents(
            model: "model-a", transcript: "[]", timeout: .seconds(5)
        ) {
            successor.append(event)
        }
        XCTAssertEqual(successor, expectedText)
        let successorPID = try await fixture.waitForPID()
        XCTAssertEqual(successorPID, pid)
    }

    func testMalformedUnsubscribeCannotPublishCompletedText() async throws {
        let fixture = try NativeCodexOwnedTextFixture(mode: .malformedUnsubscribe)
        let client = NativeCodexAppServerClient(allowTextOperations: true)
        addTeardownBlock {
            await client.cancel()
            defer { fixture.remove() }
            try await fixture.waitForChildLifetimeRelease()
        }
        try await fixture.start(client)
        _ = try await client.request(.initialize)
        var events: [NativeCodexTextEvent] = []

        do {
            for try await event in try await client.textEvents(
                model: "model-a", transcript: "[]", timeout: .seconds(5)
            ) {
                events.append(event)
            }
            XCTFail("Malformed unsubscribe was accepted")
        } catch {
            XCTAssertEqual(error as? NativeCodexTransportError, .malformedFrame)
        }

        XCTAssertFalse(events.contains { if case .completed = $0 { return true }; return false })
        let unsubscribeCount = try await fixture.waitForMarker("unsubscribe-received")
        XCTAssertEqual(unsubscribeCount, "1")
        await client.cancel()
        let stopped = await client.isStopped
        XCTAssertTrue(stopped)
        try await fixture.waitForChildLifetimeRelease()
    }

    func testCancelWaitsForHeldOriginalWriterRootBeforeReturning() async throws {
        try await assertCancellationWaitsForWriterRoot(mode: .success)
    }

    func testCancelWaitsForHeldOriginalWriterRootAfterSIGKILLEscalation() async throws {
        try await assertCancellationWaitsForWriterRoot(mode: .ignoreTerm)
    }

    private func assertCancellationWaitsForWriterRoot(mode: NativeCodexOwnedTextFixture.Mode) async throws {
        let fixture = try NativeCodexOwnedTextFixture(mode: mode)
        let gate = NativeCodexOwnedTextRoleGate(target: .writer(.turnStart))
        let client = NativeCodexAppServerClient(
            allowTextOperations: true,
            textTaskDidReturnBody: { await gate.holdIfTarget($0) }
        )
        addTeardownBlock {
            gate.release()
            await client.cancel()
            defer { fixture.remove() }
            try await fixture.waitForChildLifetimeRelease()
        }
        try await fixture.start(client)
        _ = try await client.request(.initialize)
        let streamDone = expectation(description: "cancelled stream returned")
        let stream = NativeCodexOwnedTextStreamProbe()
        let producer = consume(
            try await client.textEvents(model: "model-a", transcript: "[]", timeout: .seconds(5)),
            into: stream,
            completion: streamDone
        )
        await fulfillment(of: [gate.entered], timeout: 3)

        let cancelDone = expectation(description: "account cancellation joined writer root")
        let cancelReturned = NativeCodexOwnedTextFlag()
        let cancellation = Task {
            await client.cancel()
            cancelReturned.set()
            cancelDone.fulfill()
        }
        // Forced termination can preempt the signal handler's durable marker.
        try await fixture.waitForChildLifetimeRelease(timeout: .seconds(3))
        XCTAssertFalse(cancelReturned.value, "cancel returned before the held writer root")
        let stoppedWhileHeld = await client.isStopped
        XCTAssertFalse(stoppedWhileHeld, "child exit did not join the held writer root")

        gate.release()
        await fulfillment(of: [cancelDone, streamDone], timeout: 3)
        guard cancelReturned.value, stream.returned else {
            throw NativeCodexOwnedTextFixtureError.timedOut
        }
        await cancellation.value
        await producer.value
        XCTAssertEqual(stream.error, .cancelled)
        let stopped = await client.isStopped
        XCTAssertTrue(stopped)
        try await fixture.waitForChildLifetimeRelease()
    }

    func testForbiddenToolAfterValidatedUnsubscribeCannotPublishSuccess() async throws {
        let fixture = try NativeCodexOwnedTextFixture(mode: .toolAfterUnsubscribe)
        let gate = NativeCodexOwnedTextRoleGate(target: .unsubscribe)
        let client = NativeCodexAppServerClient(
            allowTextOperations: true,
            textTaskDidReturnBody: { await gate.holdIfTarget($0) }
        )
        addTeardownBlock {
            gate.release()
            try? fixture.emitForbiddenTool()
            await client.cancel()
            defer { fixture.remove() }
            try await fixture.waitForChildLifetimeRelease()
        }
        try await fixture.start(client)
        _ = try await client.request(.initialize)
        let done = expectation(description: "post-unsubscribe forbidden tool failed stream")
        let result = NativeCodexOwnedTextStreamProbe()
        let producer = consume(
            try await client.textEvents(model: "model-a", transcript: "[]", timeout: .seconds(5)),
            into: result,
            completion: done
        )

        await fulfillment(of: [gate.entered], timeout: 3)
        XCTAssertFalse(result.returned)
        try fixture.emitForbiddenTool()
        let toolReady = try await fixture.waitForMarker("tool-ready")
        XCTAssertEqual(toolReady, "1")
        await fulfillment(of: [done], timeout: 3)
        guard result.returned else { throw NativeCodexOwnedTextFixtureError.timedOut }
        await producer.value
        XCTAssertEqual(result.error, .capabilityNotAdmitted)
        XCTAssertFalse(result.events.contains { if case .completed = $0 { return true }; return false })
        let stoppedWhileHeld = await client.isStopped
        XCTAssertFalse(stoppedWhileHeld, "failed text roots were discarded before unsubscribe returned")

        gate.release()
        await client.cancel()
        let stopped = await client.isStopped
        XCTAssertTrue(stopped)
        try await fixture.waitForChildLifetimeRelease()
    }

    func testConsumerCancellationAfterControllerBodySealsSuppressesSuccessAndObserverStopsChild() async throws {
        let fixture = try NativeCodexOwnedTextFixture(mode: .success)
        let gate = NativeCodexOwnedTextRoleGate(target: .controller)
        let client = NativeCodexAppServerClient(
            allowTextOperations: true,
            textTaskDidReturnBody: { await gate.holdIfTarget($0) }
        )
        addTeardownBlock {
            gate.release()
            await client.cancel()
            defer { fixture.remove() }
            try await fixture.waitForChildLifetimeRelease()
        }
        try await fixture.start(client)
        _ = try await client.request(.initialize)
        let streamDone = expectation(description: "late-cancelled success candidate returned")
        let stream = NativeCodexOwnedTextStreamProbe()
        let producer = consume(
            try await client.textEvents(model: "model-a", transcript: "[]", timeout: .seconds(5)),
            into: stream,
            completion: streamDone
        )
        await fulfillment(of: [gate.entered], timeout: 3)
        XCTAssertFalse(stream.returned)

        producer.cancel()
        await fulfillment(of: [streamDone], timeout: 3)
        guard stream.returned else { throw NativeCodexOwnedTextFixtureError.timedOut }
        XCTAssertFalse(stream.events.contains { if case .completed = $0 { return true }; return false })

        // The controller business body has already ended. Releasing only its
        // retained root must let the external join observer notice the late
        // cancellation and terminate the child without an account-wide cancel.
        gate.release()
        try await fixture.waitForChildLifetimeRelease(timeout: .seconds(3))
        await producer.value
        XCTAssertFalse(stream.events.contains { if case .completed = $0 { return true }; return false })
        // The explicit call only joins cleanup already initiated by the retained
        // success-candidate observer above.
        await client.cancel()
        let stopped = await client.isStopped
        XCTAssertTrue(stopped)
        try await fixture.waitForChildLifetimeRelease()
    }

    private var expectedText: [NativeCodexTextEvent] {
        [.accepted, .delta("Hello 😀"), .completed("Hello 😀")]
    }

    private func consume(
        _ stream: AsyncThrowingStream<NativeCodexTextEvent, Error>,
        into probe: NativeCodexOwnedTextStreamProbe,
        completion: XCTestExpectation
    ) -> Task<Void, Never> {
        Task {
            do {
                for try await event in stream { probe.record(event) }
                probe.finish(error: nil)
            } catch {
                probe.finish(error: error as? NativeCodexTransportError)
            }
            completion.fulfill()
        }
    }

    private func assertBusy(
        _ client: NativeCodexAppServerClient,
        role: NativeCodexTextTaskRole
    ) async {
        do {
            _ = try await client.request(.models())
            XCTFail("\(role) did not retain RPC admission")
        } catch {
            XCTAssertEqual(error as? NativeCodexTransportError, .busy)
        }
        do {
            _ = try await client.textEvents(model: "model-a", transcript: "[]", timeout: .seconds(5))
            XCTFail("\(role) admitted a second text run")
        } catch {
            XCTAssertEqual(error as? NativeCodexTransportError, .busy)
        }
    }
}

private final class NativeCodexOwnedTextRoleGate: @unchecked Sendable {
    let entered: XCTestExpectation
    private let target: NativeCodexTextTaskRole
    private let lock = NSLock()
    private var open = false
    private var announced = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    init(target: NativeCodexTextTaskRole) {
        self.target = target
        entered = XCTestExpectation(description: "owned text role reached post-body gate: \(target)")
    }

    func holdIfTarget(_ role: NativeCodexTextTaskRole) async {
        guard role == target else { return }
        let shouldAnnounce = lock.withLock {
            if announced { return false }
            announced = true
            return true
        }
        if shouldAnnounce { entered.fulfill() }
        await withCheckedContinuation { continuation in
            let resumeNow = lock.withLock {
                if open { return true }
                waiters.append(continuation)
                return false
            }
            if resumeNow { continuation.resume() }
        }
    }

    func release() {
        let pending = lock.withLock {
            open = true
            defer { waiters.removeAll() }
            return waiters
        }
        pending.forEach { $0.resume() }
    }
}

private final class NativeCodexOwnedTextRoleProbe: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: [NativeCodexTextTaskRole] = []
    var values: [NativeCodexTextTaskRole] { lock.withLock { stored } }
    func record(_ role: NativeCodexTextTaskRole) { lock.withLock { stored.append(role) } }
}

private final class NativeCodexOwnedTextStreamProbe: @unchecked Sendable {
    private let lock = NSLock()
    private var storedEvents: [NativeCodexTextEvent] = []
    private var storedError: NativeCodexTransportError?
    private var didReturn = false
    var events: [NativeCodexTextEvent] { lock.withLock { storedEvents } }
    var error: NativeCodexTransportError? { lock.withLock { storedError } }
    var returned: Bool { lock.withLock { didReturn } }
    func record(_ event: NativeCodexTextEvent) {
        lock.withLock { storedEvents.append(event) }
    }
    func finish(error: NativeCodexTransportError?) {
        lock.withLock {
            storedError = error
            didReturn = true
        }
    }
}

private final class NativeCodexOwnedTextFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var stored = false
    var value: Bool { lock.withLock { stored } }
    func set() { lock.withLock { stored = true } }
}

private struct NativeCodexOwnedTextFixture: Sendable {
    enum Mode: String, Sendable {
        case success
        case ignoreTerm = "ignore-term"
        case heldUnsubscribe = "held-unsubscribe"
        case malformedUnsubscribe = "malformed-unsubscribe"
        case toolAfterUnsubscribe = "tool-after-unsubscribe"
    }

    let directory: URL
    let script: URL
    let mode: Mode

    init(mode: Mode) throws {
        self.mode = mode
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("fusion-codex-owned-text-\(UUID().uuidString)")
        script = directory.appendingPathComponent("child.py")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        try Self.source.write(to: script, atomically: true, encoding: .utf8)
    }

    func start(_ client: NativeCodexAppServerClient) async throws {
        try await client.start(
            executable: URL(fileURLWithPath: "/usr/bin/python3"),
            arguments: [script.path, mode.rawValue],
            directory: directory,
            version: NativeCodexProtocol.supportedVersion
        )
    }

    func waitForPID() async throws -> pid_t {
        let value = try await waitForMarker("pid")
        guard let pid = pid_t(value) else { throw NativeCodexOwnedTextFixtureError.invalidPID }
        return pid
    }

    func waitForMarker(_ name: String) async throws -> String {
        let url = directory.appendingPathComponent(name)
        let deadline = ContinuousClock.now.advanced(by: .seconds(3))
        while true {
            if let value = try? String(contentsOf: url, encoding: .utf8) { return value }
            guard ContinuousClock.now < deadline else { throw NativeCodexOwnedTextFixtureError.timedOut }
            try await Task.sleep(for: .milliseconds(5))
        }
    }

    func releaseUnsubscribe() throws {
        try Data("release".utf8).write(
            to: directory.appendingPathComponent("release-unsubscribe"),
            options: .atomic
        )
    }

    func emitForbiddenTool() throws {
        try Data("emit".utf8).write(
            to: directory.appendingPathComponent("emit-tool"),
            options: .atomic
        )
    }

    func isChildRunning(_ pid: pid_t) -> Bool {
        Darwin.kill(pid, 0) == 0
    }

    func childLifetimeReleased() throws -> Bool {
        let path = directory.appendingPathComponent("lifetime").path
        let descriptor = Darwin.open(path, O_RDWR)
        guard descriptor >= 0 else {
            if errno == ENOENT { return false }
            throw NativeCodexOwnedTextFixtureError.lifetimeObservationFailed(errno)
        }
        defer { Darwin.close(descriptor) }
        if flock(descriptor, LOCK_EX | LOCK_NB) == 0 {
            _ = flock(descriptor, LOCK_UN)
            return true
        }
        if errno == EWOULDBLOCK { return false }
        throw NativeCodexOwnedTextFixtureError.lifetimeObservationFailed(errno)
    }

    func waitForChildLifetimeRelease(timeout: Duration = .seconds(5)) async throws {
        guard FileManager.default.fileExists(atPath: directory.appendingPathComponent("pid").path) else { return }
        let deadline = ContinuousClock.now.advanced(by: timeout)
        while !(try childLifetimeReleased()) {
            guard ContinuousClock.now < deadline else {
                throw NativeCodexOwnedTextFixtureError.lifetimeReleaseTimedOut
            }
            try await Task.sleep(for: .milliseconds(5))
        }
    }

    func remove() { try? FileManager.default.removeItem(at: directory) }

    private static let source = #"""
import fcntl,json,os,signal,sys,time

mode=sys.argv[1]
count=0

def atomic(name,value):
 path=os.path.join(os.getcwd(),name)
 temporary=path+'.tmp'
 with open(temporary,'x') as receipt:
  receipt.write(str(value));receipt.flush();os.fsync(receipt.fileno())
 os.replace(temporary,path)

def emit(value):
 print(json.dumps(value,separators=(',',':')),flush=True)

def note(method,params):
 emit({'method':method,'params':params})

signal.pthread_sigmask(signal.SIG_UNBLOCK,{signal.SIGTERM})
def terminate(signum,frame):
 atomic('term',1)
 sys.exit(0)
signal.signal(signal.SIGTERM,signal.SIG_IGN if mode=='ignore-term' else terminate)
signal.alarm(30)
atomic('pid',os.getpid())
lifetime=open('lifetime','x+')
fcntl.flock(lifetime.fileno(),fcntl.LOCK_EX|fcntl.LOCK_NB)

for line in sys.stdin:
 request=json.loads(line)
 method=request.get('method')
 with open('methods','a') as methods:
  methods.write(str(method)+'\n');methods.flush();os.fsync(methods.fileno())
 if method=='initialized':
  continue
 identifier=request.get('id')
 if method=='initialize':
  emit({'id':identifier,'result':{'codexHome':'/fake','platformFamily':'unix','platformOs':'macos','userAgent':'fixture'}})
 elif method=='model/list':
  emit({'id':identifier,'result':{'data':[]}})
 elif method=='thread/start':
  count+=1
  thread='t'+str(count)
  turn='u'+str(count)
  emit({'id':identifier,'result':{'thread':{'id':thread,'ephemeral':True},'model':'model-a','approvalPolicy':'never','runtimeWorkspaceRoots':[],'sandbox':{'type':'readOnly','networkAccess':False}}})
  note('thread/started',{'thread':{'id':thread}})
 elif method=='turn/start':
  params={'threadId':thread,'turnId':turn}
  item={'type':'agentMessage','id':'m','text':'Hello 😀'}
  frames=[
   {'id':identifier,'result':{'turn':{'id':turn,'status':'inProgress'}}},
   {'method':'turn/started','params':dict(params,turn={'id':turn,'status':'inProgress'})},
   {'method':'item/started','params':dict(params,item={'type':'agentMessage','id':'m','text':''})},
   {'method':'item/agentMessage/delta','params':dict(params,itemId='m',delta='Hello 😀')},
   {'method':'item/completed','params':dict(params,item=item)},
   {'method':'turn/completed','params':dict(params,turn={'id':turn,'status':'completed','items':[item]})},
  ]
  sys.stdout.write('\n'.join(json.dumps(frame,separators=(',',':')) for frame in frames)+'\n')
  sys.stdout.flush()
 elif method=='thread/unsubscribe':
  atomic('unsubscribe-received',count)
  if mode=='held-unsubscribe' and count==1:
   while not os.path.exists('release-unsubscribe'):
    time.sleep(0.002)
  status='still-subscribed' if mode=='malformed-unsubscribe' else 'unsubscribed'
  emit({'id':identifier,'result':{'status':status}})
  if mode=='tool-after-unsubscribe':
   while not os.path.exists('emit-tool'):
    time.sleep(0.002)
   atomic('tool-ready',1)
   emit({'id':'tool-1','method':'item/commandExecution/requestApproval','params':{'threadId':thread,'turnId':turn}})
# Keep the lifetime lock after stdin EOF so this mode requires forced termination.
while mode=='ignore-term':
 time.sleep(0.1)
"""#
}

private enum NativeCodexOwnedTextFixtureError: Error {
    case timedOut
    case invalidPID
    case lifetimeObservationFailed(Int32)
    case lifetimeReleaseTimedOut
}
