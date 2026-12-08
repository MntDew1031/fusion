import Darwin
import Foundation
import XCTest
import FusionCore
@testable import FusionMac

final class NativeTerminalSessionTests: XCTestCase {
    private enum TestFailure: Error { case timeout(String), missingHelper }
    private var helper: URL {
        URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent(".build/debug/FusionTerminalBootstrap")
    }
    private func fixtureDirectory() throws -> URL {
        let url = URL(fileURLWithPath: "/private/tmp/fusion-terminal-native-test-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
        return url
    }
    private func launch(directory: URL) async throws -> NativeTerminalSession {
        guard FileManager.default.isExecutableFile(atPath: helper.path) else { throw TestFailure.missingHelper }
        let owner = try await NativeTerminalSession.launch(helper: helper, directory: directory, identity: .init())
        try await wait(owner, for: .running)
        try await owner.write(Data("PS1='FUSION> '; PS2='MORE> '; stty -echo; printf '\\nCONFIG_READY\\n'\n".utf8), identity: owner.identity)
        _ = try await read(owner, until: Data("\r\nCONFIG_READY\r\n".utf8))
        return owner
    }
    private func wait(_ owner: NativeTerminalSession, for expected: NativeTerminalSession.State,
                      timeout: TimeInterval = 8) async throws {
        let deadline = ProcessInfo.processInfo.systemUptime + timeout
        while ProcessInfo.processInfo.systemUptime < deadline {
            if await owner.snapshot().state == expected { return }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        let snapshot = await owner.snapshot()
        throw TestFailure.timeout("wanted \(expected), got \(snapshot.state), failure \(snapshot.failure ?? "none")")
    }
    private func read(_ owner: NativeTerminalSession, until needle: Data,
                      timeout: TimeInterval = 8, limit: Int = 6_000_000) async throws -> Data {
        var bytes = Data()
        let deadline = ProcessInfo.processInfo.systemUptime + timeout
        while ProcessInfo.processInfo.systemUptime < deadline {
            if let batch = try await owner.peekOutput(identity: owner.identity) {
                bytes.append(batch.bytes)
                try await owner.acknowledgeOutput(identity: owner.identity, sequence: batch.sequence)
                if bytes.range(of: needle) != nil { return bytes }
                if bytes.count > limit { throw TestFailure.timeout("bounded capture exceeded") }
            } else { try await Task.sleep(nanoseconds: 5_000_000) }
        }
        throw TestFailure.timeout("missing \(String(decoding: needle, as: UTF8.self)); suffix \(String(decoding: bytes.suffix(512), as: UTF8.self))")
    }
    private func withSession(_ body: (NativeTerminalSession, URL) async throws -> Void) async throws {
        let directory = try fixtureDirectory()
        let owner = try await launch(directory: directory)
        do {
            try await body(owner, directory)
            try await owner.stop(identity: owner.identity)
            try await wait(owner, for: .exited)
        } catch {
            // Resistant fixture release is cooperative and belongs only to this
            // test. It never signals a cached descendant PID.
            try? Data().write(to: directory.appendingPathComponent("release-job"))
            try? await owner.stop(identity: owner.identity)
            try? await wait(owner, for: .exited)
            throw error
        }
    }

    func testReviewedRootReplacementIsRefusedBeforeTerminalSpawn() async throws {
        let root = try fixtureDirectory()
        let original = try AgentWorkspaceRoot(url: root)
        let expected = try ProjectDescriptorIdentity.read(original.descriptor.value).fileIdentity
        let moved = root.deletingLastPathComponent().appendingPathComponent(root.lastPathComponent + "-moved")
        let homes = root.deletingLastPathComponent().appendingPathComponent(root.lastPathComponent + "-homes")
        defer {
            try? FileManager.default.removeItem(at: root)
            try? FileManager.default.removeItem(at: moved)
            try? FileManager.default.removeItem(at: homes)
        }
        try FileManager.default.moveItem(at: root, to: moved)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        do {
            _ = try await NativeTerminalSession.launch(helper: helper, directory: root, identity: .init(),
                                                       homeRoot: homes, expectedRootIdentity: expected)
            XCTFail("A replacement folder was admitted as the reviewed root")
        } catch NativeTerminalSession.Failure.invalidDirectory {
            XCTAssertFalse(FileManager.default.fileExists(atPath: homes.path), "No terminal home or child was created")
        }
    }

    func testRealShellStateUnicodeEnvironmentAndInterrupt() async throws {
        try await withSession { owner, directory in
            let id = owner.identity
            try await owner.write(Data("printf 'CWD=%s\\n' $PWD; export HELD=value; mkdir child; cd child; printf 'STATE=%s:%s\\n' $HELD ${PWD:t}; test -t 0 && test -t 1 && printf 'TTY_OK\\n'\n".utf8), identity: id)
            let state = try await self.read(owner, until: Data("TTY_OK\r\n".utf8))
            XCTAssertTrue(state.range(of: Data("CWD=\(directory.path)\r\n".utf8)) != nil)
            XCTAssertTrue(state.range(of: Data("STATE=value:child\r\n".utf8)) != nil)
            try await owner.write(Data("printf 'ENV=%s:%s:%s\\n' ${SSH_AUTH_SOCK-unset} ${FUSION_SENTINEL_CREDENTIAL-unset} $HOME\n".utf8), identity: id)
            _ = try await self.read(owner, until: Data("ENV=unset:unset:\(owner.privateHome.path)\r\n".utf8))
            try await owner.write(Data("read 'answer?ASK> '; printf '\\nANSWER=%s\\n' $answer\n".utf8), identity: id)
            _ = try await self.read(owner, until: Data("ASK> ".utf8))
            try await owner.write(Data("café 🌱\n".utf8), identity: id)
            _ = try await self.read(owner, until: Data("ANSWER=café 🌱\r\n".utf8))
            try await owner.resize(columns: 111, rows: 37, identity: id)
            try await owner.write(Data("stty size\n".utf8), identity: id)
            _ = try await self.read(owner, until: Data("37 111\r\n".utf8))
            let job = try await NativeTerminalJobFixture.compile(in: directory)
            XCTAssertEqual(job.deletingLastPathComponent().path, directory.path)
            XCTAssertTrue(FileManager.default.isExecutableFile(atPath: job.path))
            let jobCommand = NativeTerminalJobFixture.shellCommand(executable: job)
            try await owner.write(Data("\(jobCommand)\n".utf8), identity: id)
            _ = try await self.read(owner, until: Data("TTY=1\r\n".utf8))
            try await owner.resize(columns: 123, rows: 40, identity: id)
            _ = try await self.read(owner, until: Data("WINCH=123x40\r\n".utf8))
            try await owner.write(Data([26]), identity: id)
            _ = try await self.read(owner, until: Data("FUSION> ".utf8))
            try await owner.write(Data("fg\n".utf8), identity: id)
            _ = try await self.read(owner, until: Data("JOB_CONTINUED\r\n".utf8))
            try await owner.resize(columns: 124, rows: 41, identity: id)
            _ = try await self.read(owner, until: Data("WINCH=124x41\r\n".utf8))
            try await owner.write(Data([3]), identity: id)
            try await owner.write(Data("printf 'AFTER_INTERRUPT\\n'\n".utf8), identity: id)
            _ = try await self.read(owner, until: Data("AFTER_INTERRUPT\r\n".utf8))
        }
    }

    func testNativeJobShellCommandQuotesPathsAndArguments() {
        let command = NativeTerminalJobFixture.shellCommand(
            executable: URL(fileURLWithPath: "/private/tmp/job'fixture"),
            arguments: ["resistant", "/private/tmp/release file"])
        XCTAssertEqual(command, "'/private/tmp/job'\\''fixture' 'resistant' '/private/tmp/release file'")
    }

    func testForeignIdentityCannotWriteResizeAcknowledgeOrStop() async throws {
        try await withSession { owner, _ in
            let wrong = TerminalSessionIdentity(session: owner.identity.session)
            do { try await owner.write(Data("exit\n".utf8), identity: wrong); XCTFail("foreign write") } catch { }
            do { try await owner.resize(columns: 5, rows: 5, identity: wrong); XCTFail("foreign resize") } catch { }
            do { try await owner.acknowledgeOutput(identity: wrong, sequence: 0); XCTFail("foreign ack") } catch { }
            do { try await owner.stop(identity: wrong); XCTFail("foreign stop") } catch { }
            try await owner.write(Data("printf 'STILL_OWNED\\n'\n".utf8), identity: owner.identity)
            _ = try await self.read(owner, until: Data("STILL_OWNED\r\n".utf8))
        }
    }

    func testFiveMegabyteOutputPausesAndResumesWithoutDroppingBytes() async throws {
        try await withSession { owner, _ in
            let id = owner.identity
            try await owner.write(Data("printf '\\nFLOOD_START\\n'; head -c 5000000 /dev/zero | tr '\\0' X; printf '\\nFLOOD_END\\n'\n".utf8), identity: id)
            let deadline = ProcessInfo.processInfo.systemUptime + 10
            while !(await owner.snapshot().outputPaused), ProcessInfo.processInfo.systemUptime < deadline {
                try await Task.sleep(nanoseconds: 20_000_000)
            }
            let paused = await owner.snapshot()
            XCTAssertTrue(paused.outputPaused)
            XCTAssertEqual(paused.pendingOutputBytes, 4 * 1024 * 1024)
            try await Task.sleep(nanoseconds: 100_000_000)
            let held = await owner.snapshot()
            XCTAssertEqual(held.pendingOutputBytes, paused.pendingOutputBytes)
            let output = try await self.read(owner, until: Data("\r\nFLOOD_END\r\n".utf8), timeout: 15)
            let start = try XCTUnwrap(output.range(of: Data("\r\nFLOOD_START\r\n".utf8)))
            let end = try XCTUnwrap(output.range(of: Data("\r\nFLOOD_END\r\n".utf8)))
            let payload = output[start.upperBound..<end.lowerBound]
            XCTAssertEqual(payload.count, 5_000_000)
            XCTAssertTrue(payload.allSatisfy { $0 == 88 })
            let drained = await owner.snapshot()
            XCTAssertFalse(drained.outputPaused)
        }
    }

    func testStopCancelsSuspendedReadSourceAndDrainsAttachedProducer() async throws {
        try await withSession { owner, _ in
            try await owner.write(Data("head -c 8000000 /dev/zero | tr '\\0' X\n".utf8), identity: owner.identity)
            let deadline = ProcessInfo.processInfo.systemUptime + 8
            while !(await owner.snapshot().outputPaused), ProcessInfo.processInfo.systemUptime < deadline {
                try await Task.sleep(nanoseconds: 10_000_000)
            }
            let paused = await owner.snapshot()
            XCTAssertTrue(paused.outputPaused)
            try await owner.stop(identity: owner.identity)
            try await self.wait(owner, for: .exited)
            let stopped = await owner.snapshot()
            XCTAssertTrue(stopped.stopClosedUndrainedOutput)
            XCTAssertEqual(stopped.pendingOutputBytes, paused.pendingOutputBytes)
        }
    }

    func testAlreadyCancelledLaunchReturnsNoOwner() async throws {
        let directory = try fixtureDirectory(), executable = helper
        let cancelled = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            do {
                _ = try await NativeTerminalSession.launch(helper: executable, directory: directory, identity: .init())
                return false
            } catch is CancellationError { return true }
            catch { return false }
        }
        let rejected = await cancelled.value
        XCTAssertTrue(rejected)
    }

    func testNormalExitDrainsBeforeReapAndRejectsLateInput() async throws {
        try await withSession { owner, _ in
            try await owner.write(Data("printf 'FINAL_BYTES\\n'; exit 7\n".utf8), identity: owner.identity)
            try await self.wait(owner, for: .exited)
            _ = try await self.read(owner, until: Data("FINAL_BYTES\r\n".utf8))
            let exited = await owner.snapshot()
            XCTAssertEqual(exited.exitStatus, 7 << 8)
            XCTAssertFalse(exited.stopClosedUndrainedOutput)
            do { try await owner.write(Data("anything".utf8), identity: owner.identity); XCTFail("late input") } catch { }
        }
    }

    func testFreezePrecedesStopWithoutAutomaticallyDrainingAnotherOwner() async throws {
        try await withSession { first, _ in
            try await self.withSession { second, _ in
                try await first.freezeForClose(identity: first.identity)
                do { try await first.write(Data("exit\n".utf8), identity: first.identity); XCTFail("frozen input") } catch { }
                try await second.write(Data("printf 'SECOND_LIVE\\n'\n".utf8), identity: second.identity)
                _ = try await self.read(second, until: Data("SECOND_LIVE\r\n".utf8))
                try await Task.sleep(nanoseconds: 50_000_000)
                let held = await first.snapshot()
                XCTAssertEqual(held.state, .running)
                XCTAssertTrue(held.inputFrozen)
            }
        }
    }

    func testStopSettlesForegroundAndBackgroundJobsStartedByThisPTY() async throws {
        try await withSession { owner, _ in
            // Keep the readiness marker out of the shell's echoed input.
            let command = #"""
            /bin/sleep 300 & printf 'BACKGROUND_PID=%d\n' $!; /bin/sh -c 'printf "FOREGROUND_PID=%d_%s%s\n" $$ PID_ READY; exec /bin/sleep 300'
            """# + "\n"
            try await owner.write(Data(command.utf8), identity: owner.identity)
            let output = try await self.read(owner, until: Data("_PID_READY".utf8))
            let lines = String(decoding: output, as: UTF8.self).split(whereSeparator: \.isNewline)
            let children = try ["BACKGROUND_PID=", "FOREGROUND_PID="].map { prefix in
                let line = try XCTUnwrap(lines.first(where: { $0.hasPrefix(prefix) }))
                return try XCTUnwrap(pid_t(line.dropFirst(prefix.count).prefix(while: \.isNumber)))
            }
            XCTAssertNotEqual(children[0], children[1])
            for child in children {
                XCTAssertGreaterThan(child, 1)
                XCTAssertEqual(getsid(child), owner.originalPID)
            }

            try await owner.stop(identity: owner.identity)
            try await self.wait(owner, for: .exited)
            for child in children {
                XCTAssertEqual(getpgid(child), -1)
                XCTAssertEqual(errno, ESRCH)
            }
        }
    }

    func testResistantAttachedJobRetainsOwnerUntilCooperativeExit() async throws {
        try await withSession { owner, directory in
            let job = try await NativeTerminalJobFixture.compile(in: directory)
            let release = directory.appendingPathComponent("release-job")
            let command = NativeTerminalJobFixture.shellCommand(
                executable: job, arguments: ["resistant", release.path])
            try await owner.write(Data("\(command) &\n".utf8), identity: owner.identity)
            _ = try await self.read(owner, until: Data("SID=\(owner.originalPID)\r\n".utf8))
            try await owner.stop(identity: owner.identity)
            try await self.wait(owner, for: .cleanupIncomplete)
            let held = await owner.snapshot()
            XCTAssertNil(held.exitStatus)
            XCTAssertTrue(held.inputFrozen)
            XCTAssertTrue(held.stopClosedUndrainedOutput)
            try Data().write(to: release)
            try await self.wait(owner, for: .exited)
        }
    }

    func testMissingHelperFailsBeforeReturningOwnerAndImmediateStopSettles() async throws {
        let directory = try fixtureDirectory()
        do {
            _ = try await NativeTerminalSession.launch(helper: directory.appendingPathComponent("absent-helper"), directory: directory, identity: .init())
            XCTFail("missing helper")
        } catch NativeTerminalSession.Failure.unavailable { }
        let owner = try await NativeTerminalSession.launch(helper: helper, directory: directory, identity: .init())
        try await owner.stop(identity: owner.identity)
        try await wait(owner, for: .exited)
        let snapshot = await owner.snapshot()
        XCTAssertNotEqual(snapshot.state, .running)
    }
}
