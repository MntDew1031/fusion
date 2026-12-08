import Foundation
import XCTest
@testable import FusionMac

@MainActor
final class NativeStandaloneRuntimeRunTests: XCTestCase {
    func testRejectsPreparedRunForDifferentRequest() throws {
        let probe = StandalonePreparedProbe(cleanupState: .settled)
        let prepared = probe.makePrepared(requestID: "prepared-request")

        XCTAssertThrowsError(try NativeStandaloneRuntimeRun(
            requestID: "owner-request",
            selectionGeneration: 7,
            threadID: UUID(),
            prepared: prepared,
            didChange: { _ in XCTFail("A rejected owner changed state") }
        )) { error in
            XCTAssertEqual(
                error as? NativeRuntimeError,
                .invalidRequest("Prepared runtime ownership did not match the request.")
            )
        }
        XCTAssertEqual(probe.startCount, 0)
        XCTAssertEqual(probe.cancellationCount, 0)
        XCTAssertTrue(probe.cleanupModes.isEmpty)
        XCTAssertEqual(probe.acknowledgmentAttempts, 0)
    }

    func testNormalProducerReturnUsesFinishThenAcknowledgesAndReleasesOnce() async throws {
        let probe = StandalonePreparedProbe(cleanupState: .settled)
        let prepared = probe.makePrepared(requestID: "normal-return")
        let gate = StandaloneAsyncGate(description: "producer reached return gate")
        let run = try makeRun(requestID: "normal-return", prepared: prepared)

        let producer = try run.start {
            do { for try await _ in prepared.events() {} }
            catch { XCTFail("Prepared event stream failed: \(error)") }
            await gate.wait()
            probe.recordProducerReturn()
        }

        await fulfillment(of: [gate.entered], timeout: 3)
        XCTAssertEqual(run.producerState, .attached)
        XCTAssertTrue(probe.cleanupModes.isEmpty, "Cleanup began before the producer returned")
        XCTAssertEqual(probe.acknowledgmentAttempts, 0)
        XCTAssertEqual(run.blockingCleanupState, .pending)

        gate.open()
        await producer.value
        await fulfillment(of: [probe.acceptedAcknowledgment], timeout: 3)
        await assertEventually("normal run release") { run.isReleased }

        XCTAssertEqual(probe.startCount, 1)
        XCTAssertEqual(probe.cancellationCount, 0)
        XCTAssertEqual(probe.cleanupModes, [.finish])
        XCTAssertEqual(probe.acknowledgmentAttempts, 1)
        XCTAssertEqual(probe.acceptedAcknowledgments, 1)
        XCTAssertEqual(probe.order, [.producerReturned, .cleanup(.finish), .acknowledged])
        XCTAssertEqual(run.producerState, .joined)
        XCTAssertEqual(run.cleanupState, .settled)
        XCTAssertNil(run.blockingCleanupState)
    }

    func testStopBeforeStartSealsAndCancelsOnlyExactPreparedRun() async throws {
        let exactProbe = StandalonePreparedProbe(cleanupState: .pending)
        let decoyProbe = StandalonePreparedProbe(cleanupState: .settled)
        let prepared = exactProbe.makePrepared(requestID: "stop-before-start")
        let decoyPrepared = decoyProbe.makePrepared(requestID: "other-request")
        let run = try makeRun(requestID: "stop-before-start", prepared: prepared)

        run.requestCancellation()
        await fulfillment(of: [exactProbe.firstCleanup], timeout: 3)

        XCTAssertTrue(run.cancellationRequested)
        XCTAssertEqual(run.producerState, .sealed)
        XCTAssertEqual(exactProbe.startCount, 0)
        XCTAssertEqual(exactProbe.cancellationCount, 1)
        XCTAssertEqual(decoyProbe.cancellationCount, 0)
        XCTAssertEqual(decoyPrepared.requestID, "other-request")
        XCTAssertEqual(exactProbe.cleanupModes.first, .cancel)
        XCTAssertEqual(exactProbe.acknowledgmentAttempts, 0)
        XCTAssertFalse(run.isReleased)
        XCTAssertEqual(run.blockingCleanupState, .pending)
        XCTAssertThrowsError(try run.start({})) { error in
            XCTAssertEqual(error as? NativeRuntimeError, .cancelled)
        }

        exactProbe.setCleanupState(.settled)
        await fulfillment(of: [exactProbe.acceptedAcknowledgment], timeout: 3)
        await assertEventually("sealed run release") { run.isReleased }

        XCTAssertTrue(exactProbe.cleanupModes.allSatisfy { $0 == .cancel })
        XCTAssertEqual(exactProbe.acknowledgmentAttempts, 1)
        XCTAssertEqual(exactProbe.acceptedAcknowledgments, 1)
        XCTAssertNil(run.blockingCleanupState)
    }

    func testCancellationObservesCleanupWhileProducerIsHeldButWaitsForJoinToAcknowledge() async throws {
        let probe = StandalonePreparedProbe(cleanupState: .settled)
        let prepared = probe.makePrepared(requestID: "cancel-held-producer")
        let gate = StandaloneAsyncGate(description: "producer held after activation")
        let run = try makeRun(requestID: "cancel-held-producer", prepared: prepared)

        let producer = try run.start {
            do { for try await _ in prepared.events() {} }
            catch { XCTFail("Prepared event stream failed: \(error)") }
            await gate.wait()
            probe.recordProducerReturn()
        }
        await fulfillment(of: [gate.entered], timeout: 3)

        run.requestCancellation()
        await fulfillment(of: [probe.firstCleanup], timeout: 3)
        await assertEventually("cancel cleanup observation") { run.cleanupState == .settled }

        XCTAssertEqual(probe.cancellationCount, 1)
        XCTAssertFalse(probe.cleanupModes.isEmpty)
        XCTAssertTrue(probe.cleanupModes.allSatisfy { $0 == .cancel })
        XCTAssertEqual(run.producerState, .attached)
        XCTAssertEqual(probe.acknowledgmentAttempts, 0)
        XCTAssertFalse(run.isReleased)
        XCTAssertEqual(run.blockingCleanupState, .pending)

        gate.open()
        await producer.value
        await fulfillment(of: [probe.acceptedAcknowledgment], timeout: 3)
        await assertEventually("cancelled producer release") { run.isReleased }

        XCTAssertEqual(run.producerState, .joined)
        XCTAssertEqual(probe.acknowledgmentAttempts, 1)
        XCTAssertEqual(probe.acceptedAcknowledgments, 1)
        let order = probe.order
        XCTAssertEqual(order.first, .cleanup(.cancel))
        XCTAssertEqual(order.last, .acknowledged)
        XCTAssertLessThan(
            try XCTUnwrap(order.firstIndex(of: .cleanup(.cancel))),
            try XCTUnwrap(order.firstIndex(of: .producerReturned))
        )
        XCTAssertNil(run.blockingCleanupState)
    }

    func testOwnershipUnknownRemainsBlockingAndUnacknowledged() async throws {
        let probe = StandalonePreparedProbe(cleanupState: .ownershipUnknown)
        let prepared = probe.makePrepared(requestID: "unknown-ownership")
        let run = try makeRun(requestID: "unknown-ownership", prepared: prepared)

        let producer = try run.start {
            do { for try await _ in prepared.events() {} }
            catch { XCTFail("Prepared event stream failed: \(error)") }
            probe.recordProducerReturn()
        }
        await producer.value
        await fulfillment(of: [probe.firstCleanup], timeout: 3)
        await assertEventually("unknown cleanup observation") {
            run.producerState == .joined && run.cleanupState == .ownershipUnknown
        }

        XCTAssertEqual(probe.cleanupModes, [.finish])
        XCTAssertEqual(probe.acknowledgmentAttempts, 0)
        XCTAssertFalse(run.acknowledgmentPending)
        XCTAssertFalse(run.isReleased)
        XCTAssertEqual(run.blockingCleanupState, .ownershipUnknown)
    }

    func testPendingCleanupRemainsBlockingUntilSettlement() async throws {
        let probe = StandalonePreparedProbe(cleanupState: .pending)
        let prepared = probe.makePrepared(requestID: "pending-cleanup")
        let run = try makeRun(requestID: "pending-cleanup", prepared: prepared)

        let producer = try run.start {
            do { for try await _ in prepared.events() {} }
            catch { XCTFail("Prepared event stream failed: \(error)") }
            probe.recordProducerReturn()
        }
        await producer.value
        await fulfillment(of: [probe.firstCleanup], timeout: 3)
        await assertEventually("producer join while cleanup is pending") { run.producerState == .joined }

        XCTAssertEqual(run.cleanupState, .pending)
        XCTAssertEqual(run.blockingCleanupState, .pending)
        XCTAssertEqual(probe.acknowledgmentAttempts, 0)
        XCTAssertFalse(run.isReleased)

        probe.setCleanupState(.settled)
        await fulfillment(of: [probe.acceptedAcknowledgment], timeout: 3)
        await assertEventually("pending cleanup release") { run.isReleased }
        XCTAssertNil(run.blockingCleanupState)
    }

    func testRejectedAcknowledgmentStaysPendingAndRetriesWithoutEarlyRelease() async throws {
        let probe = StandalonePreparedProbe(cleanupState: .settled, acknowledgmentAllowed: false)
        let prepared = probe.makePrepared(requestID: "acknowledgment-retry")
        let run = try makeRun(requestID: "acknowledgment-retry", prepared: prepared)

        let producer = try run.start {
            do { for try await _ in prepared.events() {} }
            catch { XCTFail("Prepared event stream failed: \(error)") }
            probe.recordProducerReturn()
        }
        await producer.value
        await fulfillment(of: [probe.firstRejectedAcknowledgment], timeout: 3)
        await assertEventually("rejected acknowledgment state") { run.acknowledgmentPending }

        XCTAssertEqual(run.cleanupState, .settled)
        XCTAssertEqual(run.blockingCleanupState, .pending)
        XCTAssertEqual(probe.acceptedAcknowledgments, 0)
        XCTAssertFalse(run.isReleased)

        probe.setAcknowledgmentAllowed(true)
        await fulfillment(of: [probe.acceptedAcknowledgment], timeout: 3)
        await assertEventually("acknowledgment retry release") { run.isReleased }

        XCTAssertGreaterThanOrEqual(probe.acknowledgmentAttempts, 2)
        XCTAssertEqual(probe.acceptedAcknowledgments, 1)
        XCTAssertFalse(run.acknowledgmentPending)
        XCTAssertNil(run.blockingCleanupState)
    }

    func testContextAccountingRetainsOnlyExactRequestSnapshotAndPolicy() async throws {
        let policy = try makeContextPolicy(capacityTokens: 32_768, outputReserveTokens: 8_192)
        let progress = try NativeRuntimeContextProgress(phase: .ready, coveredCycles: 113, summaryRequests: 2)
        let charge = try NativeRuntimeContextCharge(
            reservedInputTokens: 32_768,
            reservedOutputTokens: 1_024,
            reported: NativeRuntimeTokenUsage(inputTokens: 31_000, outputTokens: 700, totalTokens: 31_700)
        )
        let exactSnapshot = NativeRuntimeContextAccountingSnapshot(
            requestID: "context-owner",
            policy: policy,
            progress: progress,
            charges: [charge, charge],
            finalReceipt: .confirmed,
            isFrozen: true
        )
        let foreignSnapshot = NativeRuntimeContextAccountingSnapshot(
            requestID: "foreign-request",
            policy: policy,
            progress: progress,
            charges: [charge, charge],
            finalReceipt: .confirmed,
            isFrozen: true
        )
        let exactProbe = StandalonePreparedProbe(cleanupState: .settled, contextAccounting: exactSnapshot)
        let foreignProbe = StandalonePreparedProbe(cleanupState: .settled, contextAccounting: foreignSnapshot)
        let exactRun = try makeRun(
            requestID: "context-owner",
            prepared: exactProbe.makePrepared(requestID: "context-owner")
        )
        let foreignRun = try makeRun(
            requestID: "context-foreign-owner",
            prepared: foreignProbe.makePrepared(requestID: "context-foreign-owner")
        )

        XCTAssertEqual(exactRun.contextAccountingSnapshot(), exactSnapshot)
        XCTAssertEqual(exactRun.contextAccountingSnapshot()?.requestID, exactRun.requestID)
        XCTAssertEqual(exactRun.contextAccountingSnapshot()?.policy?.capacityTokens, 32_768)
        XCTAssertEqual(exactRun.contextAccountingSnapshot()?.policy?.outputReserveTokens, 8_192)
        XCTAssertNil(foreignRun.contextAccountingSnapshot())

        exactRun.requestCancellation()
        foreignRun.requestCancellation()
        await fulfillment(
            of: [exactProbe.acceptedAcknowledgment, foreignProbe.acceptedAcknowledgment],
            timeout: 3
        )
        await assertEventually("accounting owner cleanup") {
            exactRun.isReleased && foreignRun.isReleased
        }
    }

    private func makeRun(
        requestID: String,
        prepared: NativePreparedRuntimeRun
    ) throws -> NativeStandaloneRuntimeRun {
        try NativeStandaloneRuntimeRun(
            requestID: requestID,
            selectionGeneration: 42,
            threadID: UUID(),
            prepared: prepared,
            didChange: { _ in }
        )
    }

    private func makeContextPolicy(
        capacityTokens: Int,
        outputReserveTokens: Int
    ) throws -> NativeRuntimeContextPolicy {
        let json = """
        {
          "version": 1,
          "capacityTokens": \(capacityTokens),
          "capacityProvenance": "manual",
          "outputReserveTokens": \(outputReserveTokens),
          "accountingPolicy": "estimated-openai-compatible-body-v1"
        }
        """
        return try JSONDecoder().decode(NativeRuntimeContextPolicy.self, from: Data(json.utf8))
    }

    private func assertEventually(
        _ description: String,
        file: StaticString = #filePath,
        line: UInt = #line,
        condition: @escaping @MainActor () -> Bool
    ) async {
        for _ in 0..<2_000 {
            if condition() { return }
            await Task.yield()
        }
        XCTFail("Timed out waiting for \(description)", file: file, line: line)
    }
}

private final class StandaloneAsyncGate: @unchecked Sendable {
    let entered: XCTestExpectation
    private let lock = NSLock()
    private var isOpen = false
    private var waiter: CheckedContinuation<Void, Never>?

    init(description: String) {
        entered = XCTestExpectation(description: description)
    }

    func wait() async {
        entered.fulfill()
        await withCheckedContinuation { continuation in
            let resumeImmediately = lock.withLock {
                if isOpen { return true }
                waiter = continuation
                return false
            }
            if resumeImmediately { continuation.resume() }
        }
    }

    func open() {
        let continuation = lock.withLock {
            isOpen = true
            let current = waiter
            waiter = nil
            return current
        }
        continuation?.resume()
    }
}

private final class StandalonePreparedProbe: @unchecked Sendable {
    enum OrderedEvent: Equatable {
        case producerReturned
        case cleanup(NativeRuntimeCleanupMode)
        case acknowledged
    }

    let firstCleanup = XCTestExpectation(description: "first cleanup observation")
    let firstRejectedAcknowledgment = XCTestExpectation(description: "first acknowledgment rejection")
    let acceptedAcknowledgment = XCTestExpectation(description: "cleanup acknowledgment accepted")

    private let lock = NSLock()
    private var configuredCleanupState: NativeRuntimeCleanupState
    private var configuredAcknowledgmentAllowed: Bool
    private let configuredContextAccounting: NativeRuntimeContextAccountingSnapshot?
    private var recordedStartCount = 0
    private var recordedCancellationCount = 0
    private var recordedCleanupModes: [NativeRuntimeCleanupMode] = []
    private var recordedAcknowledgmentAttempts = 0
    private var recordedAcceptedAcknowledgments = 0
    private var recordedOrder: [OrderedEvent] = []
    private var fulfilledFirstCleanup = false
    private var fulfilledFirstRejection = false
    private var fulfilledAcceptedAcknowledgment = false

    init(
        cleanupState: NativeRuntimeCleanupState,
        acknowledgmentAllowed: Bool = true,
        contextAccounting: NativeRuntimeContextAccountingSnapshot? = nil
    ) {
        configuredCleanupState = cleanupState
        configuredAcknowledgmentAllowed = acknowledgmentAllowed
        configuredContextAccounting = contextAccounting
    }

    var startCount: Int { lock.withLock { recordedStartCount } }
    var cancellationCount: Int { lock.withLock { recordedCancellationCount } }
    var cleanupModes: [NativeRuntimeCleanupMode] { lock.withLock { recordedCleanupModes } }
    var acknowledgmentAttempts: Int { lock.withLock { recordedAcknowledgmentAttempts } }
    var acceptedAcknowledgments: Int { lock.withLock { recordedAcceptedAcknowledgments } }
    var order: [OrderedEvent] { lock.withLock { recordedOrder } }

    func makePrepared(requestID: String) -> NativePreparedRuntimeRun {
        NativePreparedRuntimeRun(
            requestID: requestID,
            start: { [self] in
                lock.withLock { recordedStartCount += 1 }
                return AsyncThrowingStream { $0.finish() }
            },
            cancel: { [self] in
                lock.withLock { recordedCancellationCount += 1 }
            },
            cleanup: { [self] mode in
                observeCleanup(mode)
            },
            acknowledge: { [self] in
                acknowledge()
            },
            contextAccounting: { [self] in configuredContextAccounting }
        )
    }

    func setCleanupState(_ state: NativeRuntimeCleanupState) {
        lock.withLock { configuredCleanupState = state }
    }

    func setAcknowledgmentAllowed(_ allowed: Bool) {
        lock.withLock { configuredAcknowledgmentAllowed = allowed }
    }

    func recordProducerReturn() {
        lock.withLock { recordedOrder.append(.producerReturned) }
    }

    private func observeCleanup(_ mode: NativeRuntimeCleanupMode) -> NativeRuntimeCleanupState {
        let result = lock.withLock { () -> (NativeRuntimeCleanupState, Bool) in
            recordedCleanupModes.append(mode)
            recordedOrder.append(.cleanup(mode))
            let shouldFulfill = !fulfilledFirstCleanup
            fulfilledFirstCleanup = true
            return (configuredCleanupState, shouldFulfill)
        }
        if result.1 { firstCleanup.fulfill() }
        return result.0
    }

    private func acknowledge() -> Bool {
        let result = lock.withLock { () -> (Bool, Bool, Bool) in
            recordedAcknowledgmentAttempts += 1
            guard configuredAcknowledgmentAllowed else {
                let shouldFulfillRejection = !fulfilledFirstRejection
                fulfilledFirstRejection = true
                return (false, shouldFulfillRejection, false)
            }
            recordedAcceptedAcknowledgments += 1
            recordedOrder.append(.acknowledged)
            let shouldFulfillAcceptance = !fulfilledAcceptedAcknowledgment
            fulfilledAcceptedAcknowledgment = true
            return (true, false, shouldFulfillAcceptance)
        }
        if result.1 { firstRejectedAcknowledgment.fulfill() }
        if result.2 { acceptedAcknowledgment.fulfill() }
        return result.0
    }
}
