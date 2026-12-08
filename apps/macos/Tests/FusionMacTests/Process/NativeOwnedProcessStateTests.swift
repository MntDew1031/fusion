import Darwin
import Foundation
import XCTest
@testable import FusionMac

final class NativeOwnedProcessStateTests: XCTestCase {
    func testSuspendedAndResumedExecObservationsDoNotRetireTheOwnedChild() {
        for code in [CLD_TRAPPED, CLD_STOPPED, CLD_CONTINUED] {
            let state = NativeOwnedProcessState(adoptingUnreapedPID: 101, waitForExit: { pid, info in
                info.pointee.si_pid = pid
                info.pointee.si_code = code
                return 0
            }, reap: { _, _ in
                XCTFail("A nonterminal wait report cannot authorize reaping")
                return -1
            }, signalGroup: { _, _ in
                XCTFail("A nonterminal wait report cannot trigger cleanup signals")
                return -1
            }, listPIDs: { _, _, _, _ in 0 })
            XCTAssertEqual(state.settlementObservation, .pending)
            XCTAssertNil(state.exitCode)
        }
    }

    func testGenericLifetimeUsesOriginalObjectThroughConfirmedExit() async throws {
        var token: OwnedStateLifetime? = OwnedStateLifetime()
        weak var original = token
        let foreign = OwnedStateLifetime()
        var fixture: OwnedStateFixture? = try OwnedStateFixture.launch("exit 7", lifetime: token)
        let probe = try XCTUnwrap(fixture).probe
        defer { probe.cleanUpOriginalChild() }
        XCTAssertTrue(try XCTUnwrap(fixture).state.retainsLifetime(try XCTUnwrap(token)))
        XCTAssertFalse(try XCTUnwrap(fixture).state.retainsLifetime(foreign))
        token = nil
        try await waitForConfirmed(try XCTUnwrap(fixture).state)
        XCTAssertEqual(fixture?.state.exitCode, 7)
        XCTAssertNotNil(original, "Settlement does not release a still-retained lifetime")
        fixture = nil
        XCTAssertNil(original)
    }

    func testStopSettlesOriginalChildAndNeverSignalsAfterReaping() async throws {
        let fixture = try OwnedStateFixture.launch("sleep 30")
        defer { fixture.probe.cleanUpOriginalChild() }
        XCTAssertFalse(fixture.state.isStopping)
        fixture.state.stop()
        XCTAssertTrue(fixture.state.isStopping)
        fixture.state.killIfRunning()
        try await waitForConfirmed(fixture.state)
        let signalCount = fixture.probe.signalCount
        let reapCount = fixture.probe.reapCount
        for _ in 0..<3 {
            fixture.state.stop(); fixture.state.killIfRunning()
            XCTAssertTrue(fixture.state.hasExited)
            XCTAssertEqual(fixture.state.settlementObservation, .confirmed)
        }
        XCTAssertEqual(fixture.probe.signalCount, signalCount)
        XCTAssertEqual(fixture.probe.reapCount, reapCount)
        XCTAssertEqual(reapCount, 1)
        XCTAssertFalse(fixture.probe.signalledWithoutOwnership)
    }

    func testInvalidSizingCannotReapAndValidRetryCanSettle() async throws {
        for failure in [OwnedEnumerationMode.zeroSizing, .negativeSizing, .oversizedSizing, .misalignedSizing] {
            try await exerciseEnumerationFailure(failure)
        }
    }

    func testInvalidSecondQueryCannotReapAndValidRetryCanSettle() async throws {
        for failure in [OwnedEnumerationMode.zeroOutput, .negativeOutput, .fullOutput, .oversizedOutput, .misalignedOutput] {
            try await exerciseEnumerationFailure(failure)
        }
    }

    func testLostWaitAfterEnumerationFailureCannotRegainOwnershipOrSignal() async throws {
        let fixture = try OwnedStateFixture.launch("exit 0", mode: .zeroOutput)
        defer { fixture.probe.cleanUpOriginalChild() }
        try await waitForObservedExit(fixture)
        XCTAssertEqual(fixture.state.settlementObservation, .pending)
        XCTAssertEqual(fixture.probe.reapCount, 0)
        fixture.probe.failNextWait(EIO)
        fixture.state.stop()
        XCTAssertEqual(fixture.state.settlementObservation, .ownershipUnknown)
        let signals = fixture.probe.signalCount, queries = fixture.probe.enumerationCount
        fixture.probe.setMode(.real)
        for _ in 0..<3 {
            fixture.state.stop(); fixture.state.killIfRunning()
            XCTAssertFalse(fixture.state.hasExited)
            XCTAssertNil(fixture.state.exitCode)
            XCTAssertEqual(fixture.state.settlementObservation, .ownershipUnknown)
        }
        XCTAssertEqual(fixture.probe.signalCount, signals)
        XCTAssertEqual(fixture.probe.enumerationCount, queries)
        XCTAssertEqual(fixture.probe.reapCount, 0)
        XCTAssertTrue(fixture.probe.originalExitedButUnreaped)
        XCTAssertFalse(fixture.probe.signalledWithoutOwnership)
    }

    func testInterruptedWaitDoesNotEnumerateOrSignalAndCanRetry() async throws {
        let fixture = try OwnedStateFixture.launch("sleep 30")
        defer { fixture.probe.cleanUpOriginalChild() }
        fixture.probe.failNextWait(EINTR)
        fixture.state.stop()
        XCTAssertEqual(fixture.probe.signalCount, 0)
        XCTAssertEqual(fixture.probe.enumerationCount, 0)
        XCTAssertEqual(fixture.state.settlementObservation, .pending)
        fixture.state.killIfRunning()
        try await waitForConfirmed(fixture.state)
        XCTAssertFalse(fixture.probe.signalledWithoutOwnership)
    }

    private func exerciseEnumerationFailure(_ mode: OwnedEnumerationMode) async throws {
        let fixture = try OwnedStateFixture.launch("exit 0", mode: mode)
        defer { fixture.probe.cleanUpOriginalChild() }
        try await waitForObservedExit(fixture)
        for _ in 0..<3 {
            XCTAssertEqual(fixture.state.settlementObservation, .pending, "\(mode)")
            XCTAssertFalse(fixture.state.hasExited, "\(mode)")
            XCTAssertNil(fixture.state.exitCode, "\(mode)")
            fixture.state.stop(); fixture.state.killIfRunning()
        }
        XCTAssertEqual(fixture.probe.reapCount, 0, "Invalid enumeration must never reach waitpid: \(mode)")
        XCTAssertTrue(fixture.probe.originalExitedButUnreaped, "Original identity is still reserved: \(mode)")
        XCTAssertFalse(fixture.probe.signalledWithoutOwnership)
        fixture.probe.setMode(.real)
        try await waitForConfirmed(fixture.state)
        XCTAssertEqual(fixture.probe.reapCount, 1)
        XCTAssertEqual(fixture.state.exitCode, 0)
    }

    private func waitForObservedExit(_ fixture: OwnedStateFixture) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(3))
        while !fixture.probe.observedExit, ContinuousClock.now < deadline {
            _ = fixture.state.settlementObservation
            try await Task.sleep(for: .milliseconds(5))
        }
        guard fixture.probe.observedExit else { XCTFail("Original child did not exit"); throw OwnedStateTestError.timeout }
    }

    private func waitForConfirmed(_ state: NativeOwnedProcessState) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(3))
        while state.settlementObservation == .pending, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        guard state.settlementObservation == .confirmed else { XCTFail("Original child did not settle"); throw OwnedStateTestError.timeout }
    }
}

private final class OwnedStateLifetime: @unchecked Sendable {}
private enum OwnedStateTestError: Error { case launch, timeout }
private enum OwnedEnumerationMode: Sendable {
    case real, zeroSizing, negativeSizing, oversizedSizing, misalignedSizing
    case zeroOutput, negativeOutput, fullOutput, oversizedOutput, misalignedOutput
}

private struct OwnedStateFixture {
    let state: NativeOwnedProcessState
    let probe: OwnedStateProbe

    static func launch(_ script: String, lifetime: (any Sendable)? = nil,
                       mode: OwnedEnumerationMode = .real) throws -> Self {
        let probe = OwnedStateProbe(mode: mode)
        var attributes: posix_spawnattr_t?
        var actions: posix_spawn_file_actions_t?
        guard posix_spawnattr_init(&attributes) == 0 else { throw OwnedStateTestError.launch }
        defer { posix_spawnattr_destroy(&attributes) }
        guard posix_spawn_file_actions_init(&actions) == 0 else { throw OwnedStateTestError.launch }
        defer { posix_spawn_file_actions_destroy(&actions) }
        guard posix_spawnattr_setflags(&attributes, Int16(POSIX_SPAWN_CLOEXEC_DEFAULT | POSIX_SPAWN_SETPGROUP)) == 0,
              posix_spawnattr_setpgroup(&attributes, 0) == 0 else { throw OwnedStateTestError.launch }
        for fd in [STDIN_FILENO, STDOUT_FILENO, STDERR_FILENO] {
            guard "/dev/null".withCString({ posix_spawn_file_actions_addopen(&actions, fd, $0, O_RDWR, 0) }) == 0 else {
                throw OwnedStateTestError.launch
            }
        }
        let arguments: [String] = ["/bin/sh", "-c", script]
        var argv = arguments.map { strdup($0) }
        guard argv.allSatisfy({ $0 != nil }) else { argv.forEach { free($0) }; throw OwnedStateTestError.launch }
        defer { argv.forEach { free($0) } }
        argv.append(nil)
        var environment: [UnsafeMutablePointer<CChar>?] = [nil]
        var pid: pid_t = 0
        let result = argv.withUnsafeMutableBufferPointer { argv in
            environment.withUnsafeMutableBufferPointer { environment in
                posix_spawn(&pid, "/bin/sh", &actions, &attributes, argv.baseAddress!, environment.baseAddress!)
            }
        }
        guard result == 0, pid > 0 else { throw OwnedStateTestError.launch }
        // All following steps are synchronous/nonthrowing; no Foundation.Process
        // or competing reaper ever owns this exact child.
        probe.adopt(pid)
        let state = NativeOwnedProcessState(adoptingUnreapedPID: pid, lifetime: lifetime,
            waitForExit: { probe.wait($0, $1) }, reap: { probe.reap($0, $1) },
            signalGroup: { probe.signal($0, $1) }, listPIDs: { probe.listPIDs($0, $1, $2, $3) })
        return Self(state: state, probe: probe)
    }
}

/// Fault injection changes only the selected syscall result. Wait/reap controls
/// retain real children and never manufacture successful reaping. Cleanup uses
/// an independent real WNOWAIT ownership check before signalling its fixture.
private final class OwnedStateProbe: @unchecked Sendable {
    private let lock = NSLock()
    private var pid: pid_t = 0
    private var mode: OwnedEnumerationMode
    private var nextWaitFailure: Int32?
    private var signals = 0, reaps = 0, enumerations = 0
    private var exited = false, unsafeSignal = false
    init(mode: OwnedEnumerationMode) { self.mode = mode }
    func adopt(_ pid: pid_t) { lock.withLock { self.pid = pid } }
    func setMode(_ mode: OwnedEnumerationMode) { lock.withLock { self.mode = mode } }
    func failNextWait(_ code: Int32) { lock.withLock { nextWaitFailure = code } }
    var signalCount: Int { lock.withLock { signals } }
    var reapCount: Int { lock.withLock { reaps } }
    var enumerationCount: Int { lock.withLock { enumerations } }
    var observedExit: Bool { lock.withLock { exited } }
    var signalledWithoutOwnership: Bool { lock.withLock { unsafeSignal } }
    func wait(_ pid: pid_t, _ info: UnsafeMutablePointer<siginfo_t>) -> Int32 {
        if let failure = lock.withLock({ let value = nextWaitFailure; nextWaitFailure = nil; return value }) {
            errno = failure; return -1
        }
        let result = waitid(P_PID, id_t(pid), info, WEXITED | WNOHANG | WNOWAIT)
        if result == 0, info.pointee.si_pid == pid { lock.withLock { exited = true } }
        return result
    }
    func reap(_ pid: pid_t, _ status: UnsafeMutablePointer<Int32>) -> pid_t {
        lock.withLock { reaps += 1 }
        return waitpid(pid, status, WNOHANG)
    }
    func signal(_ pid: pid_t, _ signal: Int32) -> Int32 {
        lock.withLock { signals += 1 }
        var info = siginfo_t()
        guard waitid(P_PID, id_t(pid), &info, WEXITED | WNOHANG | WNOWAIT) == 0 else {
            lock.withLock { unsafeSignal = true }; return -1
        }
        return kill(-pid, signal)
    }
    func listPIDs(_ type: UInt32, _ group: UInt32, _ buffer: UnsafeMutableRawPointer?, _ capacity: Int32) -> Int32 {
        let mode = lock.withLock { enumerations += 1; return self.mode }
        if buffer == nil {
            switch mode {
            case .zeroSizing: return 0
            case .negativeSizing: return -1
            case .oversizedSizing: return 4_194_308
            case .misalignedSizing: return 3
            default: return proc_listpids(type, group, nil, capacity)
            }
        }
        switch mode {
        case .zeroOutput: return 0
        case .negativeOutput: return -1
        case .fullOutput: return capacity
        case .oversizedOutput: return capacity + 4
        case .misalignedOutput: return 3
        default: return proc_listpids(type, group, buffer, capacity)
        }
    }
    var originalExitedButUnreaped: Bool {
        let child = lock.withLock { pid }
        var info = siginfo_t()
        return child > 0 && waitid(P_PID, id_t(child), &info, WEXITED | WNOHANG | WNOWAIT) == 0 && info.si_pid == child
    }
    func cleanUpOriginalChild() {
        let child = lock.withLock { pid }
        guard child > 0 else { return }
        var info = siginfo_t()
        guard waitid(P_PID, id_t(child), &info, WEXITED | WNOHANG | WNOWAIT) == 0 else { return }
        _ = kill(-child, SIGKILL)
        var status: Int32 = 0
        while waitpid(child, &status, 0) < 0 && errno == EINTR {}
    }
}
