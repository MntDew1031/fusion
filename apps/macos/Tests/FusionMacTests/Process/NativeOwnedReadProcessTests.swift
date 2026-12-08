import Darwin
import Foundation
import XCTest
@testable import FusionMac

final class NativeOwnedReadProcessTests: XCTestCase {
    func testDistinctSaturatedPipesAndConcurrentResultWaitersPreserveExactBytes() async throws {
        let fixture = try ReadProcessFixture(); defer { fixture.removeWhenSettled() }
        let process = try fixture.launchPython("import os\nfor i in range(128):\n os.write(1,b'O'*16384)\n os.write(2,b'E'*128)\n")
        async let first = process.result()
        async let second = process.result()
        let a = try settled(await first), b = try settled(await second)
        XCTAssertEqual(a.stdout, Data(repeating: 79, count: 2 * 1024 * 1024))
        XCTAssertEqual(a.stderr, Data(repeating: 69, count: 16 * 1024))
        XCTAssertEqual(a.stdout, b.stdout); XCTAssertEqual(a.stderr, b.stderr)
        XCTAssertEqual(a.snapshot.admissionID, b.snapshot.admissionID)
        XCTAssertEqual(a.snapshot.termination, .exited); XCTAssertEqual(a.exitCode, 0)
    }

    func testStdinIsEOFAndOnlyExplicitSyntheticEnvironmentArrives() async throws {
        let key = "FUSION_READ_TEST_SENTINEL"
        // Set and inspect only this synthetic value; no ambient credential is read.
        XCTAssertEqual(setenv(key, "must-not-be-inherited", 1), 0)
        defer { unsetenv(key) }
        let fixture = try ReadProcessFixture(); defer { fixture.removeWhenSettled() }
        let process = try fixture.launchShell("if IFS= read -r line; then printf bad; else printf eof; fi; printf '|%s|%s' \"${FUSION_READ_TEST_SENTINEL-absent}\" \"$EXPLICIT\"; printf diagnostic >&2; exit 7",
            environment: ["EXPLICIT": "synthetic"])
        let capture = try settled(await process.result())
        XCTAssertEqual(capture.stdout, Data("eof|absent|synthetic".utf8))
        XCTAssertEqual(capture.stderr, Data("diagnostic".utf8))
        XCTAssertEqual(capture.exitCode, 7, "Transport settlement is not a success bit")
    }

    func testExactStreamCapsAndOneByteOverflowsAreDistinctFailures() async throws {
        for stream in [NativeOwnedReadProcess.Stream.stdout, .stderr] {
            for extra in [0, 1] {
                let fixture = try ReadProcessFixture(); defer { fixture.removeWhenSettled() }
                let limits = NativeOwnedReadProcess.Limits(stdoutBytes: 8192, stderrBytes: 8192, cleanupTimeout: .seconds(2))
                let fd = stream == .stdout ? 1 : 2
                let process = try fixture.launchPython("import os\nos.write(\(fd), b'X'*\(8192 + extra))\n", limits: limits)
                let capture = try settled(await process.result())
                XCTAssertEqual(stream == .stdout ? capture.stdout : capture.stderr, Data(repeating: 88, count: 8192))
                XCTAssertEqual(capture.snapshot.termination, extra == 0 ? .exited : .outputLimit(stream))
                XCTAssertEqual(stream == .stdout ? capture.snapshot.observedStdoutBytes : capture.snapshot.observedStderrBytes,
                    UInt64(8192 + extra))
            }
        }
    }

    func testContinuousOverflowIsStoppedAndNeverPresentedAsCompleteOutput() async throws {
        let fixture = try ReadProcessFixture(); defer { fixture.removeWhenSettled() }
        let limits = NativeOwnedReadProcess.Limits(stdoutBytes: 4096, stderrBytes: 1024, cleanupTimeout: .seconds(2))
        let process = try fixture.launchPython("import os\nwhile True: os.write(1,b'x'*65536)\n", limits: limits)
        let capture = try settled(await process.result())
        XCTAssertEqual(capture.snapshot.termination, .outputLimit(.stdout))
        XCTAssertEqual(capture.stdout.count, 4096)
        XCTAssertGreaterThan(capture.snapshot.observedStdoutBytes, UInt64(capture.stdout.count))
    }

    func testCancelledExpiredAndReusedAdmissionCannotLaunchAgain() async throws {
        let fixture = try ReadProcessFixture(); defer { fixture.removeWhenSettled() }
        let cancelled = NativeOwnedReadProcess.Admission(deadline: .now.advanced(by: .seconds(3)))
        cancelled.cancel()
        XCTAssertThrowsError(try fixture.launchShell("printf forbidden > marker", admission: cancelled)) {
            XCTAssertEqual($0 as? NativeOwnedReadProcess.LaunchError, .cancelled)
        }
        let expired = NativeOwnedReadProcess.Admission(deadline: .now.advanced(by: .seconds(-1)))
        XCTAssertThrowsError(try fixture.launchShell("printf forbidden > marker", admission: expired)) {
            XCTAssertEqual($0 as? NativeOwnedReadProcess.LaunchError, .timedOut)
        }
        let once = NativeOwnedReadProcess.Admission(deadline: .now.advanced(by: .seconds(3)))
        let first = try fixture.launchShell("exit 0", admission: once)
        _ = try settled(await first.result())
        XCTAssertThrowsError(try fixture.launchShell("printf forbidden > marker", admission: once)) {
            XCTAssertEqual($0 as? NativeOwnedReadProcess.LaunchError, .reusedAdmission)
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.root.appendingPathComponent("marker").path))
    }

    func testCancellationDuringSetupIsCheckedBeforeSpawn() throws {
        let fixture = try ReadProcessFixture(); defer { fixture.removeWhenSettled() }
        let admission = NativeOwnedReadProcess.Admission(deadline: .now.advanced(by: .seconds(3)))
        let hooks = NativeOwnedReadProcess.TestHooks(observeWriterBeforeSpawn: { _, _ in admission.cancel() })
        XCTAssertThrowsError(try fixture.launchShell("printf forbidden > marker", admission: admission, hooks: hooks)) {
            XCTAssertEqual($0 as? NativeOwnedReadProcess.LaunchError, .cancelled)
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.root.appendingPathComponent("marker").path))
    }

    func testTimeoutAndCancelledWaiterDrainExactProcess() async throws {
        for cancel in [false, true] {
            let fixture = try ReadProcessFixture(); defer { fixture.removeWhenSettled() }
            let admission = NativeOwnedReadProcess.Admission(deadline: .now.advanced(by: cancel ? .seconds(3) : .milliseconds(100)))
            let process = try fixture.launchShell("printf ready; exec /bin/sleep 30", admission: admission)
            try await until { process.snapshot.stdoutBytes == 5 }
            let waiter = Task { await process.result() }
            if cancel { waiter.cancel() }
            let capture = try settled(await waiter.value)
            XCTAssertEqual(capture.snapshot.termination, cancel ? .cancelled : .timedOut)
            XCTAssertEqual(capture.stdout, Data("ready".utf8))
        }
    }

    func testCwdUsesDuplicatedDescriptorAfterOriginalCloseReuseAndRename() async throws {
        let fixture = try ReadProcessFixture(); defer { fixture.removeWhenSettled() }
        try Data("original".utf8).write(to: fixture.root.appendingPathComponent("identity"))
        let moved = fixture.root.appendingPathExtension("moved")
        defer { try? FileManager.default.removeItem(at: moved) }
        let hooks = NativeOwnedReadProcess.TestHooks(observeWriterBeforeSpawn: { stream, _ in
            guard stream == .stdout else { return }
            try FileManager.default.moveItem(at: fixture.root, to: moved)
            try FileManager.default.createDirectory(at: fixture.root, withIntermediateDirectories: false)
            try Data("replacement".utf8).write(to: fixture.root.appendingPathComponent("identity"))
            fixture.replaceCallerDescriptorWithCurrentRoot()
        })
        let process = try fixture.launchShell("/bin/cat identity", hooks: hooks)
        let capture = try settled(await process.result())
        XCTAssertEqual(capture.stdout, Data("original".utf8))
        XCTAssertEqual(capture.exitCode, 0)
    }

    func testInvalidCwdArgumentAndEnvironmentRefuseBeforeSpawn() throws {
        let fixture = try ReadProcessFixture(); defer { fixture.removeWhenSettled() }
        let file = fixture.root.appendingPathComponent("plain")
        try Data().write(to: file)
        let fd = open(file.path, O_RDONLY | O_CLOEXEC); defer { Darwin.close(fd) }
        XCTAssertThrowsError(try fixture.launchShell("exit 0", cwd: fd)) {
            XCTAssertEqual($0 as? NativeOwnedReadProcess.LaunchError, .invalidRequest)
        }
        XCTAssertThrowsError(try fixture.launchShell("exit 0", cwd: -1))
        for environment in [["BAD=KEY": "x"], ["NUL": "x\0y"], [String(repeating: "x", count: 129): "value"]] {
            XCTAssertThrowsError(try fixture.launchShell("exit 0", environment: environment)) {
                XCTAssertEqual($0 as? NativeOwnedReadProcess.LaunchError, .invalidRequest)
            }
        }
        XCTAssertThrowsError(try fixture.launchShell("x\0y"))
        XCTAssertThrowsError(try fixture.launchShell(String(repeating: "x", count: 4097)))
    }

    func testActualEOFMustNotReleaseBeforeChildSettlement() async throws {
        let fixture = try ReadProcessFixture(); defer { fixture.removeWhenSettled() }
        let process = try fixture.launchShell("exec 1>&-; exec 2>&-; exec /bin/sleep 30")
        try await until { process.snapshot.stdoutEOF && process.snapshot.stderrEOF && process.snapshot.readersClosed }
        XCTAssertEqual(process.snapshot.process, .pending)
        XCTAssertNotEqual(process.snapshot.cleanup, .settled)
        XCTAssertTrue(process.retainsLifetime(fixture.lifetime))
        process.cancel()
        _ = try settled(await process.result())
    }

    func testReadFailureSettlesPhysicalOwnershipWithoutManufacturingEOF() async throws {
        let fixture = try ReadProcessFixture(); defer { fixture.removeWhenSettled() }
        let hooks = NativeOwnedReadProcess.TestHooks(readBytes: { stream, fd, bytes, count in
            if stream == .stdout { errno = EIO; return -1 }
            return Darwin.read(fd, bytes, count)
        })
        var process: NativeOwnedReadProcess? = try fixture.launchShell("printf trigger; exec /bin/sleep 30", hooks: hooks)
        weak var retained = process
        guard case .settled(let capture) = await process!.result() else { return XCTFail("Failed read must physically settle") }
        XCTAssertEqual(capture.snapshot.termination, .readFailed(.stdout))
        XCTAssertEqual(capture.snapshot.process, .confirmed)
        XCTAssertEqual(capture.snapshot.cleanup, .settled)
        XCTAssertTrue(capture.snapshot.readersClosed)
        XCTAssertFalse(capture.snapshot.stdoutEOF)
        XCTAssertTrue(capture.snapshot.stderrEOF)
        XCTAssertEqual(capture.stdout, Data())
        fixture.forgetProcessReference(); process = nil
        try await until { retained == nil }
    }

    func testConfirmedChildWithHeldPipeReturnsIncompleteAndLaterActuallySettles() async throws {
        let fixture = try ReadProcessFixture(); defer { fixture.removeWhenSettled() }
        let held = HeldReadWriter(); defer { held.close() }
        let hooks = NativeOwnedReadProcess.TestHooks(observeWriterBeforeSpawn: { stream, fd in
            if stream == .stdout { try held.duplicate(fd) }
        })
        let admission = NativeOwnedReadProcess.Admission(deadline: .now.advanced(by: .milliseconds(150)))
        let process = try fixture.launchShell("printf exact; exit 0", admission: admission,
            limits: .init(stdoutBytes: 1024, stderrBytes: 1024, cleanupTimeout: .milliseconds(100)), hooks: hooks)
        let first = await process.result()
        guard case .incomplete(let capture) = first else { return XCTFail("Held writer must not manufacture EOF") }
        XCTAssertEqual(capture.snapshot.process, .confirmed)
        XCTAssertFalse(capture.snapshot.stdoutEOF)
        XCTAssertFalse(capture.snapshot.readersClosed)
        XCTAssertEqual(capture.snapshot.termination, .timedOut)
        XCTAssertTrue(process.retainsLifetime(fixture.lifetime))
        XCTAssertEqual(capture.stdout, Data("exact".utf8))
        held.close()
        try await until { process.snapshot.cleanup == .settled }
        XCTAssertTrue(process.snapshot.stdoutEOF && process.snapshot.stderrEOF && process.snapshot.readersClosed)
        guard case .incomplete = await process.result() else { return XCTFail("Repeated result must return original cached attempt") }
    }

    func testDroppedCallerStillRetainsPumpUntilCancellationSettlement() async throws {
        let fixture = try ReadProcessFixture(); defer { fixture.removeWhenSettled() }
        let admission = NativeOwnedReadProcess.Admission(deadline: .now.advanced(by: .seconds(3)))
        var process: NativeOwnedReadProcess? = try fixture.launchShell("exec /bin/sleep 30", admission: admission)
        weak var retained = process
        fixture.forgetProcessReference()
        process = nil
        XCTAssertNotNil(retained)
        admission.cancel()
        try await until { retained == nil }
    }

    func testInterruptedEscalationRetriesAfterObservationRecovers() async throws {
        let fixture = try ReadProcessFixture(); defer { fixture.removeWhenSettled() }
        let probe = ReadInterruptedEscalation()
        let hooks = NativeOwnedReadProcess.TestHooks(waitForExit: { probe.wait($0, $1) },
            signalGroup: { probe.signal($0, $1) })
        let process = try fixture.launchPython("import signal, time\nsignal.signal(signal.SIGTERM, signal.SIG_IGN)\nprint('ready', flush=True)\nwhile True: time.sleep(1)\n",
            limits: .init(stdoutBytes: 1024, stderrBytes: 1024, cleanupTimeout: .milliseconds(350)), hooks: hooks)
        // Test-only fallback keeps the deliberately reproduced old-code failure
        // from leaking a live fixture. It never reaps or looks up another PID.
        defer { probe.requestFixtureCleanup(); process.cancel() }
        try await until { process.snapshot.stdoutBytes == 6 }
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
        try await until { process.snapshot.cleanup == .settled }
        XCTAssertEqual(process.snapshot.process, .confirmed)
        XCTAssertTrue(process.snapshot.stdoutEOF && process.snapshot.stderrEOF && process.snapshot.readersClosed)
        // result() preserves the original bounded observation; later physical
        // settlement is read from the owner snapshot rather than a new outcome.
        guard case .incomplete = await process.result() else { return XCTFail("Initial timeout receipt was replaced") }
        XCTAssertFalse(probe.signalledWithoutOwnership)
    }

    func testLostWaitOwnershipRetainsOriginalLifetimeAndNeverSignals() async throws {
        // An intentionally quarantined unknown owner remains retained after this
        // test. Its synthetic child is reaped independently, and its tiny private
        // directory is retained; no production lease disposal is claimed.
        let fixture = try ReadProcessFixture()
        let probe = UnknownReadOwnerProbe()
        let hooks = NativeOwnedReadProcess.TestHooks(waitForExit: { probe.wait($0, $1) },
            signalGroup: { probe.signal($0, $1) })
        var process: NativeOwnedReadProcess? = try fixture.launchShell("exit 0",
            limits: .init(stdoutBytes: 1024, stderrBytes: 1024, cleanupTimeout: .milliseconds(50)), hooks: hooks)
        weak var retained = process
        let outcome = await process!.result()
        guard case .incomplete(let capture) = outcome else { return XCTFail("Unknown ownership cannot settle") }
        XCTAssertEqual(capture.snapshot.process, .ownershipUnknown)
        XCTAssertEqual(capture.snapshot.cleanup, .ownershipUnknown)
        try await until { process!.snapshot.stdoutEOF && process!.snapshot.stderrEOF }
        XCTAssertTrue(process!.retainsLifetime(fixture.lifetime))
        process!.cancel()
        fixture.forgetProcessReference(); process = nil
        XCTAssertNotNil(retained)
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(probe.signalCount, 0)
        XCTAssertEqual(probe.waitCount, 1)
        probe.reapOriginalExitedChild()
    }

    private func settled(_ outcome: NativeOwnedReadProcess.Outcome) throws -> NativeOwnedReadProcess.Capture {
        guard case .settled(let capture) = outcome else { XCTFail("Expected actual settlement"); throw ReadProcessTestError.failed }
        XCTAssertEqual(capture.snapshot.cleanup, .settled)
        XCTAssertEqual(capture.snapshot.process, .confirmed)
        XCTAssertTrue(capture.snapshot.stdoutEOF && capture.snapshot.stderrEOF && capture.snapshot.readersClosed)
        return capture
    }
    private func until(_ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(4))
        while !condition(), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
        guard condition() else { XCTFail("Timed out waiting for fixture"); throw ReadProcessTestError.failed }
    }
}

private enum ReadProcessTestError: Error { case failed }
private final class ReadProcessLifetime: @unchecked Sendable {}
private final class ReadProcessFixture: @unchecked Sendable {
    let root: URL
    let lifetime = ReadProcessLifetime()
    private var descriptor: Int32
    private var process: NativeOwnedReadProcess?
    init() throws {
        root = URL(fileURLWithPath: "/private/tmp/FusionReadProcess-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        descriptor = open(root.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW)
        guard descriptor >= 0 else { throw ReadProcessTestError.failed }
    }
    deinit { Darwin.close(descriptor) }
    func replaceCallerDescriptorWithCurrentRoot() {
        let replacement = open(root.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW)
        precondition(replacement >= 0)
        precondition(Darwin.close(descriptor) == 0)
        precondition(dup2(replacement, descriptor) == descriptor)
        if replacement != descriptor { Darwin.close(replacement) }
    }
    func forgetProcessReference() { process = nil }
    func launchShell(_ script: String, environment: [String: String] = [:],
                     admission: NativeOwnedReadProcess.Admission? = nil,
                     limits: NativeOwnedReadProcess.Limits = .production,
                     hooks: NativeOwnedReadProcess.TestHooks = .init(), cwd: Int32? = nil) throws -> NativeOwnedReadProcess {
        try launch(executable: "/bin/sh", arguments: ["-c", script], environment: environment,
            admission: admission, limits: limits, hooks: hooks, cwd: cwd)
    }
    func launchPython(_ script: String, limits: NativeOwnedReadProcess.Limits = .production,
                      hooks: NativeOwnedReadProcess.TestHooks = .init()) throws -> NativeOwnedReadProcess {
        try launch(executable: "/usr/bin/python3", arguments: ["-c", script], environment: [:],
            admission: nil, limits: limits, hooks: hooks, cwd: nil)
    }
    private func launch(executable: String, arguments: [String], environment: [String: String],
                        admission: NativeOwnedReadProcess.Admission?, limits: NativeOwnedReadProcess.Limits,
                        hooks: NativeOwnedReadProcess.TestHooks, cwd: Int32?) throws -> NativeOwnedReadProcess {
        let process = try NativeOwnedReadProcess.launchForTesting(executable: URL(fileURLWithPath: executable),
            arguments: arguments, cwdDescriptor: cwd ?? descriptor, environment: environment, lifetime: lifetime,
            admission: admission ?? .init(deadline: .now.advanced(by: .seconds(3))), limits: limits, hooks: hooks)
        self.process = process
        return process
    }
    func removeWhenSettled() {
        guard process == nil || process?.snapshot.cleanup == .settled else { process?.cancel(); return }
        try? FileManager.default.removeItem(at: root)
    }
}
private final class HeldReadWriter: @unchecked Sendable {
    private let lock = NSLock()
    private var fd: Int32 = -1
    func duplicate(_ original: Int32) throws {
        try lock.withLock {
            guard fd == -1 else { throw ReadProcessTestError.failed }
            fd = fcntl(original, F_DUPFD_CLOEXEC, 3)
            guard fd >= 3 else { throw ReadProcessTestError.failed }
        }
    }
    func close() { lock.withLock { if fd >= 0 { Darwin.close(fd); fd = -1 } } }
    deinit { close() }
}
private final class UnknownReadOwnerProbe: @unchecked Sendable {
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
        guard child > 0, waitid(P_PID, id_t(child), &info, WEXITED | WNOHANG | WNOWAIT) == 0, info.si_pid == child else {
            XCTFail("Fixture child was not independently known exited/unreaped"); return
        }
        var status: Int32 = 0
        while waitpid(child, &status, 0) < 0 && errno == EINTR {}
    }
}

/// Injects only wait interruption after real TERM delivery. The real child has
/// already installed its TERM-ignore handler before cancellation begins.
private final class ReadInterruptedEscalation: @unchecked Sendable {
    private let lock = NSLock()
    private var child: pid_t = 0
    private var interrupted = false, cleanupRequested = false, unsafeSignal = false
    private var terms = 0, kills = 0, interruptions = 0
    var termCount: Int { lock.withLock { terms } }
    var killCount: Int { lock.withLock { kills } }
    var interruptionCount: Int { lock.withLock { interruptions } }
    var signalledWithoutOwnership: Bool { lock.withLock { unsafeSignal } }
    func resumeObservations() { lock.withLock { interrupted = false } }
    func requestFixtureCleanup() { lock.withLock { interrupted = false; cleanupRequested = true } }
    func wait(_ pid: pid_t, _ info: UnsafeMutablePointer<siginfo_t>) -> Int32 {
        let state = lock.withLock { () -> (interrupt: Bool, valid: Bool) in
            if child == 0 { child = pid }
            let valid = child == pid
            if !valid { unsafeSignal = true }
            if interrupted, valid { interruptions += 1 }
            return (interrupted && valid, valid)
        }
        guard state.valid else { errno = ECHILD; return -1 }
        if state.interrupt { errno = EINTR; return -1 }
        let result = waitid(P_PID, id_t(pid), info, WEXITED | WNOHANG | WNOWAIT)
        // A successful WNOWAIT call confirms this exact recorded child remains
        // ours and unreaped. Only the production owner subsequently reaps it.
        if result == 0, lock.withLock({ cleanupRequested && child == pid }) { _ = kill(-pid, SIGKILL) }
        return result
    }
    func signal(_ pid: pid_t, _ number: Int32) -> Int32 {
        let valid = lock.withLock { () -> Bool in
            if child == 0 { child = pid }
            if child != pid { unsafeSignal = true }
            return child == pid
        }
        guard valid else { errno = ECHILD; return -1 }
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
