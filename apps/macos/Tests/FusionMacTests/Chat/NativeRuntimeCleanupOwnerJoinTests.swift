import Foundation
import XCTest
@testable import FusionMac

final class NativeRuntimeCleanupOwnerJoinTests: XCTestCase {
    func testInitialJoinWakesAllWaitersAndPreservesPendingPhysicalState() async {
        let taskGate = CleanupOwnerTaskGate()
        let waiterEntries = CleanupOwnerWaiterEntries()
        let observation = CleanupOwnerObservation()
        let owner = NativeRuntimeCleanupOwner()
        let ownedTask = Task {
            await taskGate.hold()
            observation.markTaskReturned()
        }
        await taskGate.waitUntilEntered()
        owner.begin(tasks: [ownedTask]) { observation.state }

        let first = Task {
            waiterEntries.recordEntry()
            await owner.waitForInitialJoin()
            return (observation.taskReturned, owner.state)
        }
        let second = Task {
            waiterEntries.recordEntry()
            await owner.waitForInitialJoin()
            return (observation.taskReturned, owner.state)
        }
        await waiterEntries.waitUntilCount(2)
        await taskGate.release()

        let firstResult = await first.value
        let secondResult = await second.value
        XCTAssertTrue(firstResult.0)
        XCTAssertTrue(secondResult.0)
        XCTAssertEqual(firstResult.1, .pending)
        XCTAssertEqual(secondResult.1, .pending)

        // Once the original task snapshot has joined, repeated callers return
        // while the independent physical observation remains genuinely pending.
        await owner.waitForInitialJoin()
        await owner.waitForInitialJoin()
        XCTAssertEqual(owner.state, .pending)

        observation.setState(.settled)
        XCTAssertEqual(owner.state, .settled)
    }
}

private actor CleanupOwnerTaskGate {
    private var entered = false
    private var released = false
    private var entryWaiters: [CheckedContinuation<Void, Never>] = []
    private var releaseWaiters: [CheckedContinuation<Void, Never>] = []

    func hold() async {
        entered = true
        let waiters = entryWaiters
        entryWaiters.removeAll()
        waiters.forEach { $0.resume() }
        if !released {
            await withCheckedContinuation { releaseWaiters.append($0) }
        }
    }

    func waitUntilEntered() async {
        if !entered {
            await withCheckedContinuation { entryWaiters.append($0) }
        }
    }

    func release() {
        released = true
        let waiters = releaseWaiters
        releaseWaiters.removeAll()
        waiters.forEach { $0.resume() }
    }
}

private final class CleanupOwnerWaiterEntries: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    private var waiters: [(Int, CheckedContinuation<Void, Never>)] = []

    func recordEntry() {
        let ready = lock.withLock { () -> [CheckedContinuation<Void, Never>] in
            count += 1
            let ready = waiters.filter { $0.0 <= count }.map { $0.1 }
            waiters.removeAll { $0.0 <= count }
            return ready
        }
        ready.forEach { $0.resume() }
    }

    func waitUntilCount(_ expected: Int) async {
        await withCheckedContinuation { continuation in
            let ready = lock.withLock {
                if count >= expected { return true }
                waiters.append((expected, continuation))
                return false
            }
            if ready { continuation.resume() }
        }
    }
}

private final class CleanupOwnerObservation: @unchecked Sendable {
    private let lock = NSLock()
    private var current: NativeRuntimeCleanupState = .pending
    private var returned = false

    var state: NativeRuntimeCleanupState { lock.withLock { current } }
    var taskReturned: Bool { lock.withLock { returned } }
    func markTaskReturned() { lock.withLock { returned = true } }
    func setState(_ state: NativeRuntimeCleanupState) { lock.withLock { current = state } }
}
