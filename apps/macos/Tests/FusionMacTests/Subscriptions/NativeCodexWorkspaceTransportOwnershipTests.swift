import Darwin
import Foundation
import XCTest
@testable import FusionMac

final class NativeCodexWorkspaceTransportOwnershipTests: XCTestCase {
    func testHeldRequestWriterRetainsCancellationCleanupAfterResponse() async throws {
        let fixture = try WorkspaceOwnershipFixture(mode: .request)
        let process = try fixture.process()
        let gate = WorkspaceTransportRoleGate(target: .requestWriter(1))
        let transport = NativeCodexWorkspaceTransport(
            process: process, limits: try limits(), receive: { _ in }, ended: { _ in },
            taskDidReturnBody: { await gate.holdIfTarget($0) }
        )
        addTeardownBlock {
            await gate.release()
            _ = await transport.cancelAndDrain()
            fixture.remove()
        }
        await transport.startReading()

        let response = try await transport.request(method: "fixture/request", params: [:])
        XCTAssertEqual(String(decoding: response, as: UTF8.self), #"{"ok":true}"#)
        await fulfillment(of: [gate.entered], timeout: 2)
        let requestMarker = try await fixture.waitForMarker("request")
        XCTAssertEqual(requestMarker, "fixture/request")

        let returned = WorkspaceBoolProbe()
        let cancellation = Task { let value = await transport.cancelAndDrain(); returned.record(value); return value }
        let termMarker = try await fixture.waitForMarker("term")
        XCTAssertEqual(termMarker, "1")
        XCTAssertFalse(returned.didReturn)
        let held = await transport.cleanupState
        XCTAssertEqual(held, .pending)

        await gate.release()
        try await waitUntil("request writer cancellation did not return") { returned.didReturn }
        let cancellationSettled = await cancellation.value
        XCTAssertTrue(cancellationSettled)
        try await waitUntil("request writer cleanup did not settle") { await transport.cleanupState == .settled }
        XCTAssertEqual(process.physicalCleanupState, .settled)
    }

    func testHeldInitializedWriterRetainsCleanupAfterChildReceivesFrame() async throws {
        let fixture = try WorkspaceOwnershipFixture(mode: .initialized)
        let process = try fixture.process()
        let gate = WorkspaceTransportRoleGate(target: .writer(1))
        let transport = NativeCodexWorkspaceTransport(
            process: process, limits: try limits(), receive: { _ in }, ended: { _ in },
            taskDidReturnBody: { await gate.holdIfTarget($0) }
        )
        addTeardownBlock {
            await gate.release()
            _ = await transport.cancelAndDrain()
            fixture.remove()
        }
        await transport.startReading()
        let notifying = Task { try await transport.notifyInitialized() }
        await fulfillment(of: [gate.entered], timeout: 2)
        let initializedMarker = try await fixture.waitForMarker("initialized")
        XCTAssertEqual(initializedMarker, "1")

        let returned = WorkspaceBoolProbe()
        let cancellation = Task { let value = await transport.cancelAndDrain(); returned.record(value); return value }
        let termMarker = try await fixture.waitForMarker("term")
        XCTAssertEqual(termMarker, "1")
        XCTAssertFalse(returned.didReturn)
        let held = await transport.cleanupState
        XCTAssertEqual(held, .pending)

        await gate.release()
        _ = await notifying.result
        try await waitUntil("initialized writer cancellation did not return") { returned.didReturn }
        let cancellationSettled = await cancellation.value
        XCTAssertTrue(cancellationSettled)
        try await waitUntil("initialized writer cleanup did not settle") { await transport.cleanupState == .settled }
    }

    func testNaturalFinishSharesOneCloseAndWaitsForCloseInputAndReaderRoots() async throws {
        for role in [NativeCodexWorkspaceTransportTaskRole.closeInput, .reader] {
            let fixture = try WorkspaceOwnershipFixture(mode: .natural)
            let process = try fixture.process()
            let gate = WorkspaceTransportRoleGate(target: role)
            let bytes = WorkspaceBytesProbe()
            let transport = NativeCodexWorkspaceTransport(
                process: process, limits: try limits(frame: 128 * 1024, wire: 256 * 1024),
                receive: { bytes.recordFrame($0) }, ended: { error in bytes.recordEnd(error) },
                capture: { bytes.recordBytes($0) }, taskDidReturnBody: { await gate.holdIfTarget($0) }
            )
            addTeardownBlock {
                await gate.release()
                _ = await transport.cancelAndDrain()
                fixture.remove()
            }
            await transport.startReading()
            let firstProbe = WorkspaceBoolProbe(), secondProbe = WorkspaceBoolProbe()
            let first = Task {
                defer { firstProbe.record(true) }
                return try await transport.finishNaturally()
            }
            let second = Task {
                defer { secondProbe.record(true) }
                return try await transport.finishNaturally()
            }

            await fulfillment(of: [gate.entered], timeout: 3)
            let finalMarker = try await fixture.waitForMarker("final-output")
            XCTAssertEqual(finalMarker, "65536")
            try await waitUntil("reader did not capture the complete final frame") { bytes.frames.count == 1 }
            XCTAssertEqual(bytes.frames.first, fixture.expectedFinalFrame)
            XCTAssertEqual(bytes.raw, fixture.expectedFinalWire)
            try await waitUntil("natural child did not exit") { process.exitObservation == .exited(0) }
            XCTAssertFalse(firstProbe.didReturn)
            XCTAssertFalse(secondProbe.didReturn)
            let held = await transport.cleanupState
            XCTAssertEqual(held, .pending)
            XCTAssertFalse(fixture.hasMarker("term"))

            await gate.release()
            try await waitUntil("shared natural finish callers did not return") {
                firstProbe.didReturn && secondProbe.didReturn
            }
            let firstMetrics = try await first.value
            let secondMetrics = try await second.value
            XCTAssertEqual(firstMetrics.incomingBytes, fixture.expectedFinalWire.count)
            XCTAssertEqual(secondMetrics.incomingBytes, firstMetrics.incomingBytes)
            XCTAssertEqual(firstMetrics.frames, 1)
            XCTAssertEqual(bytes.endCount, 1)
            XCTAssertNil(bytes.endError)
            try await waitUntil("natural cleanup did not settle") { await transport.cleanupState == .settled }
            XCTAssertEqual(process.physicalCleanupState, .settled)
            XCTAssertFalse(fixture.hasMarker("term"))
        }
    }

    func testPrestartCallsAreInertAndCancelBeforeReadingRejectsEveryLateWrite() async throws {
        let usableFixture = try WorkspaceOwnershipFixture(mode: .request)
        let usableProcess = try usableFixture.process()
        let usable = NativeCodexWorkspaceTransport(
            process: usableProcess, limits: try limits(), receive: { _ in }, ended: { _ in }
        )
        addTeardownBlock {
            _ = await usable.cancelAndDrain()
            usableFixture.remove()
        }
        do { _ = try await usable.request(method: "prestart", params: [:]); XCTFail("Pre-start request admitted") }
        catch { XCTAssertEqual(error as? NativeCodexTransportError, .notStarted) }
        do { try await usable.notifyInitialized(); XCTFail("Pre-start notification admitted") }
        catch { XCTAssertEqual(error as? NativeCodexTransportError, .notStarted) }
        do { _ = try await usable.finishNaturally(); XCTFail("Pre-start finish admitted") }
        catch { XCTAssertEqual(error as? NativeCodexTransportError, .notStarted) }

        await usable.startReading()
        let response = try await usable.request(method: "fixture/request", params: [:])
        XCTAssertEqual(String(decoding: response, as: UTF8.self), #"{"ok":true}"#)
        let requestMarker = try await usableFixture.waitForMarker("request")
        XCTAssertEqual(requestMarker, "fixture/request")
        let usableDrained = await usable.cancelAndDrain()
        XCTAssertTrue(usableDrained)

        let fixture = try WorkspaceOwnershipFixture(mode: .idle)
        let process = try fixture.process()
        let ended = WorkspaceBytesProbe()
        let transport = NativeCodexWorkspaceTransport(
            process: process, limits: try limits(), receive: { _ in }, ended: { ended.recordEnd($0) }
        )
        addTeardownBlock {
            _ = await transport.cancelAndDrain()
            fixture.remove()
        }
        transport.cancelAdmission()
        await transport.startReading()
        let drained = await transport.cancelAndDrain()
        XCTAssertTrue(drained)

        do { _ = try await transport.request(method: "late", params: [:]); XCTFail("Late request admitted") }
        catch { XCTAssertEqual(error as? NativeCodexTransportError, .cancelled) }
        do { try await transport.notifyInitialized(); XCTFail("Late notification admitted") }
        catch { XCTAssertEqual(error as? NativeCodexTransportError, .cancelled) }
        let reply = try WorkspaceReply()
        do { try await transport.publish(reply.reply, admission: reply.admission); XCTFail("Late publication admitted") }
        catch { XCTAssertEqual(error as? NativeCodexTransportError, .cancelled) }
        XCTAssertFalse(reply.admission.wasUsed)

        XCTAssertEqual(ended.endCount, 1)
        XCTAssertEqual(ended.endError as? NativeCodexTransportError, .cancelled)
        let state = await transport.cleanupState
        XCTAssertEqual(state, .settled)
        XCTAssertEqual(process.physicalCleanupState, .settled)
    }

    func testCancellationDuringFirstCallbackDropsSecondFrameFromSameReadBatch() async throws {
        let fixture = try WorkspaceOwnershipFixture(mode: .batched)
        let process = try fixture.process()
        let probe = WorkspaceBatchReceiveProbe(first: fixture.firstBatchFrame)
        let capture = WorkspaceBytesProbe()
        let transport = NativeCodexWorkspaceTransport(
            process: process, limits: try limits(), receive: { try await probe.receive($0) },
            ended: { capture.recordEnd($0) }, capture: { capture.recordBytes($0) }
        )
        addTeardownBlock {
            await probe.release()
            _ = await transport.cancelAndDrain()
            fixture.remove()
        }
        await transport.startReading()
        await fulfillment(of: [probe.firstEntered], timeout: 2)
        let batchMarker = try await fixture.waitForMarker("batch-written")
        XCTAssertEqual(batchMarker, "2")
        XCTAssertEqual(capture.raw, fixture.expectedBatchWire)
        XCTAssertEqual(probe.frames, [fixture.firstBatchFrame])

        transport.cancelAdmission()
        let returned = WorkspaceBoolProbe()
        let cancellation = Task {
            let value = await transport.cancelAndDrain()
            returned.record(value)
            return value
        }
        let termMarker = try await fixture.waitForMarker("term")
        XCTAssertEqual(termMarker, "1")
        XCTAssertFalse(returned.didReturn)
        let held = await transport.cleanupState
        XCTAssertEqual(held, .pending)

        await probe.release()
        try await waitUntil("batched-frame cancellation did not return") { returned.didReturn }
        let settled = await cancellation.value
        XCTAssertTrue(settled)
        XCTAssertEqual(probe.frames, [fixture.firstBatchFrame])
        XCTAssertFalse(probe.frames.contains(fixture.secondBatchFrame))
        let state = await transport.cleanupState
        XCTAssertEqual(state, .settled)
        XCTAssertEqual(process.physicalCleanupState, .settled)
    }

    func testPendingWaitStillReapsWithUncertainSpawnDescriptorAndRemainsUnknown() async throws {
        let fixture = try WorkspaceOwnershipFixture(mode: .idle)
        let wait = WorkspaceWaitProbe()
        let closes = WorkspaceCloseProbe()
        let process = try fixture.process(
            waitForChild: { pid, status, options in wait.observe(pid, status, options) },
            closeSpawnDescriptor: { closes.close($0) }
        )
        let transport = NativeCodexWorkspaceTransport(
            process: process, limits: try limits(), receive: { _ in }, ended: { _ in }
        )
        addTeardownBlock {
            wait.allow()
            _ = await transport.cancelAndDrain()
            fixture.remove()
        }
        await transport.startReading()
        let drained = await transport.cancelAndDrain()
        XCTAssertFalse(drained)
        let initial = await transport.cleanupState
        XCTAssertEqual(initial, .ownershipUnknown)
        XCTAssertEqual(closes.uniqueCount, 2)
        XCTAssertEqual(closes.repeatCount, 0)
        let closeCalls = closes.callCount
        let waitCalls = wait.callCount

        wait.allow()
        try await waitUntil("independent wait owner did not reap the exact workspace child") { wait.reaped }
        XCTAssertGreaterThan(wait.callCount, waitCalls)
        XCTAssertEqual(closes.callCount, closeCalls)
        XCTAssertEqual(closes.repeatCount, 0)
        let final = await transport.cleanupState
        XCTAssertEqual(final, .ownershipUnknown)
    }

    func testCommandRegistryWaitsForFullTransportReceiptAfterReaderAndChildExit() async throws {
        let fixture = try WorkspaceOwnershipFixture(mode: .natural)
        let lease = NativeCodexStateLease(Darwin.open("/dev/null", O_RDONLY))
        let configuration = try NativeWorkspaceConfiguration(grantID: UUID().uuidString.lowercased(), tools: ["runCommand"])
        let fence = NativeWorkspacePublicationFence(configuration: configuration)
        let commands = try NativeSubscriptionCommandOwnership(lease: lease, publicationFence: fence)
        commands.closeRegistrationAfterHandlerJoin()
        let process = try fixture.process()
        let gate = WorkspaceTransportRoleGate(target: .closeInput)
        let transport = NativeCodexWorkspaceTransport(
            process: process, limits: try limits(frame: 128 * 1024, wire: 256 * 1024),
            receive: { _ in }, ended: { _ in }, taskDidReturnBody: { await gate.holdIfTarget($0) }
        )
        await transport.observeCommandSettlement(commands)
        addTeardownBlock {
            await gate.release()
            _ = await transport.cancelAndDrain()
            fixture.remove()
        }
        await transport.startReading()
        let finishReturned = WorkspaceBoolProbe()
        let finishing = Task {
            defer { finishReturned.record(true) }
            return try await transport.finishNaturally()
        }
        await fulfillment(of: [gate.entered], timeout: 3)
        await transport.waitForReaderReturnForTesting()
        try await waitUntil("natural command fixture child did not exit") { process.exitObservation == .exited(0) }
        XCTAssertFalse(commands.settled, "Reader return or child exit alone released command ownership")
        let held = await transport.cleanupState
        XCTAssertEqual(held, .pending)

        await gate.release()
        try await waitUntil("command transport natural finish did not return") { finishReturned.didReturn }
        _ = try await finishing.value
        try await waitUntil("transport receipt did not settle command registry") { commands.settled }
        let settled = await transport.cleanupState
        XCTAssertEqual(settled, .settled)
        XCTAssertTrue(commands.settled)
    }

    private func limits(frame: Int = 4096, wire: Int = 16_384) throws -> NativeCodexWorkspaceTransport.Limits {
        try .init(frameBytes: frame, incomingBytes: wire, outgoingBytes: wire)
    }

    private func waitUntil(_ message: String, _ predicate: () async -> Bool) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while !(await predicate()) {
            guard ContinuousClock.now < deadline else { XCTFail(message); throw NativeCodexTransportError.timedOut }
            try await Task.sleep(for: .milliseconds(5))
        }
    }
}

private actor WorkspaceTransportGate {
    private var open = false
    private var waiters = [CheckedContinuation<Void, Never>]()
    func wait() async { if !open { await withCheckedContinuation { waiters.append($0) } } }
    func release() { open = true; waiters.forEach { $0.resume() }; waiters.removeAll() }
}

private final class WorkspaceTransportRoleGate: @unchecked Sendable {
    let entered = XCTestExpectation(description: "workspace transport root reached post-body gate")
    private let target: NativeCodexWorkspaceTransportTaskRole
    private let gate = WorkspaceTransportGate()
    private let lock = NSLock()
    private var enteredOnce = false
    init(target: NativeCodexWorkspaceTransportTaskRole) { self.target = target }
    func holdIfTarget(_ role: NativeCodexWorkspaceTransportTaskRole) async {
        guard role == target else { return }
        let first = lock.withLock { if enteredOnce { return false }; enteredOnce = true; return true }
        guard first else { return }
        entered.fulfill()
        await gate.wait()
    }
    func release() async { await gate.release() }
}

private final class WorkspaceBoolProbe: @unchecked Sendable {
    private let lock = NSLock()
    private var result: Bool?
    var didReturn: Bool { lock.withLock { result != nil } }
    func record(_ value: Bool) { lock.withLock { result = value } }
}

private final class WorkspaceBytesProbe: @unchecked Sendable {
    private let lock = NSLock()
    private var captured = Data()
    private var received = [Data]()
    private var endings = [Error?]()
    var raw: Data { lock.withLock { captured } }
    var frames: [Data] { lock.withLock { received } }
    var endCount: Int { lock.withLock { endings.count } }
    var endError: Error? { lock.withLock { endings.last.flatMap { $0 } } }
    func recordBytes(_ value: Data) { lock.withLock { captured.append(value) } }
    func recordFrame(_ value: Data) { lock.withLock { received.append(value) } }
    func recordEnd(_ error: Error?) { lock.withLock { endings.append(error) } }
}

private final class WorkspaceBatchReceiveProbe: @unchecked Sendable {
    let firstEntered = XCTestExpectation(description: "first frame callback entered")
    private let first: Data
    private let gate = WorkspaceTransportGate()
    private let lock = NSLock()
    private var entered = false
    private var received = [Data]()
    var frames: [Data] { lock.withLock { received } }
    init(first: Data) { self.first = first }
    func receive(_ frame: Data) async throws {
        let shouldHold = lock.withLock { () -> Bool in
            received.append(frame)
            guard frame == first, !entered else { return false }
            entered = true
            return true
        }
        if shouldHold {
            firstEntered.fulfill()
            await gate.wait()
        }
    }
    func release() async { await gate.release() }
}

private final class WorkspaceWaitProbe: @unchecked Sendable {
    private let lock = NSLock()
    private var allowed = false
    private var calls = 0
    private var didReap = false
    var callCount: Int { lock.withLock { calls } }
    var reaped: Bool { lock.withLock { didReap } }
    func allow() { lock.withLock { allowed = true } }
    func observe(_ pid: pid_t, _ status: UnsafeMutablePointer<Int32>, _ options: Int32) -> pid_t {
        let ready = lock.withLock { calls += 1; return allowed }
        guard ready else { return 0 }
        let result = Darwin.waitpid(pid, status, options)
        if result == pid { lock.withLock { didReap = true } }
        return result
    }
}

private final class WorkspaceCloseProbe: @unchecked Sendable {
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
        if ordinal == 1 { errno = EINTR; return -1 }
        return result
    }
}

private struct WorkspaceReply {
    let reply: NativeSubscriptionPreparedReply
    let admission: NativeSubscriptionPublicationAdmission
    init() throws {
        let configuration = try NativeWorkspaceConfiguration(grantID: UUID().uuidString.lowercased(), tools: ["readFile"])
        let fence = NativeWorkspacePublicationFence(configuration: configuration)
        let call = NativeWorkspaceToolCall(callID: UUID().uuidString.lowercased(), grantID: configuration.grantId,
            toolName: "readFile", arguments: .init(path: "fixture.txt"))
        let result = NativeWorkspaceToolResult(success: false, output: "Unavailable", publicationFence: fence)
        let projection = try NativeSubscriptionToolProjection.make(call: call, result: result,
            configuration: configuration, expectedPublicationFence: fence, strategy: .nativeReceiptText)
        reply = try .encode(identity: .init(scope: .codex(session: UUID(), thread: try .init("t"), turn: try .init("u")),
            rpc: .integer(1), call: try .init("c"), message: nil, outerControl: nil), projection: projection)
        admission = .init(cancellation: .init(fence: fence, deadline: .now.advanced(by: .seconds(5))))
    }
}

private struct WorkspaceOwnershipFixture {
    enum Mode: String { case request, initialized, natural, batched, idle }
    let directory: URL
    let script: URL
    let mode: Mode
    let expectedFinalFrame: Data
    var expectedFinalWire: Data {
        var value = expectedFinalFrame
        value.append(10)
        return value
    }
    var firstBatchFrame: Data { Data(#"{"method":"first","params":{}}"#.utf8) }
    var secondBatchFrame: Data { Data(#"{"method":"second","params":{}}"#.utf8) }
    var expectedBatchWire: Data {
        var value = firstBatchFrame
        value.append(10)
        value.append(secondBatchFrame)
        value.append(10)
        return value
    }
    init(mode: Mode) throws {
        self.mode = mode
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("fusion-codex-workspace-owner-\(UUID())")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        script = directory.appendingPathComponent("fixture.py")
        expectedFinalFrame = Data((#"{"method":"fixture","params":{"text":""#
            + String(repeating: "x", count: 65_536) + #""}}"#).utf8)
        try Self.source.write(to: script, atomically: true, encoding: .utf8)
    }
    func process(waitForChild: @escaping NativeCodexChildProcess.WaitForChild = { Darwin.waitpid($0, $1, $2) },
                 closeSpawnDescriptor: @escaping @Sendable (Int32) -> Int32 = { Darwin.close($0) }) throws -> NativeCodexChildProcess {
        try .init(executable: URL(fileURLWithPath: "/usr/bin/python3"), arguments: [script.path, mode.rawValue],
            directory: directory, waitForChild: waitForChild, closeSpawnDescriptor: closeSpawnDescriptor)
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
    func hasMarker(_ name: String) -> Bool { FileManager.default.fileExists(atPath: directory.appendingPathComponent(name).path) }
    func remove() { try? FileManager.default.removeItem(at: directory) }
    private static let source = #"""
import json,os,signal,sys,time
mode=sys.argv[1]
def atomic(name,value):
 path=os.path.join(os.getcwd(),name);temporary=path+'.tmp'
 with open(temporary,'x') as receipt:
  receipt.write(str(value));receipt.flush();os.fsync(receipt.fileno())
 os.replace(temporary,path)
def terminate(signum,frame):
 if not os.path.exists('term'):atomic('term',1)
 sys.exit(0)
signal.pthread_sigmask(signal.SIG_UNBLOCK,{signal.SIGTERM})
signal.signal(signal.SIGTERM,terminate);signal.alarm(30)
if mode=='request':
 line=sys.stdin.readline();request=json.loads(line);atomic('request',request['method'])
 print(json.dumps({'id':request['id'],'result':{'ok':True}},separators=(',',':')),flush=True)
 time.sleep(30)
elif mode=='initialized':
 request=json.loads(sys.stdin.readline());assert request['method']=='initialized';atomic('initialized',1);time.sleep(30)
elif mode=='natural':
 sys.stdin.buffer.read()
 frame=json.dumps({'method':'fixture','params':{'text':'x'*65536}},sort_keys=True,separators=(',',':')).encode()+b'\n'
 offset=0
 while offset<len(frame):offset+=os.write(1,frame[offset:])
 atomic('final-output',65536);os._exit(0)
elif mode=='batched':
 frame=b'{"method":"first","params":{}}\n{"method":"second","params":{}}\n'
 offset=0
 while offset<len(frame):offset+=os.write(1,frame[offset:])
 atomic('batch-written',2);time.sleep(30)
else:time.sleep(30)
"""#
}
