import Foundation
import XCTest
@testable import FusionMac

final class NativeCodexSharedAdmissionRegistryTests: XCTestCase {
    func testMixedCapacityCountsCancelledUnacknowledgedAndRejectsForeignCredits() throws {
        let registry = NativeCodexPreparedRunRegistry(capacity: .shared)
        let foreign = NativeCodexPreparedRunRegistry(capacity: .shared)
        let a = try registry.reserve("same", fence: nil)
        let b = try registry.reserveSharedLegacy("same")
        let c = try registry.reserve("C", fence: nil)
        let d = try registry.reserveSharedLegacy("D")
        XCTAssertEqual(registry.activeCount, 4)
        XCTAssertFalse(registry.permits(nil))
        XCTAssertNil(registry.legacyRun(requestID: "same"))
        XCTAssertThrowsError(try registry.reserveLegacy("unscoped"))
        a.requestCancellation(); b.cancel()
        XCTAssertThrowsError(try registry.reserve("fifth", fence: nil))
        XCTAssertThrowsError(try registry.reserveSharedLegacy("fifth"))
        XCTAssertFalse(foreign.acknowledge(a))
        XCTAssertFalse(foreign.finishSharedLegacy(b))
        XCTAssertTrue(registry.acknowledge(a))
        XCTAssertTrue(registry.finishSharedLegacy(b))
        let replacement = try registry.reserve("same", fence: nil)
        XCTAssertTrue(registry.acknowledge(a))
        XCTAssertTrue(registry.finishSharedLegacy(b))
        XCTAssertEqual(registry.activeCount, 3)
        XCTAssertTrue(registry.permits(replacement))
        XCTAssertFalse(foreign.acknowledge(a), "even acknowledged owners belong only to their registry")
        c.requestCancellation(); d.cancel(); replacement.requestCancellation()
        XCTAssertTrue(registry.acknowledge(c)); XCTAssertTrue(registry.finishSharedLegacy(d))
        XCTAssertTrue(registry.acknowledge(replacement))
    }

    func testSharedLegacyWaitsForActualRootThenOriginalNativeObservation() async throws {
        let registry = NativeCodexPreparedRunRegistry(capacity: .shared)
        let rootGate = SharedAdmissionGate(), nativeGate = SharedAdmissionGate()
        defer { rootGate.release(); nativeGate.release() }
        let run = try registry.reserveSharedLegacy("held")
        let pair = AsyncThrowingStream<NativeCodexTextEvent, Error>.makeStream()
        pair.continuation.finish()
        XCTAssertTrue(run.start { owner in
            try! owner.installNative(.init(events: pair.stream, waitForSettlement: {
                await nativeGate.hold(); return .settled
            }))
            await rootGate.hold()
        })
        try await wait { rootGate.entered }
        XCTAssertFalse(run.start { _ in XCTFail("second root must not start") })
        run.cancel()
        XCTAssertFalse(registry.finishSharedLegacy(run))
        XCTAssertFalse(nativeGate.entered, "native observation follows actual root return")
        rootGate.release()
        try await wait { nativeGate.entered }
        XCTAssertFalse(registry.finishSharedLegacy(run))
        XCTAssertEqual(registry.activeCount, 1)
        nativeGate.release()
        try await wait { run.state == .settled }
        XCTAssertTrue(registry.finishSharedLegacy(run))
        XCTAssertEqual(registry.activeCount, 0)
    }

    func testCancelBeforeStartClosesEnrollmentAndNeverRunsOperation() throws {
        let registry = NativeCodexPreparedRunRegistry(capacity: .shared)
        let run = try registry.reserveSharedLegacy("unused")
        XCTAssertFalse(registry.finishSharedLegacy(run), "absence of a root is not completion")
        run.cancel()
        XCTAssertFalse(run.start { _ in XCTFail("cancelled startup cannot run") })
        XCTAssertTrue(registry.finishSharedLegacy(run))
        XCTAssertEqual(registry.activeCount, 0)
    }

    func testNativePendingRetriesSameOwnerAndUnknownKeepsCapacity() async throws {
        let registry = NativeCodexPreparedRunRegistry(capacity: .shared)
        let samples = SharedAdmissionSamples([.pending, .settled])
        let run = try registry.reserveSharedLegacy("retry")
        XCTAssertTrue(run.start { owner in
            let pair = AsyncThrowingStream<NativeCodexTextEvent, Error>.makeStream()
            pair.continuation.finish()
            try! owner.installNative(.init(events: pair.stream, waitForSettlement: { samples.next() }))
        })
        try await wait { samples.count > 0 }
        try await wait { registry.finishSharedLegacy(run) }
        XCTAssertEqual(samples.count, 2)
        let unknown = try registry.reserveSharedLegacy("unknown")
        let uncertain = SharedAdmissionSamples([.ownershipUnknown, .settled])
        XCTAssertTrue(unknown.start { owner in
            let pair = AsyncThrowingStream<NativeCodexTextEvent, Error>.makeStream()
            pair.continuation.finish()
            try! owner.installNative(.init(events: pair.stream, waitForSettlement: { uncertain.next() }))
        })
        try await wait { unknown.state == .ownershipUnknown }
        for _ in 0..<4 { XCTAssertFalse(registry.finishSharedLegacy(unknown)) }
        XCTAssertEqual(uncertain.count, 1)
        XCTAssertEqual(registry.activeCount, 1)
    }

    func testMissingNativeDispositionClosesBeforeOriginalTaskReturns() async throws {
        let registry = NativeCodexPreparedRunRegistry(capacity: .shared)
        let returning = SharedAdmissionGate()
        defer { returning.release() }
        let run = try registry.reserveSharedLegacy("unresolved")
        XCTAssertTrue(run.start(operationDidReturnBody: { await returning.hold() }, operation: { _ in }))
        try await wait { returning.entered }
        XCTAssertFalse(run.hasJoinedOperation, "actual root is still returning")
        XCTAssertThrowsError(try run.finishedWithoutNativeWork())
        let pair = AsyncThrowingStream<NativeCodexTextEvent, Error>.makeStream()
        pair.continuation.finish()
        XCTAssertThrowsError(try run.installNative(.init(events: pair.stream, waitForSettlement: { .settled })))
        run.cancel()
        XCTAssertFalse(registry.finishSharedLegacy(run))
        returning.release()
        try await wait { run.hasJoinedOperation }
        XCTAssertFalse(registry.finishSharedLegacy(run))
        XCTAssertEqual(registry.activeCount, 1)
    }

    func testExclusiveDefaultKeepsOneSlotAcrossLegacyAndPrepared() throws {
        let registry = NativeCodexPreparedRunRegistry()
        let legacy = try registry.reserveLegacy("legacy")
        XCTAssertThrowsError(try registry.reserve("second", fence: nil))
        XCTAssertThrowsError(try registry.reserveSharedLegacy("shared"))
        XCTAssertTrue(registry.legacyRun(requestID: "legacy") === legacy)
        registry.finishLegacy(legacy)
        let prepared = try registry.reserve("prepared", fence: nil)
        XCTAssertThrowsError(try registry.reserveLegacy("second"))
        prepared.requestCancellation()
        XCTAssertTrue(registry.acknowledge(prepared))
        XCTAssertTrue(registry.permits(nil))
    }

    private func wait(_ condition: @escaping @Sendable () -> Bool) async throws {
        for _ in 0..<300 {
            if condition() { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        throw NativeCodexTransportError.timedOut
    }
}

private final class SharedAdmissionGate: @unchecked Sendable {
    private let lock = NSLock()
    private var seen = false, released = false
    private var waiter: CheckedContinuation<Void, Never>?
    var entered: Bool { lock.withLock { seen } }
    func hold() async {
        await withCheckedContinuation { continuation in
            let ready = lock.withLock {
                seen = true
                if released { return true }
                waiter = continuation; return false
            }
            if ready { continuation.resume() }
        }
    }
    func release() {
        let old = lock.withLock {
            released = true; let old = waiter; waiter = nil; return old
        }
        old?.resume()
    }
}
private final class SharedAdmissionSamples: @unchecked Sendable {
    private let lock = NSLock()
    private let values: [NativeRuntimeCleanupState]
    private var index = 0
    init(_ values: [NativeRuntimeCleanupState]) { self.values = values }
    var count: Int { lock.withLock { index } }
    func next() -> NativeRuntimeCleanupState {
        lock.withLock { defer { index += 1 }; return values[min(index, values.count - 1)] }
    }
}
