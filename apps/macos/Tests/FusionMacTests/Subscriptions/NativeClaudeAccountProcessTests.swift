import Darwin
import Foundation
import XCTest
@testable import FusionMac

final class NativeClaudeAccountProcessTests: XCTestCase {
    func testCancellingRealAuthShapedChildDrainsItsHelper() async throws {
        let fixture = try directory(); defer { try? FileManager.default.removeItem(at: fixture) }
        let child = try NativeClaudeAccountProcess(executable: URL(fileURLWithPath: "/bin/sh"),
            arguments: ["-c", "sleep 30 & echo $!; wait"], directory: fixture)
        var output = Data()
        let deadline = ContinuousClock.now.advanced(by: .seconds(3))
        while !output.contains(10), ContinuousClock.now < deadline {
            if let chunk = try child.readAvailable() { output.append(chunk) }
            try await Task.sleep(for: .milliseconds(10))
        }
        let helper = try XCTUnwrap(Int32(String(decoding: output, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)))
        let settled = await child.drain()
        XCTAssertTrue(settled); XCTAssertTrue(child.hasExited)
        XCTAssertEqual(child.settlementObservation, .confirmed)
        var info = proc_bsdinfo(); let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        if proc_pidinfo(helper, PROC_PIDTBSDINFO, 0, &info, size) == size { XCTAssertEqual(info.pbi_status, UInt32(SZOMB)) }
        else { XCTAssertEqual(kill(helper, 0), -1); XCTAssertEqual(errno, ESRCH) }
        let again = await child.drain(); XCTAssertTrue(again)
    }
    func testManualCodeUsesPrivateStdinExactlyOnceWithOneNewline() async throws {
        let fixture = try directory(); defer { try? FileManager.default.removeItem(at: fixture) }
        let child = try NativeClaudeAccountProcess(executable: URL(fileURLWithPath: "/usr/bin/head"),
            arguments: ["-n", "1"], directory: fixture)
        let challenge = NativeClaudeLoginChallenge(url: URL(string: "https://claude.com/cai/oauth/authorize?state=fixture")!)
        var payload = try NativeClaudeManualAuthorizationCode.payload("synthetic-code#fixture", challenge: challenge)
        try child.write(payload)
        payload.resetBytes(in: payload.startIndex..<payload.endIndex)
        var result = Data()
        let deadline = ContinuousClock.now.advanced(by: .seconds(3))
        while ContinuousClock.now < deadline {
            if let bytes = try child.readAvailable() { result.append(bytes) }
            else if child.hasExited { break }
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertEqual(result, Data("synthetic-code#fixture\n".utf8)); XCTAssertEqual(child.exitCode, 0)
    }
    func testRealExitStatusIsNotInferredFromPrintedSuccess() async throws {
        let fixture = try directory(); defer { try? FileManager.default.removeItem(at: fixture) }
        let child = try NativeClaudeAccountProcess(executable: URL(fileURLWithPath: "/bin/sh"),
            arguments: ["-c", "printf 'Success'; exit 7"], directory: fixture)
        let deadline = ContinuousClock.now.advanced(by: .seconds(3))
        while !child.hasExited, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertEqual(child.exitCode, 7)
        XCTAssertEqual(child.settlementObservation, .confirmed)
        XCTAssertEqual(try child.readAvailable(), Data("Success".utf8))
    }
    func testInterruptedWaitObservationRemainsPendingAndCanRetry() async throws {
        let fixture = try directory(); defer { try? FileManager.default.removeItem(at: fixture) }
        let once = WaitFailureOnce()
        let probe = ClaudeProcessObservationProbe(); defer { probe.cleanUpOwnedChild() }
        let child = try NativeClaudeAccountProcess(executable: URL(fileURLWithPath: "/bin/sleep"),
            arguments: ["30"], directory: fixture,
            waitForExit: { pid, info in
                probe.recordWait(pid)
                if once.take() { errno = EINTR; return -1 }
                return waitid(P_PID, id_t(pid), info, WEXITED | WNOHANG | WNOWAIT)
            }, signalGroup: { probe.signal($0, $1) })
        child.stop()
        XCTAssertEqual(probe.signalCount, 0, "Interrupted observation cannot authorize a signal")
        XCTAssertFalse(child.hasExited)
        XCTAssertEqual(child.settlementObservation, .pending)
        let settled = await child.drain(); XCTAssertTrue(settled)
        XCTAssertEqual(child.settlementObservation, .confirmed)
    }
    func testNaturalLeaderExitDrainsHelperBeforeReleasingOwnership() async throws {
        let fixture = try directory(); defer { try? FileManager.default.removeItem(at: fixture) }
        let child = try NativeClaudeAccountProcess(executable: URL(fileURLWithPath: "/bin/sh"),
            arguments: ["-c", "(sleep 1; printf late > late.txt) & exit 0"], directory: fixture)
        let deadline = ContinuousClock.now.advanced(by: .seconds(3))
        while !child.hasExited, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertTrue(child.hasExited)
        try await Task.sleep(for: .milliseconds(1100))
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.appendingPathComponent("late.txt").path))
    }
    func testWaitOwnershipLossIsStickyAndNeverSignalsAgain() throws {
        for failure in [EIO, ECHILD] {
            let fixture = try directory(); defer { try? FileManager.default.removeItem(at: fixture) }
            let probe = ClaudeProcessObservationProbe(); defer { probe.cleanUpOwnedChild() }
            let once = WaitFailureOnce()
            let child = try NativeClaudeAccountProcess(executable: URL(fileURLWithPath: "/bin/sleep"),
                arguments: ["30"], directory: fixture,
                waitForExit: { pid, info in
                    probe.recordWait(pid)
                    if once.take() { errno = failure; return -1 }
                    return waitid(P_PID, id_t(pid), info, WEXITED | WNOHANG | WNOWAIT)
                }, signalGroup: { probe.signal($0, $1) })
            XCTAssertEqual(child.settlementObservation, .ownershipUnknown)
            for _ in 0..<3 {
                child.stop(); child.killIfRunning()
                XCTAssertFalse(child.hasExited)
                XCTAssertNil(child.exitCode)
                XCTAssertEqual(child.settlementObservation, .ownershipUnknown)
            }
            XCTAssertEqual(probe.waitCount, 1, "No fresh observation can restore lost identity")
            XCTAssertEqual(probe.signalCount, 0)
            XCTAssertTrue(probe.originalChildIsAlive)
        }
    }

    func testFinalReapOwnershipLossIsStickyAfterOriginalChildWasReapedElsewhere() async throws {
        for failure in [ECHILD, EIO] {
            let fixture = try directory(); defer { try? FileManager.default.removeItem(at: fixture) }
            let probe = ClaudeProcessObservationProbe(); defer { probe.cleanUpOwnedChild() }
            let child = try NativeClaudeAccountProcess(executable: URL(fileURLWithPath: "/bin/sh"),
                arguments: ["-c", "exit 0"], directory: fixture,
                waitForExit: { probe.wait($0, $1) },
                reap: { pid, status in
                    // Model a different owner reaping between WNOWAIT and final
                    // waitpid, with a real reaped child rather than fake success.
                    let result = probe.reap(pid, status)
                    if result == pid { errno = failure; return -1 }
                    return result
                }, signalGroup: { probe.signal($0, $1) })
            let deadline = ContinuousClock.now.advanced(by: .seconds(3))
            while child.settlementObservation == .pending, ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(5))
            }
            XCTAssertEqual(child.settlementObservation, .ownershipUnknown)
            let signalsAtLoss = probe.signalCount
            let waitsAtLoss = probe.waitCount
            XCTAssertEqual(probe.reapCount, 1)
            for _ in 0..<3 {
                child.stop(); child.killIfRunning()
                XCTAssertFalse(child.hasExited); XCTAssertNil(child.exitCode)
                XCTAssertEqual(child.settlementObservation, .ownershipUnknown)
            }
            XCTAssertEqual(probe.signalCount, signalsAtLoss, "Never signal a now-reusable process group")
            XCTAssertEqual(probe.waitCount, waitsAtLoss)
            XCTAssertEqual(probe.reapCount, 1)
        }
    }

    func testInterruptedFinalReapRemainsPendingUntilActualReaping() async throws {
        let fixture = try directory(); defer { try? FileManager.default.removeItem(at: fixture) }
        let probe = ClaudeProcessObservationProbe(); defer { probe.cleanUpOwnedChild() }
        let once = WaitFailureOnce()
        let child = try NativeClaudeAccountProcess(executable: URL(fileURLWithPath: "/bin/sh"),
            arguments: ["-c", "exit 7"], directory: fixture,
            waitForExit: { probe.wait($0, $1) },
            reap: { pid, status in
                if once.take() { probe.recordInterruptedReap(); errno = EINTR; return -1 }
                return probe.reap(pid, status)
            })
        var observation = child.settlementObservation
        let deadline = ContinuousClock.now.advanced(by: .seconds(3))
        while probe.interruptedReapCount == 0, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
            observation = child.settlementObservation
        }
        XCTAssertEqual(probe.interruptedReapCount, 1)
        XCTAssertEqual(observation, .pending)
        while !child.hasExited, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertEqual(child.settlementObservation, .confirmed)
        XCTAssertEqual(child.exitCode, 7)
        XCTAssertEqual(probe.reapCount, 1)
    }

    func testExactLeaseRemainsLockedThroughPendingAndConfirmedProcessLifetime() async throws {
        let fixture = try directory(); defer { try? FileManager.default.removeItem(at: fixture) }
        let lockURL = fixture.appendingPathComponent("lease.lock")
        let descriptor = Darwin.open(lockURL.path, O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
        XCTAssertGreaterThanOrEqual(descriptor, 0)
        XCTAssertEqual(flock(descriptor, LOCK_EX | LOCK_NB), 0)
        var lease: NativeClaudeStateLease? = NativeClaudeStateLease(descriptor)
        weak var original = lease
        let foreign = NativeClaudeStateLease(-1)
        XCTAssertFalse(foreign.isHeld)
        let competitor = Darwin.open(lockURL.path, O_RDWR | O_CLOEXEC)
        XCTAssertGreaterThanOrEqual(competitor, 0)
        defer { Darwin.close(competitor) }
        let probe = ClaudeProcessObservationProbe(); defer { probe.cleanUpOwnedChild() }
        var child: NativeClaudeAccountProcess? = try NativeClaudeAccountProcess(
            executable: URL(fileURLWithPath: "/bin/sleep"), arguments: ["30"], directory: fixture,
            lifetime: lease, waitForExit: { probe.wait($0, $1) })
        XCTAssertTrue(child!.retainsLease(lease!))
        XCTAssertFalse(child!.retainsLease(foreign))
        XCTAssertEqual(child!.settlementObservation, .pending)
        lease = nil
        XCTAssertTrue(original?.isHeld == true)
        XCTAssertEqual(flock(competitor, LOCK_EX | LOCK_NB), -1)
        let drained = await child!.drain()
        XCTAssertTrue(drained)
        XCTAssertEqual(child!.settlementObservation, .confirmed)
        XCTAssertTrue(original?.isHeld == true)
        XCTAssertEqual(flock(competitor, LOCK_EX | LOCK_NB), -1, "Confirmed exit cannot unlock a still-retained lease")
        child = nil
        XCTAssertNil(original)
        XCTAssertEqual(flock(competitor, LOCK_EX | LOCK_NB), 0)
        _ = flock(competitor, LOCK_UN)
    }

    func testOwnershipExtractionDoesNotAdmitGitOrAmbientCredentialEnvironment() throws {
        let fixture = try directory(); defer { try? FileManager.default.removeItem(at: fixture) }
        for key in ["GIT_DIR", "SSH_AUTH_SOCK", "DYLD_INSERT_LIBRARIES"] {
            XCTAssertThrowsError(try NativeClaudeAccountProcess(
                executable: URL(fileURLWithPath: "/bin/sh"),
                arguments: ["-c", "printf forbidden > launched"], directory: fixture,
                environment: [key: "synthetic-not-a-credential"])) { error in
                XCTAssertEqual(error as? NativeClaudeAccountError, .invalidRequest)
            }
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.appendingPathComponent("launched").path))
    }

    func testOwnershipExtractionPreservesProgressAndClosedInputErrors() async throws {
        let fixture = try directory(); defer { try? FileManager.default.removeItem(at: fixture) }
        let child = try NativeClaudeAccountProcess(executable: URL(fileURLWithPath: "/bin/cat"),
            arguments: [], directory: fixture)
        XCTAssertThrowsError(try child.write(Data("unsent".utf8),
            deadline: ContinuousClock.now.advanced(by: .seconds(3)),
            checkProgress: { throw NativeClaudeAccountError.timedOut })) { error in
            XCTAssertEqual(error as? NativeClaudeAccountError, .timedOut)
        }
        try child.closeInput()
        XCTAssertThrowsError(try child.write(Data("unsent".utf8))) { error in
            XCTAssertEqual(error as? NativeClaudeAccountError, .writeFailed)
        }
        let drained = await child.drain()
        XCTAssertTrue(drained)
        XCTAssertNil(try child.readAvailable(), "Rejected writes never reached the child")
    }

    func testPinnedPrivateStatusSmokeWhenExplicitlyEnabled() async throws {
        guard ProcessInfo.processInfo.environment["FUSION_CLAUDE_PINNED_STATUS_SMOKE"] == "1" else {
            throw XCTSkip("Explicit opt-in: unchanged vendor status only in a new private account directory.")
        }
        let fixture = try directory(); defer { try? FileManager.default.removeItem(at: fixture) }
        let launch = try NativeClaudeLegacyPinnedFixture.prepare(stateRoot: fixture.appendingPathComponent("account"))
        let client = NativeClaudeAccountClient(launch: launch)
        do {
            let account = try await client.readAccount(); XCTAssertNil(account)
            let drained = await client.disconnect(); XCTAssertTrue(drained)
        } catch {
            _ = await client.disconnect(); throw error
        }
    }
    private func directory() throws -> URL {
        let url = URL(fileURLWithPath: "/private/tmp/ClaudeProcessTests-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        return url
    }
}

private final class WaitFailureOnce: @unchecked Sendable {
    private let lock = NSLock()
    private var pending = true
    func take() -> Bool { lock.withLock { let value = pending; pending = false; return value } }
}

/// Syscall recording never manufactures successful reaping. Cleanup independently
/// checks real wait ownership before signalling the synthetic child on failure.
private final class ClaudeProcessObservationProbe: @unchecked Sendable {
    private let lock = NSLock()
    private var pid: pid_t = 0
    private var waits = 0
    private var signals = 0
    private var reaps = 0
    private var interruptedReaps = 0
    var waitCount: Int { lock.withLock { waits } }
    var signalCount: Int { lock.withLock { signals } }
    var reapCount: Int { lock.withLock { reaps } }
    var interruptedReapCount: Int { lock.withLock { interruptedReaps } }
    func recordWait(_ pid: pid_t) { lock.withLock { self.pid = pid; waits += 1 } }
    func recordInterruptedReap() { lock.withLock { interruptedReaps += 1 } }
    func wait(_ pid: pid_t, _ info: UnsafeMutablePointer<siginfo_t>) -> Int32 {
        recordWait(pid)
        return waitid(P_PID, id_t(pid), info, WEXITED | WNOHANG | WNOWAIT)
    }
    func reap(_ pid: pid_t, _ status: UnsafeMutablePointer<Int32>) -> pid_t {
        lock.withLock { reaps += 1 }
        return waitpid(pid, status, WNOHANG)
    }
    func signal(_ pid: pid_t, _ signal: Int32) -> Int32 {
        lock.withLock { signals += 1 }
        return kill(-pid, signal)
    }
    var originalChildIsAlive: Bool {
        let child = lock.withLock { pid }
        var info = siginfo_t()
        return child > 0 && waitid(P_PID, id_t(child), &info, WEXITED | WNOHANG | WNOWAIT) == 0 && info.si_pid == 0
    }
    func cleanUpOwnedChild() {
        let child = lock.withLock { pid }
        guard child > 0 else { return }
        var info = siginfo_t()
        guard waitid(P_PID, id_t(child), &info, WEXITED | WNOHANG | WNOWAIT) == 0 else { return }
        _ = kill(-child, SIGKILL)
        var status: Int32 = 0
        while waitpid(child, &status, 0) < 0 && errno == EINTR {}
    }
}
