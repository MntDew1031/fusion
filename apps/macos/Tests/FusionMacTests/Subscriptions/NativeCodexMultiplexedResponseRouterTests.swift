import Foundation
import XCTest
@testable import FusionMac

final class NativeCodexMultiplexedResponseRouterTests: XCTestCase {
    private func reply(_ ticket: NativeCodexMultiplexedRPCBudget.Ticket, text: String) throws -> Data {
        try NativeCodexProtocol.encode(["id": ticket.id, "result": ["text": text]])
    }
    private func register(_ h: RouterHarness, _ ticket: NativeCodexMultiplexedRPCBudget.Ticket) throws {
        try h.router.register(ticket) { h.results.add(ticket.id, $0) }
    }

    func testReversedRunAndCatalogueRepliesKeepTheirExactRecipients() async throws {
        let h = RouterHarness()
        let a = try h.budget.reserveRun(), b = try h.budget.reserveRun()
        let first = try h.budget.begin(.turnStart, for: a), second = try h.budget.begin(.turnStart, for: b)
        let models = try h.budget.beginAccountRequest()
        let requests: [(NativeCodexMultiplexedRPCBudget.Ticket, NativeCodexMultiplexedWriter.Lane, NativeCodexProtocol.Request)] = [
            (first, .ordinary(a), .textTurn(threadID: "alpha", prompt: "project alpha")),
            (second, .ordinary(b), .textTurn(threadID: "beta", prompt: "project beta")),
            (models, .ordinary(nil), .models())
        ]
        for (ticket, lane, request) in requests {
            try register(h, ticket)
            let job = try h.enqueue(ticket, lane: lane, request: request)
            let result = try await h.writer.join(job); XCTAssertEqual(result, .written)
            h.budget.writerJoined(ticket)
        }
        XCTAssertEqual(h.budget.snapshot.ordinaryRPCs, 3)
        try h.router.consumeResponse(reply(models, text: "catalogue"))
        try h.router.consumeResponse(reply(second, text: "beta"))
        XCTAssertEqual(h.results.values.map(\.0), [models.id, second.id])
        XCTAssertEqual(h.router.pendingCount, 1)
        try h.router.consumeResponse(reply(first, text: "alpha"))
        XCTAssertEqual(h.results.values.map(\.0), [models.id, second.id, first.id])
        for (id, expected) in [(first.id, "alpha"), (second.id, "beta"), (models.id, "catalogue")] {
            let data = try XCTUnwrap(h.results.values.first { $0.0 == id }).1.get()
            XCTAssertEqual((try JSONSerialization.jsonObject(with: data) as? [String: String])?["text"], expected)
        }
        XCTAssertEqual(h.budget.snapshot.ordinaryRPCs, 0)
        h.router.seal(); _ = await h.writer.sealAndJoin()
    }

    func testCancellingResponsePreventsQueuedWriteAndLateReplyCannotResumeAgain() async throws {
        let gate = RouterPhysicalGate(), h = RouterHarness(write: { try gate.write($0) })
        defer { gate.release() }
        let held = try h.writer.enqueue(Data("{}\n".utf8), lane: .ordinary(nil), authorize: {})
        try await waitFor { gate.entered }
        let a = try h.budget.beginAccountRequest(), b = try h.budget.beginAccountRequest()
        try register(h, a); try register(h, b)
        let jobA = try h.enqueue(a), jobB = try h.enqueue(b)
        XCTAssertTrue(h.router.cancel(a)); XCTAssertFalse(h.router.cancel(a))
        XCTAssertEqual(try h.router.consumeResponse(reply(a, text: "late")), .ignoredCancelled)
        XCTAssertEqual(h.results.values.count, 1)
        XCTAssertFalse(h.budget.claimWrite(a))
        XCTAssertFalse(h.writer.snapshot.sealed)
        gate.release()
        _ = try await h.writer.join(held)
        let resultA = try await h.writer.join(jobA), resultB = try await h.writer.join(jobB)
        XCTAssertEqual(resultA, .cancelledBeforeWrite); XCTAssertEqual(resultB, .written)
        h.budget.writerJoined(a); h.budget.writerJoined(b)
        try h.router.consumeResponse(reply(b, text: "sibling"))
        XCTAssertEqual(h.results.values.count, 2)
        XCTAssertEqual(h.results.error(for: a.id), .cancelled)
        XCTAssertEqual(gate.writes.count, 2, "Held account frame and B only")
        XCTAssertEqual(h.budget.snapshot.ordinaryRPCs, 0)
        h.router.seal(); _ = await h.writer.sealAndJoin()
    }

    func testUnsentOrMalformedReplySealsPendingRequestsWithoutWriterProof() throws {
        for malformed in [false, true] {
            let h = RouterHarness()
            let a = try h.budget.beginAccountRequest(), b = try h.budget.beginAccountRequest()
            try register(h, a); try register(h, b)
            let bytes = malformed ? Data("{\"id\":true,\"result\":{}}".utf8) : try reply(a, text: "unsolicited")
            XCTAssertThrowsError(try h.router.consumeResponse(bytes))
            XCTAssertEqual(h.results.values.count, 2)
            XCTAssertEqual(h.router.pendingCount, 0)
            XCTAssertTrue(h.writer.snapshot.sealed); XCTAssertTrue(h.budget.snapshot.sealed)
            XCTAssertEqual(h.budget.snapshot.ordinaryRPCs, 2, "Responses cannot claim the writers have joined")
            h.router.seal()
            XCTAssertEqual(h.results.values.count, 2)
            h.budget.writerJoined(a); h.budget.writerJoined(b) // No jobs were accepted.
            XCTAssertEqual(h.budget.snapshot.ordinaryRPCs, 0)
        }
    }

    func testDuplicateAnsweredReplyFailsSiblingButValidRemoteErrorDoesNot() async throws {
        let h = RouterHarness()
        let a = try h.budget.beginAccountRequest(), b = try h.budget.beginAccountRequest()
        for ticket in [a, b] {
            try register(h, ticket)
            let job = try h.enqueue(ticket); _ = try await h.writer.join(job)
            h.budget.writerJoined(ticket)
        }
        let error = try NativeCodexProtocol.encode(["id": a.id, "error": ["code": -1, "message": "fixture failure"]])
        try h.router.consumeResponse(error)
        XCTAssertEqual(h.results.error(for: a.id), .remoteFailure)
        XCTAssertNil(h.router.terminalError); XCTAssertFalse(h.writer.snapshot.sealed)
        XCTAssertEqual(h.router.pendingCount, 1)
        XCTAssertThrowsError(try h.router.consumeResponse(error))
        XCTAssertEqual(h.results.error(for: b.id), .unexpectedResponse)
        XCTAssertEqual(h.results.values.count, 2)
        XCTAssertTrue(h.writer.snapshot.sealed)
        _ = await h.writer.sealAndJoin()
    }

    func testForeignTicketsDuplicateRegistrationAndLateRegistrationAreRefused() async throws {
        let h = RouterHarness(), foreignBudget = NativeCodexMultiplexedRPCBudget()
        let own = try h.budget.beginAccountRequest(), foreign = try foreignBudget.beginAccountRequest()
        XCTAssertEqual(own.id, foreign.id)
        XCTAssertThrowsError(try h.router.register(foreign) { _ in XCTFail("foreign callback retained") })
        try register(h, own)
        XCTAssertThrowsError(try h.router.register(own) { _ in XCTFail("duplicate callback retained") })
        XCTAssertFalse(h.router.cancel(foreign))
        XCTAssertEqual(h.router.pendingCount, 1)
        let late = try h.budget.beginAccountRequest()
        let lateJob = try h.enqueue(late); _ = try await h.writer.join(lateJob)
        XCTAssertThrowsError(try h.router.register(late) { _ in XCTFail("late route retained") })
        h.budget.writerJoined(late); h.budget.responseResolved(late)
        XCTAssertTrue(h.router.cancel(own)); h.budget.writerJoined(own)
        h.router.seal(); _ = await h.writer.sealAndJoin()
    }

    func testCompletionCanReenterRouterAndCannotRetireHeldWriterRoot() async throws {
        let gate = RouterReturnGate(), h = RouterHarness(returnHook: { await gate.hold() })
        let ticket = try h.budget.beginAccountRequest()
        try h.router.register(ticket) {
            h.results.add(ticket.id, $0)
            XCTAssertEqual(h.router.pendingCount, 0)
            XCTAssertFalse(h.router.cancel(ticket))
        }
        let job = try h.enqueue(ticket)
        try await waitFor { h.budget.writeWasClaimed(ticket) == true }
        try h.router.consumeResponse(reply(ticket, text: "accepted-before-root-return"))
        XCTAssertEqual(h.results.values.count, 1)
        XCTAssertEqual(h.budget.snapshot.ordinaryRPCs, 1)
        XCTAssertEqual(h.writer.snapshot.jobs, 1)
        await gate.release()
        _ = try await h.writer.join(job); h.budget.writerJoined(ticket)
        XCTAssertEqual(h.budget.snapshot.ordinaryRPCs, 0)
        h.router.seal(); _ = await h.writer.sealAndJoin()
    }

    func testLateCancelledReplyFloodIsBoundedAndUnknownIDNeverRoutes() throws {
        let h = RouterHarness(), cancelled = try h.budget.beginAccountRequest()
        try register(h, cancelled); XCTAssertTrue(h.router.cancel(cancelled))
        h.budget.writerJoined(cancelled) // Cancelled before a writer was enqueued.
        let late = try reply(cancelled, text: "ignored")
        for _ in 0..<NativeCodexMultiplexedResponseRouter.maximumIgnoredResponses {
            XCTAssertEqual(try h.router.consumeResponse(late), .ignoredCancelled)
        }
        let active = try h.budget.beginAccountRequest(); try register(h, active)
        XCTAssertThrowsError(try h.router.consumeResponse(late))
        XCTAssertEqual(h.router.terminalError, .outputLimit)
        XCTAssertEqual(h.results.error(for: active.id), .outputLimit)
        XCTAssertEqual(h.results.values.count, 2)
        h.budget.writerJoined(active)
        let other = RouterHarness(), pending = try other.budget.beginAccountRequest()
        try register(other, pending)
        XCTAssertThrowsError(try other.router.consumeResponse(Data("{\"id\":127,\"result\":{}}".utf8)))
        XCTAssertEqual(other.results.error(for: pending.id), .unexpectedResponse)
        other.budget.writerJoined(pending)
    }

    func testFatalFrameClosesAdmissionBeforeOtherRepliesCanInterleave() async throws {
        let boundary = RouterPhysicalGate()
        defer { boundary.release() }
        let h = RouterHarness(failureBoundary: { try? boundary.write(Data()) })
        let active = try h.budget.beginAccountRequest(), unregistered = try h.budget.beginAccountRequest()
        try register(h, active)
        let job = try h.enqueue(active)
        _ = try await h.writer.join(job); h.budget.writerJoined(active)
        let fault = Task.detached { () -> NativeCodexTransportError? in
            do { try h.router.consumeResponse(Data("{\"id\":127,\"result\":{}}".utf8)); return nil }
            catch { return error as? NativeCodexTransportError }
        }
        try await waitFor { boundary.entered }
        // The fault is already detected at this boundary. Neither new writes nor
        // new RPCs may remain open while callback delivery is held.
        XCTAssertTrue(h.budget.snapshot.sealed)
        XCTAssertTrue(h.writer.snapshot.sealed)
        let receiveEntered = expectation(description: "concurrent receive scheduled")
        let siblingReply = try reply(active, text: "must not win after fatal detection")
        let sibling = Task.detached { () -> NativeCodexTransportError? in
            receiveEntered.fulfill()
            do { try h.router.consumeResponse(siblingReply); return nil }
            catch { return error as? NativeCodexTransportError }
        }
        let registerEntered = expectation(description: "concurrent register scheduled")
        let registration = Task.detached { () -> NativeCodexTransportError? in
            registerEntered.fulfill()
            do { try h.router.register(unregistered) { _ in }; return nil }
            catch { return error as? NativeCodexTransportError }
        }
        await fulfillment(of: [receiveEntered, registerEntered], timeout: 1)
        boundary.release()
        let failure = await fault.value, received = await sibling.value, registered = await registration.value
        XCTAssertEqual(failure, .unexpectedResponse)
        XCTAssertEqual(received, .unexpectedResponse)
        XCTAssertEqual(registered, .unexpectedResponse)
        XCTAssertEqual(h.results.values.count, 1)
        XCTAssertEqual(h.results.error(for: active.id), .unexpectedResponse)
        h.budget.responseResolved(unregistered); h.budget.writerJoined(unregistered)
        _ = await h.writer.sealAndJoin()
    }

    private func waitFor(_ condition: @escaping @Sendable () -> Bool) async throws {
        let end = ContinuousClock.now.advanced(by: .seconds(5))
        while !condition() {
            guard ContinuousClock.now < end else { throw NativeCodexTransportError.timedOut }
            try await Task.sleep(for: .milliseconds(1))
        }
    }
}

private struct RouterHarness: Sendable {
    let budget = NativeCodexMultiplexedRPCBudget()
    let writer: NativeCodexMultiplexedWriter
    let router: NativeCodexMultiplexedResponseRouter
    let results = RouterResults()
    init(write: @escaping @Sendable (Data) throws -> Void = { _ in }, returnHook: @escaping @Sendable () async -> Void = {},
         failureBoundary: @escaping @Sendable () -> Void = {}) {
        writer = .init(write: write, didReturnBody: returnHook)
        router = .init(budget: budget, writer: writer, failureBoundary: failureBoundary)
    }
    func enqueue(_ ticket: NativeCodexMultiplexedRPCBudget.Ticket, lane: NativeCodexMultiplexedWriter.Lane = .ordinary(nil),
                 request: NativeCodexProtocol.Request = .models()) throws -> NativeCodexMultiplexedWriter.Job {
        try writer.enqueue(request.envelope(id: ticket.id), lane: lane, authorize: {
            guard budget.claimWrite(ticket) else { throw NativeCodexTransportError.cancelled }
        })
    }
}
private final class RouterResults: @unchecked Sendable {
    private let lock = NSLock()
    private var entries: [(Int, Result<Data, NativeCodexTransportError>)] = []
    var values: [(Int, Result<Data, NativeCodexTransportError>)] { lock.withLock { entries } }
    func add(_ id: Int, _ result: Result<Data, NativeCodexTransportError>) { lock.withLock { entries.append((id, result)) } }
    func error(for id: Int) -> NativeCodexTransportError? {
        guard let result = values.first(where: { $0.0 == id })?.1, case .failure(let error) = result else { return nil }
        return error
    }
}
private final class RouterPhysicalGate: @unchecked Sendable {
    private let lock = NSLock(), gate = DispatchSemaphore(value: 0)
    private var started = false
    private var output: [Data] = []
    var entered: Bool { lock.withLock { started } }
    var writes: [Data] { lock.withLock { output } }
    func release() { gate.signal() }
    func write(_ bytes: Data) throws {
        let first = lock.withLock { let first = !started; started = true; return first }
        if first { guard gate.wait(timeout: .now() + 5) == .success else { throw NativeCodexTransportError.timedOut } }
        lock.withLock { output.append(bytes) }
    }
}
private actor RouterReturnGate {
    private var opened = false
    private var continuation: CheckedContinuation<Void, Never>?
    func hold() async { if !opened { await withCheckedContinuation { continuation = $0 } } }
    func release() { opened = true; continuation?.resume(); continuation = nil }
}
