import Foundation
import FusionCore
import XCTest
@testable import FusionMac

@MainActor
final class NativeClaudePreparedRuntimeTests: XCTestCase {
    func testUnusedReservationIsSealedWithoutResolvingAndReplayIsRejected() async throws {
        let fixture = ClaudePreparedProbe(), admission = ClaudePreparedAdmission()
        let runtime = runtime(fixture, admission)
        let request = try input().0
        let run = try prepare(runtime, request)
        XCTAssertTrue(runtime.supportsPreparedRuns(for: request))
        XCTAssertThrowsError(try prepare(runtime, request))
        let state = try await observe(run, .finish)
        XCTAssertEqual(state, .settled)
        XCTAssertTrue(run.acknowledgeCleanup())
        XCTAssertEqual(admission.resolutions, 0)
        XCTAssertThrowsError(try prepare(runtime, request))
        let fresh = try prepare(runtime, try input().0)
        let freshState = try await observe(fresh, .cancel)
        XCTAssertEqual(freshState, .settled)
        XCTAssertTrue(fresh.acknowledgeCleanup())
    }

    func testDroppingUnusedTicketReleasesOnlyItsAdmission() throws {
        let admission = ClaudePreparedAdmission()
        let runtime = runtime(ClaudePreparedProbe(), admission)
        var run: NativePreparedRuntimeRun? = try prepare(runtime, try input().0)
        XCTAssertNotNil(run)
        run = nil
        var fresh: NativePreparedRuntimeRun? = try prepare(runtime, try input().0)
        XCTAssertNotNil(fresh)
        fresh = nil
        XCTAssertEqual(admission.resolutions, 0)
    }

    func testTextSuccessWaitsForOriginalProducerAndLibraryAcknowledgment() async throws {
        try await heldSuccess(workspace: false)
    }
    func testWorkspaceSuccessWaitsForOriginalProducerAndPreservesFence() async throws {
        try await heldSuccess(workspace: true)
    }
    private func heldSuccess(workspace: Bool) async throws {
        let gate = gate(), probe = ClaudePreparedProbe(), admission = ClaudePreparedAdmission()
        let runtime = runtime(probe, admission, hook: { _ in await gate.hold() })
        let (request, binding) = try input()
        let run = try prepare(runtime, request, workspace ? binding : nil)
        let output = ClaudePreparedOutput(), consumer = consume(run, output)
        try await wait { await gate.entered }
        let held = try await observe(run, .finish)
        XCTAssertEqual(held, .pending)
        XCTAssertFalse(output.completed)
        XCTAssertFalse(run.acknowledgeCleanup())
        XCTAssertEqual(admission.finished, 0)
        let next = try prepare(runtime, try input().0)
        let queued = ClaudePreparedOutput(), nextConsumer = consume(next, queued)
        try await wait { queued.events == 1 }
        let before = await probe.snapshot()
        XCTAssertEqual(before.acks, 0)
        XCTAssertEqual(before.reservations, 1, "A queued chat must not reserve another native child")
        XCTAssertFalse(queued.ended)
        await gate.release()
        try await wait { output.ended }
        await consumer.value
        try await wait { try await observe(run, .finish) == .settled }
        XCTAssertTrue(output.completed)
        XCTAssertNil(output.error)
        XCTAssertEqual(admission.finished, workspace ? 1 : 0)
        XCTAssertTrue(binding.workspace.publicationFence.authorize(grantID: binding.workspace.configuration.grantId))
        let snapshot = await probe.snapshot()
        XCTAssertEqual(snapshot.runs, 1, "Native completion cannot dispatch the queued chat before the library acknowledges the original ticket")
        XCTAssertEqual(snapshot.reservations, 1)
        XCTAssertFalse(queued.ended)
        XCTAssertEqual(snapshot.cancels, 0)
        XCTAssertEqual(snapshot.disconnects, 0)
        XCTAssertTrue(run.acknowledgeCleanup())
        try await wait { try await observe(next, .finish) == .settled && queued.ended }
        await nextConsumer.value
        XCTAssertTrue(queued.completed)
        XCTAssertNil(queued.error)
        XCTAssertTrue(next.acknowledgeCleanup())
        let after = await probe.snapshot()
        XCTAssertEqual(after.runs, 2)
    }

    func testCancelStartsExactCleanupBeforeHeldProducerReturns() async throws {
        let gate = gate(), probe = ClaudePreparedProbe(), admission = ClaudePreparedAdmission()
        let runtime = runtime(probe, admission, hook: { _ in await gate.hold() })
        let (request, binding) = try input()
        let run = try prepare(runtime, request, binding)
        let output = ClaudePreparedOutput(), consumer = consume(run, output)
        try await wait { await gate.entered }
        run.requestCancellation()
        try await wait { await probe.snapshot().cancels == 1 }
        let held = try await observe(run, .cancel)
        XCTAssertEqual(held, .pending)
        XCTAssertFalse(output.completed)
        XCTAssertFalse(run.acknowledgeCleanup())
        XCTAssertFalse(binding.workspace.publicationFence.authorize(grantID: binding.workspace.configuration.grantId))
        await gate.release()
        try await wait { try await observe(run, .cancel) == .settled && output.ended }
        await consumer.value
        XCTAssertFalse(output.completed)
        XCTAssertTrue(run.acknowledgeCleanup())
    }

    func testLateTextReservationIsDrainedWithoutActivation() async throws {
        let reserve = gate(), probe = ClaudePreparedProbe(), admission = ClaudePreparedAdmission()
        let runtime = runtime(probe, admission, reserve: reserve)
        let run = try prepare(runtime, try input().0)
        let output = ClaudePreparedOutput(), consumer = consume(run, output)
        try await wait { await reserve.entered }
        run.requestCancellation()
        let held = try await observe(run, .cancel)
        XCTAssertEqual(held, .pending)
        await reserve.release()
        try await wait { try await observe(run, .cancel) == .settled && output.ended }
        await consumer.value
        let snapshot = await probe.snapshot()
        XCTAssertEqual(snapshot.reservations, 1)
        XCTAssertEqual(snapshot.runs, 0)
        XCTAssertEqual(snapshot.cancels, 1)
        XCTAssertEqual(admission.resolutions, 1)
        XCTAssertTrue(run.acknowledgeCleanup())
    }

    func testConsumerTerminationStartsCleanupWhileProducerIsHeld() async throws {
        let gate = gate(), probe = ClaudePreparedProbe(), admission = ClaudePreparedAdmission()
        let runtime = runtime(probe, admission, hook: { _ in await gate.hold() })
        let run = try prepare(runtime, try input().0)
        let output = ClaudePreparedOutput(), consumer = consume(run, output)
        try await wait { await gate.entered }
        consumer.cancel()
        try await wait { await probe.snapshot().cancels == 1 }
        let held = try await observe(run, .finish)
        XCTAssertEqual(held, .pending)
        await gate.release()
        try await wait { try await observe(run, .cancel) == .settled && output.ended }
        await consumer.value
        XCTAssertFalse(output.completed)
        XCTAssertTrue(run.acknowledgeCleanup())
    }

    func testPendingReceiptRetriesSameReservationWithoutReplayingProducer() async throws {
        let probe = ClaudePreparedProbe(state: .pending), admission = ClaudePreparedAdmission()
        let runtime = runtime(probe, admission)
        let run = try prepare(runtime, try input().0)
        let output = ClaudePreparedOutput(), consumer = consume(run, output)
        try await wait { output.ended }
        await consumer.value
        let first = await probe.snapshot()
        XCTAssertEqual(first.cleanups, 1)
        XCTAssertEqual(first.runs, 1)
        XCTAssertFalse(run.acknowledgeCleanup())
        await probe.setState(.settled)
        try await wait { try await observe(run, .cancel) == .settled }
        let after = await probe.snapshot()
        XCTAssertEqual(after.reservations, 1)
        XCTAssertEqual(after.runs, 1)
        XCTAssertEqual(after.cleanups, 2)
        XCTAssertTrue(run.acknowledgeCleanup())
        XCTAssertFalse(output.completed)
    }

    func testUnknownIsStickyAndRetainsOriginalClientAfterTicketDrop() async throws {
        let probe = ClaudePreparedProbe(state: .ownershipUnknown), admission = ClaudePreparedAdmission()
        var client: ClaudePreparedClient? = ClaudePreparedClient(probe)
        weak var original = client
        var runtime: NativeClaudeTextRuntime? = makeRuntime(try XCTUnwrap(client), admission)
        var run: NativePreparedRuntimeRun? = try prepare(try XCTUnwrap(runtime), try input().0)
        let output = ClaudePreparedOutput(), consumer = consume(try XCTUnwrap(run), output)
        try await wait { output.ended }
        await consumer.value
        try await wait { try await observe(try XCTUnwrap(run), .finish) == .ownershipUnknown }
        await probe.setState(.settled)
        let later = try await observe(try XCTUnwrap(run), .cancel)
        XCTAssertEqual(later, .ownershipUnknown)
        XCTAssertFalse(try XCTUnwrap(run).acknowledgeCleanup())
        run = nil; runtime = nil; client = nil
        XCTAssertNotNil(original)
        let snapshot = await probe.snapshot()
        XCTAssertEqual(snapshot.cleanups, 1)
        XCTAssertEqual(snapshot.acks, 0)
    }

    func testCurrentnessRevokedDuringNativeAcknowledgmentCannotPublishSuccess() async throws {
        let ack = gate(), probe = ClaudePreparedProbe(), admission = ClaudePreparedAdmission()
        let runtime = runtime(probe, admission, acknowledgment: ack)
        let (request, binding) = try input()
        let run = try prepare(runtime, request, binding)
        let output = ClaudePreparedOutput(), consumer = consume(run, output)
        try await wait { await ack.entered }
        admission.current = false
        run.requestCancellation()
        let pending = try await observe(run, .cancel)
        XCTAssertEqual(pending, .pending)
        XCTAssertFalse(output.completed)
        await ack.release()
        try await wait { try await observe(run, .cancel) == .settled && output.ended }
        await consumer.value
        XCTAssertFalse(output.completed)
        XCTAssertEqual(admission.finished, 1)
        XCTAssertTrue(run.acknowledgeCleanup())
    }

    func testUniteratedStreamCanBeCancelledWithoutStartingAnotherProducer() async throws {
        let gate = gate(), probe = ClaudePreparedProbe(), admission = ClaudePreparedAdmission()
        let runtime = runtime(probe, admission, hook: { _ in await gate.hold() })
        let run = try prepare(runtime, try input().0)
        let stream = run.events() // No consumer is required for cleanup ownership.
        try await wait { await gate.entered }
        run.requestCancellation()
        try await wait { await probe.snapshot().cancels == 1 }
        let duplicate = ClaudePreparedOutput()
        let duplicateTask = consume(run, duplicate)
        try await wait { duplicate.ended }
        await duplicateTask.value
        XCTAssertFalse(duplicate.completed)
        await gate.release()
        try await wait { try await observe(run, .cancel) == .settled }
        XCTAssertTrue(run.acknowledgeCleanup())
        withExtendedLifetime(stream) {}
        let snapshot = await probe.snapshot()
        XCTAssertEqual(snapshot.runs, 1)
    }

    func testDelayedLegacyStringCancellationCannotTargetPreparedSuccessorAcrossRuntimeCopies() async throws {
        let probe = ClaudePreparedProbe(), client = ClaudePreparedClient(probe)
        let store = NativeClaudeSubscriptionStore(factory: { client }, openBrowser: { _ in false })
        store.reconnectSavedAccount()
        try await wait { store.isConnected }
        let legacy = try XCTUnwrap(store.makeChatRuntime() as? NativeClaudeTextRuntime)
        let prepared = try XCTUnwrap(store.makeChatRuntime() as? NativeClaudeTextRuntime)
        let request = try input(accountID: try XCTUnwrap(store.chatAdmissionID)).0
        let previous = ClaudePreparedOutput()
        let oldConsumer = Task {
            do {
                for try await event in legacy.events(for: request) {
                    if case .completed = event { previous.completed = true }
                }
            } catch { previous.error = error }
            previous.ended = true
        }
        addTeardownBlock { oldConsumer.cancel() }
        try await wait { previous.ended }
        await oldConsumer.value
        XCTAssertTrue(previous.completed)
        XCTAssertNil(previous.error)
        // Join a possible final legacy tail before reserving its deliberately
        // reused text ID through a different production runtime copy.
        try await cancelAndWait(legacy, requestID: request.requestID)
        let run = try prepare(prepared, request)
        try await cancelAndWait(legacy, requestID: request.requestID)
        let output = ClaudePreparedOutput(), consumer = consume(run, output)
        try await wait { try await observe(run, .finish) == .settled && output.ended }
        await consumer.value
        XCTAssertTrue(output.completed, "A stale legacy request string must not seal the exact prepared ticket")
        XCTAssertNil(output.error)
        let snapshot = await probe.snapshot()
        XCTAssertEqual(snapshot.reservations, 1)
        XCTAssertEqual(snapshot.cancels, 0)
        XCTAssertTrue(run.acknowledgeCleanup())
        let stopped = ClaudePreparedOutput()
        let disconnect = Task { await store.disconnect(); stopped.ended = true }
        addTeardownBlock { disconnect.cancel() }
        try await wait { stopped.ended }
        await disconnect.value
    }

    func testAcknowledgedWorkspaceTicketCancellationAndDropPreserveSuccessfulFence() async throws {
        let probe = ClaudePreparedProbe(), admission = ClaudePreparedAdmission()
        let runtime = runtime(probe, admission)
        let (request, binding) = try input()
        var run: NativePreparedRuntimeRun? = try prepare(runtime, request, binding)
        let output = ClaudePreparedOutput(), consumer = consume(try XCTUnwrap(run), output)
        try await wait { try await observe(try XCTUnwrap(run), .finish) == .settled && output.ended }
        await consumer.value
        XCTAssertTrue(output.completed)
        XCTAssertTrue(try XCTUnwrap(run).acknowledgeCleanup())
        let before = await probe.snapshot()
        run?.requestCancellation()
        run = nil // Public lifetime sentinel must honor the committed ack too.
        XCTAssertTrue(binding.workspace.publicationFence.authorize(grantID: binding.workspace.configuration.grantId))
        let after = await probe.snapshot()
        XCTAssertEqual(after.cleanups, before.cleanups)
        XCTAssertEqual(after.cancels, before.cancels)
        XCTAssertEqual(after.acks, before.acks)
    }

    func testAcknowledgmentRejectsWhileAcceptedCancellationIsApplying() async throws {
        let gate = ClaudePreparedSynchronousGate()
        addTeardownBlock { gate.release() }
        let output = ClaudePreparedOutput()
        let owner = NativeClaudePreparedRunOwner(run: { $0.finish() }, cleanup: { _ in .settled },
            beginCancellation: {}, cancelAdmission: { gate.hold() }, finishCancellation: {}, release: { true })
        let stream = owner.events()
        try await wait { owner.state == .settled }
        let cancel = Task.detached { owner.requestCancellation(); await MainActor.run { output.ended = true } }
        addTeardownBlock { cancel.cancel() }
        try await wait { gate.entered }
        // The cancellation has been accepted and has captured its admission
        // action. Ack cannot release the slot before that action takes effect.
        XCTAssertFalse(owner.acknowledge())
        await Task.yield()
        XCTAssertFalse(output.ended)
        gate.release()
        try await wait { output.ended }
        await cancel.value
        XCTAssertTrue(owner.acknowledge())
        owner.requestCancellation()
        XCTAssertEqual(gate.entries, 1)
        XCTAssertFalse(gate.timedOut)
        withExtendedLifetime(stream) {}
    }

    func testCancellationWinsBeforeAcceptedEventPublicationClaim() async throws {
        try await cancelBeforePublication(.event)
    }
    func testCancellationWinsBeforeTerminalPublicationClaim() async throws {
        try await cancelBeforePublication(.terminal)
    }
    private func cancelBeforePublication(_ role: NativeClaudePreparedPublicationRole) async throws {
        let gate = gate(), probe = ClaudePreparedProbe(), admission = ClaudePreparedAdmission()
        let client = ClaudePreparedClient(probe)
        let runtime = NativeClaudeTextRuntime(preparedWillPublish: { phase in
            switch (role, phase) {
            case (.event, .event), (.terminal, .terminal): await gate.hold()
            default: break
            }
        }) { _ in
            .init(client: client, isCurrent: { admission.current })
        }
        let run = try prepare(runtime, try input().0)
        let output = ClaudePreparedOutput(), consumer = consume(run, output)
        try await wait { await gate.entered }
        run.requestCancellation()
        let held = try await observe(run, .cancel)
        XCTAssertEqual(held, .pending)
        XCTAssertFalse(output.completed)
        await gate.release()
        try await wait { try await observe(run, .cancel) == .settled && output.ended }
        await consumer.value
        XCTAssertFalse(output.completed)
        switch role {
        case .event:
            XCTAssertEqual(output.events, 0, "Cancellation won after the initial check and before accepted could enqueue")
            let snapshot = await probe.snapshot()
            XCTAssertEqual(snapshot.cancels, 1)
        case .terminal:
            XCTAssertEqual(output.events, 1, "Only the earlier accepted event may remain queued")
        }
        XCTAssertTrue(run.acknowledgeCleanup())
    }

    func testProductionStoreTextRuntimeCopiesShareAdmissionThroughOuterAcknowledgment() async throws {
        try await sharedStoreAdmission(workspace: false)
    }
    func testProductionStoreWorkspaceRuntimeCopiesShareAdmissionAndReplayTombstone() async throws {
        try await sharedStoreAdmission(workspace: true)
    }
    private func sharedStoreAdmission(workspace: Bool) async throws {
        let acknowledgment = gate(), probe = ClaudePreparedProbe()
        let client = ClaudePreparedClient(probe, acknowledgment: acknowledgment)
        let store = NativeClaudeSubscriptionStore(factory: { client }, openBrowser: { _ in false })
        store.reconnectSavedAccount()
        try await wait { store.isConnected }
        let first = try XCTUnwrap(store.makeChatRuntime() as? NativeClaudeTextRuntime)
        let second = try XCTUnwrap(store.makeChatRuntime() as? NativeClaudeTextRuntime)
        let (request, binding) = try input(accountID: try XCTUnwrap(store.chatAdmissionID))
        let run = try prepare(first, request, workspace ? binding : nil)
        // No async resolution or account reservation can rescue this check.
        XCTAssertThrowsError(try prepare(second, request, workspace ? binding : nil))
        let before = await probe.snapshot()
        XCTAssertEqual(before.reservations, 0)
        let output = ClaudePreparedOutput(), consumer = consume(run, output)
        try await wait { await acknowledgment.entered }
        XCTAssertThrowsError(try prepare(second, request, workspace ? binding : nil))
        let pending = try await observe(run, .finish)
        XCTAssertEqual(pending, .pending)
        await acknowledgment.release()
        try await wait { try await observe(run, .finish) == .settled && output.ended }
        await consumer.value
        XCTAssertTrue(output.completed)
        let native = await probe.snapshot()
        XCTAssertEqual(native.acks, 1)
        // The account has released its exact inner receipt, but the outer
        // library has not acknowledged the run or released store admission.
        XCTAssertThrowsError(try prepare(second, request, workspace ? binding : nil))
        let (freshRequest, freshBinding) = try input(accountID: try XCTUnwrap(store.chatAdmissionID))
        let fresh = try prepare(second, freshRequest, workspace ? freshBinding : nil)
        let queued = ClaudePreparedOutput(), freshConsumer = consume(fresh, queued)
        try await wait { queued.events == 1 }
        let beforeAck = await probe.snapshot()
        XCTAssertEqual(beforeAck.reservations, 1, "The shared account cannot enter a queued grant until the exact outer acknowledgment")
        XCTAssertFalse(queued.ended)
        XCTAssertTrue(run.acknowledgeCleanup())
        XCTAssertThrowsError(try prepare(second, request, workspace ? binding : nil))
        try await wait { try await observe(fresh, .finish) == .settled && queued.ended }
        await freshConsumer.value
        XCTAssertTrue(queued.completed)
        XCTAssertNil(queued.error)
        XCTAssertTrue(fresh.acknowledgeCleanup())
        let afterAck = await probe.snapshot()
        XCTAssertEqual(afterAck.reservations, 2)
        let stopped = ClaudePreparedOutput()
        let disconnect = Task { await store.disconnect(); stopped.ended = true }
        addTeardownBlock { disconnect.cancel() }
        try await wait { stopped.ended }
        await disconnect.value
        XCTAssertFalse(store.isConnected)
    }

    private func runtime(_ probe: ClaudePreparedProbe, _ admission: ClaudePreparedAdmission,
        reserve: ClaudePreparedGate? = nil, acknowledgment: ClaudePreparedGate? = nil,
        hook: @escaping @Sendable (NativeClaudePreparedTaskRole) async -> Void = { _ in }) -> NativeClaudeTextRuntime {
        makeRuntime(ClaudePreparedClient(probe, reserve: reserve, acknowledgment: acknowledgment), admission, hook: hook)
    }
    private func makeRuntime(_ client: ClaudePreparedClient, _ admission: ClaudePreparedAdmission,
        hook: @escaping @Sendable (NativeClaudePreparedTaskRole) async -> Void = { _ in }) -> NativeClaudeTextRuntime {
        NativeClaudeTextRuntime(preparedTaskDidReturnBody: hook) { _ in
            admission.resolutions += 1
            return .init(client: client, isCurrent: { admission.current },
                failed: { _ in admission.failures += 1 }, admitWorkspace: { _ in admission.admitted += 1 },
                finishWorkspace: { _ in admission.finished += 1 })
        }
    }
    private func input(accountID suppliedAccountID: String? = nil) throws -> (NativeRuntimeGenerateRequest, NativeSubscriptionRunBinding) {
        let accountID = suppliedAccountID ?? UUID().uuidString.lowercased()
        let request = try NativeRuntimeGenerateRequest(prompt: "fixture",
            provider: .init(kind: .claude, providerId: "claude", modelId: "default", baseUrl: ""), subscriptionConnectionID: accountID)
        let workspace = try NativeWorkspaceRunBinding(configuration: .init(grantID: UUID().uuidString.lowercased(),
            tools: NativeSubscriptionToolCatalog.readNames)) { _, _ in XCTFail("No native tools"); return .init(success: false, output: "unused") }
        return (request, .init(requestID: request.requestID, subscriptionConnectionID: accountID, workspace: workspace, isCurrent: { true }))
    }
    private func prepare(_ runtime: NativeClaudeTextRuntime, _ request: NativeRuntimeGenerateRequest,
        _ binding: NativeSubscriptionRunBinding? = nil) throws -> NativePreparedRuntimeRun {
        try runtime.prepareRun(for: request, toolHandler: nil, subscriptionBinding: binding, workspaceBinding: nil)
    }
    private func gate() -> ClaudePreparedGate {
        let gate = ClaudePreparedGate()
        addTeardownBlock { await gate.release() }
        return gate
    }
    private func consume(_ run: NativePreparedRuntimeRun, _ output: ClaudePreparedOutput) -> Task<Void, Never> {
        let stream = run.events()
        let task = Task {
            do { for try await event in stream { output.events += 1; if case .completed = event { output.completed = true } } }
            catch { output.error = error }
            output.ended = true
        }
        addTeardownBlock { task.cancel() }
        return task
    }
    private func cancelAndWait(_ runtime: NativeClaudeTextRuntime, requestID: String) async throws {
        let output = ClaudePreparedOutput()
        let task = Task { await runtime.cancel(requestID: requestID); output.ended = true }
        addTeardownBlock { task.cancel() }
        try await wait { output.ended }
        await task.value
    }
    private func observe(_ run: NativePreparedRuntimeRun, _ mode: NativeRuntimeCleanupMode) async throws -> NativeRuntimeCleanupState {
        let output = ClaudePreparedObservation()
        let task = Task { output.state = await run.cleanup(mode) }
        addTeardownBlock { task.cancel() }
        try await wait { output.state != nil }
        await task.value
        return try XCTUnwrap(output.state)
    }
    private func wait(_ predicate: () async throws -> Bool) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(3))
        while !(try await predicate()) {
            guard ContinuousClock.now < deadline else { throw NativeRuntimeError.timedOut }
            await Task.yield()
        }
    }
}

@MainActor private final class ClaudePreparedAdmission {
    var resolutions = 0, admitted = 0, finished = 0, failures = 0
    var current = true
}
@MainActor private final class ClaudePreparedOutput { var completed = false, ended = false; var events = 0; var error: Error? }
private actor ClaudePreparedGate {
    private(set) var entered = false
    private var released = false
    private var waiters: [CheckedContinuation<Void, Never>] = []
    func hold() async { entered = true; if !released { await withCheckedContinuation { waiters.append($0) } } }
    func release() { released = true; let pending = waiters; waiters.removeAll(); pending.forEach { $0.resume() } }
}
private actor ClaudePreparedProbe {
    struct Snapshot: Sendable { let reservations: Int; let runs: Int; let cancels: Int; let cleanups: Int; let acks: Int; let disconnects: Int }
    private var reservations = 0, runs = 0, cancels = 0, cleanups = 0, acks = 0, disconnects = 0
    private var state: NativeRuntimeCleanupState
    private var acknowledged = Set<UUID>()
    private var cancelled = Set<UUID>()
    init(state: NativeRuntimeCleanupState = .settled) { self.state = state }
    func reserve() -> UUID { reservations += 1; return UUID() }
    func ran() { runs += 1 }
    func cleanup(_ mode: NativeRuntimeCleanupMode, id: UUID) -> NativeRuntimeCleanupState {
        if acknowledged.contains(id) { return .settled }
        cleanups += 1
        if mode == .cancel, cancelled.insert(id).inserted { cancels += 1 }
        return state
    }
    func acknowledge(_ id: UUID) -> Bool {
        guard state == .settled else { return false }
        if acknowledged.insert(id).inserted { acks += 1 }
        return true
    }
    func setState(_ state: NativeRuntimeCleanupState) { self.state = state }
    func disconnect() { disconnects += 1 }
    func snapshot() -> Snapshot { .init(reservations: reservations, runs: runs, cancels: cancels, cleanups: cleanups, acks: acks, disconnects: disconnects) }
}
private actor ClaudePreparedClient: NativeClaudeAccountConnecting {
    nonisolated let supportsWorkspaceReads = true
    let probe: ClaudePreparedProbe
    private var disconnected = false
    let reserve: ClaudePreparedGate?
    let acknowledgment: ClaudePreparedGate?
    init(_ probe: ClaudePreparedProbe, reserve: ClaudePreparedGate? = nil, acknowledgment: ClaudePreparedGate? = nil) {
        self.probe = probe; self.reserve = reserve; self.acknowledgment = acknowledgment
    }
    func generateText(_ request: NativeRuntimeGenerateRequest,
        onEvent: @escaping @Sendable (NativeRuntimeEvent) async throws -> Void) async throws {
        try await onEvent(.accepted)
        try await onEvent(.completed(text: "legacy reply", finishReason: "stop", usage: nil))
    }
    func reserveText(_ request: NativeRuntimeGenerateRequest) async throws -> NativeClaudePreparedTextReservation {
        await reserve?.hold()
        let id = await probe.reserve()
        return .init(run: { [self] sink in
            await probe.ran()
            try await sink(.accepted)
            try await sink(.completed(text: "reply", finishReason: "stop", usage: nil))
        }, cleanup: { [self] mode in await probe.cleanup(mode, id: id) }, acknowledge: { [self] in
            await acknowledgment?.hold(); return await probe.acknowledge(id)
        })
    }
    func reserveWorkspace(_ request: NativeRuntimeGenerateRequest, binding: NativeSubscriptionRunBinding) async throws -> NativeClaudeWorkspaceReservation {
        await reserve?.hold()
        let id = await probe.reserve()
        return .init(run: { [self] sink in
            await probe.ran()
            try sink(.completed(text: "reply", finishReason: "stop", usage: nil))
        }, cleanup: { [self] mode in await probe.cleanup(mode, id: id) }, acknowledge: { [self] in
            await acknowledgment?.hold(); return await probe.acknowledge(id)
        })
    }
    func readAccount() async throws -> NativeClaudeAccountSummary? { .init(authMethod: "claude.ai", subscriptionType: "pro") }
    func login(subscription: Bool, onChallenge: @escaping @Sendable (NativeClaudeLoginChallenge) async -> Void) async throws { throw NativeClaudeAccountError.invalidRequest }
    func disconnect() async -> Bool { disconnected = true; await probe.disconnect(); return true }
    var cleanupState: NativeRuntimeCleanupState { disconnected ? .settled : .pending }
    func disconnectState() async -> NativeRuntimeCleanupState { _ = await disconnect(); return .settled }
    func observeDisconnectCleanup() async -> NativeRuntimeCleanupState { await disconnectState() }
}

@MainActor private final class ClaudePreparedObservation { var state: NativeRuntimeCleanupState? }

private final class ClaudePreparedSynchronousGate: @unchecked Sendable {
    private let lock = NSLock()
    private let signal = DispatchSemaphore(value: 0)
    private var count = 0
    private var timeout = false
    var entered: Bool { lock.withLock { count > 0 } }
    var entries: Int { lock.withLock { count } }
    var timedOut: Bool { lock.withLock { timeout } }
    func hold() {
        lock.withLock { count += 1 }
        if signal.wait(timeout: .now() + 3) != .success { lock.withLock { timeout = true } }
    }
    func release() { signal.signal() }
}
