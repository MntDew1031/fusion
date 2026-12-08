import Darwin
import Foundation
import XCTest
@testable import FusionMac

final class NativeOwnedDuplexProcessTests: XCTestCase {
    func testPersistentEchoAcrossManyRequestsAndPartialWrites() async throws {
        let fixture = try DuplexFixture(); defer { fixture.removeWhenSettled() }
        let hooks = NativeOwnedDuplexProcess.TestHooks(writeBytes: { fd, bytes, count in
            Darwin.write(fd, bytes, min(count, 137))
        })
        let process = try fixture.launch("echo", hooks: hooks)
        for index in 0..<12 {
            let payload = Data(repeating: UInt8(index), count: 128 * 1024 + index)
            try process.send(payload)
            try await until { process.snapshot.queuedInputFrames > 0 }
            XCTAssertEqual(process.takeNextFrame(), payload)
            XCTAssertNil(process.takeNextFrame())
            XCTAssertNil(process.snapshot.termination)
        }
        process.cancel()
        try await settled(process)
        XCTAssertEqual(process.snapshot.termination, .cancelled)
        XCTAssertTrue(process.snapshot.stdinClosed)
    }

    func testSplitReplyAndNaturalExitPreserveCompleteFrame() async throws {
        let fixture = try DuplexFixture(); defer { fixture.removeWhenSettled() }
        let process = try fixture.launch("split")
        try await settled(process)
        XCTAssertEqual(process.snapshot.termination, .exited)
        XCTAssertEqual(process.snapshot.exitCode, 0)
        XCTAssertTrue(process.snapshot.stdoutEOF && process.snapshot.stderrEOF)
        XCTAssertEqual(process.takeNextFrame(), Data("split-peer".utf8))
    }

    func testTruncatedReplyIsFailureEvenIfChildAlreadyExited() async throws {
        let fixture = try DuplexFixture(); defer { fixture.removeWhenSettled() }
        let process = try fixture.launch("truncated")
        try await settled(process)
        XCTAssertEqual(process.snapshot.termination, .malformedFrame)
        XCTAssertNil(process.takeNextFrame())
    }

    func testClosedStdinDoesNotRaiseSIGPIPEInHost() async throws {
        let fixture = try DuplexFixture(); defer { fixture.removeWhenSettled() }
        let process = try fixture.launch("close-stdin-stay-alive")
        // A large frame necessarily reaches the closed reader even if its first
        // pipe buffer was accepted before Python reached close(0).
        try process.send(Data(repeating: 65, count: 1024 * 1024))
        try await settled(process)
        XCTAssertEqual(process.snapshot.termination, .inputClosed)
    }

    func testStalledWriterCanBeCancelledWithBoundedQueue() async throws {
        let fixture = try DuplexFixture(); defer { fixture.removeWhenSettled() }
        let process = try fixture.launch("stall")
        try process.send(Data(repeating: 66, count: 1024 * 1024))
        try await Task.sleep(for: .milliseconds(80))
        XCTAssertEqual(process.snapshot.queuedOutputFrames, 1)
        XCTAssertEqual(process.snapshot.queuedOutputBytes, 1024 * 1024 + 4)
        process.cancel()
        try await settled(process)
        XCTAssertEqual(process.snapshot.queuedOutputBytes, 0)
    }

    func testOutgoingBudgetOverflowStopsOwnedPeer() async throws {
        let fixture = try DuplexFixture(); defer { fixture.removeWhenSettled() }
        let limits = NativeOwnedDuplexProcess.Limits(queuedFrames: 1, queuedBytes: 2048,
                                                    cleanupTimeout: .seconds(2))
        let hooks = NativeOwnedDuplexProcess.TestHooks(writeBytes: { _, _, _ in errno = EAGAIN; return -1 })
        let process = try fixture.launch("stall", limits: limits, hooks: hooks)
        try process.send(Data(repeating: 65, count: 1024))
        XCTAssertThrowsError(try process.send(Data([66]))) {
            XCTAssertEqual($0 as? NativeOwnedDuplexProcess.SendError, .backpressure)
        }
        try await settled(process)
        XCTAssertEqual(process.snapshot.termination, .backpressure)
    }

    func testSlowConsumerOverflowFailsInsteadOfDroppingReplies() async throws {
        let fixture = try DuplexFixture(); defer { fixture.removeWhenSettled() }
        let limits = NativeOwnedDuplexProcess.Limits(queuedFrames: 1, cleanupTimeout: .seconds(2))
        let process = try fixture.launch("echo", limits: limits)
        try process.send(Data([1]))
        try await until { process.snapshot.queuedInputFrames == 1 }
        // First reply stays queued: the second must fail the transport.
        try process.send(Data([2]))
        try await settled(process)
        XCTAssertEqual(process.snapshot.termination, .backpressure)
        XCTAssertNil(process.takeNextFrame())
    }

    func testAggregateByteBudgetCountsBothDirectionsAndRejectsOverflow() async throws {
        let fixture = try DuplexFixture(); defer { fixture.removeWhenSettled() }
        let limits = NativeOwnedDuplexProcess.Limits(queuedFrames: 8, queuedBytes: 1033,
                                                    cleanupTimeout: .seconds(2))
        let process = try fixture.launch("budget-exact", limits: limits)
        try await until { process.snapshot.queuedInputBytes == 1028 }
        // One five-byte wire frame fills the shared budget. The child never
        // reads, but even if the kernel accepts that small frame, a six-byte
        // submission cannot fit alongside the retained 1028-byte replies.
        try process.send(Data([1]))
        XCTAssertThrowsError(try process.send(Data([2, 3]))) {
            XCTAssertEqual($0 as? NativeOwnedDuplexProcess.SendError, .backpressure)
        }
        try await settled(process)
        XCTAssertEqual(process.snapshot.termination, .backpressure)
        XCTAssertNil(process.takeNextFrame())
    }

    func testIncomingByteBudgetAcceptsExactCapacityAndRejectsOneExtraByte() async throws {
        for overflow in [false, true] {
            let fixture = try DuplexFixture(); defer { fixture.removeWhenSettled() }
            let process = try fixture.launch(overflow ? "budget-overflow" : "budget-exact",
                limits: .init(queuedFrames: 8, queuedBytes: 1028, cleanupTimeout: .seconds(2)))
            if overflow {
                try await settled(process)
                XCTAssertEqual(process.snapshot.termination, .backpressure)
                XCTAssertNil(process.takeNextFrame())
            } else {
                try await until { process.snapshot.queuedInputBytes == 1028 }
                XCTAssertEqual(process.takeNextFrame(), Data(repeating: 65, count: 1024))
                XCTAssertEqual(process.takeNextFrame(), Data("1234".utf8))
                XCTAssertEqual(process.snapshot.queuedInputBytes, 0)
                process.cancel(); try await settled(process)
            }
        }
    }

    func testStderrFloodIsDrainedIndependentlyAndBounded() async throws {
        let fixture = try DuplexFixture(); defer { fixture.removeWhenSettled() }
        let process = try fixture.launch("flood-stderr")
        try await settled(process)
        XCTAssertEqual(process.snapshot.termination, .stderrLimit)
        XCTAssertEqual(process.snapshot.stderr, Data(repeating: 69, count: 32 * 1024))
    }

    func testAdmissionCancellationExpiryAndReuseReturnSpecificLaunchErrors() async throws {
        let fixture = try DuplexFixture(); defer { fixture.removeWhenSettled() }
        let cancelled = NativeOwnedDuplexProcess.Admission(deadline: .now.advanced(by: .seconds(3)))
        cancelled.cancel()
        XCTAssertThrowsError(try fixture.launch("stall", admission: cancelled)) {
            XCTAssertEqual($0 as? NativeOwnedDuplexProcess.LaunchError, .cancelled)
        }
        let expired = NativeOwnedDuplexProcess.Admission(deadline: .now.advanced(by: .seconds(-1)))
        XCTAssertThrowsError(try fixture.launch("stall", admission: expired)) {
            XCTAssertEqual($0 as? NativeOwnedDuplexProcess.LaunchError, .timedOut)
        }
        let once = NativeOwnedDuplexProcess.Admission(deadline: .now.advanced(by: .seconds(3)))
        let process = try fixture.launch("split", admission: once)
        try await settled(process)
        XCTAssertThrowsError(try fixture.launch("stall", admission: once)) {
            XCTAssertEqual($0 as? NativeOwnedDuplexProcess.LaunchError, .reusedAdmission)
        }
    }

    func testLaunchDeadlineDoesNotExpireHealthySession() async throws {
        let fixture = try DuplexFixture(); defer { fixture.removeWhenSettled() }
        let admission = NativeOwnedDuplexProcess.Admission(deadline: .now.advanced(by: .seconds(1)))
        let process = try fixture.launch("echo", admission: admission)
        try await Task.sleep(for: .milliseconds(1100))
        XCTAssertNil(process.snapshot.termination)
        try process.send(Data([0xAB]))
        try await until { process.snapshot.queuedInputFrames == 1 }
        XCTAssertEqual(process.takeNextFrame(), Data([0xAB]))
        process.cancel(); try await settled(process)
    }

    func testSetupCancellationReturnsLaunchErrorAndInvalidPayloadDoesNotPoisonSession() async throws {
        let fixture = try DuplexFixture(); defer { fixture.removeWhenSettled() }
        let admission = NativeOwnedDuplexProcess.Admission(deadline: .now.advanced(by: .seconds(3)))
        let hooks = NativeOwnedDuplexProcess.TestHooks(observeWriterBeforeSpawn: { _, _ in admission.cancel() })
        XCTAssertThrowsError(try fixture.launch("stall", admission: admission, hooks: hooks)) {
            XCTAssertEqual($0 as? NativeOwnedDuplexProcess.LaunchError, .cancelled)
        }
        let process = try fixture.launch("echo")
        XCTAssertThrowsError(try process.send(Data())) {
            XCTAssertEqual($0 as? NativeOwnedDuplexProcess.SendError, .invalidPayload)
        }
        try process.send(Data([3]))
        try await until { process.snapshot.queuedInputFrames == 1 }
        XCTAssertEqual(process.takeNextFrame(), Data([3]))
        process.cancel()
        XCTAssertThrowsError(try process.send(Data([4]))) {
            XCTAssertEqual($0 as? NativeOwnedDuplexProcess.SendError, .stopped)
        }
        try await settled(process)
    }

    func testConfirmedExitWithHeldWriterRemainsIncompleteUntilActualEOF() async throws {
        let fixture = try DuplexFixture(); defer { fixture.removeWhenSettled() }
        let held = DuplexHeldWriter(); defer { held.close() }
        let hooks = NativeOwnedDuplexProcess.TestHooks(observeWriterBeforeSpawn: { stream, fd in
            if stream == .stdout { try held.duplicate(fd) }
        })
        let process = try fixture.launch("split", limits: .init(cleanupTimeout: .milliseconds(100)), hooks: hooks)
        try await until { process.snapshot.cleanup == .incomplete }
        XCTAssertEqual(process.snapshot.process, .confirmed)
        XCTAssertFalse(process.snapshot.stdoutEOF)
        XCTAssertFalse(process.snapshot.readersClosed)
        XCTAssertTrue(process.retainsLifetime(fixture.lifetime))
        XCTAssertEqual(process.takeNextFrame(), Data("split-peer".utf8))
        held.close()
        try await settled(process)
        XCTAssertTrue(process.snapshot.stdoutEOF)
    }

    func testEOFDoesNotReleaseRunningChildOrLifetime() async throws {
        let fixture = try DuplexFixture(); defer { fixture.removeWhenSettled() }
        let process = try fixture.launch("close-outputs-stay-alive")
        try await until { process.snapshot.readersClosed }
        XCTAssertTrue(process.snapshot.stdoutEOF && process.snapshot.stderrEOF)
        XCTAssertEqual(process.snapshot.process, .pending)
        XCTAssertNotEqual(process.snapshot.cleanup, .settled)
        XCTAssertTrue(process.retainsLifetime(fixture.lifetime))
        process.cancel(); try await settled(process)
    }

    func testReadFailureDoesNotManufactureEOF() async throws {
        let fixture = try DuplexFixture(); defer { fixture.removeWhenSettled() }
        let hooks = NativeOwnedDuplexProcess.TestHooks(readBytes: { stream, fd, bytes, count in
            if stream == .stdout { errno = EIO; return -1 }
            return Darwin.read(fd, bytes, count)
        })
        let process = try fixture.launch("split", hooks: hooks)
        try await settled(process)
        XCTAssertEqual(process.snapshot.termination, .readFailed(.stdout))
        XCTAssertFalse(process.snapshot.stdoutEOF)
        XCTAssertTrue(process.snapshot.readersClosed)
        XCTAssertNil(process.takeNextFrame())
    }

    func testDroppingCallerDoesNotDropActiveProcessSupervisor() async throws {
        let fixture = try DuplexFixture(); defer { fixture.removeWhenSettled() }
        let admission = NativeOwnedDuplexProcess.Admission(deadline: .now.advanced(by: .seconds(3)))
        var process: NativeOwnedDuplexProcess? = try fixture.launch("stall", admission: admission)
        weak var retained = process
        fixture.forgetProcesses(); process = nil
        XCTAssertNotNil(retained)
        admission.cancel()
        try await until { retained == nil }
    }

    func testInterruptedEscalationRetriesAfterObservationRecovers() async throws {
        let fixture = try DuplexFixture(); defer { fixture.removeWhenSettled() }
        let probe = DuplexInterruptedEscalation()
        let hooks = NativeOwnedDuplexProcess.TestHooks(waitForExit: { probe.wait($0, $1) },
                                                       signalGroup: { probe.signal($0, $1) })
        let process = try fixture.launch("ignore-term", limits: .init(cleanupTimeout: .milliseconds(350)), hooks: hooks)
        // Test-only fallback keeps the deliberately reproduced old-code failure
        // from leaking a live fixture. It never reaps or looks up another PID.
        defer { probe.requestFixtureCleanup(); process.cancel() }
        try await until { process.snapshot.queuedInputFrames == 1 }
        XCTAssertEqual(process.takeNextFrame(), Data("ready".utf8))
        process.cancel()
        try await until { process.snapshot.cleanup == .incomplete }
        XCTAssertEqual(process.snapshot.process, .pending)
        XCTAssertEqual(process.snapshot.termination, .cancelled)
        XCTAssertTrue(process.retainsLifetime(fixture.lifetime))
        XCTAssertEqual(probe.termCount, 1)
        XCTAssertEqual(probe.killCount, 0)
        XCTAssertGreaterThan(probe.interruptionCount, 0)

        probe.resumeObservations()
        let deadline = ContinuousClock.now.advanced(by: .seconds(3))
        while process.snapshot.cleanup != .settled, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        let recoveredWithoutFallback = process.snapshot.cleanup == .settled
        XCTAssertTrue(recoveredWithoutFallback, "Retryable EINTR must not permanently consume forced-stop escalation")
        XCTAssertGreaterThan(probe.killCount, 0, "Recovery must send SIGKILL to the TERM-ignoring original peer")
        if !recoveredWithoutFallback { probe.requestFixtureCleanup() }
        try await settled(process)
        XCTAssertEqual(process.snapshot.exitCode, 128 + SIGKILL)
        XCTAssertFalse(probe.signalledWithoutOwnership)
    }

    func testUnknownOwnershipIsStickyRetainsLifetimeAndNeverSignals() async throws {
        // Intentionally quarantined synthetic owner: the fixture independently
        // reaps only its recorded, confirmed-exited child. No production lifetime
        // release is claimed when wait ownership is ambiguous.
        let fixture = try DuplexFixture()
        let probe = DuplexUnknownOwner()
        let hooks = NativeOwnedDuplexProcess.TestHooks(waitForExit: { probe.wait($0, $1) },
                                                       signalGroup: { probe.signal($0, $1) })
        var process: NativeOwnedDuplexProcess? = try fixture.launch("split",
            limits: .init(cleanupTimeout: .milliseconds(50)), hooks: hooks)
        weak var retained = process
        try await until { process!.snapshot.cleanup == .ownershipUnknown && process!.snapshot.readersClosed }
        XCTAssertTrue(process!.retainsLifetime(fixture.lifetime))
        XCTAssertNotEqual(process!.snapshot.cleanup, .settled)
        process!.cancel()
        fixture.forgetProcesses(); process = nil
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertNotNil(retained)
        XCTAssertEqual(probe.signalCount, 0)
        XCTAssertEqual(probe.waitCount, 1)
        probe.reapOriginalExitedChild()
    }

    private func until(_ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(8))
        while !condition() {
            guard ContinuousClock.now < deadline else { throw DuplexFixture.Failure.timeout }
            try await Task.sleep(for: .milliseconds(20))
        }
    }
    private func settled(_ process: NativeOwnedDuplexProcess) async throws {
        try await until { process.snapshot.cleanup == .settled }
        XCTAssertEqual(process.snapshot.process, .confirmed)
        XCTAssertTrue(process.snapshot.stdinClosed && process.snapshot.readersClosed)
    }
}

private final class DuplexLifetime: @unchecked Sendable {}
private final class DuplexFixture {
    enum Failure: Error { case setup, timeout }
    let root: URL
    let lifetime = DuplexLifetime()
    private let cwd: Int32
    private var processes: [NativeOwnedDuplexProcess] = []
    init() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("fusion-duplex-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        cwd = open(root.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard cwd >= 0 else { throw Failure.setup }
    }
    deinit { Darwin.close(cwd) }
    func launch(_ mode: String, admission: NativeOwnedDuplexProcess.Admission? = nil,
                limits: NativeOwnedDuplexProcess.Limits = .production,
                hooks: NativeOwnedDuplexProcess.TestHooks = .init()) throws -> NativeOwnedDuplexProcess {
        let peer = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Fixtures/language_service_peer.py")
        let process = try NativeOwnedDuplexProcess.launchForTesting(
            executable: URL(fileURLWithPath: "/usr/bin/python3"), arguments: [peer.path, mode],
            cwdDescriptor: cwd, environment: ["HOME": root.path, "TMPDIR": root.path, "LANG": "C"],
            lifetime: lifetime,
            admission: admission ?? .init(deadline: .now.advanced(by: .seconds(5))), limits: limits, hooks: hooks)
        processes.append(process); return process
    }
    func forgetProcesses() { processes.removeAll() }
    func removeWhenSettled() {
        // Successful tests explicitly await settlement before reaching defer.
        // If an assertion/timeout exits early, cancel but retain its private root
        // until investigated; deletion must not race an unsettled owned child.
        for process in processes where process.snapshot.cleanup != .settled { process.cancel() }
        if processes.allSatisfy({ $0.snapshot.cleanup == .settled }) { try? FileManager.default.removeItem(at: root) }
    }
}

private final class DuplexHeldWriter: @unchecked Sendable {
    private let lock = NSLock()
    private var fd: Int32 = -1
    func duplicate(_ original: Int32) throws {
        try lock.withLock {
            guard fd == -1 else { throw DuplexFixture.Failure.setup }
            fd = fcntl(original, F_DUPFD_CLOEXEC, 3)
            guard fd >= 3 else { throw DuplexFixture.Failure.setup }
        }
    }
    func close() { lock.withLock { if fd >= 0 { Darwin.close(fd); fd = -1 } } }
    deinit { close() }
}
private final class DuplexUnknownOwner: @unchecked Sendable {
    private let lock = NSLock()
    private var pid: pid_t = 0
    private var waits = 0, signals = 0
    var waitCount: Int { lock.withLock { waits } }
    var signalCount: Int { lock.withLock { signals } }
    func wait(_ pid: pid_t, _ info: UnsafeMutablePointer<siginfo_t>) -> Int32 {
        lock.withLock { self.pid = pid; waits += 1 }
        errno = EIO; return -1
    }
    func signal(_ pid: pid_t, _ signal: Int32) -> Int32 { lock.withLock { signals += 1 }; return -1 }
    func reapOriginalExitedChild() {
        let child = lock.withLock { pid }
        var info = siginfo_t()
        guard child > 0, waitid(P_PID, id_t(child), &info, WEXITED | WNOHANG | WNOWAIT) == 0,
              info.si_pid == child else { XCTFail("Fixture child is not confirmed exited/unreaped"); return }
        var status: Int32 = 0
        while waitpid(child, &status, 0) < 0 && errno == EINTR {}
    }
}

/// Injects only wait interruption after real TERM delivery. The real child has
/// already acknowledged its TERM-ignore handler before cancellation begins.
private final class DuplexInterruptedEscalation: @unchecked Sendable {
    private let lock = NSLock()
    private var interrupted = false, cleanupRequested = false, unsafeSignal = false
    private var terms = 0, kills = 0, interruptions = 0
    var termCount: Int { lock.withLock { terms } }
    var killCount: Int { lock.withLock { kills } }
    var interruptionCount: Int { lock.withLock { interruptions } }
    var signalledWithoutOwnership: Bool { lock.withLock { unsafeSignal } }
    func resumeObservations() { lock.withLock { interrupted = false } }
    func requestFixtureCleanup() { lock.withLock { interrupted = false; cleanupRequested = true } }
    func wait(_ pid: pid_t, _ info: UnsafeMutablePointer<siginfo_t>) -> Int32 {
        let interrupt = lock.withLock {
            if interrupted { interruptions += 1 }
            return interrupted
        }
        if interrupt { errno = EINTR; return -1 }
        let result = waitid(P_PID, id_t(pid), info, WEXITED | WNOHANG | WNOWAIT)
        // A successful WNOWAIT call confirms this exact recorded child remains
        // ours and unreaped. Only the production owner subsequently reaps it.
        if result == 0, lock.withLock({ cleanupRequested }) { _ = kill(-pid, SIGKILL) }
        return result
    }
    func signal(_ pid: pid_t, _ number: Int32) -> Int32 {
        var info = siginfo_t()
        guard waitid(P_PID, id_t(pid), &info, WEXITED | WNOHANG | WNOWAIT) == 0 else {
            lock.withLock { unsafeSignal = true }; return -1
        }
        let result = kill(-pid, number)
        lock.withLock {
            if number == SIGTERM { terms += 1; interrupted = true }
            if number == SIGKILL { kills += 1 }
        }
        return result
    }
}
