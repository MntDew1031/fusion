import Darwin
import Foundation
import XCTest
@testable import FusionMac

final class NativeRuntimeChildProcessTests: XCTestCase {
    func testKnownExitIsDecodedOnceAndPreventsLaterSignals() {
        let probe = NativeRuntimeChildProbe(steps: [.exited(23)])
        let child = probe.makeChild(pid: 41_001)

        XCTAssertEqual(child.exitObservation, .exited(23))
        XCTAssertEqual(child.exitObservation.exitCode, 23)
        child.send(SIGTERM)
        child.send(SIGKILL)

        XCTAssertEqual(probe.waitCalls, 1)
        XCTAssertEqual(probe.signalCalls, [])
        XCTAssertEqual(probe.waitPIDs, [41_001])
        XCTAssertEqual(probe.waitOptions, [WNOHANG])
    }

    func testKnownSignalIsDecodedOnceAndPreventsLaterSignals() {
        let probe = NativeRuntimeChildProbe(steps: [.signalled(SIGTERM)])
        let child = probe.makeChild(pid: 41_002)

        XCTAssertEqual(child.waitForExit(), .signalled(SIGTERM))
        XCTAssertEqual(child.exitObservation.exitCode, 128 + SIGTERM)
        child.send(SIGKILL)

        XCTAssertEqual(probe.waitCalls, 1)
        XCTAssertEqual(probe.signalCalls, [])
    }

    func testECHILDBecameStickyUnknownAndSuppressesEveryLaterSignal() {
        let probe = NativeRuntimeChildProbe(steps: [.failure(ECHILD), .exited(0)])
        let child = probe.makeChild(pid: 41_003)

        child.send(SIGTERM)
        XCTAssertEqual(child.exitObservation, .ownershipUnknown(ECHILD))
        XCTAssertNil(child.exitObservation.exitCode)

        for _ in 0..<3 {
            child.send(SIGTERM)
            child.send(SIGKILL)
            XCTAssertEqual(child.exitObservation, .ownershipUnknown(ECHILD))
        }

        XCTAssertEqual(probe.waitCalls, 1, "Permanent ownership loss must never be retried or upgraded")
        XCTAssertEqual(probe.remainingSteps, 1, "The later synthetic exit must remain unobserved")
        XCTAssertEqual(probe.signalCalls, [], "A PID with unknown ownership must never be signalled")
    }

    func testEINTRSuppressesSignalForThatAttemptAndAllowsAValidatedRetry() {
        let probe = NativeRuntimeChildProbe(steps: [.failure(EINTR), .running, .running])
        let child = probe.makeChild(pid: 41_004)

        child.send(SIGTERM)
        XCTAssertEqual(probe.waitCalls, 1)
        XCTAssertEqual(probe.signalCalls, [], "An interrupted observation cannot authorize a signal")

        XCTAssertEqual(child.exitObservation, .running)
        XCTAssertEqual(probe.waitCalls, 2)
        XCTAssertEqual(probe.signalCalls, [])

        child.send(SIGTERM)
        XCTAssertEqual(probe.waitCalls, 3)
        XCTAssertEqual(probe.signalCalls, [.init(pid: 41_004, signal: SIGTERM)])
    }

    func testWaitForExitReapsTheExactRealChild() throws {
        let fixture = try NativeRuntimeRealChildFixture.launch(exitCode: 37)
        defer { fixture.cleanUpExactChildIfNeeded() }

        XCTAssertEqual(fixture.child.waitForExit(), .exited(37))
        XCTAssertEqual(fixture.child.exitObservation.exitCode, 37)

        var status: Int32 = 0
        errno = 0
        XCTAssertEqual(Darwin.waitpid(fixture.pid, &status, WNOHANG), -1)
        XCTAssertEqual(errno, ECHILD, "The retained owner, not the test fixture, must reap its exact child")
    }
}

private final class NativeRuntimeChildProbe: @unchecked Sendable {
    struct SignalCall: Equatable {
        let pid: pid_t
        let signal: Int32
    }

    enum WaitStep {
        case running
        case exited(Int32)
        case signalled(Int32)
        case failure(Int32)
    }

    private let lock = NSLock()
    private var steps: [WaitStep]
    private var observedWaitPIDs: [pid_t] = []
    private var observedWaitOptions: [Int32] = []
    private var observedSignals: [SignalCall] = []

    init(steps: [WaitStep]) {
        self.steps = steps
    }

    var waitCalls: Int { lock.withLock { observedWaitPIDs.count } }
    var waitPIDs: [pid_t] { lock.withLock { observedWaitPIDs } }
    var waitOptions: [Int32] { lock.withLock { observedWaitOptions } }
    var signalCalls: [SignalCall] { lock.withLock { observedSignals } }
    var remainingSteps: Int { lock.withLock { steps.count } }

    func makeChild(pid: pid_t) -> NativeRuntimeChildProcess {
        NativeRuntimeChildProcess(
            processIdentifier: pid,
            waitForChild: { [self] pid, status, options in wait(pid, status: status, options: options) },
            signalChild: { [self] pid, signal in recordSignal(pid: pid, signal: signal) }
        )
    }

    private func wait(
        _ pid: pid_t,
        status: UnsafeMutablePointer<Int32>,
        options: Int32
    ) -> pid_t {
        let step: WaitStep = lock.withLock {
            observedWaitPIDs.append(pid)
            observedWaitOptions.append(options)
            return steps.isEmpty ? .running : steps.removeFirst()
        }
        switch step {
        case .running:
            status.pointee = 0
            return 0
        case .exited(let code):
            status.pointee = (code & 0xff) << 8
            return pid
        case .signalled(let signal):
            status.pointee = signal & 0x7f
            return pid
        case .failure(let code):
            errno = code
            return -1
        }
    }

    private func recordSignal(pid: pid_t, signal: Int32) -> Int32 {
        lock.withLock { observedSignals.append(.init(pid: pid, signal: signal)) }
        return 0
    }
}

/// This fixture adopts one direct child immediately after `posix_spawn`. No
/// `Foundation.Process` or competing waiter can reap it. Emergency teardown
/// verifies that the PID is still this process's unreaped child before sending a
/// signal, so a reused or unrelated PID is never targeted.
private struct NativeRuntimeRealChildFixture {
    let pid: pid_t
    let child: NativeRuntimeChildProcess

    static func launch(exitCode: Int32) throws -> Self {
        var actions: posix_spawn_file_actions_t?
        var attributes: posix_spawnattr_t?
        guard posix_spawn_file_actions_init(&actions) == 0 else {
            throw NativeRuntimeChildTestError.launch
        }
        defer { posix_spawn_file_actions_destroy(&actions) }
        guard posix_spawnattr_init(&attributes) == 0 else {
            throw NativeRuntimeChildTestError.launch
        }
        defer { posix_spawnattr_destroy(&attributes) }
        guard posix_spawnattr_setflags(&attributes, Int16(POSIX_SPAWN_CLOEXEC_DEFAULT)) == 0 else {
            throw NativeRuntimeChildTestError.launch
        }
        for descriptor in [STDIN_FILENO, STDOUT_FILENO, STDERR_FILENO] {
            let result = "/dev/null".withCString {
                posix_spawn_file_actions_addopen(&actions, descriptor, $0, O_RDWR, 0)
            }
            guard result == 0 else { throw NativeRuntimeChildTestError.launch }
        }

        let script = "import os; os._exit(\(exitCode))"
        let argumentStrings: [String] = ["/usr/bin/python3", "-c", script]
        var arguments: [UnsafeMutablePointer<CChar>?] = argumentStrings.map {
            $0.withCString { Darwin.strdup($0) }
        }
        guard arguments.allSatisfy({ $0 != nil }) else {
            arguments.compactMap { $0 }.forEach { Darwin.free($0) }
            throw NativeRuntimeChildTestError.launch
        }
        defer { arguments.compactMap { $0 }.forEach { Darwin.free($0) } }
        arguments.append(nil)
        var environment: [UnsafeMutablePointer<CChar>?] = [nil]
        var pid: pid_t = 0
        let result = arguments.withUnsafeMutableBufferPointer { arguments in
            environment.withUnsafeMutableBufferPointer { environment in
                posix_spawn(
                    &pid,
                    "/usr/bin/python3",
                    &actions,
                    &attributes,
                    arguments.baseAddress!,
                    environment.baseAddress!
                )
            }
        }
        guard result == 0, pid > 0 else { throw NativeRuntimeChildTestError.launch }

        // Adoption is synchronous and nonthrowing after spawn succeeds.
        return Self(pid: pid, child: NativeRuntimeChildProcess(processIdentifier: pid))
    }

    func cleanUpExactChildIfNeeded() {
        var info = siginfo_t()
        var result: Int32
        repeat {
            result = waitid(P_PID, id_t(pid), &info, WEXITED | WNOHANG | WNOWAIT)
        } while result < 0 && errno == EINTR
        guard result == 0 else { return }

        // `si_pid == 0` means the still-reserved direct child has not exited.
        // A nonzero value is the same unreaped child and needs only reaping.
        if info.si_pid == 0 { _ = Darwin.kill(pid, SIGKILL) }
        var status: Int32 = 0
        while Darwin.waitpid(pid, &status, 0) < 0 && errno == EINTR {}
    }
}

private enum NativeRuntimeChildTestError: Error {
    case launch
}
