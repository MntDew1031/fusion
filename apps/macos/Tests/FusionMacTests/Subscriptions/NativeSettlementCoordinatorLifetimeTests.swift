import Darwin
import Foundation
import XCTest
@testable import FusionMac

#if DEBUG
@MainActor
final class NativeSettlementCoordinatorLifetimeTests: XCTestCase {
    func testFailedInitializationNeverCreatesRetainedCoordinator() async throws {
        for mode in ["missingBudget", "bothBudgets", "cancelledBudget", "revokedFence"] {
            let h = try await CoordinatorFixture()
            defer { h.project.cleanUp() }
            let observed = CoordinatorObservation()
            if mode == "cancelledBudget" { h.budget.cancel() }
            if mode == "revokedFence" { h.binding.workspace.publicationFence.revoke() }
            XCTAssertThrowsError(try h.session(
                budget: mode == "missingBudget" ? nil : h.budget,
                deadline: mode == "bothBudgets" ? .init(remaining: .seconds(30)) : nil,
                observed: observed), mode)
            XCTAssertEqual(observed.created, 0, mode)
            XCTAssertNil(observed.coordinator, mode)
            await h.close()
        }
    }

    func testSuccessfulSessionCachesWitnessAndReleasesCoordinator() async throws {
        let h = try await CoordinatorFixture()
        defer { h.project.cleanUp() }
        let observed = CoordinatorObservation()
        var session: NativeSubscriptionToolSession? = try h.session(budget: h.budget, observed: observed)
        XCTAssertEqual(observed.created, 1, "the allocation observer must actually be connected")
        let identity = try XCTUnwrap(session?.nativeIdentity)
        let first = await session?.settleNatively()
        let repeated = await session?.settleNatively()
        XCTAssertTrue(try XCTUnwrap(first).identifies(identity))
        XCTAssertTrue(try XCTUnwrap(repeated).identifies(identity))
        XCTAssertTrue(try XCTUnwrap(repeated).admission === h.admission)
        session = nil
        try await waitUntil { observed.coordinator == nil }
        await h.close()
        XCTAssertTrue(h.commands.settled)
    }

    func testWitnessIsNotCachedBeforeOriginalJoinActuallyReturns() async throws {
        let h = try await CoordinatorFixture()
        defer { h.project.cleanUp() }
        let schedule = CoordinatorSchedule(holdSuccessfulJoin: true), observed = CoordinatorObservation()
        let session = try h.session(budget: h.budget, observed: observed,
                                    hook: { await schedule.returned($0) })
        let waiter = Task { await session.settleNatively() }
        try await waitUntil { await schedule.retryHeld }
        XCTAssertFalse(try XCTUnwrap(observed.coordinator).hasCachedSettlement,
                       "success must not be available through the cache while the original join is held")
        await schedule.releaseRetry()
        let witness = await waiter.value
        XCTAssertTrue(try XCTUnwrap(witness).identifies(try XCTUnwrap(session.nativeIdentity)))
        XCTAssertTrue(try XCTUnwrap(observed.coordinator).hasCachedSettlement)
        await h.close()
    }

    func testOldFailedWaiterCannotClearHeldRetryOrCancelItsOwnedJoin() async throws {
        let h = try await CoordinatorFixture()
        let control = NativeAgentCommandSettlementTestControl()
        let schedule = CoordinatorSchedule(), observed = CoordinatorObservation()
        await h.project.commands.setSettlementTestControl(control)
        defer { control.releaseNativeSettlement(); h.project.cleanUp() }
        let session = try h.session(budget: h.budget, observed: observed,
                                    hook: { await schedule.returned($0) })
        let command = NativeSubscriptionVendorCall(identity: .init(scope: h.scope, rpc: .integer(1),
            call: try .init("command"), message: nil, outerControl: nil), nativeToolName: "runCommand",
            argumentsJSON: Data(#"{"path":".","command":"printf held > held.txt"}"#.utf8))
        let work = Task { try await session.submit(command) }
        try await h.project.approve()
        do { try await work.value; XCTFail("pending command handle cannot publish success") } catch {}
        XCTAssertEqual(try String(contentsOf: h.project.root.appendingPathComponent("held.txt"), encoding: .utf8), "held")
        XCTAssertTrue(h.project.store.isApplying)
        XCTAssertFalse(h.commands.nativeConfirmed)

        // A finishes its original join but pauses before clearing its attempt.
        let old = Task { await session.settleNatively() }
        try await waitUntil { await schedule.oldWaiterHeld }
        // A second waiter finishes that same attempt and permits a retry.
        let firstFailure = await session.settleNatively()
        XCTAssertNil(firstFailure)
        let retry = Task { await session.settleNatively() }
        try await waitUntil { await schedule.retryHeld }
        let observedRetryID = await schedule.retryID
        let retryID = try XCTUnwrap(observedRetryID)
        XCTAssertEqual(observed.coordinator?.activeAttemptID, retryID)
        old.cancel() // Cancels this waiter, not the independently owned retry.
        await schedule.releaseOld()
        let oldFailure = await old.value
        XCTAssertNil(oldFailure)
        XCTAssertEqual(observed.coordinator?.activeAttemptID, retryID,
                       "a late waiter must not clear the newer still-held native join")
        await schedule.releaseRetry()
        let retryFailure = await retry.value
        XCTAssertNil(retryFailure)
        XCTAssertFalse(h.commands.nativeConfirmed)
        XCTAssertTrue(h.account.lease.isHeld)

        control.releaseNativeSettlement()
        try await waitUntil { h.commands.nativeConfirmed && !h.project.store.isApplying }
        let witness = await session.settleNatively()
        XCTAssertTrue(try XCTUnwrap(witness).identifies(try XCTUnwrap(session.nativeIdentity)))
        XCTAssertEqual(h.project.releases, 1)
        let cached = await session.settleNatively()
        XCTAssertTrue(try XCTUnwrap(cached).admission === h.admission)
        let count = await schedule.joinCount
        XCTAssertEqual(count, 3, "two failed attempts and one confirmed attempt; cached lookup adds no work")
        await h.close()
        XCTAssertTrue(h.commands.settled)
    }

    private func waitUntil(_ condition: () async -> Bool) async throws {
        for _ in 0..<300 {
            if await condition() { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        throw NativeSubscriptionToolError.invalidPhase
    }
}

private final class CoordinatorObservation: @unchecked Sendable {
    private let lock = NSLock()
    private weak var value: NativeSubscriptionNativeSettlementCoordinator?
    private var count = 0
    var coordinator: NativeSubscriptionNativeSettlementCoordinator? { lock.withLock { value } }
    var created: Int { lock.withLock { count } }
    func record(_ coordinator: NativeSubscriptionNativeSettlementCoordinator) {
        lock.withLock { value = coordinator; count += 1 }
    }
}

private actor CoordinatorSchedule {
    private let holdSuccessfulJoin: Bool
    init(holdSuccessfulJoin: Bool = false) { self.holdSuccessfulJoin = holdSuccessfulJoin }
    private var joins: [UUID] = []
    private var oldContinuation: CheckedContinuation<Void, Never>?
    private var retryContinuation: CheckedContinuation<Void, Never>?
    private(set) var oldWaiterHeld = false
    private(set) var retryHeld = false
    var retryID: UUID? { joins.count > 1 ? joins[1] : nil }
    var joinCount: Int { joins.count }
    func returned(_ role: NativeSubscriptionToolTaskRole) async {
        switch role {
        case .nativeSettlementJoin(let id):
            joins.append(id)
            if joins.count == (holdSuccessfulJoin ? 1 : 2) {
                await withCheckedContinuation { retryContinuation = $0; retryHeld = true }
            }
        case .nativeSettlementWaiter(let id):
            if !holdSuccessfulJoin, id == joins.first, !oldWaiterHeld {
                await withCheckedContinuation { oldContinuation = $0; oldWaiterHeld = true }
            }
        default: break
        }
    }
    func releaseOld() { oldContinuation?.resume(); oldContinuation = nil }
    func releaseRetry() { retryContinuation?.resume(); retryContinuation = nil }
}

@MainActor
private final class CoordinatorFixture {
    let project: NativeSharedWorkspaceFixture
    let account: CoordinatorAccountLock
    let binding: NativeSubscriptionRunBinding
    let scope: NativeSubscriptionVendorScope
    let budget: NativeSubscriptionRunBudget
    let admission: NativeCodexRunNativeAdmission
    let commands: NativeSubscriptionCommandOwnership
    private let transport: NativeCodexMultiplexedTransport
    private let run: NativeCodexMultiplexedRPCBudget.Run

    init() async throws {
        project = try await NativeSharedWorkspaceFixture()
        account = try CoordinatorAccountLock()
        let rpc = NativeCodexMultiplexedRPCBudget()
        let writer = NativeCodexMultiplexedWriter(write: { _ in })
        let router = NativeCodexMultiplexedResponseRouter(budget: rpc, writer: writer)
        let bindings = NativeCodexMultiplexedBindings(budget: rpc)
        transport = NativeCodexMultiplexedTransport(budget: rpc, writer: writer, router: router,
            bindings: bindings, nativeAccountLease: account.lease)
        // Obtain an actual opaque admission. No vendor process or turn is started
        // in this session-unit fixture; it does not claim transport integration.
        run = try await transport.admit(model: "fixture", deliver: { _ in true })
        admission = try await transport.nativeAdmission(for: run)
        let connection = await transport.connectionID
        binding = NativeSubscriptionRunBinding(requestID: UUID().uuidString,
            subscriptionConnectionID: connection.uuidString, workspace: project.binding, isCurrent: { true })
        scope = .codex(session: UUID(), thread: try .init("T"), turn: try .init("U"))
        budget = try NativeSubscriptionRunBudget(remaining: .seconds(30), onExpiry: {})
        commands = try NativeSubscriptionCommandOwnership(lease: account.lease,
            publicationFence: project.binding.publicationFence, obligation: .sharedRun(admission))
    }

    func session(budget: NativeSubscriptionRunBudget?, deadline: NativeSubscriptionRunDeadline? = nil,
                 observed: CoordinatorObservation,
                 hook: @escaping @Sendable (NativeSubscriptionToolTaskRole) async -> Void = { _ in }) throws
        -> NativeSubscriptionToolSession {
        let capability = try NativeSubscriptionReadCapability(provider: .codex, verifiedVersion: NativeCodexProtocol.supportedVersion,
            transfer: .init(frameBytes: 4_194_304, replyBytesPerTurn: 16_777_216,
                            maximumProjectedTextUTF16Units: 2_097_152), workspaceCapability: .reviewedCommands)
        return try NativeSubscriptionToolSession(binding: binding, scope: scope, capability: capability,
            publisher: .init(prepare: { try .encode(identity: $0, projection: $1) },
                publish: { _, admission in try admission.perform {} }, cancelAndDrain: { false }),
            deadline: deadline, budget: budget, commandOwnership: commands, sharedAdmission: admission,
            nativeCoordinatorDidCreate: { observed.record($0) }, taskDidReturnBody: hook)
    }

    func close() async {
        // Actual native handles must already have settled before discharging the
        // fixture's independently never-started vendor obligation.
        commands.closeRegistrationAfterHandlerJoin()
        do {
            let receipt = try await transport.retire(run)
            XCTAssertTrue(commands.observeSharedRunSettlement(receipt))
        }
        catch { XCTFail("fixture vendor retirement failed: \(error)") }
    }
}

private final class CoordinatorAccountLock {
    private let path = "/private/tmp/fusion-coordinator-lock-" + UUID().uuidString
    let lease: NativeCodexStateLease
    init() throws {
        let descriptor = Darwin.open(path, O_CREAT | O_EXCL | O_RDWR | O_CLOEXEC, 0o600)
        guard descriptor >= 0 else { throw NativeSubscriptionToolError.invalidPhase }
        guard flock(descriptor, LOCK_EX | LOCK_NB) == 0 else {
            Darwin.close(descriptor); throw NativeSubscriptionToolError.invalidPhase
        }
        lease = NativeCodexStateLease(descriptor)
    }
    deinit { try? FileManager.default.removeItem(atPath: path) }
}
#endif
