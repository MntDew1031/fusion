import Darwin
import Foundation
import FusionCore
import XCTest
@testable import FusionMac

#if DEBUG
@MainActor
final class NativeSubscriptionCommandOwnershipTests: XCTestCase {
    /// Extracted verbatim to NativeSharedWorkspaceFixture.swift so other
    /// subscription tests can construct the same real workspace.
    private typealias Fixture = NativeSharedWorkspaceFixture

    private func run(_ fixture: Fixture, ownership: NativeSubscriptionCommandOwnership, token: UUID,
                     expected: NativeWorkspaceToolCall? = nil, actual: NativeWorkspaceToolCall? = nil,
                     register: Bool = true) async throws -> NativeAgentCommandAccessSettlement {
        let actual = actual ?? fixture.call()
        try ownership.beginCall(expected ?? actual, token: token)
        let recorder = OwnershipHandleRecorder()
        let context = NativeWorkspaceToolExecutionContext(beginApproval: {}, endApproval: {},
            beginExecution: { try ownership.beganExecution(token: token) },
            registerCommandSettlement: { value in
                recorder.record(value)
                if register { ownership.register(value, token: token) }
            })
        let task = Task { await fixture.binding.handler(actual, context) }
        try await fixture.approve()
        let result = await task.value
        XCTAssertTrue(result.success, result.output)
        ownership.handlerJoined(token: token)
        return try XCTUnwrap(recorder.handle)
    }

    private func waitUntil(_ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(3))
        while !condition(), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(2)) }
        XCTAssertTrue(condition(), "Expected exact native/account ownership transition did not occur")
    }

    func testVendorConfirmedNativePendingKeepsOriginalFlockAfterAllExternalOwnershipDrops() async throws {
        for provider in [NativeSubscriptionReadCapability.Provider.codex, .claude] {
            let fixture = try await Fixture(), state = try OwnershipPrivateLock(provider: provider)
            defer { fixture.cleanUp() }
            let control = NativeAgentCommandSettlementTestControl()
            await fixture.commands.setSettlementTestControl(control)
            var owner: NativeSubscriptionCommandOwnership? = try .init(lease: XCTUnwrap(state.lease),
                publicationFence: fixture.binding.publicationFence)
            let weakOwner = OwnershipWeakReference(try XCTUnwrap(owner))
            state.lease = nil // Registry now carries the original private descriptor.
            let handle = try await run(fixture, ownership: XCTUnwrap(owner), token: UUID())
            XCTAssertEqual(handle.state, .pending)
            XCTAssertFalse(try XCTUnwrap(owner).nativeConfirmed)
            owner?.closeRegistrationAfterHandlerJoin(); owner?.vendorDrained(true)
            XCTAssertEqual(try XCTUnwrap(owner).cleanupState, .pending)
            XCTAssertFalse(try XCTUnwrap(owner).settled)
            owner = nil
            XCTAssertNotNil(weakOwner.value)
            state.assertLocked()
            XCTAssertTrue(fixture.store.isApplying); XCTAssertEqual(fixture.releases, 0)
            control.releaseNativeSettlement()
            XCTAssertEqual(handle.state, .pending) // MainActor editor release still owed.
            state.assertLocked()
            let confirmed = await handle.waitForSettlement()
            XCTAssertTrue(confirmed)
            try await waitUntil { weakOwner.value == nil }
            XCTAssertFalse(fixture.store.isApplying); XCTAssertEqual(fixture.releases, 1)
            try await state.assertAvailable()
        }
    }

    func testNativeConfirmedVendorFalseRetainsOriginalFlockUntilExactVendorConfirmation() async throws {
        for provider in [NativeSubscriptionReadCapability.Provider.codex, .claude] {
            let fixture = try await Fixture(), state = try OwnershipPrivateLock(provider: provider)
            defer { fixture.cleanUp() }
            var owner: NativeSubscriptionCommandOwnership? = try .init(lease: XCTUnwrap(state.lease),
                publicationFence: fixture.binding.publicationFence)
            let weakOwner = OwnershipWeakReference(try XCTUnwrap(owner))
            state.lease = nil
            let token = UUID()
            let handle = try await run(fixture, ownership: XCTUnwrap(owner), token: token)
            XCTAssertEqual(handle.state, .confirmed)
            XCTAssertTrue(try XCTUnwrap(owner).validateResult(token: token))
            XCTAssertTrue(try XCTUnwrap(owner).nativeConfirmed)
            owner?.closeRegistrationAfterHandlerJoin(); owner?.vendorDrained(false)
            XCTAssertEqual(try XCTUnwrap(owner).cleanupState, .pending)
            XCTAssertFalse(try XCTUnwrap(owner).settled)
            owner = nil
            XCTAssertNotNil(weakOwner.value)
            state.assertLocked()
            weakOwner.value?.vendorDrained(false)
            state.assertLocked()
            var retainedOwner: NativeSubscriptionCommandOwnership? = try XCTUnwrap(weakOwner.value)
            retainedOwner?.vendorDrained(true)
            XCTAssertEqual(try XCTUnwrap(retainedOwner).cleanupState, .settled)
            retainedOwner = nil
            try await waitUntil { weakOwner.value == nil }
            try await state.assertAvailable()
        }
    }

    func testFirstConfirmedCommandKeepsSameOriginalLeaseForSecondExactCall() async throws {
        for provider in [NativeSubscriptionReadCapability.Provider.codex, .claude] {
            let fixture = try await Fixture(), state = try OwnershipPrivateLock(provider: provider)
            defer { fixture.cleanUp() }
            var owner: NativeSubscriptionCommandOwnership? = try .init(lease: XCTUnwrap(state.lease),
                publicationFence: fixture.binding.publicationFence)
            let weakLease = OwnershipWeakReference(try XCTUnwrap(state.lease).object)
            state.lease = nil
            let firstToken = UUID(), first = fixture.call()
            let firstHandle = try await run(fixture, ownership: XCTUnwrap(owner), token: firstToken, actual: first)
            XCTAssertTrue(try XCTUnwrap(owner).validateResult(token: firstToken))
            state.assertLocked()
            XCTAssertNotNil(weakLease.value)
            let secondToken = UUID(), second = fixture.call(command: "printf second >> changed.txt; cat changed.txt")
            let secondHandle = try await run(fixture, ownership: XCTUnwrap(owner), token: secondToken, actual: second)
            XCTAssertFalse(firstHandle === secondHandle)
            XCTAssertEqual(firstHandle.call, first); XCTAssertEqual(secondHandle.call, second)
            XCTAssertTrue(try XCTUnwrap(owner).validateResult(token: secondToken))
            XCTAssertEqual(try String(contentsOf: fixture.root.appendingPathComponent("changed.txt"), encoding: .utf8), "ownedsecond")
            XCTAssertEqual(fixture.releases, 2)
            state.assertLocked()
            owner?.closeRegistrationAfterHandlerJoin(); owner?.vendorDrained(true)
            XCTAssertTrue(try XCTUnwrap(owner).settled)
            state.assertLocked() // Registry still associates the lease while retained.
            owner = nil
            try await waitUntil { weakLease.value == nil }
            try await state.assertAvailable()
        }
    }

    func testMissingRegisteredHandleAfterActualExecutionQuarantinesOriginalFlock() async throws {
        for provider in [NativeSubscriptionReadCapability.Provider.codex, .claude] {
            let fixture = try await Fixture(), state = try OwnershipPrivateLock(provider: provider)
            defer { fixture.cleanUp() }
            var owner: NativeSubscriptionCommandOwnership? = try .init(lease: XCTUnwrap(state.lease),
                publicationFence: fixture.binding.publicationFence)
            let weakOwner = OwnershipWeakReference(try XCTUnwrap(owner))
            state.lease = nil
            let token = UUID()
            let handle = try await run(fixture, ownership: XCTUnwrap(owner), token: token, register: false)
            XCTAssertEqual(handle.state, .confirmed)
            XCTAssertThrowsError(try XCTUnwrap(owner).validateResult(token: token))
            owner?.closeRegistrationAfterHandlerJoin(); owner?.vendorDrained(true)
            XCTAssertFalse(try XCTUnwrap(owner).nativeConfirmed)
            XCTAssertFalse(try XCTUnwrap(owner).settled)
            XCTAssertEqual(try XCTUnwrap(owner).cleanupState, .ownershipUnknown)
            owner = nil
            XCTAssertNotNil(weakOwner.value); state.assertLocked()
            // Intentional synthetic protocol failure: original test-only descriptor
            // remains quarantined for the test-process lifetime despite real cleanup.
        }
    }

    func testMismatchedArgumentHandleCannotSettleExpectedOperation() async throws {
        for provider in [NativeSubscriptionReadCapability.Provider.codex, .claude] {
            let fixture = try await Fixture(), state = try OwnershipPrivateLock(provider: provider)
            defer { fixture.cleanUp() }
            var owner: NativeSubscriptionCommandOwnership? = try .init(lease: XCTUnwrap(state.lease),
                publicationFence: fixture.binding.publicationFence)
            let weakOwner = OwnershipWeakReference(try XCTUnwrap(owner))
            state.lease = nil
            let token = UUID(), expected = fixture.call(command: "printf expected > changed.txt")
            let actual = fixture.call(command: "printf different > changed.txt", callID: expected.callID)
            let handle = try await run(fixture, ownership: XCTUnwrap(owner), token: token, expected: expected, actual: actual)
            XCTAssertEqual(handle.state, .confirmed)
            XCTAssertThrowsError(try XCTUnwrap(owner).validateResult(token: token))
            owner?.closeRegistrationAfterHandlerJoin(); owner?.vendorDrained(true)
            XCTAssertFalse(try XCTUnwrap(owner).nativeConfirmed)
            XCTAssertEqual(try XCTUnwrap(owner).cleanupState, .ownershipUnknown)
            owner = nil
            XCTAssertNotNil(weakOwner.value); state.assertLocked()
            // Intentionally retained synthetic mismatch; a real native handle cannot
            // prove cleanup for different original command arguments.
        }
    }

    func testMismatchedOriginalFenceCannotSettleExpectedOperation() async throws {
        for provider in [NativeSubscriptionReadCapability.Provider.codex, .claude] {
            let fixture = try await Fixture(), state = try OwnershipPrivateLock(provider: provider)
            defer { fixture.cleanUp() }
            let otherFence = try NativeWorkspacePublicationFence(grantID: fixture.host.grantID)
            var owner: NativeSubscriptionCommandOwnership? = try .init(lease: XCTUnwrap(state.lease), publicationFence: otherFence)
            let weakOwner = OwnershipWeakReference(try XCTUnwrap(owner))
            state.lease = nil
            let token = UUID()
            let handle = try await run(fixture, ownership: XCTUnwrap(owner), token: token)
            XCTAssertEqual(handle.state, .confirmed)
            XCTAssertFalse(handle.publicationFence === otherFence)
            XCTAssertThrowsError(try XCTUnwrap(owner).validateResult(token: token))
            owner?.closeRegistrationAfterHandlerJoin(); owner?.vendorDrained(true)
            XCTAssertFalse(try XCTUnwrap(owner).nativeConfirmed)
            XCTAssertEqual(try XCTUnwrap(owner).cleanupState, .ownershipUnknown)
            owner = nil
            XCTAssertNotNil(weakOwner.value); state.assertLocked()
            // Intentionally quarantined synthetic mismatched authority.
        }
    }

    func testLostNativeOwnershipCannotBeUpgradedByVendorCompletionOrOwnerDrop() async throws {
        for provider in [NativeSubscriptionReadCapability.Provider.codex, .claude] {
            let fixture = try await Fixture(), state = try OwnershipPrivateLock(provider: provider)
            defer { fixture.cleanUp() }
            let control = NativeAgentCommandSettlementTestControl()
            await fixture.commands.setSettlementTestControl(control)
            var owner: NativeSubscriptionCommandOwnership? = try .init(lease: XCTUnwrap(state.lease),
                publicationFence: fixture.binding.publicationFence)
            let weakOwner = OwnershipWeakReference(try XCTUnwrap(owner))
            state.lease = nil
            let handle = try await run(fixture, ownership: XCTUnwrap(owner), token: UUID())
            owner?.closeRegistrationAfterHandlerJoin(); owner?.vendorDrained(true)
            control.releaseNativeSettlement(simulateLostOwnership: true)
            let confirmed = await handle.waitForSettlement()
            XCTAssertFalse(confirmed)
            XCTAssertFalse(try XCTUnwrap(owner).nativeConfirmed)
            XCTAssertFalse(try XCTUnwrap(owner).settled)
            XCTAssertEqual(try XCTUnwrap(owner).cleanupState, .ownershipUnknown)
            owner?.vendorDrained(true)
            XCTAssertEqual(try XCTUnwrap(owner).cleanupState, .ownershipUnknown)
            owner = nil
            XCTAssertNotNil(weakOwner.value); state.assertLocked()
            XCTAssertEqual(fixture.releases, 0)
            // Synthetic lost process proof deliberately retains this test-only flock
            // and native editing hold for the lifetime of the test process.
        }
    }

    func testCancelNativeBeforeLateRegistrationCancelsAndRetainsExactNativeHandle() async throws {
        for provider in [NativeSubscriptionReadCapability.Provider.codex, .claude] {
            let fixture = try await Fixture(), state = try OwnershipPrivateLock(provider: provider)
            defer { fixture.cleanUp() }
            let control = NativeAgentCommandSettlementTestControl()
            await fixture.commands.setSettlementTestControl(control)
            var owner: NativeSubscriptionCommandOwnership? = try .init(lease: XCTUnwrap(state.lease),
                publicationFence: fixture.binding.publicationFence)
            let weakOwner = OwnershipWeakReference(try XCTUnwrap(owner))
            state.lease = nil
            let token = UUID(), call = fixture.call()
            // Scope the callback's strong registry capture to this helper so owner
            // destruction below tests only the registry's private lifetime.
            let handle = try await runWithCancellationBeforeRegistration(fixture, ownership: XCTUnwrap(owner),
                token: token, call: call, control: control)
            XCTAssertTrue(control.cancellationRequested)
            XCTAssertEqual(handle.state, .pending)
            XCTAssertEqual(handle.call, call)
            XCTAssertThrowsError(try XCTUnwrap(owner).beginCall(fixture.call(), token: UUID()))
            owner?.closeRegistrationAfterHandlerJoin(); owner?.vendorDrained(true)
            owner = nil
            XCTAssertNotNil(weakOwner.value); state.assertLocked()
            control.releaseNativeSettlement()
            let confirmed = await handle.waitForSettlement()
            XCTAssertTrue(confirmed)
            try await waitUntil { weakOwner.value == nil }
            try await state.assertAvailable()
        }
    }

    func testLateActualVendorWaitpidAfterReaderJoinRetiresDroppedRegistryAndOriginalFlock() async throws {
        let fixture = try await Fixture(), state = try OwnershipPrivateLock()
        defer { fixture.cleanUp() }
        var owner: NativeSubscriptionCommandOwnership? = try .init(lease: XCTUnwrap(state.lease),
            publicationFence: fixture.binding.publicationFence)
        let weakOwner = OwnershipWeakReference(try XCTUnwrap(owner))
        state.lease = nil
        _ = try await run(fixture, ownership: XCTUnwrap(owner), token: UUID())
        let gate = OwnershipVendorWaitGate()
        var child: NativeCodexChildProcess? = try .init(executable: URL(fileURLWithPath: "/bin/sh"),
            arguments: ["-c", "exit 0"], directory: fixture.root,
            waitForChild: { gate.wait(pid: $0, status: $1, options: $2) })
        let weakChild = OwnershipWeakReference(try XCTUnwrap(child))
        try await joinReader(try XCTUnwrap(child))
        owner?.closeRegistrationAfterHandlerJoin(); owner?.vendorDrained(false)
        owner?.observeVendorProcessAfterReaderJoin(try XCTUnwrap(child))
        try await waitUntil { gate.observations > 0 }
        XCTAssertFalse(gate.reaped)
        owner = nil; child = nil
        XCTAssertNotNil(weakOwner.value); XCTAssertNotNil(weakChild.value)
        state.assertLocked()
        gate.releaseObservation()
        try await waitUntil { weakOwner.value == nil && weakChild.value == nil }
        XCTAssertTrue(gate.reaped, "Confirmation must come from real Darwin.waitpid")
        try await state.assertAvailable()
    }

    func testVendorUnknownOwnershipAfterRealReapKeepsOriginalFlockQuarantined() async throws {
        let fixture = try await Fixture(), state = try OwnershipPrivateLock()
        defer { fixture.cleanUp() }
        var owner: NativeSubscriptionCommandOwnership? = try .init(lease: XCTUnwrap(state.lease),
            publicationFence: fixture.binding.publicationFence)
        let weakOwner = OwnershipWeakReference(try XCTUnwrap(owner))
        state.lease = nil
        _ = try await run(fixture, ownership: XCTUnwrap(owner), token: UUID())
        let gate = OwnershipVendorWaitGate()
        var child: NativeCodexChildProcess? = try .init(executable: URL(fileURLWithPath: "/bin/sh"),
            arguments: ["-c", "exit 0"], directory: fixture.root,
            waitForChild: { gate.wait(pid: $0, status: $1, options: $2) })
        let weakChild = OwnershipWeakReference(try XCTUnwrap(child))
        try await joinReader(try XCTUnwrap(child))
        owner?.closeRegistrationAfterHandlerJoin()
        owner?.observeVendorProcessAfterReaderJoin(try XCTUnwrap(child))
        try await waitUntil { gate.observations > 0 }
        owner = nil; child = nil
        gate.releaseObservation(simulateOwnershipLostAfterRealReap: true)
        try await waitUntil { gate.reaped && weakChild.value == nil }
        XCTAssertNotNil(weakOwner.value)
        XCTAssertFalse(try XCTUnwrap(weakOwner.value).settled)
        XCTAssertEqual(try XCTUnwrap(weakOwner.value).cleanupState, .ownershipUnknown)
        weakOwner.value?.vendorDrained(true)
        XCTAssertEqual(try XCTUnwrap(weakOwner.value).cleanupState, .ownershipUnknown)
        state.assertLocked()
        // Synthetic external wait-ownership loss, after actual waitpid reaps the
        // disposable shell. Registry intentionally keeps its test-only flock.
    }

    func testLateCodexTransportAttachmentForwardsRetainedUnknownCleanupState() async throws {
        let fixture = try await Fixture(), state = try OwnershipPrivateLock()
        defer { fixture.cleanUp() }
        var owner: NativeSubscriptionCommandOwnership? = try .init(lease: XCTUnwrap(state.lease),
            publicationFence: fixture.binding.publicationFence)
        let weakOwner = OwnershipWeakReference(try XCTUnwrap(owner))
        state.lease = nil
        _ = try await run(fixture, ownership: XCTUnwrap(owner), token: UUID())
        owner?.closeRegistrationAfterHandlerJoin()

        let transport = NativeCodexWorkspaceTransportOwnership()
        XCTAssertEqual(transport.observe(.ownershipUnknown), .ownershipUnknown)
        transport.attach(try XCTUnwrap(owner))
        XCTAssertEqual(try XCTUnwrap(owner).cleanupState, .ownershipUnknown)
        XCTAssertEqual(transport.observe(.settled), .ownershipUnknown)
        XCTAssertEqual(try XCTUnwrap(owner).cleanupState, .ownershipUnknown)

        owner = nil
        XCTAssertNotNil(weakOwner.value)
        state.assertLocked()
    }

    private func joinReader(_ process: NativeCodexChildProcess) async throws {
        let reader = Task.detached { while try process.readChunk() != nil {} }
        try await reader.value
    }

    private func runWithCancellationBeforeRegistration(_ fixture: Fixture, ownership: NativeSubscriptionCommandOwnership,
        token: UUID, call: NativeWorkspaceToolCall, control: NativeAgentCommandSettlementTestControl
    ) async throws -> NativeAgentCommandAccessSettlement {
        try ownership.beginCall(call, token: token)
        let recorder = OwnershipHandleRecorder()
        let context = NativeWorkspaceToolExecutionContext(beginApproval: {}, endApproval: {},
            beginExecution: { try ownership.beganExecution(token: token) }, registerCommandSettlement: { handle in
                XCTAssertFalse(control.cancellationRequested)
                ownership.cancelNative() // Valid native outcome has not registered yet.
                XCTAssertFalse(control.cancellationRequested)
                ownership.register(handle, token: token)
                XCTAssertTrue(control.cancellationRequested)
                recorder.record(handle)
            })
        let task = Task { await fixture.binding.handler(call, context) }
        try await fixture.approve()
        let result = await task.value
        XCTAssertTrue(result.success, result.output)
        ownership.handlerJoined(token: token)
        return try XCTUnwrap(recorder.handle)
    }
}

private final class OwnershipHandleRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var value: NativeAgentCommandAccessSettlement?
    var handle: NativeAgentCommandAccessSettlement? { lock.withLock { value } }
    func record(_ handle: NativeAgentCommandAccessSettlement) { lock.withLock { value = handle } }
}

private final class OwnershipWeakReference<T: AnyObject> {
    weak var value: T?
    init(_ value: T) { self.value = value }
}

private extension NativeSubscriptionCommandOwnership.AccountLease {
    var object: AnyObject {
        switch self {
        case .codex(let value): return value
        case .claude(let value): return value
        }
    }
}

private final class OwnershipPrivateLock {
    let path = "/private/tmp/fusion-command-account-flock-" + UUID().uuidString
    var lease: NativeSubscriptionCommandOwnership.AccountLease?

    init(provider: NativeSubscriptionReadCapability.Provider = .codex) throws {
        let descriptor = Darwin.open(path, O_CREAT | O_EXCL | O_RDWR | O_CLOEXEC, 0o600)
        guard descriptor >= 0 else { throw NativeCodexAccountLaunchError.privateStateUnavailable }
        guard flock(descriptor, LOCK_EX | LOCK_NB) == 0 else {
            Darwin.close(descriptor); throw NativeCodexAccountLaunchError.privateStateUnavailable
        }
        switch provider {
        case .codex: lease = .codex(NativeCodexStateLease(descriptor))
        case .claude: lease = .claude(NativeClaudeStateLease(descriptor))
        }
    }

    func assertLocked(file: StaticString = #filePath, line: UInt = #line) {
        let competing = Darwin.open(path, O_RDWR | O_CLOEXEC)
        XCTAssertGreaterThanOrEqual(competing, 0, file: file, line: line)
        guard competing >= 0 else { return }
        defer { Darwin.close(competing) }
        let result = flock(competing, LOCK_EX | LOCK_NB), failure = errno
        XCTAssertEqual(result, -1, file: file, line: line)
        XCTAssertEqual(failure, EWOULDBLOCK, file: file, line: line)
    }

    func assertAvailable(file: StaticString = #filePath, line: UInt = #line) async throws {
        let competing = Darwin.open(path, O_RDWR | O_CLOEXEC)
        XCTAssertGreaterThanOrEqual(competing, 0, file: file, line: line)
        guard competing >= 0 else { return }
        defer { _ = flock(competing, LOCK_UN); Darwin.close(competing) }
        // Weak references can clear before background deinit releases the lease.
        // Wait for the actual lock; unexpected syscall errors still fail immediately.
        let deadline = ContinuousClock.now.advanced(by: .seconds(3))
        var result = flock(competing, LOCK_EX | LOCK_NB)
        while result == -1, errno == EWOULDBLOCK, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(2))
            result = flock(competing, LOCK_EX | LOCK_NB)
        }
        XCTAssertEqual(result, 0, file: file, line: line)
    }

    deinit { try? FileManager.default.removeItem(atPath: path) }
}

private final class OwnershipVendorWaitGate: @unchecked Sendable {
    private let lock = NSLock()
    private var released = false
    private var loseAfterReap = false
    private var count = 0
    private var didReap = false
    var observations: Int { lock.withLock { count } }
    var reaped: Bool { lock.withLock { didReap } }

    func releaseObservation(simulateOwnershipLostAfterRealReap: Bool = false) {
        lock.withLock { released = true; loseAfterReap = simulateOwnershipLostAfterRealReap }
    }

    func wait(pid: pid_t, status: UnsafeMutablePointer<Int32>, options: Int32) -> pid_t {
        let permitted = lock.withLock { count += 1; return (released, loseAfterReap) }
        guard permitted.0 else { return 0 }
        let result = Darwin.waitpid(pid, status, options)
        if result == pid {
            lock.withLock { didReap = true }
            if permitted.1 { errno = ECHILD; return -1 }
        }
        return result
    }
}
#endif
