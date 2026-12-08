import Foundation
import XCTest
import FusionCore
@testable import FusionMac

// Test-only actor turn: enqueue through the actual write API and hold before a
// supervision tick can flush. No scheduling assumption or production hook.
private extension NativeTerminalSession {
    func enqueueThenHoldForTesting(_ bytes: Data, identity: TerminalSessionIdentity,
                                   attemptID: UUID) throws {
        try write(bytes, identity: identity)
        try holdInput(identity: identity, attemptID: attemptID)
    }
}

final class NativeTerminalInputHoldTests: XCTestCase {
    private enum TestFailure: Error { case timeout(String), missingHelper }
    private enum Rejection { case staleSession, inputHeld, inputHoldMismatch, inputClosed }
    private var helper: URL {
        URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent(".build/debug/FusionTerminalBootstrap")
    }

    private func wait(_ owner: NativeTerminalSession, for expected: NativeTerminalSession.State) async throws {
        let deadline = ProcessInfo.processInfo.systemUptime + 8
        while ProcessInfo.processInfo.systemUptime < deadline {
            if await owner.snapshot().state == expected { return }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        let snapshot = await owner.snapshot()
        throw TestFailure.timeout("wanted \(expected), got \(snapshot.state): \(snapshot.failure ?? "none")")
    }

    private func read(_ owner: NativeTerminalSession, until text: String) async throws -> Data {
        let needle = Data(text.utf8)
        var bytes = Data()
        let deadline = ProcessInfo.processInfo.systemUptime + 8
        while ProcessInfo.processInfo.systemUptime < deadline {
            if let batch = try await owner.peekOutput(identity: owner.identity) {
                bytes.append(batch.bytes)
                try await owner.acknowledgeOutput(identity: owner.identity, sequence: batch.sequence)
                if bytes.range(of: needle) != nil { return bytes }
                if bytes.count > 256 * 1024 { throw TestFailure.timeout("bounded test output exceeded") }
            } else { try await Task.sleep(nanoseconds: 5_000_000) }
        }
        throw TestFailure.timeout("missing \(text); suffix \(String(decoding: bytes.suffix(512), as: UTF8.self))")
    }

    private func withSession(_ body: (NativeTerminalSession, URL) async throws -> Void) async throws {
        guard FileManager.default.isExecutableFile(atPath: helper.path) else { throw TestFailure.missingHelper }
        let directory = URL(fileURLWithPath: "/private/tmp/fusion-terminal-input-hold-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        let owner = try await NativeTerminalSession.launch(helper: helper, directory: directory, identity: .init())
        do {
            try await wait(owner, for: .running)
            try await owner.write(Data("PS1='HOLD> '; PS2='MORE> '; stty -echo; printf '\\nHOLD_READY\\n'\n".utf8), identity: owner.identity)
            _ = try await read(owner, until: "\r\nHOLD_READY\r\n")
            try await body(owner, directory)
            try await owner.stop(identity: owner.identity)
            try await wait(owner, for: .exited)
        } catch {
            // Release only this test's file gate; never signal descendant PIDs.
            try? Data().write(to: directory.appendingPathComponent("emit-output"))
            try? await owner.stop(identity: owner.identity)
            try? await wait(owner, for: .exited)
            throw error
        }
    }

    private func assertRejection(_ expected: Rejection, file: StaticString = #filePath, line: UInt = #line,
                                 _ operation: () async throws -> Void) async {
        do {
            try await operation()
            XCTFail("operation was admitted", file: file, line: line)
        } catch let error as NativeTerminalSession.Failure {
            switch (expected, error) {
            case (.staleSession, .staleSession), (.inputHeld, .inputHeld),
                 (.inputHoldMismatch, .inputHoldMismatch), (.inputClosed, .inputClosed): break
            default: XCTFail("unexpected rejection \(error)", file: file, line: line)
            }
        } catch { XCTFail("unexpected error \(error)", file: file, line: line) }
    }

    func testQueuedInputPreservedWhileOutputDrainsThenResumesExact() async throws {
        try await withSession { owner, directory in
            let identity = owner.identity, attempt = UUID()
            // The shell is already running this file-gated command when input
            // is held. Releasing the file proves actual output I/O still runs.
            try await owner.write(Data("printf 'GATE_READY\\n'; while [[ ! -e emit-output ]]; do sleep 0.01; done; printf 'HELD_OUTPUT\\n'\n".utf8), identity: identity)
            _ = try await self.read(owner, until: "GATE_READY\r\n")
            let queued = Data("printf '%s\\n' 'café 🌱' > queued-output; printf 'QUEUED_COMPLETED\\n'\n".utf8)
            try await owner.enqueueThenHoldForTesting(queued, identity: identity, attemptID: attempt)
            try await owner.holdInput(identity: identity, attemptID: attempt) // exact retry is idempotent
            let before = await owner.snapshot()
            XCTAssertEqual(before.inputHoldAttemptID, attempt)
            XCTAssertEqual(before.pendingInputBytes, queued.count)
            XCTAssertFalse(before.inputFrozen)
            await self.assertRejection(.inputHeld) {
                try await owner.write(Data("exit\n".utf8), identity: identity)
            }
            try Data().write(to: directory.appendingPathComponent("emit-output"))
            let output = try await self.read(owner, until: "HELD_OUTPUT\r\n")
            XCTAssertNil(output.range(of: Data("QUEUED_COMPLETED".utf8)))
            let held = await owner.snapshot()
            XCTAssertEqual(held.state, .running)
            XCTAssertEqual(held.inputHoldAttemptID, attempt)
            XCTAssertEqual(held.pendingInputBytes, queued.count)
            XCTAssertFalse(FileManager.default.fileExists(atPath: directory.appendingPathComponent("queued-output").path))
            try await owner.releaseInputHold(identity: identity, attemptID: attempt)
            _ = try await self.read(owner, until: "QUEUED_COMPLETED\r\n")
            XCTAssertEqual(try Data(contentsOf: directory.appendingPathComponent("queued-output")), Data("café 🌱\n".utf8))
            let released = await owner.snapshot()
            XCTAssertNil(released.inputHoldAttemptID)
            XCTAssertEqual(released.pendingInputBytes, 0)
            XCTAssertFalse(released.inputFrozen)
            try await owner.write(Data("printf 'INPUT_REOPENED\\n'\n".utf8), identity: identity)
            _ = try await self.read(owner, until: "INPUT_REOPENED\r\n")
        }
    }

    func testAttemptAndGenerationCannotReplaceReleaseOrCommitHold() async throws {
        try await withSession { owner, _ in
            let identity = owner.identity, attempt = UUID(), wrongAttempt = UUID()
            let foreign = TerminalSessionIdentity(session: identity.session)
            let queued = Data("printf 'ORIGINAL_HOLD_ONLY\\n'\n".utf8)
            try await owner.enqueueThenHoldForTesting(queued, identity: identity, attemptID: attempt)
            await self.assertRejection(.inputHoldMismatch) { try await owner.holdInput(identity: identity, attemptID: wrongAttempt) }
            await self.assertRejection(.inputHoldMismatch) { try await owner.releaseInputHold(identity: identity, attemptID: wrongAttempt) }
            await self.assertRejection(.inputHoldMismatch) { try await owner.commitInputHoldForStop(identity: identity, attemptID: wrongAttempt) }
            await self.assertRejection(.staleSession) { try await owner.holdInput(identity: foreign, attemptID: attempt) }
            await self.assertRejection(.staleSession) { try await owner.releaseInputHold(identity: foreign, attemptID: attempt) }
            await self.assertRejection(.staleSession) { try await owner.commitInputHoldForStop(identity: foreign, attemptID: attempt) }
            let unchanged = await owner.snapshot()
            XCTAssertEqual(unchanged.state, .running)
            XCTAssertEqual(unchanged.inputHoldAttemptID, attempt)
            XCTAssertEqual(unchanged.pendingInputBytes, queued.count)
            XCTAssertFalse(unchanged.inputFrozen)
            try await owner.releaseInputHold(identity: identity, attemptID: attempt)
            _ = try await self.read(owner, until: "ORIGINAL_HOLD_ONLY\r\n")
        }
    }

    func testReleasedAttemptCannotAffectReplacementHold() async throws {
        try await withSession { owner, _ in
            let identity = owner.identity, first = UUID(), second = UUID()
            await self.assertRejection(.inputHoldMismatch) { try await owner.releaseInputHold(identity: identity, attemptID: first) }
            await self.assertRejection(.inputHoldMismatch) { try await owner.commitInputHoldForStop(identity: identity, attemptID: first) }
            try await owner.holdInput(identity: identity, attemptID: first)
            try await owner.releaseInputHold(identity: identity, attemptID: first)
            try await owner.holdInput(identity: identity, attemptID: second)
            await self.assertRejection(.inputHoldMismatch) { try await owner.holdInput(identity: identity, attemptID: first) }
            await self.assertRejection(.inputHoldMismatch) { try await owner.releaseInputHold(identity: identity, attemptID: first) }
            await self.assertRejection(.inputHoldMismatch) { try await owner.commitInputHoldForStop(identity: identity, attemptID: first) }
            let snapshot = await owner.snapshot()
            XCTAssertEqual(snapshot.state, .running)
            XCTAssertEqual(snapshot.inputHoldAttemptID, second)
            XCTAssertFalse(snapshot.inputFrozen)
            try await owner.releaseInputHold(identity: identity, attemptID: second)
            try await owner.write(Data("printf 'SECOND_ATTEMPT_RELEASED\\n'\n".utf8), identity: identity)
            _ = try await self.read(owner, until: "SECOND_ATTEMPT_RELEASED\r\n")
        }
    }

    func testDirectStopSupersedesHoldWithoutLateThaw() async throws {
        try await withSession { owner, directory in
            let identity = owner.identity, attempt = UUID()
            try await owner.enqueueThenHoldForTesting(Data("printf unsafe > should-not-exist\n".utf8), identity: identity, attemptID: attempt)
            try await owner.stop(identity: identity)
            await self.assertRejection(.inputHoldMismatch) { try await owner.releaseInputHold(identity: identity, attemptID: attempt) }
            await self.assertRejection(.inputHoldMismatch) { try await owner.commitInputHoldForStop(identity: identity, attemptID: attempt) }
            await self.assertRejection(.inputClosed) { try await owner.holdInput(identity: identity, attemptID: UUID()) }
            await self.assertRejection(.inputClosed) { try await owner.write(Data("exit\n".utf8), identity: identity) }
            let stopped = await owner.snapshot()
            XCTAssertNil(stopped.inputHoldAttemptID)
            XCTAssertTrue(stopped.inputFrozen)
            XCTAssertEqual(stopped.pendingInputBytes, 0)
            try await self.wait(owner, for: .exited)
            XCTAssertFalse(FileManager.default.fileExists(atPath: directory.appendingPathComponent("should-not-exist").path))
        }
    }

    func testCommitStopsClearsQueuedInputAndRetainsOutput() async throws {
        try await withSession { owner, directory in
            let identity = owner.identity, attempt = UUID()
            try await owner.write(Data("printf 'OUTPUT_BEFORE_COMMIT\\n'\n".utf8), identity: identity)
            // Peek without ack: commitment must preserve this same offered batch.
            let deadline = ProcessInfo.processInfo.systemUptime + 8
            var offered: TerminalByteFlow.OutputBatch?
            var observed = Data()
            while offered == nil, ProcessInfo.processInfo.systemUptime < deadline {
                if let batch = try await owner.peekOutput(identity: identity) {
                    observed.append(batch.bytes)
                    if observed.range(of: Data("OUTPUT_BEFORE_COMMIT\r\n".utf8)) != nil {
                        offered = batch // retain the actual marker's final batch
                    } else {
                        try await owner.acknowledgeOutput(identity: identity, sequence: batch.sequence)
                    }
                    if observed.count > 256 * 1024 { throw TestFailure.timeout("bounded commit output exceeded") }
                } else { try await Task.sleep(nanoseconds: 5_000_000) }
            }
            let batch = try XCTUnwrap(offered)
            try await owner.enqueueThenHoldForTesting(Data("printf unsafe > should-not-exist\n".utf8), identity: identity, attemptID: attempt)
            try await owner.commitInputHoldForStop(identity: identity, attemptID: attempt)
            let committed = await owner.snapshot()
            XCTAssertNil(committed.inputHoldAttemptID)
            XCTAssertTrue(committed.inputFrozen)
            XCTAssertEqual(committed.pendingInputBytes, 0)
            await self.assertRejection(.inputHoldMismatch) { try await owner.releaseInputHold(identity: identity, attemptID: attempt) }
            await self.assertRejection(.inputHoldMismatch) { try await owner.commitInputHoldForStop(identity: identity, attemptID: attempt) }
            try await self.wait(owner, for: .exited)
            let retained = try await owner.peekOutput(identity: identity)
            XCTAssertEqual(retained?.sequence, batch.sequence)
            XCTAssertEqual(retained?.bytes, batch.bytes)
            try await owner.acknowledgeOutput(identity: identity, sequence: batch.sequence)
            XCTAssertFalse(FileManager.default.fileExists(atPath: directory.appendingPathComponent("should-not-exist").path))
        }
    }

    func testFreezeForCloseSupersedesHoldWithoutStoppingUntilRequested() async throws {
        try await withSession { owner, directory in
            let identity = owner.identity, attempt = UUID()
            try await owner.enqueueThenHoldForTesting(Data("printf unsafe > should-not-exist\n".utf8), identity: identity, attemptID: attempt)
            try await owner.freezeForClose(identity: identity)
            let frozen = await owner.snapshot()
            XCTAssertEqual(frozen.state, .running)
            XCTAssertTrue(frozen.inputFrozen)
            XCTAssertNil(frozen.inputHoldAttemptID)
            XCTAssertEqual(frozen.pendingInputBytes, 0)
            await self.assertRejection(.inputHoldMismatch) { try await owner.releaseInputHold(identity: identity, attemptID: attempt) }
            await self.assertRejection(.inputClosed) { try await owner.holdInput(identity: identity, attemptID: UUID()) }
            do {
                try await owner.write(Data("exit\n".utf8), identity: identity)
                XCTFail("frozen input admitted")
            } catch TerminalByteFlow.Rejection.inputFrozen { } // preserve existing frozen-write error
            XCTAssertFalse(FileManager.default.fileExists(atPath: directory.appendingPathComponent("should-not-exist").path))
        }
    }

    func testHeldTerminalDoesNotBlockOtherTerminal() async throws {
        try await withSession { first, _ in
            try await self.withSession { second, _ in
                let attempt = UUID()
                try await first.enqueueThenHoldForTesting(Data("printf 'FIRST_RESUMED\\n'\n".utf8), identity: first.identity, attemptID: attempt)
                try await second.write(Data("printf 'SECOND_LIVE\\n'\n".utf8), identity: second.identity)
                _ = try await self.read(second, until: "SECOND_LIVE\r\n")
                await self.assertRejection(.staleSession) { try await first.releaseInputHold(identity: second.identity, attemptID: attempt) }
                await self.assertRejection(.inputHoldMismatch) { try await second.releaseInputHold(identity: second.identity, attemptID: attempt) }
                let firstHeld = await first.snapshot(), secondLive = await second.snapshot()
                XCTAssertEqual(firstHeld.inputHoldAttemptID, attempt)
                XCTAssertGreaterThan(firstHeld.pendingInputBytes, 0)
                XCTAssertNil(secondLive.inputHoldAttemptID)
                XCTAssertFalse(secondLive.inputFrozen)
                try await first.releaseInputHold(identity: first.identity, attemptID: attempt)
                _ = try await self.read(first, until: "FIRST_RESUMED\r\n")
            }
        }
    }

    func testExitedTerminalCannotAcquireHold() async throws {
        try await withSession { owner, _ in
            let attempt = UUID()
            try await owner.write(Data("exit 7\n".utf8), identity: owner.identity)
            try await self.wait(owner, for: .exited)
            await self.assertRejection(.inputClosed) { try await owner.holdInput(identity: owner.identity, attemptID: attempt) }
            await self.assertRejection(.inputHoldMismatch) { try await owner.releaseInputHold(identity: owner.identity, attemptID: attempt) }
            await self.assertRejection(.inputHoldMismatch) { try await owner.commitInputHoldForStop(identity: owner.identity, attemptID: attempt) }
            let settled = await owner.snapshot()
            XCTAssertEqual(settled.exitStatus, 7 << 8)
            XCTAssertTrue(settled.inputFrozen)
            XCTAssertNil(settled.inputHoldAttemptID)
        }
    }
}
