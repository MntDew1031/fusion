import Darwin
import Foundation
import XCTest
@testable import FusionMac

final class NativeMemoryGalaxyProcessTests: XCTestCase {
    func testHostDeadlineStopsBusyOwnedChildAndWaitsForPhysicalSettlement() async throws {
        let operation = NativeMemoryGalaxyOperation(deadline: .now.advanced(by: .milliseconds(150)))
        let process = try launch("while :; do :; done")
        operation.attach(process)
        XCTAssertFalse(operation.physicallySettled)
        try await Task.sleep(for: .milliseconds(180))
        XCTAssertThrowsError(try operation.check())
        try await until { operation.physicallySettled }
        XCTAssertEqual(process.snapshot.process, .confirmed)
        XCTAssertTrue(process.snapshot.readersClosed && process.snapshot.stdinClosed)
    }

    func testHostDeadlineEscalatesBlockedJavaScriptAfterReadinessAndReapsOwnedChild() async throws {
        let signals = GalaxyOwnedSignalLog()
        let hooks = NativeOwnedDuplexProcess.TestHooks(signalGroup: { signals.forward($0, $1) })
        let script = "process.on('SIGTERM', () => {}); require('node:fs').writeSync(1, Buffer.from([0,0,0,2,123,125])); for (;;) {}"
        let process = try launch(script, executable: NativeMemoryFixtureNode.executableURL,
            arguments: ["-e", script], hooks: hooks)
        defer { process.cancel() }
        // The handler is installed before this synchronous pipe write. TERM cannot
        // run its JS callback once the following loop blocks the event loop.
        try await until { process.snapshot.queuedInputFrames == 1 }
        XCTAssertEqual(process.takeNextFrame(), Data("{}".utf8))
        let operation = NativeMemoryGalaxyOperation(deadline: .now.advanced(by: .milliseconds(150)))
        operation.attach(process)
        try await Task.sleep(for: .milliseconds(180))
        XCTAssertThrowsError(try operation.check())
        try await until { operation.physicallySettled }
        XCTAssertTrue(signals.kinds.contains(SIGTERM))
        XCTAssertTrue(signals.kinds.contains(SIGKILL))
        XCTAssertEqual(signals.groups.count, 1)
        XCTAssertEqual(process.snapshot.process, .confirmed)
        XCTAssertTrue(process.snapshot.stdinClosed && process.snapshot.readersClosed)
        XCTAssertTrue(process.snapshot.stdoutEOF && process.snapshot.stderrEOF)
    }

    func testReceiveHeaderCapRefusesBeforeBodyAndSendCapDoesNotUse16MiBDefault() async throws {
        // Four-byte big-endian 262145 followed by no body: header alone must refuse.
        let process = try launch("printf '\\000\\004\\000\\001'; while :; do :; done",
            limits: .init(maximumPayloadBytes: 262_144, maximumSendPayloadBytes: 65_536))
        defer { process.cancel() }
        XCTAssertThrowsError(try process.send(Data(repeating: 65, count: 65_537)))
        try await until { process.snapshot.cleanup == .settled }
        XCTAssertEqual(process.snapshot.termination, .malformedFrame)
    }

    func testDelayedEOFDoesNotBecomeCleanupProof() async throws {
        let blocker = GalaxyEOFGate()
        let hooks = NativeOwnedDuplexProcess.TestHooks(readBytes: { _, fd, bytes, count in
            if blocker.blocked { errno = EAGAIN; return -1 }
            return Darwin.read(fd, bytes, count)
        })
        let process = try launch("exit 0", limits: .init(cleanupTimeout: .milliseconds(50)), hooks: hooks)
        let operation = NativeMemoryGalaxyOperation(); operation.attach(process)
        defer { blocker.release(); process.cancel() }
        try await until { process.snapshot.cleanup == .incomplete }
        XCTAssertFalse(operation.physicallySettled)
        blocker.release()
        try await until { operation.physicallySettled }
    }

    func testUnknownOwnershipCannotBeMistakenForExitedOrClosedPipes() {
        let snapshot = NativeOwnedDuplexProcess.Snapshot(admissionID: UUID(), termination: .ownershipUnknown,
            cleanup: .ownershipUnknown, process: .ownershipUnknown, exitCode: 0, stdinClosed: true,
            stdoutEOF: true, stderrEOF: true, readersClosed: true, queuedOutputFrames: 0,
            queuedOutputBytes: 0, queuedInputFrames: 0, queuedInputBytes: 0, stderr: Data())
        XCTAssertFalse(NativeMemoryGalaxyOperation.isPhysicallySettled(snapshot))
    }

    private func launch(_ script: String, executable: URL = URL(fileURLWithPath: "/bin/sh"),
                        arguments: [String]? = nil, limits: NativeOwnedDuplexProcess.Limits = .production,
                        hooks: NativeOwnedDuplexProcess.TestHooks = .init()) throws -> NativeOwnedDuplexProcess {
        let fd = open("/private/tmp", O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw NSError(domain: "fixture", code: 1) }
        defer { close(fd) }
        return try NativeOwnedDuplexProcess.launchForTesting(executable: executable,
            arguments: arguments ?? ["-c", script], cwdDescriptor: fd, environment: [:], lifetime: UUID(),
            admission: .init(deadline: .now.advanced(by: .seconds(3))), limits: limits, hooks: hooks)
    }
    private func until(_ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while !condition() {
            guard ContinuousClock.now < deadline else { throw NSError(domain: "fixture-timeout", code: 2) }
            try await Task.sleep(for: .milliseconds(10))
        }
    }
}
private final class GalaxyEOFGate: @unchecked Sendable {
    private let lock = NSLock(); private var value = true
    var blocked: Bool { lock.withLock { value } }
    func release() { lock.withLock { value = false } }
}

private final class GalaxyOwnedSignalLog: @unchecked Sendable {
    private let lock = NSLock()
    private var recorded: [(pid_t, Int32)] = []
    var kinds: Set<Int32> { lock.withLock { Set(recorded.map { $0.1 }) } }
    var groups: Set<pid_t> { lock.withLock { Set(recorded.map { $0.0 }) } }
    func forward(_ group: pid_t, _ signal: Int32) -> Int32 {
        lock.withLock { recorded.append((group, signal)) }
        return Darwin.kill(-group, signal)
    }
}
