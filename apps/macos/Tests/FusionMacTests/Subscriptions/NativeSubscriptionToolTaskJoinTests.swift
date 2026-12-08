import Foundation
import XCTest
@testable import FusionMac

final class NativeSubscriptionToolTaskJoinTests: XCTestCase {
    func testCancellationStartsPublisherDrainBeforeHeldPublishedWorkReturns() async throws {
        let roleGate = ToolTaskRoleGate(target: .work(1))
        let fixture = try ToolTaskJoinFixture(roleGate: roleGate)
        addTeardownBlock {
            await roleGate.release()
            _ = await fixture.session.cancelAndDrain()
            fixture.remove()
        }
        let submission = Task { try await fixture.session.submit(fixture.call()) }
        await fulfillment(of: [roleGate.entered], timeout: 3)
        XCTAssertEqual(fixture.publisher.publicationCount, 1)

        let returned = ToolTaskReturnProbe()
        let cancellation = Task {
            let result = await fixture.session.cancelAndDrain()
            returned.record()
            return result
        }
        try await waitUntil("publisher drain did not start while work root was held") {
            fixture.publisher.drainCallCount == 1
        }
        XCTAssertFalse(returned.didReturn)

        await roleGate.release()
        _ = await submission.result
        let result = await cancellation.value
        XCTAssertEqual(result, .settled)
        XCTAssertTrue(returned.didReturn)
        XCTAssertEqual(fixture.publisher.drainCallCount, 1)
    }

    func testConcurrentCancellationCallersJoinHeldTimeoutAndOnePublisherAttempt() async throws {
        let roleGate = ToolTaskRoleGate(target: .timeout)
        let fixture = try ToolTaskJoinFixture(roleGate: roleGate)
        addTeardownBlock {
            await roleGate.release()
            _ = await fixture.session.cancelAndDrain()
            fixture.remove()
        }
        try await fixture.session.submit(fixture.call())

        let firstReturn = ToolTaskReturnProbe()
        let secondReturn = ToolTaskReturnProbe()
        let first = Task {
            let result = await fixture.session.cancelAndDrain()
            firstReturn.record()
            return result
        }
        let second = Task {
            let result = await fixture.session.cancelAndDrain()
            secondReturn.record()
            return result
        }
        await fulfillment(of: [roleGate.entered], timeout: 3)
        try await waitUntil("shared publisher drain attempt did not start") {
            fixture.publisher.drainCallCount == 1
        }
        XCTAssertFalse(firstReturn.didReturn)
        XCTAssertFalse(secondReturn.didReturn)

        await roleGate.release()
        let firstResult = await first.value
        let secondResult = await second.value
        XCTAssertEqual(firstResult, .settled)
        XCTAssertEqual(secondResult, .settled)
        XCTAssertEqual(fixture.publisher.drainCallCount, 1)
    }

    func testDeadlineStartsOutsideCleanupWithoutPublishingOrJoiningOwnTimeoutRoot() async throws {
        let clock = ToolTaskTestClock()
        let roleGate = ToolTaskRoleGate(target: .timeout)
        let handlerGate = ToolTaskAsyncGate()
        let fixture = try ToolTaskJoinFixture(roleGate: roleGate, handlerGate: handlerGate, clock: clock)
        addTeardownBlock {
            await handlerGate.release()
            await roleGate.release()
            _ = await fixture.session.cancelAndDrain()
            fixture.remove()
        }
        let submission = Task { try await fixture.session.submit(fixture.call()) }
        await handlerGate.waitUntilEntered()
        try await waitUntil("budget timer did not register") { clock.sleeperCount >= 1 }

        clock.advance(to: .seconds(10))
        await fulfillment(of: [roleGate.entered], timeout: 3)
        try await waitUntil("expiry did not start its outside cleanup observer") {
            fixture.publisher.drainCallCount == 1
        }
        XCTAssertFalse(fixture.fence.authorize(grantID: fixture.fence.grantID))
        XCTAssertEqual(fixture.publisher.publicationCount, 0)

        await handlerGate.release()
        await roleGate.release()
        _ = await submission.result
        let result = await fixture.session.cancelAndDrain()
        XCTAssertEqual(result, .settled)
        XCTAssertEqual(fixture.publisher.publicationCount, 0)
    }

    func testNaturalFinishJoinsTimeoutWithoutCancellingSharedBudgetOrFence() async throws {
        let roleGate = ToolTaskRoleGate(target: .timeout)
        let fixture = try ToolTaskJoinFixture(roleGate: roleGate)
        addTeardownBlock {
            await roleGate.release()
            _ = await fixture.session.cancelAndDrain()
            fixture.remove()
        }
        try await fixture.session.submit(fixture.call())
        let returned = ToolTaskReturnProbe()
        let finishing = Task { () -> Result<Void, Error> in
            let result: Result<Void, Error>
            do {
                try await fixture.session.finishVendorTurn()
                result = .success(())
            } catch {
                result = .failure(error)
            }
            returned.record()
            return result
        }
        await fulfillment(of: [roleGate.entered], timeout: 3)

        XCTAssertFalse(returned.didReturn)
        XCTAssertTrue(fixture.fence.authorize(grantID: fixture.fence.grantID))
        XCTAssertNoThrow(try fixture.budget.check())
        await roleGate.release()
        let finishResult = await finishing.value
        try finishResult.get()

        XCTAssertTrue(fixture.fence.authorize(grantID: fixture.fence.grantID))
        XCTAssertNoThrow(try fixture.budget.check())
        try fixture.budget.finish()
        let end = await fixture.budget.waitForEnd()
        XCTAssertEqual(end, .finished)
    }

    func testCancellationDuringHeldNaturalFinishRevokesFenceAndRejectsFinish() async throws {
        let roleGate = ToolTaskRoleGate(target: .timeout)
        let fixture = try ToolTaskJoinFixture(roleGate: roleGate)
        addTeardownBlock {
            await roleGate.release()
            _ = await fixture.session.cancelAndDrain()
            fixture.remove()
        }
        try await fixture.session.submit(fixture.call())
        let finishReturn = ToolTaskReturnProbe()
        let finishing = Task { () -> Result<Void, Error> in
            let result: Result<Void, Error>
            do {
                try await fixture.session.finishVendorTurn()
                result = .success(())
            } catch {
                result = .failure(error)
            }
            finishReturn.record()
            return result
        }
        await fulfillment(of: [roleGate.entered], timeout: 3)

        finishing.cancel()
        try await waitUntil("finish caller cancellation did not revoke publication") {
            !fixture.fence.authorize(grantID: fixture.fence.grantID)
        }
        XCTAssertFalse(fixture.fence.authorize(grantID: fixture.fence.grantID))
        XCTAssertFalse(finishReturn.didReturn)

        await roleGate.release()
        let finishResult = await finishing.value
        switch finishResult {
        case .success:
            XCTFail("Cancelled natural finish was accepted")
        case .failure(let error):
            XCTAssertEqual(error as? NativeSubscriptionToolError, .stale)
        }
        let cancellationResult = await fixture.session.cancelAndDrain()
        XCTAssertEqual(cancellationResult, .settled)
    }

    private func waitUntil(_ message: String, _ predicate: () -> Bool) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(3))
        while !predicate() {
            guard ContinuousClock.now < deadline else {
                XCTFail(message)
                throw NativeSubscriptionToolError.limit
            }
            try await Task.sleep(for: .milliseconds(5))
        }
    }
}

private final class ToolTaskJoinFixture: @unchecked Sendable {
    let directory: URL
    let session: NativeSubscriptionToolSession
    let fence: NativeWorkspacePublicationFence
    let budget: NativeSubscriptionRunBudget
    let publisher = ToolTaskPublisherProbe()
    private let host: NativeAgentWorkspaceHost
    private let scope: NativeSubscriptionVendorScope
    private let clock: ToolTaskTestClock?

    init(roleGate: ToolTaskRoleGate, handlerGate: ToolTaskAsyncGate? = nil,
         clock: ToolTaskTestClock? = nil) throws {
        self.clock = clock
        directory = URL(fileURLWithPath: "/private/tmp/fusion-tool-task-join-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        try Data("joined fixture".utf8).write(to: directory.appendingPathComponent("a.txt"))
        let host = try NativeAgentWorkspaceHost(rootURL: directory)
        self.host = host
        let configuration = try NativeWorkspaceConfiguration(grantID: host.grantID, tools: ["readFile"])
        let workspace = try NativeWorkspaceRunBinding(configuration: configuration) { call, _ in
            await handlerGate?.wait()
            return await host.execute(call)
        }
        fence = workspace.publicationFence
        let budget = try NativeSubscriptionRunBudget(
            remaining: .seconds(10),
            clock: clock?.clock ?? .continuous,
            onExpiry: { workspace.publicationFence.revoke() }
        )
        self.budget = budget
        scope = .codex(session: UUID(), thread: try .init("thread"), turn: try .init("turn"))
        let capability = try NativeSubscriptionReadCapability(
            provider: .codex,
            verifiedVersion: NativeCodexProtocol.supportedVersion,
            transfer: .init(
                frameBytes: 4_194_304,
                replyBytesPerTurn: 16_777_216,
                maximumProjectedTextUTF16Units: 2_097_152
            )
        )
        let publisherProbe = publisher
        let publisher = NativeSubscriptionToolPublisher(
            prepare: { identity, projection in
                try NativeSubscriptionPreparedReply.encode(identity: identity, projection: projection)
            },
            publish: { reply, admission in
                try admission.perform { publisherProbe.recordPublication(reply.bytes) }
            },
            cancelAndDrain: { publisherProbe.recordDrain() }
        )
        session = try NativeSubscriptionToolSession(
            binding: .init(
                requestID: UUID().uuidString,
                subscriptionConnectionID: UUID().uuidString,
                workspace: workspace,
                isCurrent: { true }
            ),
            scope: scope,
            capability: capability,
            publisher: publisher,
            budget: budget,
            taskDidReturnBody: { await roleGate.holdIfTarget($0) }
        )
    }

    func call() throws -> NativeSubscriptionVendorCall {
        let call = try NativeSubscriptionOpaqueID("call-1")
        return .init(
            identity: .init(
                scope: scope,
                rpc: .integer(1),
                call: call,
                message: nil,
                outerControl: nil
            ),
            nativeToolName: "readFile",
            argumentsJSON: Data(#"{"path":"a.txt"}"#.utf8)
        )
    }

    func remove() {
        budget.cancel()
        clock?.close()
        try? FileManager.default.removeItem(at: directory)
    }
}

private actor ToolTaskGate {
    private var open = false
    private var waiters: [CheckedContinuation<Void, Never>] = []
    func wait() async { if !open { await withCheckedContinuation { waiters.append($0) } } }
    func release() {
        open = true
        let pending = waiters
        waiters.removeAll()
        pending.forEach { $0.resume() }
    }
}

private final class ToolTaskRoleGate: @unchecked Sendable {
    let entered = XCTestExpectation(description: "subscription tool task reached post-body hook")
    private let target: NativeSubscriptionToolTaskRole
    private let gate = ToolTaskGate()
    private let lock = NSLock()
    private var captured = false
    init(target: NativeSubscriptionToolTaskRole) { self.target = target }
    func holdIfTarget(_ role: NativeSubscriptionToolTaskRole) async {
        guard role == target else { return }
        let first = lock.withLock {
            guard !captured else { return false }
            captured = true
            return true
        }
        guard first else { return }
        entered.fulfill()
        await gate.wait()
    }
    func release() async { await gate.release() }
}

private actor ToolTaskAsyncGate {
    private var entered = false
    private var open = false
    private var entryWaiters: [CheckedContinuation<Void, Never>] = []
    private var releaseWaiters: [CheckedContinuation<Void, Never>] = []
    func wait() async {
        entered = true
        let observers = entryWaiters
        entryWaiters.removeAll()
        observers.forEach { $0.resume() }
        if !open { await withCheckedContinuation { releaseWaiters.append($0) } }
    }
    func waitUntilEntered() async {
        if !entered { await withCheckedContinuation { entryWaiters.append($0) } }
    }
    func release() {
        open = true
        let pending = releaseWaiters
        releaseWaiters.removeAll()
        pending.forEach { $0.resume() }
    }
}

private final class ToolTaskReturnProbe: @unchecked Sendable {
    private let lock = NSLock()
    private var returned = false
    var didReturn: Bool { lock.withLock { returned } }
    func record() { lock.withLock { returned = true } }
}

private final class ToolTaskPublisherProbe: @unchecked Sendable {
    private let lock = NSLock()
    private var publications: [Data] = []
    private var drains = 0
    var publicationCount: Int { lock.withLock { publications.count } }
    var drainCallCount: Int { lock.withLock { drains } }
    func recordPublication(_ value: Data) { lock.withLock { publications.append(value) } }
    func recordDrain() -> Bool { lock.withLock { drains += 1 }; return true }
}

/// Cancellation-resistant so expiry delivery is controlled only by advance().
private final class ToolTaskTestClock: @unchecked Sendable {
    private struct Sleeper {
        let deadline: Duration
        let continuation: CheckedContinuation<Void, Error>
    }
    private let lock = NSLock()
    private var now = Duration.zero
    private var closed = false
    private var sleepers: [Sleeper] = []
    var sleeperCount: Int { lock.withLock { sleepers.count } }
    var clock: NativeSubscriptionRunBudget.Clock {
        .init(
            now: { self.lock.withLock { self.now } },
            sleepUntil: { try await self.sleep(until: $0) }
        )
    }
    private func sleep(until deadline: Duration) async throws {
        try await withCheckedThrowingContinuation { continuation in
            let immediate = lock.withLock { () -> Result<Void, Error>? in
                if closed { return .failure(CancellationError()) }
                if now >= deadline { return .success(()) }
                sleepers.append(.init(deadline: deadline, continuation: continuation))
                return nil
            }
            if let immediate { continuation.resume(with: immediate) }
        }
    }
    func advance(to value: Duration) {
        let ready = lock.withLock {
            now = value
            let ready = sleepers.filter { $0.deadline <= value }
            sleepers.removeAll { $0.deadline <= value }
            return ready
        }
        ready.forEach { $0.continuation.resume() }
    }
    func close() {
        let pending = lock.withLock {
            closed = true
            let pending = sleepers
            sleepers.removeAll()
            return pending
        }
        pending.forEach { $0.continuation.resume(throwing: CancellationError()) }
    }
}
