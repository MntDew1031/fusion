import Foundation
import XCTest
@testable import FusionMac

final class NativeSubscriptionRunBudgetTests: XCTestCase {
    func testTrashPathEntersTheNativeMutationReviewPhase() throws {
        let budget = try NativeSubscriptionRunBudget(remaining: .seconds(30))
        defer { budget.cancel() }
        let token = UUID()
        try budget.beginCall(callID: "delete", token: token, toolName: "trashPath")
        try budget.beginApproval(callID: "delete", token: token)
        try budget.endApproval(callID: "delete", token: token)
        try budget.endCall(callID: "delete", token: token)
    }

    func testBrowserTransferReviewPreservesOnlyRemainingGenerationAfterNinetySeconds() throws {
        let clock = BudgetTestClock(), budget = try make(clock)
        defer { budget.cancel(); clock.close() }
        clock.advance(to: .seconds(100))
        let token = UUID()
        try budget.beginCall(callID: "browser-download", token: token, toolName: "browser_click")
        do { try budget.beginApproval(callID: "browser-download", token: token) }
        catch {
            XCTFail("Native browser transfer review was refused before its sheet could pause generation: \(error)")
            return
        }
        clock.advance(to: .seconds(190))
        XCTAssertEqual(try budget.remainingGeneration(), .seconds(20))
        try budget.endApproval(callID: "browser-download", token: token)
        try budget.endCall(callID: "browser-download", token: token)
        clock.advance(to: .seconds(209))
        XCTAssertEqual(try budget.remainingGeneration(), .seconds(1))
        clock.advance(to: .seconds(210))
        XCTAssertThrowsError(try budget.check())
    }

    func testSequentialBrowserReviewsKeepOriginalTransferCeiling() throws {
        let clock = BudgetTestClock(), budget = try make(clock)
        defer { budget.cancel(); clock.close() }
        clock.advance(to: .seconds(100))
        let token = UUID()
        try budget.beginCall(callID: "upload", token: token, toolName: "browser_click")
        try budget.beginApproval(callID: "upload", token: token, maximumDuration: .seconds(30))
        clock.advance(to: .seconds(120))
        try budget.endApproval(callID: "upload", token: token)
        clock.advance(to: .seconds(121))
        try budget.beginApproval(callID: "upload", token: token, maximumDuration: .seconds(600))
        clock.advance(to: .seconds(129))
        XCTAssertEqual(try budget.remainingGeneration(), .seconds(19))
        clock.advance(to: .seconds(130))
        XCTAssertThrowsError(try budget.endApproval(callID: "upload", token: token))
        XCTAssertThrowsError(try budget.check())
    }

    func testBrowserCallsWithoutReviewKeepGenerationDeadlineAndReviewCannotReviveStop() throws {
        let clock = BudgetTestClock(), budget = try make(clock)
        defer { budget.cancel(); clock.close() }
        let token = UUID()
        try budget.beginCall(callID: "navigate", token: token, toolName: "browser_navigate")
        clock.advance(to: .seconds(119))
        XCTAssertEqual(try budget.remainingGeneration(), .seconds(1))
        clock.advance(to: .seconds(120))
        XCTAssertThrowsError(try budget.beginApproval(callID: "navigate", token: token))
        let stopped = try NativeSubscriptionRunBudget(remaining: .seconds(120))
        let stoppedToken = UUID()
        try stopped.beginCall(callID: "stopped", token: stoppedToken, toolName: "browser_type")
        try stopped.beginApproval(callID: "stopped", token: stoppedToken)
        stopped.cancel()
        XCTAssertThrowsError(try stopped.endApproval(callID: "stopped", token: stoppedToken))
    }

    func testBrowserUploadReviewCountAndDeadlineAreBounded() throws {
        let clock = BudgetTestClock(), budget = try make(clock)
        defer { budget.cancel(); clock.close() }
        let token = UUID()
        try budget.beginCall(callID: "upload", token: token, toolName: "browser_click")
        XCTAssertThrowsError(try budget.beginApproval(callID: "upload", token: UUID()))
        XCTAssertThrowsError(try budget.beginApproval(callID: "foreign", token: token))
        XCTAssertThrowsError(try budget.beginApproval(callID: "upload", token: token, maximumDuration: .zero))
        XCTAssertThrowsError(try budget.beginApproval(callID: "upload", token: token, maximumDuration: .seconds(601)))
        for _ in 0..<16 {
            try budget.beginApproval(callID: "upload", token: token)
            try budget.endApproval(callID: "upload", token: token)
        }
        XCTAssertThrowsError(try budget.beginApproval(callID: "upload", token: token))
        try budget.endCall(callID: "upload", token: token)
        XCTAssertEqual(try budget.remainingGeneration(), .seconds(120))
    }

    func testInitialGenerationLimitAndTimerBeforeAnyTool() async throws {
        XCTAssertThrowsError(try NativeSubscriptionRunBudget(remaining: .zero))
        XCTAssertThrowsError(try NativeSubscriptionRunBudget(remaining: .seconds(121)))
        let calls = BudgetCounter()
        let budget = try NativeSubscriptionRunBudget(remaining: .milliseconds(40), onExpiry: { calls.increment() })
        let result = await budget.waitForEnd()
        XCTAssertEqual(result, .expired)
        XCTAssertEqual(calls.count, 1)
        XCTAssertThrowsError(try budget.check())
    }

    func testGenerationDebitSurvivesTwoSequentialReviewsWithoutRefill() throws {
        let clock = BudgetTestClock(), budget = try make(clock)
        defer { budget.cancel(); clock.close() }
        clock.advance(to: .seconds(20))
        let first = UUID()
        try budget.beginCall(callID: "first", token: first, toolName: "createFile")
        try budget.beginApproval(callID: "first", token: first)
        clock.advance(to: .seconds(320))
        XCTAssertEqual(try budget.remainingGeneration(), .seconds(100))
        try budget.endApproval(callID: "first", token: first)
        try budget.endCall(callID: "first", token: first)
        clock.advance(to: .seconds(350))
        let second = UUID()
        try budget.beginCall(callID: "second", token: second, toolName: "movePath")
        try budget.beginApproval(callID: "second", token: second)
        clock.advance(to: .seconds(900))
        try budget.endApproval(callID: "second", token: second)
        try budget.endCall(callID: "second", token: second)
        XCTAssertEqual(try budget.remainingGeneration(), .seconds(70))
        clock.advance(to: .seconds(969))
        XCTAssertEqual(try budget.remainingGeneration(), .seconds(1))
        clock.advance(to: .seconds(970))
        XCTAssertThrowsError(try budget.check())
    }

    func testStrictReviewCeilingExpiresSynchronouslyWithoutWaitingForTimer() async throws {
        let clock = BudgetTestClock(), calls = BudgetCounter()
        let budget = try make(clock, expiry: { calls.increment() })
        defer { budget.cancel(); clock.close() }
        let token = UUID()
        try budget.beginCall(callID: "review", token: token, toolName: "replaceFile")
        try budget.beginApproval(callID: "review", token: token)
        try await wait { clock.sleeperCount >= 2 }
        clock.advance(to: .milliseconds(599_999), wake: false)
        try budget.check()
        clock.advance(to: .seconds(600), wake: false)
        XCTAssertThrowsError(try budget.endApproval(callID: "review", token: token))
        XCTAssertEqual(calls.count, 1, "Admission must revoke immediately without a timer wake")
        assertEnd(await budget.waitForEnd(), .expired)
        XCTAssertThrowsError(try budget.beginApproval(callID: "review", token: token))
        XCTAssertEqual(calls.count, 1)
    }

    func testExpiredGenerationCannotBePausedOrRevived() async throws {
        let clock = BudgetTestClock(), calls = BudgetCounter()
        let budget = try make(clock, expiry: { calls.increment() })
        defer { budget.cancel(); clock.close() }
        let token = UUID()
        try budget.beginCall(callID: "late", token: token, toolName: "editFile")
        try await wait { clock.sleeperCount == 1 }
        clock.advance(to: .seconds(120), wake: false)
        XCTAssertThrowsError(try budget.beginApproval(callID: "late", token: token))
        XCTAssertEqual(calls.count, 1)
        XCTAssertThrowsError(try budget.remainingGeneration())
        budget.cancel()
        assertEnd(await budget.waitForEnd(), .expired)
    }

    func testWrongReadDuplicateAndOutOfOrderApprovalPhasesFailWithoutChangingClock() throws {
        let clock = BudgetTestClock(), budget = try make(clock)
        defer { budget.cancel(); clock.close() }
        let read = UUID()
        try budget.beginCall(callID: "read", token: read, toolName: "readFile")
        XCTAssertThrowsError(try budget.beginApproval(callID: "read", token: read))
        try budget.endCall(callID: "read", token: read)
        let write = UUID()
        try budget.beginCall(callID: "write", token: write, toolName: "createDirectory")
        XCTAssertThrowsError(try budget.endApproval(callID: "write", token: write))
        XCTAssertThrowsError(try budget.beginApproval(callID: "foreign", token: write))
        XCTAssertThrowsError(try budget.beginApproval(callID: "write", token: UUID()))
        try budget.beginApproval(callID: "write", token: write)
        XCTAssertThrowsError(try budget.beginApproval(callID: "write", token: write))
        XCTAssertThrowsError(try budget.endCall(callID: "write", token: write))
        XCTAssertThrowsError(try budget.finish())
        XCTAssertThrowsError(try budget.endApproval(callID: "foreign", token: write))
        clock.advance(to: .seconds(200))
        try budget.endApproval(callID: "write", token: write) // denial uses the same native completion phase
        XCTAssertThrowsError(try budget.endApproval(callID: "write", token: write))
        XCTAssertThrowsError(try budget.beginApproval(callID: "write", token: write))
        try budget.endCall(callID: "write", token: write)
        XCTAssertEqual(try budget.remainingGeneration(), .seconds(120))
        XCTAssertThrowsError(try budget.beginCall(callID: "write", token: UUID(), toolName: "createFile"))
        XCTAssertThrowsError(try budget.beginCall(callID: "new", token: write, toolName: "createFile"))
        XCTAssertThrowsError(try budget.beginCall(callID: "vendor-shell", token: UUID(), toolName: "shell"))
    }

    func testTwentyFourCallBoundAndNoTimerRefreshFromCallsOrChecks() throws {
        let clock = BudgetTestClock(), budget = try make(clock)
        defer { budget.cancel(); clock.close() }
        for index in 0..<24 {
            clock.advance(to: .seconds(index))
            let token = UUID(), name = "call-\(index)"
            try budget.beginCall(callID: name, token: token, toolName: "readFileRange")
            try budget.check()
            try budget.endCall(callID: name, token: token)
        }
        XCTAssertThrowsError(try budget.beginCall(callID: "overflow", token: UUID(), toolName: "searchFiles"))
        XCTAssertEqual(try budget.remainingGeneration(), .seconds(97))
    }

    func testCancelledOldTimersCannotExpireReviewOrResumedGeneration() async throws {
        let clock = BudgetTestClock(), calls = BudgetCounter()
        let budget = try make(clock, expiry: { calls.increment() })
        defer { budget.cancel(); clock.close() }
        try await wait { clock.sleeperCount == 1 }
        clock.advance(to: .seconds(20))
        let token = UUID()
        try budget.beginCall(callID: "one", token: token, toolName: "createFile")
        try budget.beginApproval(callID: "one", token: token)
        try await wait { clock.sleeperCount == 2 }
        clock.advance(to: .seconds(121), wake: false)
        clock.wakeOldest() // deliberately delivers a cancelled generation timer
        try budget.check()
        XCTAssertEqual(try budget.remainingGeneration(), .seconds(100))
        try budget.endApproval(callID: "one", token: token)
        try budget.endCall(callID: "one", token: token)
        try await wait { clock.sleeperCount == 2 }
        clock.advance(to: .seconds(220), wake: false)
        clock.wakeOldest() // deliberately delivers the cancelled review timer
        XCTAssertEqual(try budget.remainingGeneration(), .seconds(1))
        XCTAssertEqual(calls.count, 0)
        clock.advance(to: .seconds(221))
        assertEnd(await budget.waitForEnd(), .expired)
        XCTAssertEqual(calls.count, 1)
    }

    func testCancellationDuringReviewCannotBeResumedAndNotifiesAllObservers() async throws {
        let clock = BudgetTestClock(), calls = BudgetCounter()
        let budget = try make(clock, expiry: { calls.increment() })
        defer { clock.close() }
        let token = UUID()
        try budget.beginCall(callID: "one", token: token, toolName: "movePath")
        try budget.beginApproval(callID: "one", token: token)
        let first = Task { await budget.waitForEnd() }, second = Task { await budget.waitForEnd() }
        budget.cancel()
        XCTAssertThrowsError(try budget.endApproval(callID: "one", token: token))
        assertEnd(await first.value, .cancelled)
        assertEnd(await second.value, .cancelled)
        XCTAssertEqual(calls.count, 0, "Explicit cancellation is distinct from budget expiry")
    }

    func testCancelledObserverDoesNotCancelSharedBudgetAndFinishDoesNotExpire() async throws {
        let clock = BudgetTestClock(), calls = BudgetCounter()
        let budget = try make(clock, expiry: { calls.increment() })
        defer { clock.close() }
        let observer = Task { await budget.waitForEnd() }
        observer.cancel()
        assertEnd(await observer.value, .cancelled)
        try budget.check()
        try budget.finish()
        XCTAssertThrowsError(try budget.check())
        assertEnd(await budget.waitForEnd(), .finished)
        budget.cancel()
        assertEnd(await budget.waitForEnd(), .finished)
        XCTAssertEqual(calls.count, 0)
    }

    func testTwoCommandReviewsAndExecutionsPreserveTotalGenerationWithoutRefill() throws {
        let clock = BudgetTestClock(), budget = try make(clock)
        defer { budget.cancel(); clock.close() }
        let first = UUID(), second = UUID()
        clock.advance(to: .seconds(10))
        try budget.beginCall(callID: "first", token: first, toolName: "runCommand")
        try budget.beginApproval(callID: "first", token: first)
        clock.advance(to: .seconds(310))
        try budget.endApproval(callID: "first", token: first)
        clock.advance(to: .seconds(320))
        try budget.beginExecution(callID: "first", token: first)
        clock.advance(to: .seconds(440))
        XCTAssertEqual(try budget.remainingGeneration(), .seconds(100))
        try budget.endExecution(callID: "first", token: first)
        try budget.endCall(callID: "first", token: first)
        clock.advance(to: .seconds(460))
        try budget.beginCall(callID: "second", token: second, toolName: "runCommand")
        try budget.beginApproval(callID: "second", token: second)
        clock.advance(to: .seconds(1000))
        try budget.endApproval(callID: "second", token: second)
        clock.advance(to: .seconds(1010))
        try budget.beginExecution(callID: "second", token: second)
        clock.advance(to: .seconds(1134))
        XCTAssertEqual(try budget.remainingGeneration(), .seconds(70))
        try budget.endExecution(callID: "second", token: second)
        try budget.endCall(callID: "second", token: second)
        clock.advance(to: .seconds(1203))
        XCTAssertEqual(try budget.remainingGeneration(), .seconds(1))
        clock.advance(to: .seconds(1204))
        XCTAssertThrowsError(try budget.check())
    }

    func testExecutionRequiresExactCommandAndCompletedNativeReviewOnce() throws {
        let clock = BudgetTestClock(), budget = try make(clock)
        defer { budget.cancel(); clock.close() }
        for name in ["readFile", "createFile"] {
            let token = UUID()
            try budget.beginCall(callID: name, token: token, toolName: name)
            if name == "createFile" {
                try budget.beginApproval(callID: name, token: token)
                try budget.endApproval(callID: name, token: token)
            }
            XCTAssertThrowsError(try budget.beginExecution(callID: name, token: token))
            try budget.endCall(callID: name, token: token)
        }
        let token = UUID()
        try budget.beginCall(callID: "command", token: token, toolName: "runCommand")
        XCTAssertThrowsError(try budget.beginExecution(callID: "command", token: token))
        XCTAssertThrowsError(try budget.endExecution(callID: "command", token: token))
        try budget.beginApproval(callID: "command", token: token)
        XCTAssertThrowsError(try budget.beginExecution(callID: "command", token: token))
        try budget.endApproval(callID: "command", token: token)
        XCTAssertThrowsError(try budget.beginExecution(callID: "foreign", token: token))
        XCTAssertThrowsError(try budget.beginExecution(callID: "command", token: UUID()))
        try budget.beginExecution(callID: "command", token: token)
        XCTAssertThrowsError(try budget.beginExecution(callID: "command", token: token))
        XCTAssertThrowsError(try budget.beginApproval(callID: "command", token: token))
        XCTAssertThrowsError(try budget.endApproval(callID: "command", token: token))
        XCTAssertThrowsError(try budget.endCall(callID: "command", token: token))
        XCTAssertThrowsError(try budget.finish())
        XCTAssertThrowsError(try budget.endExecution(callID: "foreign", token: token))
        XCTAssertThrowsError(try budget.endExecution(callID: "command", token: UUID()))
        try budget.endExecution(callID: "command", token: token)
        XCTAssertThrowsError(try budget.endExecution(callID: "command", token: token))
        XCTAssertThrowsError(try budget.beginExecution(callID: "command", token: token))
        XCTAssertThrowsError(try budget.beginApproval(callID: "command", token: token))
        try budget.endCall(callID: "command", token: token)
        XCTAssertThrowsError(try budget.beginCall(callID: "command", token: UUID(), toolName: "runCommand"))
        // A declined native review ends without entering execution. The budget
        // deliberately does not replace the native handler's approval decision.
        let declined = UUID()
        try budget.beginCall(callID: "declined", token: declined, toolName: "runCommand")
        try budget.beginApproval(callID: "declined", token: declined)
        try budget.endApproval(callID: "declined", token: declined)
        try budget.endCall(callID: "declined", token: declined)
        XCTAssertThrowsError(try budget.beginExecution(callID: "declined", token: declined))
        try budget.finish()
    }

    func testCommandReviewAndExecutionHaveStrictIndependentCeilingsAndSynchronousExpiry() async throws {
        for duringExecution in [false, true] {
            let clock = BudgetTestClock(), calls = BudgetCounter()
            let budget = try make(clock, expiry: { calls.increment() })
            defer { budget.cancel(); clock.close() }
            let token = UUID()
            try budget.beginCall(callID: "command", token: token, toolName: "runCommand")
            try budget.beginApproval(callID: "command", token: token)
            if duringExecution {
                try budget.endApproval(callID: "command", token: token)
                try budget.beginExecution(callID: "command", token: token)
            }
            let ceiling = Duration.seconds(duringExecution ? 125 : 600)
            clock.advance(to: ceiling - .milliseconds(1), wake: false)
            try budget.check()
            XCTAssertEqual(try budget.remainingGeneration(), .seconds(120))
            clock.advance(to: ceiling, wake: false)
            if duringExecution { XCTAssertThrowsError(try budget.endExecution(callID: "command", token: token)) }
            else { XCTAssertThrowsError(try budget.endApproval(callID: "command", token: token)) }
            XCTAssertEqual(calls.count, 1, "Native revocation must not depend on a scheduled timer wake")
            assertEnd(await budget.waitForEnd(), .expired)
            XCTAssertThrowsError(try budget.beginExecution(callID: "command", token: token))
            XCTAssertThrowsError(try budget.endCall(callID: "command", token: token))
            XCTAssertEqual(calls.count, 1)
        }
    }

    func testExpiredResumedGenerationCannotEnterCommandExecution() throws {
        let clock = BudgetTestClock(), calls = BudgetCounter()
        let budget = try make(clock, expiry: { calls.increment() })
        defer { budget.cancel(); clock.close() }
        let token = UUID()
        clock.advance(to: .seconds(119))
        try budget.beginCall(callID: "command", token: token, toolName: "runCommand")
        try budget.beginApproval(callID: "command", token: token)
        clock.advance(to: .seconds(200))
        try budget.endApproval(callID: "command", token: token)
        clock.advance(to: .seconds(201), wake: false)
        XCTAssertThrowsError(try budget.beginExecution(callID: "command", token: token))
        XCTAssertEqual(calls.count, 1)
    }

    func testExecutionCancellationCannotReviveAndObserverCancellationCannotStopExecution() async throws {
        let clock = BudgetTestClock(), calls = BudgetCounter()
        let budget = try make(clock, expiry: { calls.increment() })
        defer { clock.close() }
        let token = UUID()
        try budget.beginCall(callID: "command", token: token, toolName: "runCommand")
        try budget.beginApproval(callID: "command", token: token)
        try budget.endApproval(callID: "command", token: token)
        try budget.beginExecution(callID: "command", token: token)
        let observer = Task { await budget.waitForEnd() }
        observer.cancel()
        assertEnd(await observer.value, .cancelled)
        try budget.check()
        budget.cancel()
        XCTAssertThrowsError(try budget.endExecution(callID: "command", token: token))
        XCTAssertThrowsError(try budget.beginExecution(callID: "command", token: token))
        XCTAssertThrowsError(try budget.finish())
        assertEnd(await budget.waitForEnd(), .cancelled)
        XCTAssertEqual(calls.count, 0)
    }

    func testStaleTimersCannotExpireExecutionOrItsResumedGeneration() async throws {
        let clock = BudgetTestClock(), calls = BudgetCounter()
        let budget = try make(clock, expiry: { calls.increment() })
        defer { budget.cancel(); clock.close() }
        try await wait { clock.sleeperCount == 1 }
        let token = UUID()
        clock.advance(to: .seconds(20))
        try budget.beginCall(callID: "command", token: token, toolName: "runCommand")
        try budget.beginApproval(callID: "command", token: token)
        try await wait { clock.sleeperCount == 2 }
        clock.advance(to: .seconds(200), wake: false)
        try budget.endApproval(callID: "command", token: token)
        try await wait { clock.sleeperCount == 3 }
        clock.advance(to: .seconds(210), wake: false)
        try budget.beginExecution(callID: "command", token: token)
        try await wait { clock.sleeperCount == 4 }
        clock.advance(to: .seconds(334), wake: false)
        clock.wakeOldest() // generation deadline120
        clock.wakeOldest() // review deadline620 (cancelled early wake)
        clock.wakeOldest() // resumed generation deadline300
        XCTAssertEqual(try budget.remainingGeneration(), .seconds(90))
        try budget.endExecution(callID: "command", token: token)
        try budget.endCall(callID: "command", token: token)
        try await wait { clock.sleeperCount == 2 }
        clock.advance(to: .seconds(336), wake: false)
        clock.wakeOldest() // old execution deadline335 cannot expire successor
        XCTAssertEqual(try budget.remainingGeneration(), .seconds(88))
        XCTAssertEqual(calls.count, 0)
        clock.advance(to: .seconds(424))
        assertEnd(await budget.waitForEnd(), .expired)
        XCTAssertEqual(calls.count, 1)
    }

    private func assertEnd(_ actual: NativeSubscriptionRunBudget.End, _ expected: NativeSubscriptionRunBudget.End) {
        XCTAssertEqual(actual, expected)
    }

    private func make(_ clock: BudgetTestClock, expiry: @escaping @Sendable () -> Void = {}) throws -> NativeSubscriptionRunBudget {
        try .init(remaining: .seconds(120), clock: clock.clock, onExpiry: expiry)
    }
    private func wait(_ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(2))
        while !condition() {
            guard ContinuousClock.now < deadline else { XCTFail("Budget test clock did not arm"); throw NativeSubscriptionToolError.limit }
            try await Task.sleep(for: .milliseconds(1))
        }
    }
}

private final class BudgetCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var value = 0
    var count: Int { lock.withLock { value } }
    func increment() { lock.withLock { value += 1 } }
}

/// Intentionally ignores task cancellation so tests can deliver stale timer
/// wakes. close() releases every continuation and rejects later sleepers.
private final class BudgetTestClock: @unchecked Sendable {
    private struct Sleeper { let deadline: Duration; let continuation: CheckedContinuation<Void, Error> }
    private let lock = NSLock()
    private var now = Duration.zero
    private var closed = false
    private var sleepers: [Sleeper] = []
    var sleeperCount: Int { lock.withLock { sleepers.count } }
    var clock: NativeSubscriptionRunBudget.Clock {
        .init(now: { self.lock.withLock { self.now } }, sleepUntil: { try await self.sleep(until: $0) })
    }
    private func sleep(until: Duration) async throws {
        try await withCheckedThrowingContinuation { continuation in
            let immediate: Result<Void, Error>? = lock.withLock {
                if closed { return .failure(CancellationError()) }
                if now >= until { return .success(()) }
                sleepers.append(.init(deadline: until, continuation: continuation))
                return nil
            }
            if let immediate { continuation.resume(with: immediate) }
        }
    }
    func advance(to value: Duration, wake: Bool = true) {
        let ready = lock.withLock {
            now = value
            guard wake else { return [Sleeper]() }
            let ready = sleepers.filter { $0.deadline <= value }
            sleepers.removeAll { $0.deadline <= value }
            return ready
        }
        ready.forEach { $0.continuation.resume() }
    }
    func wakeOldest() {
        let first = lock.withLock { sleepers.isEmpty ? nil : sleepers.removeFirst() }
        first?.continuation.resume()
    }
    func close() {
        let pending = lock.withLock { closed = true; let all = sleepers; sleepers.removeAll(); return all }
        pending.forEach { $0.continuation.resume(throwing: CancellationError()) }
    }
}
