import Darwin
import Foundation
import XCTest
@testable import FusionMac

final class NativeCodexAccountCleanupReceiptTests: XCTestCase {
    func testTypedPendingAccountReceiptRetriesSameOriginalTransportToSettlement() async throws {
        let launch = try Self.launch()
        let transport = AccountCleanupReceiptTransport(states: [.pending, .settled])
        let account = NativeCodexAccountClient(launch: launch, transportFactory: { transport })
        addTeardownBlock { launch.lease.releaseAfterOwnedDrain() }

        try await account.prepare()
        let first = await account.disconnectState()
        XCTAssertEqual(first, .pending)
        let pending = await account.cleanupState
        XCTAssertEqual(pending, .pending)
        let second = await account.disconnectState()
        XCTAssertEqual(second, .settled)
        let booleanProjection = await account.disconnect()
        XCTAssertTrue(booleanProjection)
        let drainCount = await transport.drainCount
        XCTAssertEqual(drainCount, 2)
        let settled = await account.cleanupState
        XCTAssertEqual(settled, .settled)
    }

    func testTypedUnknownAccountReceiptStaysUnknownAfterLaterTransportSuccess() async throws {
        let launch = try Self.launch()
        let transport = AccountCleanupReceiptTransport(states: [.ownershipUnknown, .settled])
        let account = NativeCodexAccountClient(launch: launch, transportFactory: { transport })
        addTeardownBlock { launch.lease.releaseAfterOwnedDrain() }

        try await account.prepare()
        let first = await account.disconnectState()
        XCTAssertEqual(first, .ownershipUnknown)
        let retry = await account.disconnectState()
        XCTAssertEqual(retry, .ownershipUnknown)
        let booleanProjection = await account.disconnect()
        XCTAssertFalse(booleanProjection)
        let state = await account.cleanupState
        XCTAssertEqual(state, .ownershipUnknown)
        XCTAssertTrue(launch.lease.isHeld)
        let drainCount = await transport.drainCount
        XCTAssertEqual(drainCount, 1)
    }

    func testObservationStartsHeldDrainWithoutJoiningAndConcurrentDisconnectsShareIt() async throws {
        let launch = try Self.launch()
        let gate = AccountCleanupReceiptGate()
        let transport = AccountCleanupReceiptTransport(states: [.settled], gate: gate)
        let account = NativeCodexAccountClient(launch: launch, transportFactory: { transport })
        addTeardownBlock {
            await gate.release()
            launch.lease.releaseAfterOwnedDrain()
        }

        try await account.prepare()
        let observed = await account.observeDisconnectCleanup()
        XCTAssertEqual(observed, .pending)
        let gateEntered = expectation(description: "held transport drain starts")
        let entryWaiter = Task {
            await gate.entered()
            gateEntered.fulfill()
        }
        addTeardownBlock { entryWaiter.cancel() }
        guard await XCTWaiter.fulfillment(of: [gateEntered], timeout: 1) == .completed else {
            entryWaiter.cancel()
            await gate.release()
            XCTFail("Nonjoining observation did not start the transport drain")
            throw NativeCodexTransportError.timedOut
        }

        let firstReturnedEarly = expectation(description: "first typed disconnect returned while held")
        firstReturnedEarly.isInverted = true
        let secondReturnedEarly = expectation(description: "second typed disconnect returned while held")
        secondReturnedEarly.isInverted = true
        let firstReturned = expectation(description: "first typed disconnect returns")
        let secondReturned = expectation(description: "second typed disconnect returns")
        let earlyWindow = AccountCleanupReceiptObservationWindow()
        let first = Task {
            let state = await account.disconnectState()
            if earlyWindow.isOpen { firstReturnedEarly.fulfill() }
            firstReturned.fulfill()
            return state
        }
        let second = Task {
            let state = await account.disconnectState()
            if earlyWindow.isOpen { secondReturnedEarly.fulfill() }
            secondReturned.fulfill()
            return state
        }
        addTeardownBlock { first.cancel(); second.cancel() }

        await fulfillment(of: [firstReturnedEarly, secondReturnedEarly], timeout: 0.05)
        let pending = await account.cleanupState
        XCTAssertEqual(pending, .pending)
        let drainCountWhileHeld = await transport.drainCount
        XCTAssertEqual(drainCountWhileHeld, 1)

        earlyWindow.close()
        await gate.release()
        guard await XCTWaiter.fulfillment(of: [firstReturned, secondReturned], timeout: 1) == .completed else {
            first.cancel()
            second.cancel()
            XCTFail("Held typed disconnect did not return after transport release")
            throw NativeCodexTransportError.timedOut
        }
        let results = await (first.value, second.value)
        XCTAssertEqual(results.0, .settled)
        XCTAssertEqual(results.1, .settled)
        let settled = await account.cleanupState
        XCTAssertEqual(settled, .settled)
    }

    private static func launch() throws -> NativeCodexAccountLaunch {
        let descriptor = Darwin.open("/dev/null", O_RDONLY | O_CLOEXEC)
        guard descriptor >= 0 else { throw NativeCodexTransportError.launchFailed }
        return .init(arguments: [], directory: URL(fileURLWithPath: "/private/tmp"),
                     environment: [:], lease: NativeCodexStateLease(descriptor))
    }
}

private actor AccountCleanupReceiptTransport: NativeCodexAccountTransporting {
    private let eventsPair = AsyncStream<NativeCodexAccountEvent>.makeStream()
    private var states: [NativeRuntimeCleanupState]
    private var state: NativeRuntimeCleanupState = .pending
    private let gate: AccountCleanupReceiptGate?
    private(set) var drainCount = 0

    init(states: [NativeRuntimeCleanupState], gate: AccountCleanupReceiptGate? = nil) {
        self.states = states
        self.gate = gate
    }

    func prepare(launch: NativeCodexAccountLaunch) async throws {
        guard launch.lease.isHeld else { throw NativeCodexTransportError.cancelled }
    }
    func events() async -> AsyncStream<NativeCodexAccountEvent> { eventsPair.stream }
    func request(_ request: NativeCodexProtocol.Request, timeout: Duration) async throws -> Data {
        throw NativeCodexTransportError.invalidRequest
    }
    func textEvents(
        model: String, reasoningEffort: String? = nil, transcript: String, timeout: Duration, admission: NativeCodexAccountTextAdmission
    ) async throws -> AsyncThrowingStream<NativeCodexTextEvent, Error> {
        throw NativeCodexTransportError.invalidRequest
    }
    func cancelAndDrain() async -> Bool { await cancelAndDrainState() == .settled }
    var cleanupState: NativeRuntimeCleanupState { state }
    func cancelAndDrainState() async -> NativeRuntimeCleanupState {
        drainCount += 1
        state = .pending
        await gate?.wait()
        state = states.isEmpty ? state : states.removeFirst()
        if state != .pending { eventsPair.continuation.finish() }
        return state
    }
}

private actor AccountCleanupReceiptGate {
    private var released = false
    private var didEnter = false
    private var waiters = [CheckedContinuation<Void, Never>]()
    private var entryWaiters = [CheckedContinuation<Void, Never>]()

    func wait() async {
        didEnter = true
        entryWaiters.forEach { $0.resume() }
        entryWaiters.removeAll()
        guard !released else { return }
        await withCheckedContinuation { waiters.append($0) }
    }

    func entered() async {
        guard !didEnter, !released else { return }
        await withCheckedContinuation { entryWaiters.append($0) }
    }

    func release() {
        released = true
        waiters.forEach { $0.resume() }
        waiters.removeAll()
        entryWaiters.forEach { $0.resume() }
        entryWaiters.removeAll()
    }
}

private final class AccountCleanupReceiptObservationWindow: @unchecked Sendable {
    private let lock = NSLock()
    private var open = true

    var isOpen: Bool { lock.withLock { open } }
    func close() { lock.withLock { open = false } }
}
