import Darwin
import Foundation
import XCTest
@testable import FusionMac

final class NativeCodexAccountTextOwnershipTests: XCTestCase {
    func testPreparedCancellationSealsHeldNativeAttachmentWithoutCancellingCallerTask() async throws {
        let gate = AccountTextGate()
        // The attachment gate deliberately ignores cancellation until released.
        let heldTransport = AccountTextTransport(attachmentGate: gate)
        let launch = accountTextLaunch()
        let owner = NativeCodexAccountClient(launch: launch, transportFactory: { heldTransport })
        addTeardownBlock { await gate.release(); _ = await owner.disconnect() }
        try await owner.prepare()
        let admission = NativeCodexPreparedNativeAdmission()
        let account: any NativeCodexAccountConnecting = owner
        let starting = Task {
            try await account.preparedTextEvents(model: "fixture-model", transcript: "[]",
                timeout: .seconds(5), admission: admission)
        }
        await gate.entered()
        admission.cancel()
        XCTAssertFalse(starting.isCancelled, "The shared cancellation gate must seal native admission independently")
        XCTAssertEqual(heldTransport.businessStarts, 0)
        await gate.release()
        do { _ = try await starting.value; XCTFail("A sealed activation returned a native stream") }
        catch { XCTAssertEqual(error as? NativeCodexTransportError, .cancelled) }
        try await waitUntil("Prepared attachment cancellation did not release the exact lease") { !launch.lease.isHeld }
        XCTAssertEqual(heldTransport.businessStarts, 0)
        XCTAssertEqual(heldTransport.drainCount, 1)
    }

    func testPreparedReceiptWaitsForOriginalForwarderBeforeReportingSettled() async throws {
        let gate = AccountTextRoleGate(target: .forwarder)
        let transport = AccountTextTransport(), launch = accountTextLaunch()
        let owner = NativeCodexAccountClient(launch: launch, transportFactory: { transport },
            textTaskDidReturnBody: { await gate.holdIfTarget($0) })
        addTeardownBlock { await gate.release(); _ = await owner.disconnect() }
        try await owner.prepare()
        let admission = NativeCodexPreparedNativeAdmission()
        let original = try await owner.preparedTextEvents(model: "fixture-model", transcript: "[]",
            timeout: .seconds(5), admission: admission)
        let streamProbe = AccountTextStreamProbe()
        let streamDone = expectation(description: "prepared stream returned")
        let producer = consume(original.events, into: streamProbe, completion: streamDone)
        let receiptProbe = AccountTextBoolProbe()
        let receipt = Task {
            let state = await original.waitForSettlement()
            receiptProbe.record(state == .settled)
            return state
        }
        await fulfillment(of: [gate.entered], timeout: 2)
        XCTAssertFalse(receiptProbe.returned)
        XCTAssertFalse(streamProbe.returned)
        await assertBusy(owner)
        await gate.release()
        let settled = await receipt.value
        XCTAssertEqual(settled, .settled)
        await fulfillment(of: [streamDone], timeout: 2)
        await producer.value
        XCTAssertEqual(streamProbe.events, expectedAccountText)
        XCTAssertEqual(transport.drainCount, 0)
        admission.finish()
        var successor = [NativeCodexTextEvent]()
        for try await event in try await owner.textEvents(model: "fixture-model", transcript: "[]", timeout: .seconds(5)) {
            successor.append(event)
        }
        admission.cancel()
        XCTAssertEqual(successor, expectedAccountText)
        XCTAssertEqual(transport.drainCount, 0, "A completed original admission must not drain a successor")
    }

    func testAlreadyCancelledPreparedAdmissionRejectsThroughProtocolWitnessWithoutNativeWork() async throws {
        let transport = AccountTextTransport(), launch = accountTextLaunch()
        let owner = NativeCodexAccountClient(launch: launch, transportFactory: { transport })
        addTeardownBlock { _ = await owner.disconnect() }
        try await owner.prepare()
        let account: any NativeCodexAccountConnecting = owner
        let admission = NativeCodexPreparedNativeAdmission(); admission.cancel()
        do {
            _ = try await account.preparedTextEvents(model: "fixture-model", transcript: "[]",
                timeout: .seconds(5), admission: admission)
            XCTFail("A pre-cancelled prepared run entered native work")
        } catch { XCTAssertEqual(error as? NativeRuntimeError, .cancelled) }
        XCTAssertEqual(transport.businessStarts, 0)
    }

    func testCancellationBeforeHeldTransportAttachmentStartsNoNativeBusiness() async throws {
        let attachmentGate = AccountTextGate()
        let transport = AccountTextTransport(attachmentGate: attachmentGate)
        let launch = accountTextLaunch()
        let owner = NativeCodexAccountClient(launch: launch, transportFactory: { transport })
        addTeardownBlock {
            await attachmentGate.release()
            _ = await owner.disconnect()
        }
        try await owner.prepare()

        let starting = Task {
            try await owner.textEvents(model: "fixture-model", transcript: "[]", timeout: .seconds(5))
        }
        await attachmentGate.entered()
        starting.cancel()

        let admission = try XCTUnwrap(transport.latestAdmission)
        XCTAssertFalse(admission.hasNativeAttachment)
        XCTAssertEqual(transport.businessStarts, 0)

        await attachmentGate.release()
        do {
            _ = try await starting.value
            XCTFail("A cancelled pre-attachment activation returned a stream")
        } catch {
            XCTAssertEqual(error as? NativeCodexTransportError, .cancelled)
        }
        try await waitUntil("cancelled activation did not drain") { transport.drainCount == 1 }
        XCTAssertFalse(transport.lastAttachmentSucceeded)
        XCTAssertEqual(transport.businessStarts, 0)
        try await waitUntil("cancelled activation retained the account lease after exact cleanup") {
            !launch.lease.isHeld
        }

        let stopped = await owner.disconnect()
        XCTAssertTrue(stopped)
        XCTAssertFalse(launch.lease.isHeld)
    }

    func testCancellationWinsHeldActivationTransportFailure() async throws {
        let attachmentGate = AccountTextGate()
        let transport = AccountTextTransport(
            attachmentGate: attachmentGate,
            forcedPreAttachmentError: .childExited
        )
        let launch = accountTextLaunch()
        let owner = NativeCodexAccountClient(launch: launch, transportFactory: { transport })
        addTeardownBlock {
            await attachmentGate.release()
            _ = await owner.disconnect()
        }
        try await owner.prepare()

        let starting = Task {
            try await owner.textEvents(model: "fixture-model", transcript: "[]", timeout: .seconds(5))
        }
        await attachmentGate.entered()
        starting.cancel()
        let admission = try XCTUnwrap(transport.latestAdmission)
        XCTAssertEqual(admission.failure, .cancelled)

        await attachmentGate.release()
        do {
            _ = try await starting.value
            XCTFail("Cancelled activation returned a stream after its transport failed")
        } catch {
            XCTAssertEqual(error as? NativeCodexTransportError, .cancelled,
                           "The later transport failure replaced the admission's first cause")
        }
        try await waitUntil("cancelled failing activation did not drain") { transport.drainCount == 1 }
        XCTAssertFalse(transport.lastAttachmentSucceeded)
        XCTAssertEqual(transport.businessStarts, 0)
        try await waitUntil("cancelled failing activation retained its lease") { !launch.lease.isHeld }
    }

    func testHeldActivationRootKeepsLeaseUntilDisconnectJoinsIt() async throws {
        let roleGate = AccountTextRoleGate(target: .activation)
        let transport = AccountTextTransport()
        let launch = accountTextLaunch()
        let owner = NativeCodexAccountClient(
            launch: launch,
            transportFactory: { transport },
            textTaskDidReturnBody: { await roleGate.holdIfTarget($0) }
        )
        addTeardownBlock {
            await roleGate.release()
            _ = await owner.disconnect()
        }
        try await owner.prepare()

        let starting = Task {
            try await owner.textEvents(model: "fixture-model", transcript: "[]", timeout: .seconds(5))
        }
        await fulfillment(of: [roleGate.entered], timeout: 2)
        let admission = try XCTUnwrap(transport.latestAdmission)
        XCTAssertTrue(admission.hasNativeAttachment)
        XCTAssertEqual(transport.businessStarts, 1)

        let stoppedProbe = AccountTextBoolProbe()
        let stopping = Task {
            let stopped = await owner.disconnect()
            stoppedProbe.record(stopped)
            return stopped
        }
        try await waitUntil("disconnect did not begin draining the attached transport") {
            transport.drainCount == 1
        }
        XCTAssertFalse(stoppedProbe.returned, "Disconnect returned before the exact activation wrapper returned")
        XCTAssertTrue(launch.lease.isHeld, "Disconnect released the account lease while activation was retained")

        await roleGate.release()
        do {
            _ = try await starting.value
            XCTFail("Disconnected activation returned a stream")
        } catch {
            XCTAssertEqual(error as? NativeCodexTransportError, .cancelled)
        }
        let stopped = await stopping.value
        XCTAssertTrue(stopped)
        XCTAssertFalse(launch.lease.isHeld)
    }

    func testHeldForwarderBuffersCompletionAndKeepsSameAccountBusyUntilReturn() async throws {
        let roleGate = AccountTextRoleGate(target: .forwarder)
        let transport = AccountTextTransport()
        let launch = accountTextLaunch()
        let owner = NativeCodexAccountClient(
            launch: launch,
            transportFactory: { transport },
            textTaskDidReturnBody: { await roleGate.holdIfTarget($0) }
        )
        addTeardownBlock {
            await roleGate.release()
            _ = await owner.disconnect()
        }
        try await owner.prepare()

        let firstProbe = AccountTextStreamProbe()
        let firstDone = expectation(description: "first account text stream returned")
        let firstProducer = consume(
            try await owner.textEvents(model: "fixture-model", transcript: "[]", timeout: .seconds(5)),
            into: firstProbe,
            completion: firstDone
        )
        await fulfillment(of: [roleGate.entered], timeout: 2)

        XCTAssertFalse(firstProbe.returned)
        XCTAssertFalse(firstProbe.events.contains { if case .completed = $0 { return true }; return false },
                       "Completed text escaped before the exact forwarder wrapper returned")
        await assertBusy(owner)
        XCTAssertEqual(transport.drainCount, 0)
        XCTAssertTrue(launch.lease.isHeld)

        await roleGate.release()
        await fulfillment(of: [firstDone], timeout: 2)
        await firstProducer.value
        XCTAssertNil(firstProbe.error)
        XCTAssertEqual(firstProbe.events, expectedAccountText)

        var successor = [NativeCodexTextEvent]()
        for try await event in try await owner.textEvents(
            model: "fixture-model", transcript: "[{\"role\":\"user\",\"content\":\"again\"}]",
            timeout: .seconds(5)
        ) {
            successor.append(event)
        }
        XCTAssertEqual(successor, expectedAccountText)
        XCTAssertEqual(transport.prepareCount, 1, "Normal text completion replaced the persistent account")
        XCTAssertEqual(transport.businessStarts, 2)
        XCTAssertEqual(transport.drainCount, 0)
        XCTAssertTrue(launch.lease.isHeld)

        let stopped = await owner.disconnect()
        XCTAssertTrue(stopped)
    }

    func testListenerEOFSuppressesHeldSuccessCandidateAndSealsAdmission() async throws {
        let roleGate = AccountTextRoleGate(target: .forwarder)
        let transport = AccountTextTransport()
        let launch = accountTextLaunch()
        let owner = NativeCodexAccountClient(
            launch: launch,
            transportFactory: { transport },
            textTaskDidReturnBody: { await roleGate.holdIfTarget($0) }
        )
        addTeardownBlock {
            await roleGate.release()
            _ = await owner.disconnect()
        }
        try await owner.prepare()

        let probe = AccountTextStreamProbe()
        let done = expectation(description: "listener EOF failed held success candidate")
        let producer = consume(
            try await owner.textEvents(model: "fixture-model", transcript: "[]", timeout: .seconds(5)),
            into: probe,
            completion: done
        )
        await fulfillment(of: [roleGate.entered], timeout: 2)
        transport.endAccountEvents()
        try await waitUntil("listener EOF did not initiate the original transport drain") {
            transport.drainCount == 1
        }
        await fulfillment(of: [done], timeout: 2)
        XCTAssertEqual(probe.error as? NativeCodexTransportError, .childExited)
        XCTAssertFalse(probe.events.contains { if case .completed = $0 { return true }; return false })
        let admission = try XCTUnwrap(transport.latestAdmission)
        XCTAssertEqual(admission.failure, .childExited)

        await roleGate.release()
        await producer.value
        let disconnectedBeforeExplicitCleanup = await owner.isDisconnected
        XCTAssertFalse(disconnectedBeforeExplicitCleanup,
                       "A listener failure was relabelled as consumer cancellation")
        XCTAssertTrue(launch.lease.isHeld,
                      "A listener failure released the launch before explicit cleanup")
        let stopped = await owner.disconnect()
        XCTAssertTrue(stopped)
        XCTAssertFalse(launch.lease.isHeld)
    }

    func testLateCancellationAfterControllerBodyUsesRetainedOwnerToStopTransport() async throws {
        let roleGate = AccountTextRoleGate(target: .controller)
        let transport = AccountTextTransport()
        let launch = accountTextLaunch()
        let owner = NativeCodexAccountClient(
            launch: launch,
            transportFactory: { transport },
            textTaskDidReturnBody: { await roleGate.holdIfTarget($0) }
        )
        addTeardownBlock {
            await roleGate.release()
            _ = await owner.disconnect()
        }
        try await owner.prepare()

        let probe = AccountTextStreamProbe()
        let done = expectation(description: "cancelled controller-held stream returned")
        let producer = consume(
            try await owner.textEvents(model: "fixture-model", transcript: "[]", timeout: .seconds(5)),
            into: probe,
            completion: done
        )
        await fulfillment(of: [roleGate.entered], timeout: 2)
        let admission = try XCTUnwrap(transport.latestAdmission)
        producer.cancel()
        try await waitUntil("consumer cancellation did not seal admission") {
            admission.isCancelled
        }
        XCTAssertFalse(probe.events.contains { if case .completed = $0 { return true }; return false })
        XCTAssertEqual(transport.prepareCount, 1)
        XCTAssertTrue(launch.lease.isHeld,
                      "Cancellation released the lease before the retained controller wrapper returned")

        await roleGate.release()
        try await waitUntil("late stream cancellation did not stop its original transport") {
            transport.drainCount == 1
        }
        await fulfillment(of: [done], timeout: 2)
        await producer.value
        XCTAssertFalse(probe.events.contains { if case .completed = $0 { return true }; return false })
        try await waitUntil("consumer cancellation did not finish original-account cleanup") {
            await owner.isDisconnected && !launch.lease.isHeld
        }
        XCTAssertFalse(launch.lease.isHeld)
        XCTAssertEqual(transport.drainCount, 1, "The outside observer restarted its retained drain")
    }

    func testCompletedFalseDrainRetainsOriginalLeaseAndRetriesSameTransport() async throws {
        let roleGate = AccountTextRoleGate(target: .controller)
        let transport = AccountTextTransport(drainResults: [false, true])
        let launch = accountTextLaunch()
        let owner = NativeCodexAccountClient(
            launch: launch,
            transportFactory: { transport },
            textTaskDidReturnBody: { await roleGate.holdIfTarget($0) }
        )
        addTeardownBlock {
            await roleGate.release()
            _ = await owner.disconnect()
        }
        try await owner.prepare()

        let probe = AccountTextStreamProbe()
        let done = expectation(description: "pending-drain stream returned")
        let producer = consume(
            try await owner.textEvents(model: "fixture-model", transcript: "[]", timeout: .seconds(5)),
            into: probe,
            completion: done
        )
        await fulfillment(of: [roleGate.entered], timeout: 2)
        let admission = try XCTUnwrap(transport.latestAdmission)
        producer.cancel()
        try await waitUntil("consumer cancellation did not seal admission") {
            admission.isCancelled
        }
        await roleGate.release()
        try await waitUntil("first cleanup attempt did not return pending") { transport.drainCount == 1 }
        await fulfillment(of: [done], timeout: 2)
        await producer.value

        try await waitUntil("pending cleanup state was not retained") { await owner.cleanupIncomplete }
        XCTAssertTrue(launch.lease.isHeld)
        XCTAssertEqual(transport.prepareCount, 1)
        XCTAssertEqual(transport.drainCount, 1)

        let stopped = await owner.disconnect()
        XCTAssertTrue(stopped)
        XCTAssertEqual(transport.prepareCount, 1, "Retry replaced the original account transport")
        XCTAssertEqual(transport.drainCount, 2)
        XCTAssertFalse(launch.lease.isHeld)
    }

    func testDroppingUniteratedStreamCancelsRetainedOwnerAndReleasesLease() async throws {
        let roleGate = AccountTextRoleGate(target: .forwarder)
        let transport = AccountTextTransport()
        let launch = accountTextLaunch()
        let owner = NativeCodexAccountClient(
            launch: launch,
            transportFactory: { transport },
            textTaskDidReturnBody: { await roleGate.holdIfTarget($0) }
        )
        addTeardownBlock {
            await roleGate.release()
            _ = await owner.disconnect()
        }
        try await owner.prepare()

        var stream: AsyncThrowingStream<NativeCodexTextEvent, Error>? = try await owner.textEvents(
            model: "fixture-model", transcript: "[]", timeout: .seconds(5)
        )
        XCTAssertNotNil(stream)
        await fulfillment(of: [roleGate.entered], timeout: 2)
        stream = nil
        XCTAssertTrue(launch.lease.isHeld,
                      "Dropping the stream released the lease before the retained forwarder returned")

        await roleGate.release()
        try await waitUntil("dropped stream did not drain its retained account owner") {
            transport.drainCount == 1
        }
        try await waitUntil("dropped stream cleanup did not release the launch lease") {
            await owner.isDisconnected && !launch.lease.isHeld
        }
        XCTAssertEqual(transport.prepareCount, 1)
        XCTAssertEqual(transport.businessStarts, 1)
        XCTAssertFalse(launch.lease.isHeld)
    }

    func testInvalidTextPreflightLeavesPersistentAccountUsableWithoutTransportEffects() async throws {
        let transport = AccountTextTransport()
        let launch = accountTextLaunch()
        let owner = NativeCodexAccountClient(launch: launch, transportFactory: { transport })
        addTeardownBlock { _ = await owner.disconnect() }
        try await owner.prepare()

        do {
            _ = try await owner.textEvents(
                model: "fixture-model", transcript: "[]", timeout: .milliseconds(999)
            )
            XCTFail("Sub-second text timeout was admitted")
        } catch {
            XCTAssertEqual(error as? NativeCodexTransportError, .invalidRequest)
        }
        do {
            _ = try await owner.textEvents(
                model: "fixture-model", transcript: String(repeating: "x", count: 128 * 1024 + 1),
                timeout: .seconds(5)
            )
            XCTFail("Oversized text transcript was admitted")
        } catch {
            XCTAssertEqual(error as? NativeCodexTransportError, .invalidRequest)
        }
        XCTAssertNil(transport.latestAdmission)
        XCTAssertEqual(transport.businessStarts, 0)
        XCTAssertEqual(transport.drainCount, 0)
        XCTAssertEqual(transport.prepareCount, 1)
        XCTAssertTrue(launch.lease.isHeld)

        var events = [NativeCodexTextEvent]()
        for try await event in try await owner.textEvents(
            model: "fixture-model", transcript: "[]", timeout: .seconds(5)
        ) {
            events.append(event)
        }
        XCTAssertEqual(events, expectedAccountText)
        XCTAssertEqual(transport.prepareCount, 1)
        XCTAssertEqual(transport.businessStarts, 1)
        XCTAssertEqual(transport.drainCount, 0)

        let stopped = await owner.disconnect()
        XCTAssertTrue(stopped)
    }

    private var expectedAccountText: [NativeCodexTextEvent] {
        [.accepted, .delta("fixture text"), .completed("fixture text")]
    }

    private func accountTextLaunch() -> NativeCodexAccountLaunch {
        .init(
            arguments: ["synthetic-account-text"],
            directory: URL(fileURLWithPath: "/private/tmp"),
            environment: [:],
            lease: NativeCodexStateLease(Darwin.open("/dev/null", O_RDONLY))
        )
    }

    private func assertBusy(_ owner: NativeCodexAccountClient,
                            file: StaticString = #filePath, line: UInt = #line) async {
        do {
            _ = try await owner.models()
            XCTFail("Concurrent account operation was admitted", file: file, line: line)
        } catch {
            XCTAssertEqual(error as? NativeCodexTransportError, .busy, file: file, line: line)
        }
    }

    private func waitUntil(_ message: String, _ predicate: () async -> Bool) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(2))
        while !(await predicate()) {
            guard ContinuousClock.now < deadline else {
                XCTFail(message)
                throw NativeCodexTransportError.timedOut
            }
            try await Task.sleep(for: .milliseconds(5))
        }
    }

    private func consume(
        _ stream: AsyncThrowingStream<NativeCodexTextEvent, Error>,
        into probe: AccountTextStreamProbe,
        completion: XCTestExpectation
    ) -> Task<Void, Never> {
        Task {
            do {
                for try await event in stream { probe.record(event) }
                probe.finish(error: nil)
            } catch {
                probe.finish(error: error)
            }
            completion.fulfill()
        }
    }
}

private actor AccountTextGate {
    private var open = false
    private var reached = false
    private var waiters = [CheckedContinuation<Void, Never>]()
    private var entryWaiters = [CheckedContinuation<Void, Never>]()

    func wait() async {
        reached = true
        entryWaiters.forEach { $0.resume() }
        entryWaiters.removeAll()
        if !open { await withCheckedContinuation { waiters.append($0) } }
    }

    func entered() async {
        if !reached { await withCheckedContinuation { entryWaiters.append($0) } }
    }

    func release() {
        open = true
        waiters.forEach { $0.resume() }
        waiters.removeAll()
    }
}

private final class AccountTextRoleGate: @unchecked Sendable {
    let entered: XCTestExpectation
    private let target: NativeCodexAccountTextTaskRole
    private let gate = AccountTextGate()
    private let lock = NSLock()
    private var signalled = false

    init(target: NativeCodexAccountTextTaskRole) {
        self.target = target
        entered = XCTestExpectation(description: "account text wrapper reached post-body gate")
    }

    func holdIfTarget(_ role: NativeCodexAccountTextTaskRole) async {
        guard accountTextRolesMatch(role, target) else { return }
        let first = lock.withLock {
            guard !signalled else { return false }
            signalled = true
            return true
        }
        if first { entered.fulfill() }
        await gate.wait()
    }

    func release() async { await gate.release() }
}

private func accountTextRolesMatch(_ lhs: NativeCodexAccountTextTaskRole,
                                   _ rhs: NativeCodexAccountTextTaskRole) -> Bool {
    switch (lhs, rhs) {
    case (.activation, .activation), (.forwarder, .forwarder), (.controller, .controller):
        return true
    default:
        return false
    }
}

private final class AccountTextTransport: NativeCodexAccountTransporting, @unchecked Sendable {
    private let lock = NSLock()
    private let accountEventsPair = AsyncStream<NativeCodexAccountEvent>.makeStream()
    private let attachmentGate: AccountTextGate?
    private let forcedPreAttachmentError: NativeCodexTransportError?
    private var _prepareCount = 0
    private var _drainCount = 0
    private var _businessStarts = 0
    private var _latestAdmission: NativeCodexAccountTextAdmission?
    private var _lastAttachmentSucceeded = false
    private var drainResults: [Bool]
    private var cleanup: NativeRuntimeCleanupState = .pending

    init(attachmentGate: AccountTextGate? = nil,
         forcedPreAttachmentError: NativeCodexTransportError? = nil,
         drainResults: [Bool] = [true]) {
        self.attachmentGate = attachmentGate
        self.forcedPreAttachmentError = forcedPreAttachmentError
        self.drainResults = drainResults
    }

    var prepareCount: Int { lock.withLock { _prepareCount } }
    var drainCount: Int { lock.withLock { _drainCount } }
    var businessStarts: Int { lock.withLock { _businessStarts } }
    var latestAdmission: NativeCodexAccountTextAdmission? { lock.withLock { _latestAdmission } }
    var lastAttachmentSucceeded: Bool { lock.withLock { _lastAttachmentSucceeded } }

    func prepare(launch: NativeCodexAccountLaunch) async throws {
        lock.withLock { _prepareCount += 1 }
    }

    func events() async -> AsyncStream<NativeCodexAccountEvent> { accountEventsPair.stream }

    func request(_ request: NativeCodexProtocol.Request, timeout: Duration) async throws -> Data {
        switch request {
        case .models:
            return Data(#"{"data":[{"id":"fixture","displayName":"Fixture","model":"fixture-model"}]}"#.utf8)
        default:
            throw NativeCodexTransportError.invalidRequest
        }
    }

    func textEvents(model: String, reasoningEffort: String? = nil, transcript: String, timeout: Duration,
                    admission: NativeCodexAccountTextAdmission) async throws -> AsyncThrowingStream<NativeCodexTextEvent, Error> {
        lock.withLock { _latestAdmission = admission }
        await attachmentGate?.wait()
        if let forcedPreAttachmentError { throw forcedPreAttachmentError }

        let native = NativeCodexTextTaskOwnership(accountAdmission: admission)
        let attached = admission.attach(native, from: ObjectIdentifier(self))
        lock.withLock { _lastAttachmentSucceeded = attached }
        guard attached else {
            native.requestCancellation()
            native.markRootsReturned()
            throw admission.failure ?? NativeCodexTransportError.cancelled
        }
        guard admission.isOpen else {
            native.markRootsReturned()
            throw admission.failure ?? NativeCodexTransportError.cancelled
        }
        lock.withLock { _businessStarts += 1 }

        let pair = AsyncThrowingStream<NativeCodexTextEvent, Error>.makeStream()
        pair.continuation.yield(.accepted)
        pair.continuation.yield(.delta("fixture text"))
        pair.continuation.yield(.completed("fixture text"))
        pair.continuation.finish()
        native.markRootsReturned()
        return pair.stream
    }

    func cancelAndDrain() async -> Bool {
        let stopped = lock.withLock {
            _drainCount += 1
            let result = drainResults.isEmpty ? true : drainResults.removeFirst()
            cleanup = .pending
            return result
        }
        accountEventsPair.continuation.finish()
        lock.withLock { cleanup = stopped ? .settled : .pending }
        return stopped
    }

    var cleanupState: NativeRuntimeCleanupState { lock.withLock { cleanup } }
    func cancelAndDrainState() async -> NativeRuntimeCleanupState {
        _ = await cancelAndDrain()
        return cleanupState
    }

    func endAccountEvents() { accountEventsPair.continuation.finish() }
}

private final class AccountTextStreamProbe: @unchecked Sendable {
    private let lock = NSLock()
    private var recorded = [NativeCodexTextEvent]()
    private var terminalError: Error?
    private var didReturn = false

    var events: [NativeCodexTextEvent] { lock.withLock { recorded } }
    var error: Error? { lock.withLock { terminalError } }
    var returned: Bool { lock.withLock { didReturn } }

    func record(_ event: NativeCodexTextEvent) { lock.withLock { recorded.append(event) } }
    func finish(error: Error?) {
        lock.withLock {
            terminalError = error
            didReturn = true
        }
    }
}

private final class AccountTextBoolProbe: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Bool?
    var returned: Bool { lock.withLock { value != nil } }
    func record(_ value: Bool) { lock.withLock { self.value = value } }
}
