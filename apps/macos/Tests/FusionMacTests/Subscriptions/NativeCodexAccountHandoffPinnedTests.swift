import Foundation
import XCTest
@testable import FusionMac

final class NativeCodexAccountHandoffPinnedTests: XCTestCase {
    /// Actual pinned processes sharing one lock/state: initial account,
    /// initialize-only workspace surrogate, two resumed accounts. No accounts, login,
    /// models, tools or generation requests occur in any of them.
    func testPinnedInitializeOnlyHandoffRetainsStateLease() async throws {
        guard ProcessInfo.processInfo.environment["FUSION_TEST_CODEX_INITIALIZE_ONLY"] == "1" else {
            throw XCTSkip("Set FUSION_TEST_CODEX_INITIALIZE_ONLY=1 for fresh-state pinned handoff smoke.")
        }
        let root = URL(fileURLWithPath: "/private/tmp/fusion-account-handoff-pinned-" + UUID().uuidString)
        let launch = try NativeCodexAccountLaunch.prepare(stateRoot: root)
        let owner = NativeCodexAccountClient(launch: launch)
        let events = await owner.events()
        let observer = Task { var result = [NativeCodexAccountEvent](); for await event in events { result.append(event) }; return result }
        do {
            try await owner.prepare()
            let lease = try await owner.acquireWorkspaceLease()
            XCTAssertThrowsError(try NativeCodexAccountLaunch.prepare(stateRoot: root)) {
                XCTAssertEqual($0 as? NativeCodexTransportError, .busy, "Original private-state lock was released during retirement")
            }
            let child = InitializationChild()
            try await lease.run(child: child) { received in
                XCTAssertTrue(received.lease === launch.lease)
                XCTAssertEqual(received.arguments, launch.arguments)
                XCTAssertEqual(received.environment, launch.environment)
                XCTAssertEqual(received.directory, launch.directory)
                try await child.initialize(received)
            }
            // A second reservation proves actual account initialization resumed.
            let second = try await owner.acquireWorkspaceLease()
            do { try await lease.release(); XCTFail("First lease replayed over second reservation") } catch {}
            try await second.release()
        } catch {
            let stopped = await owner.disconnect()
            _ = await observer.value
            if stopped { try? FileManager.default.removeItem(at: root) }
            throw error
        }
        let stopped = await owner.disconnect(); XCTAssertTrue(stopped)
        let received = await observer.value; XCTAssertEqual(received, [])
        if stopped { try FileManager.default.removeItem(at: root) }
    }
}

private actor InitializationChild: NativeCodexAccountWorkspaceOwning {
    nonisolated let admission = Admission()
    private let transport = NativeCodexOwnedAccountTransport()
    private var preparing: Task<Void, Error>?
    private var preparationJoined = false
    func initialize(_ launch: NativeCodexAccountLaunch) async throws {
        guard !admission.cancelled, preparing == nil else { throw NativeCodexTransportError.cancelled }
        let transport = transport, admission = admission
        let task = Task {
            guard !admission.cancelled else { throw NativeCodexTransportError.cancelled }
            try await transport.prepare(launch: launch)
        }
        preparing = task
        defer { preparationJoined = true }
        try await task.value
        guard !admission.cancelled else { throw NativeCodexTransportError.cancelled }
    }
    nonisolated func cancelAdmission() { admission.cancel() }
    func cancelAndDrain() async -> Bool {
        cancelAdmission(); preparing?.cancel(); _ = await preparing?.result
        return await transport.cancelAndDrain()
    }
    var cleanupState: NativeRuntimeCleanupState {
        get async {
            guard preparing == nil || preparationJoined else { return .pending }
            return await transport.cleanupState
        }
    }
    func cancelAndDrainState() async -> NativeRuntimeCleanupState {
        cancelAdmission()
        let draining = Task { await transport.cancelAndDrainState() }
        preparing?.cancel()
        _ = await preparing?.result
        preparationJoined = true
        return await draining.value
    }
    func finishAndDrainState() async -> NativeRuntimeCleanupState {
        await cancelAndDrainState()
    }
    final class Admission: @unchecked Sendable {
        private let lock = NSLock()
        private var revoked = false
        var cancelled: Bool { lock.withLock { revoked } }
        func cancel() { lock.withLock { revoked = true } }
    }
}
