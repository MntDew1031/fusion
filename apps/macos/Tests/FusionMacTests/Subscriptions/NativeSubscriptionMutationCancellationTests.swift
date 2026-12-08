import Foundation
import FusionCore
import XCTest
@testable import FusionMac

@MainActor
final class NativeSubscriptionMutationCancellationTests: XCTestCase {
    func testCancelBeforeCommitKeepsEditorLeaseUntilNativeSettlementAndWritesNothing() async throws {
        try await exerciseHeldCommit(afterCommit: false)
    }

    func testCancelAfterCommitKeepsEditorLeaseUntilUncertainSettlementAndRetainsJournal() async throws {
        try await exerciseHeldCommit(afterCommit: true)
    }

    private func exerciseHeldCommit(afterCommit: Bool) async throws {
        let checkpoint = HeldMutationCheckpoint(afterCommit: afterCommit)
        let h = try await CancellationMutationHarness(checkpoint: checkpoint)
        defer { checkpoint.release(); h.abort() }
        let run = try h.start()
        let review = try await h.review()
        h.store.resolveReview(id: review.id, approved: true)
        try await h.wait { checkpoint.entered }
        let destination = h.root.appendingPathComponent("target")
        XCTAssertEqual(FileManager.default.fileExists(atPath: destination.path), afterCommit)
        XCTAssertTrue(h.window.agentMutationHold)
        XCTAssertTrue(h.other.agentMutationHold)
        XCTAssertTrue(h.window.editors.isEditingSuspended)
        XCTAssertFalse(h.window.canPrepareForQuit)
        XCTAssertTrue(h.store.isApplying)
        let journals = try h.journals()
        XCTAssertEqual(journals.count, 1)
        let journal = try XCTUnwrap(journals.first)
        XCTAssertTrue(FileManager.default.fileExists(atPath: journal.appendingPathComponent("intent.json").path))
        let retainedIntent = try Data(contentsOf: journal.appendingPathComponent("intent.json"))
        XCTAssertFalse(FileManager.default.fileExists(atPath: journal.appendingPathComponent("verified.json").path))

        h.session.cancelAdmission()
        run.task?.cancel()
        XCTAssertFalse(h.authorized)
        let drain = Task { await h.session.cancelAndDrain() }
        // Physical native work still owns the editor exclusion. A successor
        // window also inherits it; cancellation must not pretend work settled.
        let fresh = h.services.makeWindow()
        XCTAssertTrue(fresh.agentMutationHold)
        XCTAssertTrue(h.window.agentMutationHold)
        XCTAssertFalse(run.finished)
        XCTAssertNil(h.window.chooseFolder())
        XCTAssertTrue(h.writes.values.isEmpty)
        checkpoint.release()
        try await h.wait { run.finished }
        _ = await drain.value
        XCTAssertNotNil(run.error)
        for window in [h.window, h.other, fresh] {
            XCTAssertFalse(window.agentMutationHold)
            XCTAssertFalse(window.editors.isEditingSuspended)
        }
        XCTAssertFalse(h.store.isApplying)
        XCTAssertTrue(h.writes.values.isEmpty)
        XCTAssertEqual(try Data(contentsOf: journal.appendingPathComponent("intent.json")), retainedIntent)
        // Create has no original snapshot. Before commit the proposed bytes stay
        // in the journal; after atomic rename those exact bytes are the target.
        XCTAssertFalse(FileManager.default.fileExists(atPath: journal.appendingPathComponent("original").path))
        XCTAssertEqual(FileManager.default.fileExists(atPath: journal.appendingPathComponent("proposed").path), !afterCommit)
        if !afterCommit { XCTAssertEqual(try Data(contentsOf: journal.appendingPathComponent("proposed")), Data(CancellationMutationHarness.text.utf8)) }
        XCTAssertEqual(FileManager.default.fileExists(atPath: destination.path), afterCommit)
        if afterCommit {
            XCTAssertEqual(try Data(contentsOf: destination), Data(CancellationMutationHarness.text.utf8))
            // Cancellation interrupts the native postcommit verification path.
            // A changed destination must never become a clean no-write failure.
            XCTAssertTrue(h.store.mutationStatus?.contains("may have changed") == true)
            XCTAssertTrue(h.store.mutationStatus?.contains("Do not retry automatically") == true)
            XCTAssertFalse(FileManager.default.fileExists(atPath: journal.appendingPathComponent("verified.json").path))
        } else {
            XCTAssertTrue(h.store.mutationStatus?.contains("No destination file was written") == true)
            XCTAssertFalse(FileManager.default.fileExists(atPath: journal.appendingPathComponent("verified.json").path))
        }
        await fresh.close()
        await h.close()
    }

    func testRealPendingReviewCanOutliveOriginalGenerationDurationWithoutRefill() async throws {
        let h = try await CancellationMutationHarness(remaining: .seconds(1))
        defer { h.abort() }
        let run = try h.start()
        let review = try await h.review()
        let before = try h.budget.remainingGeneration()
        try await Task.sleep(for: .milliseconds(1100))
        XCTAssertTrue(h.authorized)
        XCTAssertFalse(run.finished)
        XCTAssertEqual(h.store.pendingReview?.id, review.id)
        XCTAssertEqual(try h.budget.remainingGeneration(), before)
        h.store.resolveReview(id: review.id, approved: true)
        try await h.wait { run.finished }
        XCTAssertNil(run.error)
        XCTAssertEqual(h.writes.values.count, 1)
        XCTAssertEqual(try Data(contentsOf: h.root.appendingPathComponent("target")), Data(CancellationMutationHarness.text.utf8))
        XCTAssertLessThan(try h.budget.remainingGeneration(), before)
        try await h.session.finishVendorTurn()
        try h.budget.finish()
        XCTAssertTrue(h.authorized, "Normal finish preserves the original fence for final delivery")
        await h.close()
    }

    func testSharedReviewExpiryRevokesSynchronouslyAndSettlesActualReviewContinuation() async throws {
        let clock = MutationReviewClock()
        defer { clock.close() }
        let h = try await CancellationMutationHarness(clock: clock.clock)
        defer { h.abort() }
        let run = try h.start()
        let review = try await h.review()
        clock.advance(to: .milliseconds(599_999))
        try h.budget.check()
        XCTAssertTrue(h.authorized)
        XCTAssertEqual(h.store.pendingReview?.id, review.id)
        clock.advance(to: .seconds(600))
        XCTAssertThrowsError(try h.budget.check())
        XCTAssertFalse(h.authorized, "Expiry revokes before any observer or actor can run")
        try await h.wait { run.finished && h.store.pendingReview == nil }
        XCTAssertNotNil(run.error)
        XCTAssertFalse(h.store.isApplying)
        XCTAssertFalse(h.window.agentMutationHold)
        XCTAssertTrue(h.writes.values.isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: h.root.appendingPathComponent("target").path))
        h.store.resolveReview(id: review.id, approved: true)
        XCTAssertThrowsError(try h.budget.check())
        XCTAssertTrue(h.writes.values.isEmpty)
        await h.close()
    }
}

private final class HeldMutationCheckpoint: @unchecked Sendable {
    private let lock = NSLock()
    private let semaphore = DispatchSemaphore(value: 0)
    private var hit = false
    private var released = false
    let afterCommit: Bool
    init(afterCommit: Bool) { self.afterCommit = afterCommit }
    var entered: Bool { lock.withLock { hit } }
    func visit(_ boundary: NativeAgentMutationBoundary) throws {
        let matches: Bool
        switch boundary {
        case .beforeCommit: matches = !afterCommit
        case .afterCommit: matches = afterCommit
        case .recoveryReady: matches = false
        }
        guard matches else { return }
        let wait = lock.withLock { hit = true; return !released }
        if wait && semaphore.wait(timeout: .now() + 5) != .success { throw NativeRuntimeError.timedOut }
    }
    func release() { if lock.withLock({ if released { return false }; released = true; return true }) { semaphore.signal() } }
}

private final class CancellationMutationWrites: @unchecked Sendable {
    private let lock = NSLock()
    private var bytes: [Data] = []
    var values: [Data] { lock.withLock { bytes } }
    func append(_ data: Data) { lock.withLock { bytes.append(data) } }
}

@MainActor
private final class CancellationMutationRun {
    var task: Task<Void, Never>?
    var finished = false
    var error: Error?
}

@MainActor
private final class CancellationMutationHarness {
    static let text = "actual native held commit 🌱\n"
    let base: URL
    let root: URL
    let services: NativeProjectServices
    let window: ProjectWindowStore
    let other: ProjectWindowStore
    let store = NativeAgentWorkspaceAccessStore()
    let writes = CancellationMutationWrites()
    let scope = NativeSubscriptionVendorScope.codex(session: UUID(), thread: try! .init("thread"), turn: try! .init("turn"))
    var binding: NativeWorkspaceRunBinding!
    var budget: NativeSubscriptionRunBudget!
    var session: NativeSubscriptionToolSession!
    private var runs: [CancellationMutationRun] = []
    var authorized: Bool { binding.publicationFence.authorize(grantID: binding.configuration.grantId) }

    init(checkpoint: HeldMutationCheckpoint? = nil, remaining: Duration = .seconds(30),
         clock: NativeSubscriptionRunBudget.Clock = .continuous) async throws {
        base = URL(fileURLWithPath: "/private/tmp/fusion-mutation-cancellation-" + UUID().uuidString)
        root = base.appendingPathComponent("workspace")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let resources = ProjectResourceBudget()
        services = NativeProjectServices(profileID: LocalProfileID(), budget: resources,
            projectStorage: ProjectGrantStorage(rootURL: base.appendingPathComponent("metadata"), budget: resources))
        window = services.makeWindow(); other = services.makeWindow()
        let request = try XCTUnwrap(window.chooseFolder())
        window.pickerCompleted(.success([root]), request: request)
        window.confirmConsent()
        await window.waitForOpening()
        let selection = try XCTUnwrap(window.selection)
        let host = try NativeAgentWorkspaceHost(rootURL: root, allowsEditing: true, mutationCheckpoint: { try checkpoint?.visit($0) })
        XCTAssertEqual(selection.rootIdentity, host.rootIdentity)
        let services = services
        store.acquireMutationLease = { try services.acquireAgentMutation(selection: $0, review: $1) }
        await store.replaceHost(host, selection: selection)
        store.requireApprovalForSession()
        binding = try XCTUnwrap(store.binding(selection: selection, isCurrent: { true }))
        let fence = binding.publicationFence
        budget = try NativeSubscriptionRunBudget(remaining: remaining, clock: clock, onExpiry: { fence.revoke() })
        let writes = writes
        let publisher = NativeSubscriptionToolPublisher(prepare: { try .encode(identity: $0, projection: $1) },
            publish: { reply, admission in try admission.perform { writes.append(reply.bytes) } }, cancelAndDrain: { true })
        let capability = try NativeSubscriptionReadCapability(provider: .codex, verifiedVersion: NativeCodexProtocol.supportedVersion,
            transfer: .init(frameBytes: 4194304, replyBytesPerTurn: 16777216, maximumProjectedTextUTF16Units: 2097152),
            workspaceCapability: .reviewedMutations)
        session = try NativeSubscriptionToolSession(binding: .init(requestID: "mutation-cancellation", subscriptionConnectionID: UUID().uuidString,
            workspace: binding, isCurrent: { fence.authorize(grantID: host.grantID) }), scope: scope, capability: capability,
            publisher: publisher, budget: budget)
    }
    func start() throws -> CancellationMutationRun {
        let call = NativeSubscriptionVendorCall(identity: .init(scope: scope, rpc: .integer(1), call: try .init("call"), message: nil, outerControl: nil),
            nativeToolName: "createFile", argumentsJSON: try JSONSerialization.data(withJSONObject: ["path": "target", "text": Self.text]))
        let run = CancellationMutationRun(); runs.append(run)
        let session = session!
        run.task = Task {
            do { try await session.submit(call) } catch { run.error = error }
            run.finished = true
        }
        return run
    }
    func review() async throws -> NativeAgentMutationReview {
        try await wait { self.store.pendingReview != nil }
        // Native beginApproval completes before the store exposes this review.
        return try XCTUnwrap(store.pendingReview)
    }
    func wait(_ predicate: () -> Bool) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while !predicate() {
            guard ContinuousClock.now < deadline else { throw NativeRuntimeError.timedOut }
            try await Task.sleep(for: .milliseconds(2))
        }
    }
    func journals() throws -> [URL] {
        try FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)
            .filter { $0.lastPathComponent.hasPrefix(".fusion-agent-recovery-") && $0.lastPathComponent != ".fusion-agent-recovery-lock" && $0.lastPathComponent != ".fusion-agent-recovery-archive" }
    }
    func abort() { session?.cancelAdmission(); runs.forEach { $0.task?.cancel() }; store.disconnect() }
    func close() async {
        abort()
        _ = await session.cancelAndDrain()
        await window.close(); await other.close()
        if runs.allSatisfy({ $0.finished }) { try? FileManager.default.removeItem(at: base) }
    }
}

/// Timer wake is intentionally withheld: admission itself must detect expiry.
private final class MutationReviewClock: @unchecked Sendable {
    private let lock = NSLock()
    private var time = Duration.zero
    private var closed = false
    private var sleepers: [CheckedContinuation<Void, Error>] = []
    var clock: NativeSubscriptionRunBudget.Clock {
        .init(now: { self.lock.withLock { self.time } }, sleepUntil: { _ in
            try await withCheckedThrowingContinuation { continuation in
                let done = self.lock.withLock {
                    if self.closed { return true }
                    self.sleepers.append(continuation); return false
                }
                if done { continuation.resume(throwing: CancellationError()) }
            }
        })
    }
    func advance(to value: Duration) { lock.withLock { time = value } }
    func close() {
        let pending = lock.withLock { closed = true; let pending = sleepers; sleepers.removeAll(); return pending }
        pending.forEach { $0.resume(throwing: CancellationError()) }
    }
}
