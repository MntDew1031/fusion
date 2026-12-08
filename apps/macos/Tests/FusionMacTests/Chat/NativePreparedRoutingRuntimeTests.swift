import XCTest
@testable import FusionMac

@MainActor final class NativePreparedRoutingRuntimeTests: XCTestCase {
    func testPrestartCancellationSealsWithoutPreparingProvider() async throws {
        let runtime = PreparedRoutingRuntime(probes: [])
        let router = NativeProviderRoutingRuntime(local: runtime, resolve: { _, _ in runtime })
        let prepared = try router.prepareRun(for: localRequest(), toolHandler: nil,
            subscriptionBinding: nil, workspaceBinding: nil)

        prepared.requestCancellation()

        let cleanup = try await boundedCleanup(prepared, mode: .cancel)
        XCTAssertEqual(cleanup, .settled)
        XCTAssertTrue(prepared.acknowledgeCleanup())
        XCTAssertEqual(runtime.prepareCount, 0)
    }

    func testCancellationDuringResolutionStaysPendingUntilForwarderReturnsAndNeverPrepares() async throws {
        let probe = PreparedRoutingProbe(state: .settled, finishesOnStart: true)
        let runtime = PreparedRoutingRuntime(probes: [probe])
        let gate = PreparedRoutingResolutionGate()
        let router = NativeProviderRoutingRuntime(local: runtime, resolve: { _, _ in
            await gate.wait()
            return runtime
        })
        let prepared = try router.prepareRun(for: subscriptionRequest(), toolHandler: nil,
            subscriptionBinding: nil, workspaceBinding: nil)
        let consumer = Task { await Self.consume(prepared.events()) }
        try await waitUntil { await gate.entered }

        prepared.requestCancellation()
        let heldCleanup = try await boundedCleanup(prepared, mode: .cancel)
        XCTAssertEqual(heldCleanup, .pending)
        XCTAssertEqual(runtime.prepareCount, 0)

        await gate.release()
        _ = await consumer.value
        try await waitForCleanup(prepared, expected: .settled)
        XCTAssertTrue(prepared.acknowledgeCleanup())
        XCTAssertEqual(runtime.prepareCount, 0)
    }

    func testBindingInvalidatedDuringResolutionNeverPreparesProvider() async throws {
        let probe = PreparedRoutingProbe(state: .settled, finishesOnStart: true)
        let runtime = PreparedRoutingRuntime(probes: [probe])
        let gate = PreparedRoutingResolutionGate()
        let currentness = PreparedRoutingCurrentness()
        let request = try subscriptionRequest()
        let configuration = try NativeWorkspaceConfiguration(
            grantID: UUID().uuidString.lowercased(), tools: ["readFile"], projectName: "workspace")
        let workspace = try NativeWorkspaceRunBinding(configuration: configuration) { _, _ in
            .init(success: true, output: "unused")
        }
        let binding = NativeSubscriptionRunBinding(requestID: request.requestID,
            subscriptionConnectionID: request.subscriptionConnectionID!, workspace: workspace,
            isCurrent: { await currentness.value })
        let router = NativeProviderRoutingRuntime(local: runtime, resolve: { _, _ in
            await gate.wait()
            return runtime
        })
        let prepared = try router.prepareRun(for: request, toolHandler: nil,
            subscriptionBinding: binding, workspaceBinding: nil)
        let consumer = Task { await Self.consume(prepared.events()) }
        try await waitUntil { await gate.entered }

        await currentness.invalidate()
        await gate.release()
        let error = await consumer.value
        XCTAssertEqual(error as? NativeRuntimeError, .cancelled)
        try await waitForCleanup(prepared, expected: .settled)
        XCTAssertTrue(prepared.acknowledgeCleanup())
        XCTAssertEqual(runtime.prepareCount, 0)
    }

    func testCleanupObservesInnerWhileForwarderIsHeldAndRequiresBothProofs() async throws {
        let probe = PreparedRoutingProbe(state: .pending, finishesOnStart: false)
        let runtime = PreparedRoutingRuntime(probes: [probe])
        let router = NativeProviderRoutingRuntime(local: runtime, resolve: { _, _ in runtime })
        let prepared = try router.prepareRun(for: localRequest(), toolHandler: nil,
            subscriptionBinding: nil, workspaceBinding: nil)
        let consumer = Task { await Self.consume(prepared.events()) }
        try await waitUntil { probe.startCount == 1 }

        let forwardingHeld = try await boundedCleanup(prepared, mode: .finish)
        XCTAssertEqual(forwardingHeld, .pending)
        XCTAssertEqual(probe.cleanupCount, 1)
        probe.state = .settled
        // Inner settlement alone cannot prove the router producer returned.
        let innerSettled = try await boundedCleanup(prepared, mode: .finish)
        XCTAssertEqual(innerSettled, .pending)

        probe.finish()
        _ = await consumer.value
        try await waitForCleanup(prepared, expected: .settled)
        XCTAssertTrue(prepared.acknowledgeCleanup())
        XCTAssertEqual(probe.acknowledgmentCount, 1)
    }

    func testInnerUnknownIsStickyAndKeepsAdmissionQuarantined() async throws {
        let probe = PreparedRoutingProbe(state: .ownershipUnknown, finishesOnStart: true)
        let runtime = PreparedRoutingRuntime(probes: [probe])
        let router = NativeProviderRoutingRuntime(local: runtime, resolve: { _, _ in runtime })
        let prepared = try router.prepareRun(for: localRequest(), toolHandler: nil,
            subscriptionBinding: nil, workspaceBinding: nil)
        _ = await Self.consume(prepared.events())

        try await waitForCleanup(prepared, expected: .ownershipUnknown)
        probe.state = .settled
        let sticky = try await boundedCleanup(prepared, mode: .finish)
        XCTAssertEqual(sticky, .ownershipUnknown)
        XCTAssertFalse(prepared.acknowledgeCleanup())
        XCTAssertThrowsError(try router.prepareRun(for: localRequest(), toolHandler: nil,
            subscriptionBinding: nil, workspaceBinding: nil)) { error in
            XCTAssertEqual(error as? NativeRuntimeError, .busy)
        }
    }

    func testMismatchedInnerIdentityIsCancelledAndQuarantinedWithoutStarting() async throws {
        let probe = PreparedRoutingProbe(state: .settled, finishesOnStart: true,
            returnedRequestID: UUID().uuidString.lowercased())
        let runtime = PreparedRoutingRuntime(probes: [probe])
        let router = NativeProviderRoutingRuntime(local: runtime, resolve: { _, _ in runtime })
        let prepared = try router.prepareRun(for: localRequest(), toolHandler: nil,
            subscriptionBinding: nil, workspaceBinding: nil)
        _ = await Self.consume(prepared.events())

        let cleanup = try await boundedCleanup(prepared, mode: .cancel)
        XCTAssertEqual(cleanup, .ownershipUnknown)
        XCTAssertEqual(probe.startCount, 0)
        XCTAssertEqual(probe.cancellationCount, 1)
        XCTAssertEqual(probe.cleanupCount, 1)
        XCTAssertFalse(prepared.acknowledgeCleanup())
    }

    func testUnsupportedPreparedAdapterFailsWithoutUsingLegacyActivation() async throws {
        let runtime = PreparedRoutingRuntime(probes: [])
        let router = NativeProviderRoutingRuntime(local: runtime, resolve: { _, _ in runtime })
        let prepared = try router.prepareRun(for: localRequest(), toolHandler: nil,
            subscriptionBinding: nil, workspaceBinding: nil)

        let error = await Self.consume(prepared.events())
        XCTAssertEqual(error as? NativeRuntimeError,
            .invalidRequest("Missing prepared fixture."))
        try await waitForCleanup(prepared, expected: .settled, mode: .cancel)
        XCTAssertTrue(prepared.acknowledgeCleanup())
        XCTAssertEqual(runtime.legacyStartCount, 0)
    }

    func testAcknowledgedSameIDRunCannotCancelOrAcknowledgeSuccessor() async throws {
        let firstProbe = PreparedRoutingProbe(state: .settled, finishesOnStart: true)
        let secondProbe = PreparedRoutingProbe(state: .pending, finishesOnStart: false)
        let runtime = PreparedRoutingRuntime(probes: [firstProbe, secondProbe])
        let router = NativeProviderRoutingRuntime(local: runtime, resolve: { _, _ in runtime })
        let request = localRequest()
        let first = try router.prepareRun(for: request, toolHandler: nil,
            subscriptionBinding: nil, workspaceBinding: nil)
        _ = await Self.consume(first.events())
        try await waitForCleanup(first, expected: .settled)
        XCTAssertTrue(first.acknowledgeCleanup())

        let second = try router.prepareRun(for: request, toolHandler: nil,
            subscriptionBinding: nil, workspaceBinding: nil)
        let consumer = Task { await Self.consume(second.events()) }
        try await waitUntil { secondProbe.startCount == 1 }
        first.requestCancellation()
        XCTAssertTrue(first.acknowledgeCleanup())
        XCTAssertEqual(secondProbe.cancellationCount, 0)
        let secondPending = try await boundedCleanup(second, mode: .finish)
        XCTAssertEqual(secondPending, .pending)

        second.requestCancellation()
        secondProbe.state = .settled
        _ = await consumer.value
        try await waitForCleanup(second, expected: .settled, mode: .cancel)
        XCTAssertTrue(second.acknowledgeCleanup())
    }

    func testLegacyAndPreparedPathsShareSingleActiveAdmission() async throws {
        let firstProbe = PreparedRoutingProbe(state: .settled, finishesOnStart: true)
        let runtime = PreparedRoutingRuntime(probes: [firstProbe])
        let router = NativeProviderRoutingRuntime(local: runtime, resolve: { _, _ in runtime })
        let prepared = try router.prepareRun(for: localRequest(), toolHandler: nil,
            subscriptionBinding: nil, workspaceBinding: nil)

        let legacyError = await Self.consume(router.events(for: localRequest()))
        XCTAssertEqual(legacyError as? NativeRuntimeError, .busy)
        prepared.requestCancellation()
        let cleanup = try await boundedCleanup(prepared, mode: .cancel)
        XCTAssertEqual(cleanup, .settled)
        XCTAssertTrue(prepared.acknowledgeCleanup())

        let legacyRequest = localRequest()
        let legacyConsumer = Task { await Self.consume(router.events(for: legacyRequest)) }
        try await waitUntil { runtime.legacyStartCount == 1 }
        XCTAssertThrowsError(try router.prepareRun(for: localRequest(), toolHandler: nil,
            subscriptionBinding: nil, workspaceBinding: nil)) { error in
            XCTAssertEqual(error as? NativeRuntimeError, .busy)
        }
        await router.cancel(requestID: legacyRequest.requestID)
        _ = await legacyConsumer.value
    }

    private func localRequest(requestID: String = UUID().uuidString.lowercased()) -> NativeRuntimeGenerateRequest {
        try! .init(requestID: requestID, prompt: "hello", provider: .developerDefault)
    }

    private func subscriptionRequest() throws -> NativeRuntimeGenerateRequest {
        try .init(prompt: "hello", provider: .init(kind: .codex, providerId: "codex",
            modelId: "model", baseUrl: ""), subscriptionConnectionID: UUID().uuidString.lowercased())
    }

    private func waitForCleanup(
        _ prepared: NativePreparedRuntimeRun,
        expected: NativeRuntimeCleanupState,
        mode: NativeRuntimeCleanupMode = .finish
    ) async throws {
        for _ in 0..<1_000 {
            if try await boundedCleanup(prepared, mode: mode) == expected { return }
            try await Task.sleep(for: .milliseconds(1))
        }
        XCTFail("Cleanup never reached \(expected)")
    }

    private func boundedCleanup(
        _ prepared: NativePreparedRuntimeRun,
        mode: NativeRuntimeCleanupMode
    ) async throws -> NativeRuntimeCleanupState {
        let completed = expectation(description: "router cleanup snapshot returned")
        let result = PreparedRoutingCleanupResult()
        Task.detached {
            result.value = await prepared.cleanup(mode)
            completed.fulfill()
        }
        await fulfillment(of: [completed], timeout: 2)
        guard let value = result.value else { throw PreparedRoutingTestError.cleanupTimedOut }
        return value
    }

    private func waitUntil(_ predicate: @escaping @Sendable () async -> Bool) async throws {
        for _ in 0..<1_000 {
            if await predicate() { return }
            try await Task.sleep(for: .milliseconds(1))
        }
        XCTFail("Condition was not observed")
    }

    private nonisolated static func consume(
        _ stream: AsyncThrowingStream<NativeRuntimeEvent, Error>
    ) async -> Error? {
        do {
            for try await _ in stream {}
            return nil
        } catch {
            return error
        }
    }
}

private final class PreparedRoutingRuntime: NativeChatRuntime, @unchecked Sendable {
    private let lock = NSLock()
    private var probes: [PreparedRoutingProbe]
    private var preparations = 0
    private var legacyStarts = 0
    private var legacyContinuation: AsyncThrowingStream<NativeRuntimeEvent, Error>.Continuation?

    init(probes: [PreparedRoutingProbe]) { self.probes = probes }

    var prepareCount: Int { lock.withLock { preparations } }
    var legacyStartCount: Int { lock.withLock { legacyStarts } }

    func prepareRun(for request: NativeRuntimeGenerateRequest,
                    toolHandler: NativeWorkspaceToolHandler?,
                    subscriptionBinding: NativeSubscriptionRunBinding?,
                    workspaceBinding: NativeWorkspaceRunBinding?) throws -> NativePreparedRuntimeRun {
        let probe = try lock.withLock { () throws -> PreparedRoutingProbe in
            preparations += 1
            guard !probes.isEmpty else { throw NativeRuntimeError.invalidRequest("Missing prepared fixture.") }
            return probes.removeFirst()
        }
        return probe.makeRun(requestID: request.requestID)
    }

    func events(for request: NativeRuntimeGenerateRequest) -> AsyncThrowingStream<NativeRuntimeEvent, Error> {
        AsyncThrowingStream { continuation in
            lock.withLock {
                legacyStarts += 1
                legacyContinuation = continuation
            }
            continuation.yield(.accepted)
        }
    }

    func cancel(requestID: String) async {
        let continuation = lock.withLock { () -> AsyncThrowingStream<NativeRuntimeEvent, Error>.Continuation? in
            let value = legacyContinuation
            legacyContinuation = nil
            return value
        }
        continuation?.finish(throwing: NativeRuntimeError.cancelled)
    }
}

private final class PreparedRoutingProbe: @unchecked Sendable {
    private let lock = NSLock()
    private var cleanupState: NativeRuntimeCleanupState
    private let finishesOnStart: Bool
    private let returnedRequestID: String?
    private var continuation: AsyncThrowingStream<NativeRuntimeEvent, Error>.Continuation?
    private var starts = 0
    private var cancellations = 0
    private var cleanups = 0
    private var acknowledgments = 0

    init(state: NativeRuntimeCleanupState, finishesOnStart: Bool,
         returnedRequestID: String? = nil) {
        cleanupState = state
        self.finishesOnStart = finishesOnStart
        self.returnedRequestID = returnedRequestID
    }

    var state: NativeRuntimeCleanupState {
        get { lock.withLock { cleanupState } }
        set { lock.withLock { cleanupState = newValue } }
    }
    var startCount: Int { lock.withLock { starts } }
    var cancellationCount: Int { lock.withLock { cancellations } }
    var cleanupCount: Int { lock.withLock { cleanups } }
    var acknowledgmentCount: Int { lock.withLock { acknowledgments } }

    func makeRun(requestID: String) -> NativePreparedRuntimeRun {
        NativePreparedRuntimeRun(requestID: returnedRequestID ?? requestID,
            start: { [self] in stream() },
            cancel: { [self] in cancel() },
            cleanup: { [self] _ in observeCleanup() },
            acknowledge: { [self] in acknowledge() })
    }

    func finish() {
        let current = lock.withLock { () -> AsyncThrowingStream<NativeRuntimeEvent, Error>.Continuation? in
            let value = continuation
            continuation = nil
            return value
        }
        current?.finish()
    }

    private func stream() -> AsyncThrowingStream<NativeRuntimeEvent, Error> {
        AsyncThrowingStream { continuation in
            lock.withLock {
                starts += 1
                self.continuation = continuation
            }
            continuation.yield(.accepted)
            if finishesOnStart { finish() }
        }
    }

    private func cancel() {
        let current = lock.withLock { () -> AsyncThrowingStream<NativeRuntimeEvent, Error>.Continuation? in
            cancellations += 1
            let value = continuation
            continuation = nil
            return value
        }
        current?.finish(throwing: NativeRuntimeError.cancelled)
    }

    private func observeCleanup() -> NativeRuntimeCleanupState {
        lock.withLock {
            cleanups += 1
            return cleanupState
        }
    }

    private func acknowledge() -> Bool {
        lock.withLock {
            acknowledgments += 1
            return true
        }
    }
}

private actor PreparedRoutingResolutionGate {
    private(set) var entered = false
    private var waiter: CheckedContinuation<Void, Never>?

    func wait() async {
        entered = true
        await withCheckedContinuation { waiter = $0 }
    }

    func release() {
        waiter?.resume()
        waiter = nil
    }
}

private actor PreparedRoutingCurrentness {
    private(set) var value = true
    func invalidate() { value = false }
}

private final class PreparedRoutingCleanupResult: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: NativeRuntimeCleanupState?
    var value: NativeRuntimeCleanupState? {
        get { lock.withLock { stored } }
        set { lock.withLock { stored = newValue } }
    }
}

private enum PreparedRoutingTestError: Error {
    case cleanupTimedOut
}
