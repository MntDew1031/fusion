import Foundation
import XCTest
@testable import FusionMac

final class NativeCodexMultiplexedWriterTests: XCTestCase {
    private func frame(_ value: String) -> Data { Data(("{\"value\":\"" + value + "\"}\n").utf8) }
    private func waitFor(_ condition: @escaping @Sendable () -> Bool) async throws {
        let end = ContinuousClock.now.advanced(by: .seconds(5))
        while !condition() {
            guard ContinuousClock.now < end else { throw NativeCodexTransportError.timedOut }
            try await Task.sleep(for: .milliseconds(1))
        }
    }

    func testAllFourCleanupSlotsSurviveFullOrdinaryAndNativeLanes() async throws {
        let sink = HeldWriterSink(), budget = NativeCodexMultiplexedRPCBudget()
        defer { sink.release() }
        let writer = NativeCodexMultiplexedWriter(write: sink.write)
        let owners = try (0..<4).map { _ in try budget.reserveRun() }
        var jobs: [NativeCodexMultiplexedWriter.Job] = []
        var expected: [Data] = []
        for (index, run) in owners.enumerated() {
            let bytes = frame("ordinary-\(index)"); expected.append(bytes)
            jobs.append(try writer.enqueue(bytes, lane: .ordinary(run), authorize: {}))
        }
        try await waitFor { sink.started }
        XCTAssertThrowsError(try writer.enqueue(frame("overflow"), lane: .ordinary(nil), authorize: {}))
        for (index, run) in owners.enumerated() {
            let bytes = frame("native-\(index)"); expected.append(bytes)
            jobs.append(try writer.enqueue(bytes, lane: .nativeReply(run), authorize: {}))
        }
        XCTAssertThrowsError(try writer.enqueue(frame("duplicate-native"), lane: .nativeReply(owners[0]), authorize: {}))
        for (index, run) in owners.enumerated() {
            let bytes = frame("stop-\(index)"); expected.append(bytes)
            jobs.append(try writer.enqueue(bytes, lane: .cleanup(run), authorize: {}))
        }
        XCTAssertThrowsError(try writer.enqueue(frame("duplicate-stop"), lane: .cleanup(owners[0]), authorize: {}))
        XCTAssertEqual(writer.snapshot.jobs, 12)
        XCTAssertEqual(writer.snapshot.retainedBytes, expected.reduce(0) { $0 + $1.count })
        XCTAssertTrue(sink.values.isEmpty)
        sink.release()
        for job in jobs { let result = try await writer.join(job); XCTAssertEqual(result, .written) }
        XCTAssertEqual(sink.values, expected)
        XCTAssertEqual(sink.maximumConcurrentWrites, 1)
        XCTAssertEqual(writer.snapshot.jobs, 0); XCTAssertEqual(writer.snapshot.retainedBytes, 0)
        _ = await writer.sealAndJoin()
    }

    func testRunStopSuppressesQueuedStartAndReplyButAllowsCleanupAndSibling() async throws {
        let sink = HeldWriterSink(), budget = NativeCodexMultiplexedRPCBudget()
        defer { sink.release() }
        let writer = NativeCodexMultiplexedWriter(write: sink.write)
        let a = try budget.reserveRun(), b = try budget.reserveRun()
        let held = try writer.enqueue(frame("held-account"), lane: .ordinary(nil), authorize: {})
        try await waitFor { sink.started }
        let startTicket = try budget.begin(.turnStart, for: a)
        let start = try writer.enqueue(frame("must-not-start"), lane: .ordinary(a), authorize: {
            guard budget.claimWrite(startTicket) else { throw NativeCodexTransportError.cancelled }
        })
        let native = try writer.enqueue(frame("must-not-reply"), lane: .nativeReply(a), authorize: {})
        budget.seal(a); writer.seal(a)
        XCTAssertThrowsError(try writer.enqueue(frame("late-start"), lane: .ordinary(a), authorize: {}))
        XCTAssertThrowsError(try writer.enqueue(frame("late-reply"), lane: .nativeReply(a), authorize: {}))
        let stopTicket = try budget.begin(.interrupt, for: a)
        let stop = try writer.enqueue(frame("stop-A"), lane: .cleanup(a), authorize: {
            guard budget.claimWrite(stopTicket) else { throw NativeCodexTransportError.cancelled }
        })
        let sibling = try writer.enqueue(frame("B"), lane: .ordinary(b), authorize: {})
        sink.release()
        let heldResult = try await writer.join(held), startResult = try await writer.join(start)
        let nativeResult = try await writer.join(native), stopResult = try await writer.join(stop)
        let siblingResult = try await writer.join(sibling)
        XCTAssertEqual(heldResult, .written); XCTAssertEqual(startResult, .cancelledBeforeWrite)
        XCTAssertEqual(nativeResult, .cancelledBeforeWrite); XCTAssertEqual(stopResult, .written)
        XCTAssertEqual(siblingResult, .written)
        XCTAssertEqual(budget.turnStartWriteWasClaimed(a), false)
        XCTAssertEqual(sink.values, [frame("held-account"), frame("stop-A"), frame("B")])
        // Queue joins alone never settle the RPC's response continuation.
        budget.writerJoined(startTicket); budget.writerJoined(stopTicket)
        XCTAssertEqual(budget.snapshot.ordinaryRPCs, 1); XCTAssertEqual(budget.snapshot.cleanupRPCs, 1)
        budget.responseResolved(startTicket); budget.responseResolved(stopTicket)
        XCTAssertTrue(budget.retireReservation(a))
        _ = await writer.sealAndJoin()
    }

    func testAccountSealJoinsHeldWriteAndDropsEveryQueuedLane() async throws {
        let sink = HeldWriterSink(), budget = NativeCodexMultiplexedRPCBudget()
        defer { sink.release() }
        let writer = NativeCodexMultiplexedWriter(write: sink.write)
        let run = try budget.reserveRun()
        let held = try writer.enqueue(frame("claimed"), lane: .ordinary(nil), authorize: {})
        try await waitFor { sink.started }
        let queued = try [NativeCodexMultiplexedWriter.Lane.ordinary(run), .cleanup(run), .nativeReply(run)].map {
            try writer.enqueue(frame("never"), lane: $0, authorize: {})
        }
        writer.sealAccount()
        let done = WriterCompletionFlag()
        let observerEntered = expectation(description: "account join observer scheduled")
        let earlyReturn = expectation(description: "account join cannot return while I/O is held")
        earlyReturn.isInverted = true
        let join = Task {
            observerEntered.fulfill()
            let result = await writer.sealAndJoin()
            done.finish(); earlyReturn.fulfill(); return result
        }
        await fulfillment(of: [observerEntered], timeout: 1)
        await fulfillment(of: [earlyReturn], timeout: 0.05)
        XCTAssertFalse(done.value); XCTAssertEqual(writer.snapshot.jobs, 4)
        XCTAssertThrowsError(try writer.enqueue(frame("late"), lane: .ordinary(nil), authorize: {}))
        sink.release()
        let success = await join.value
        XCTAssertTrue(success.belongs(to: writer)); XCTAssertFalse(success.encounteredWriteFailure); XCTAssertTrue(done.value)
        XCTAssertEqual(sink.values, [frame("claimed")]); XCTAssertEqual(writer.snapshot.jobs, 0)
        for job in [held] + queued {
            do { _ = try await writer.join(job); XCTFail("retired job reused") }
            catch { XCTAssertEqual(error as? NativeCodexTransportError, .invalidRequest) }
        }
    }

    func testWriteFailureSealsSiblingsButAdmissionRefusalDoesNot() async throws {
        let sink = HeldWriterSink(failFirst: true)
        defer { sink.release() }
        let writer = NativeCodexMultiplexedWriter(write: sink.write)
        let refused = try writer.enqueue(frame("refused"), lane: .ordinary(nil), authorize: {
            throw NativeCodexTransportError.cancelled
        })
        let first = try writer.enqueue(frame("partial"), lane: .ordinary(nil), authorize: {})
        try await waitFor { sink.started }
        let next = try writer.enqueue(frame("never"), lane: .ordinary(nil), authorize: {})
        sink.release()
        let refusedResult = try await writer.join(refused), firstResult = try await writer.join(first)
        let nextResult = try await writer.join(next)
        XCTAssertEqual(refusedResult, .cancelledBeforeWrite); XCTAssertEqual(firstResult, .writeFailed)
        XCTAssertEqual(nextResult, .cancelledBeforeWrite)
        XCTAssertEqual(sink.invocations, 1)
        XCTAssertTrue(writer.snapshot.sealed)
        let drained = await writer.sealAndJoin(); XCTAssertTrue(drained.encounteredWriteFailure)
    }

    func testOutsideJoinWaitsForRootReturnAndRejectsForeignJob() async throws {
        let gate = WriterReturnGate(), sink = HeldWriterSink(holdFirst: false)
        let writer = NativeCodexMultiplexedWriter(write: sink.write, didReturnBody: { await gate.hold() })
        let other = NativeCodexMultiplexedWriter(write: { _ in })
        let job = try writer.enqueue(frame("done-I/O"), lane: .ordinary(nil), authorize: {})
        try await waitFor { sink.invocations == 1 }
        let done = WriterCompletionFlag()
        let observerEntered = expectation(description: "job join observer scheduled")
        let earlyReturn = expectation(description: "job join cannot return while root hook is held")
        earlyReturn.isInverted = true
        let waiter = Task {
            observerEntered.fulfill()
            let outcome = try await writer.join(job)
            done.finish(); earlyReturn.fulfill(); return outcome
        }
        waiter.cancel()
        await fulfillment(of: [observerEntered], timeout: 1)
        await fulfillment(of: [earlyReturn], timeout: 0.05)
        XCTAssertFalse(done.value); XCTAssertEqual(writer.snapshot.jobs, 1)
        do { _ = try await other.join(job); XCTFail("foreign job accepted") }
        catch { XCTAssertEqual(error as? NativeCodexTransportError, .invalidRequest) }
        await gate.release()
        let result = try await waiter.value
        XCTAssertEqual(result, .written); XCTAssertTrue(done.value); XCTAssertEqual(writer.snapshot.jobs, 0)
        let receipt = await writer.sealAndJoin()
        XCTAssertTrue(receipt.belongs(to: writer)); XCTAssertFalse(receipt.belongs(to: other))
        _ = await other.sealAndJoin()
    }

    func testExhaustedOwnerIdentitiesDoNotCancelAnAlreadyAdmittedSibling() async throws {
        let sink = HeldWriterSink(), budget = NativeCodexMultiplexedRPCBudget()
        defer { sink.release() }
        let writer = NativeCodexMultiplexedWriter(write: sink.write)
        // Reserved-only runs return every RPC credit. The writer's retained
        // identities are therefore a separate idle-rotation trigger.
        for _ in 0..<31 {
            let old = try budget.reserveRun()
            writer.seal(old); budget.seal(old)
            XCTAssertTrue(budget.retireReservation(old))
        }
        XCTAssertEqual(budget.snapshot.lastIssuedID, 0)
        let b = try budget.reserveRun()
        let held = try writer.enqueue(frame("B"), lane: .ordinary(b), authorize: {})
        try await waitFor { sink.started }
        let unseen = try budget.reserveRun()
        writer.seal(unseen); budget.seal(unseen)
        XCTAssertFalse(writer.snapshot.sealed)
        XCTAssertThrowsError(try writer.enqueue(frame("new-owner"), lane: .cleanup(unseen), authorize: {})) {
            XCTAssertEqual($0 as? NativeCodexTransportError, .sessionExhausted)
        }
        let cleanup = try writer.enqueue(frame("B-stop"), lane: .cleanup(b), authorize: {})
        sink.release()
        let first = try await writer.join(held), second = try await writer.join(cleanup)
        XCTAssertEqual(first, .written); XCTAssertEqual(second, .written)
        XCTAssertEqual(sink.values, [frame("B"), frame("B-stop")])
        _ = await writer.sealAndJoin()
    }

    func testInvalidFramesNeverReserveOrReachPhysicalWriter() async throws {
        let sink = HeldWriterSink(holdFirst: false)
        let writer = NativeCodexMultiplexedWriter(write: sink.write)
        for bytes in [Data(), Data("{}".utf8), Data("{}\n{}\n".utf8),
                      Data(repeating: 65, count: NativeCodexProtocol.maximumFrameBytes + 1)] {
            XCTAssertThrowsError(try writer.enqueue(bytes, lane: .ordinary(nil), authorize: {}))
        }
        XCTAssertEqual(writer.snapshot.jobs, 0); XCTAssertEqual(sink.invocations, 0)
        _ = await writer.sealAndJoin()
    }
}

private final class HeldWriterSink: @unchecked Sendable {
    private let lock = NSLock(), gate = DispatchSemaphore(value: 0)
    private var count = 0, active = 0, maximum = 0
    private var output: [Data] = []
    private let holdFirst: Bool, failFirst: Bool
    init(holdFirst: Bool = true, failFirst: Bool = false) { self.holdFirst = holdFirst; self.failFirst = failFirst }
    var started: Bool { invocations > 0 }
    var invocations: Int { lock.withLock { count } }
    var maximumConcurrentWrites: Int { lock.withLock { maximum } }
    var values: [Data] { lock.withLock { output } }
    func release() { gate.signal() }
    func write(_ bytes: Data) throws {
        let first = lock.withLock { count += 1; active += 1; maximum = max(maximum, active); return count == 1 }
        defer { lock.withLock { active -= 1 } }
        if first && holdFirst {
            guard gate.wait(timeout: .now() + 5) == .success else { throw NativeCodexTransportError.timedOut }
        }
        if first && failFirst { throw NativeCodexTransportError.writeFailed }
        lock.withLock { output.append(bytes) }
    }
}
private final class WriterCompletionFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var done = false
    var value: Bool { lock.withLock { done } }
    func finish() { lock.withLock { done = true } }
}
private actor WriterReturnGate {
    private var opened = false
    private var continuation: CheckedContinuation<Void, Never>?
    func hold() async { if !opened { await withCheckedContinuation { continuation = $0 } } }
    func release() { opened = true; continuation?.resume(); continuation = nil }
}
