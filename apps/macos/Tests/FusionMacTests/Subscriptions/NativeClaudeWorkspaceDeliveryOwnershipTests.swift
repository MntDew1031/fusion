import Foundation
import FusionCore
import XCTest
@testable import FusionMac

@MainActor
final class NativeClaudeWorkspaceDeliveryOwnershipTests: XCTestCase {
    func testSuccessWaitsForOriginalProducerReturnAndPreservesFence() async throws {
        try await heldSuccess(.producer)
    }

    func testSuccessWaitsForOriginalControllerReturnAndPreservesFence() async throws {
        try await heldSuccess(.controller)
    }

    private func heldSuccess(_ role: NativeClaudeWorkspaceDeliveryTaskRole) async throws {
        let gate = ClaudeDeliveryGate()
        addTeardownBlock { await gate.release() }
        let probe = ClaudeDeliveryProbe()
        let client = ClaudeDeliveryClient(probe: probe)
        let state = ClaudeDeliveryAdmission()
        let runtime = makeRuntime(client, state: state, hook: { current in
            switch (role, current) {
            case (.producer, .producer), (.controller, .controller): await gate.hold()
            default: break
            }
        })
        let (request, binding) = try input()
        let output = ClaudeDeliveryOutput()
        let consumer = consume(runtime, request: request, binding: binding, output: output)
        try await wait { await gate.entered }
        XCTAssertEqual(state.finished, 0)
        XCTAssertFalse(output.completed)
        let before = await probe.snapshot()
        XCTAssertEqual(before.acknowledgments, 0)
        XCTAssertEqual(before.cancellations, 0)
        let (nextRequest, nextBinding) = try input()
        do { _ = try await collect(runtime, request: nextRequest, binding: nextBinding); XCTFail("Reentered before original root returned") }
        catch { XCTAssertEqual(error as? NativeRuntimeError, .busy) }
        await gate.release()
        try await wait { output.ended }
        await consumer.value
        XCTAssertTrue(output.completed)
        XCTAssertNil(output.error)
        XCTAssertEqual(state.finished, 1)
        XCTAssertTrue(binding.workspace.publicationFence.authorize(grantID: binding.workspace.configuration.grantId))
        let after = await probe.snapshot()
        XCTAssertEqual(after.acknowledgments, 1)
        XCTAssertEqual(after.cancellations, 0)
        let (freshRequest, freshBinding) = try input()
        _ = try await collect(runtime, request: freshRequest, binding: freshBinding)
        XCTAssertEqual(state.finished, 2)
    }

    func testCancellationStartsExactDrainWhileOriginalProducerIsHeld() async throws {
        let gate = ClaudeDeliveryGate()
        addTeardownBlock { await gate.release() }
        let probe = ClaudeDeliveryProbe()
        let state = ClaudeDeliveryAdmission()
        let runtime = makeRuntime(ClaudeDeliveryClient(probe: probe), state: state, hook: { role in
            if case .producer = role { await gate.hold() }
        })
        let (request, binding) = try input()
        let output = ClaudeDeliveryOutput()
        let consumer = consume(runtime, request: request, binding: binding, output: output)
        try await wait { await gate.entered }
        let cancellationDone = ClaudeDeliveryOutput()
        let cancellation = Task { await runtime.cancel(requestID: request.requestID); cancellationDone.ended = true }
        addTeardownBlock { cancellation.cancel() }
        try await wait { await probe.snapshot().cancellations == 1 }
        XCTAssertEqual(state.finished, 0)
        XCTAssertFalse(output.ended)
        XCTAssertFalse(binding.workspace.publicationFence.authorize(grantID: binding.workspace.configuration.grantId))
        await gate.release()
        try await wait { cancellationDone.ended }
        await cancellation.value
        try await wait { output.ended }
        await consumer.value
        XCTAssertFalse(output.completed)
        XCTAssertNotNil(output.error)
        XCTAssertEqual(state.finished, 1)
    }

    func testCancellationRetainsAndDrainsLateReservationWithoutRunningIt() async throws {
        let reserve = ClaudeDeliveryGate()
        addTeardownBlock { await reserve.release() }
        let probe = ClaudeDeliveryProbe()
        let state = ClaudeDeliveryAdmission()
        let runtime = makeRuntime(ClaudeDeliveryClient(probe: probe, reserveGate: reserve), state: state)
        let (request, binding) = try input()
        let output = ClaudeDeliveryOutput()
        let consumer = consume(runtime, request: request, binding: binding, output: output)
        try await wait { await reserve.entered }
        let cancellationDone = ClaudeDeliveryOutput()
        let cancellation = Task { await runtime.cancel(requestID: request.requestID); cancellationDone.ended = true }
        addTeardownBlock { cancellation.cancel() }
        try await wait { !binding.workspace.publicationFence.authorize(grantID: binding.workspace.configuration.grantId) }
        XCTAssertEqual(state.finished, 0)
        await reserve.release()
        try await wait { cancellationDone.ended }
        await cancellation.value
        try await wait { output.ended }
        await consumer.value
        let observed = await probe.snapshot()
        XCTAssertEqual(observed.runs, 0)
        XCTAssertEqual(observed.cancellations, 1)
        XCTAssertEqual(observed.acknowledgments, 1)
        XCTAssertFalse(output.completed)
        XCTAssertEqual(state.finished, 1)
    }

    func testConsumerTerminationStartsExactDrainWhileControllerReturnIsHeld() async throws {
        let controller = ClaudeDeliveryGate()
        addTeardownBlock { await controller.release() }
        let probe = ClaudeDeliveryProbe()
        let state = ClaudeDeliveryAdmission()
        let runtime = makeRuntime(ClaudeDeliveryClient(probe: probe), state: state, hook: { role in
            if case .controller = role { await controller.hold() }
        })
        let (request, binding) = try input()
        let output = ClaudeDeliveryOutput()
        let consumer = consume(runtime, request: request, binding: binding, output: output)
        try await wait { await controller.entered }
        // Cancel only the consumer. No explicit runtime.cancel may rescue this
        // path: the controller has already left its cancellation stream loop.
        consumer.cancel()
        try await wait { await probe.snapshot().cancellations == 1 }
        XCTAssertEqual(state.finished, 0)
        XCTAssertFalse(output.completed)
        XCTAssertFalse(binding.workspace.publicationFence.authorize(grantID: binding.workspace.configuration.grantId))
        await controller.release()
        try await wait { state.finished == 1 && output.ended }
        await consumer.value
        let observed = await probe.snapshot()
        XCTAssertEqual(observed.acknowledgments, 1)
        XCTAssertEqual(observed.cancellations, 1)
    }

    func testConsumerTerminationDrainsLateReservationWithoutInvokingIt() async throws {
        let reserve = ClaudeDeliveryGate()
        addTeardownBlock { await reserve.release() }
        let probe = ClaudeDeliveryProbe()
        let state = ClaudeDeliveryAdmission()
        let runtime = makeRuntime(ClaudeDeliveryClient(probe: probe, reserveGate: reserve), state: state)
        let (request, binding) = try input()
        let output = ClaudeDeliveryOutput()
        let consumer = consume(runtime, request: request, binding: binding, output: output)
        try await wait { await reserve.entered }
        consumer.cancel()
        try await wait { !binding.workspace.publicationFence.authorize(grantID: binding.workspace.configuration.grantId) }
        XCTAssertEqual(state.finished, 0)
        await reserve.release()
        try await wait { state.finished == 1 && output.ended }
        await consumer.value
        let observed = await probe.snapshot()
        XCTAssertEqual(observed.runs, 0)
        XCTAssertEqual(observed.acknowledgments, 1)
        XCTAssertEqual(observed.cancellations, 1)
        XCTAssertFalse(output.completed)
    }

    func testCurrentnessRevocationDuringAcknowledgmentSuppressesTerminal() async throws {
        let acknowledgment = ClaudeDeliveryGate()
        addTeardownBlock { await acknowledgment.release() }
        let probe = ClaudeDeliveryProbe()
        let state = ClaudeDeliveryAdmission()
        let runtime = makeRuntime(ClaudeDeliveryClient(probe: probe, acknowledgmentGate: acknowledgment), state: state)
        let (request, binding) = try input()
        let output = ClaudeDeliveryOutput()
        let consumer = consume(runtime, request: request, binding: binding, output: output)
        try await wait { await acknowledgment.entered }
        XCTAssertEqual(state.finished, 0)
        XCTAssertFalse(output.completed)
        state.current = false
        binding.workspace.publicationFence.revoke()
        await acknowledgment.release()
        try await wait { output.ended }
        await consumer.value
        XCTAssertFalse(output.completed)
        XCTAssertNotNil(output.error)
        XCTAssertEqual(state.finished, 1)
        let observed = await probe.snapshot()
        XCTAssertEqual(observed.cancellations, 1)
    }

    func testUnknownReceiptRetainsOriginalClientAndRegistrationAfterRuntimeDrops() async throws {
        let probe = ClaudeDeliveryProbe(state: .ownershipUnknown)
        let state = ClaudeDeliveryAdmission()
        var client: ClaudeDeliveryClient? = ClaudeDeliveryClient(probe: probe)
        weak var original = client
        var runtime: NativeClaudeTextRuntime? = makeRuntime(try XCTUnwrap(client), state: state)
        let (request, binding) = try input()
        do { _ = try await collect(try XCTUnwrap(runtime), request: request, binding: binding); XCTFail("Unknown ownership was acknowledged") }
        catch { XCTAssertEqual(error as? NativeClaudeAccountError, .cleanupIncomplete) }
        XCTAssertEqual(state.finished, 0)
        let observed = await runtime?.workspaceCleanupState(requestID: request.requestID)
        XCTAssertEqual(observed, .ownershipUnknown)
        // A later optimistic fixture receipt must not erase the original unknown.
        await probe.setState(.settled)
        try await cancelAndWait(try XCTUnwrap(runtime), requestID: request.requestID)
        let repeated = await runtime?.workspaceCleanupState(requestID: request.requestID)
        XCTAssertEqual(repeated, .ownershipUnknown)
        let snapshot = await probe.snapshot()
        XCTAssertEqual(snapshot.acknowledgments, 0)
        client = nil
        runtime = nil
        XCTAssertNotNil(original)
        XCTAssertEqual(state.finished, 0)
    }

    private func makeRuntime(_ client: ClaudeDeliveryClient, state: ClaudeDeliveryAdmission,
        hook: @escaping @Sendable (NativeClaudeWorkspaceDeliveryTaskRole) async -> Void = { _ in }) -> NativeClaudeTextRuntime {
        NativeClaudeTextRuntime(workspaceTaskDidReturnBody: hook, resolve: { _ in
            .init(client: client, isCurrent: { state.current }, failed: { _ in state.failures += 1 },
                  admitWorkspace: { _ in state.admitted += 1 }, finishWorkspace: { _ in state.finished += 1 })
        })
    }
    private func input() throws -> (NativeRuntimeGenerateRequest, NativeSubscriptionRunBinding) {
        let accountID = UUID().uuidString.lowercased()
        let request = try NativeRuntimeGenerateRequest(requestID: UUID().uuidString.lowercased(), prompt: "Read project",
            provider: .init(kind: .claude, providerId: "claude", modelId: "default", baseUrl: ""),
            subscriptionConnectionID: accountID)
        let workspace = try NativeWorkspaceRunBinding(configuration: .init(grantID: UUID().uuidString.lowercased(),
            tools: NativeSubscriptionToolCatalog.readNames, projectName: "project")) { _, _ in .init(success: true, output: "read") }
        return (request, NativeSubscriptionRunBinding(requestID: request.requestID, subscriptionConnectionID: accountID,
            workspace: workspace, isCurrent: { true }))
    }
    private func consume(_ runtime: NativeClaudeTextRuntime, request: NativeRuntimeGenerateRequest,
        binding: NativeSubscriptionRunBinding, output: ClaudeDeliveryOutput) -> Task<Void, Never> {
        let task = Task {
            do {
                for try await event in runtime.events(for: request, toolHandler: nil, subscriptionBinding: binding) {
                    output.events.append(event)
                    if case .completed = event { output.completed = true }
                }
            } catch { output.error = error }
            output.ended = true
        }
        addTeardownBlock { task.cancel() }
        return task
    }
    private func collect(_ runtime: NativeClaudeTextRuntime, request: NativeRuntimeGenerateRequest,
        binding: NativeSubscriptionRunBinding) async throws -> [NativeRuntimeEvent] {
        let output = ClaudeDeliveryOutput()
        let task = consume(runtime, request: request, binding: binding, output: output)
        do { try await wait { output.ended } }
        catch { task.cancel(); throw error }
        await task.value
        if let error = output.error { throw error }
        return output.events
    }
    private func cancelAndWait(_ runtime: NativeClaudeTextRuntime, requestID: String) async throws {
        let output = ClaudeDeliveryOutput()
        let task = Task { await runtime.cancel(requestID: requestID); output.ended = true }
        addTeardownBlock { task.cancel() }
        try await wait { output.ended }
        await task.value
    }
    private func wait(_ condition: () async -> Bool) async throws {
        let end = ContinuousClock.now.advanced(by: .seconds(3))
        while !(await condition()) {
            guard ContinuousClock.now < end else { throw NativeRuntimeError.timedOut }
            await Task.yield()
        }
    }
}

@MainActor private final class ClaudeDeliveryAdmission {
    var current = true
    var admitted = 0
    var finished = 0
    var failures = 0
}
@MainActor private final class ClaudeDeliveryOutput {
    var events: [NativeRuntimeEvent] = []
    var completed = false
    var ended = false
    var error: Error?
}
private actor ClaudeDeliveryGate {
    private(set) var entered = false
    private var released = false
    private var waiters: [CheckedContinuation<Void, Never>] = []
    func hold() async {
        entered = true
        if !released { await withCheckedContinuation { waiters.append($0) } }
    }
    func release() {
        released = true
        let pending = waiters; waiters.removeAll()
        for waiter in pending { waiter.resume() }
    }
}
private actor ClaudeDeliveryProbe {
    struct Snapshot: Sendable { let runs: Int; let cancellations: Int; let acknowledgments: Int }
    private var runs = 0, cancellations = 0, acknowledgments = 0
    private var state: NativeRuntimeCleanupState
    private var cancelledReservations = Set<UUID>()
    init(state: NativeRuntimeCleanupState = .settled) { self.state = state }
    func ran() { runs += 1 }
    func cleanup(_ mode: NativeRuntimeCleanupMode, reservation: UUID) -> NativeRuntimeCleanupState {
        if mode == .cancel, cancelledReservations.insert(reservation).inserted { cancellations += 1 }
        return state
    }
    func acknowledge() -> Bool { acknowledgments += 1; return state == .settled }
    func setState(_ value: NativeRuntimeCleanupState) { state = value }
    func snapshot() -> Snapshot { .init(runs: runs, cancellations: cancellations, acknowledgments: acknowledgments) }
}
private actor ClaudeDeliveryClient: NativeClaudeAccountConnecting {
    nonisolated let supportsWorkspaceReads = true
    let probe: ClaudeDeliveryProbe
    let reserveGate: ClaudeDeliveryGate?
    let acknowledgmentGate: ClaudeDeliveryGate?
    private var cleanup: NativeRuntimeCleanupState = .pending
    init(probe: ClaudeDeliveryProbe, reserveGate: ClaudeDeliveryGate? = nil, acknowledgmentGate: ClaudeDeliveryGate? = nil) {
        self.probe = probe; self.reserveGate = reserveGate; self.acknowledgmentGate = acknowledgmentGate
    }
    func reserveWorkspace(_ request: NativeRuntimeGenerateRequest, binding: NativeSubscriptionRunBinding) async throws -> NativeClaudeWorkspaceReservation {
        await reserveGate?.hold()
        let reservation = UUID()
        return .init(run: { [self] sink in
            await probe.ran()
            try sink(.completed(text: "reply", finishReason: "stop", usage: nil))
        }, cleanup: { [self] mode in await probe.cleanup(mode, reservation: reservation) }, acknowledge: { [self] in
            await acknowledgmentGate?.hold()
            return await probe.acknowledge()
        })
    }
    func readAccount() async throws -> NativeClaudeAccountSummary? { .init(authMethod: "claude.ai", subscriptionType: "pro") }
    func login(subscription: Bool, onChallenge: @escaping @Sendable (NativeClaudeLoginChallenge) async -> Void) async throws {
        throw NativeClaudeAccountError.invalidRequest
    }
    func disconnect() async -> Bool { cleanup = .settled; return true }
    var cleanupState: NativeRuntimeCleanupState { cleanup }
    func disconnectState() async -> NativeRuntimeCleanupState {
        _ = await disconnect()
        return cleanup
    }
    func observeDisconnectCleanup() async -> NativeRuntimeCleanupState {
        _ = await disconnect()
        return cleanup
    }
}
