import AppKit
import XCTest
import FusionCore
@testable import FusionMac

private extension NativeTerminalSession {
    // One actual actor turn makes queued bytes deterministic without a runtime hook.
    func queueAndHoldForQuitTest(_ bytes: Data, attempt: UUID) throws {
        try write(bytes, identity: identity)
        try holdInput(identity: identity, attemptID: attempt)
    }
}

@MainActor
final class NativeTerminalQuitIntegrationTests: XCTestCase {
    private enum Failure: Error { case timeout, missingHelper }

    private func until(_ predicate: () async -> Bool) async throws {
        let deadline = ProcessInfo.processInfo.systemUptime + 8
        while ProcessInfo.processInfo.systemUptime < deadline {
            if await predicate() { return }
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        throw Failure.timeout
    }

    private func read(_ session: NativeTerminalSession, marker: String) async throws {
        var bytes = Data()
        try await until {
            if let batch = try? await session.peekOutput(identity: session.identity) {
                bytes.append(batch.bytes)
                try? await session.acknowledgeOutput(identity: session.identity, sequence: batch.sequence)
            }
            return bytes.range(of: Data(marker.utf8)) != nil
        }
    }

    private func withPair(_ body: (Participant, Participant) async throws -> Void) async throws {
        let helper = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent(".build/debug/FusionTerminalBootstrap")
        guard FileManager.default.isExecutableFile(atPath: helper.path) else { throw Failure.missingHelper }
        var participants: [Participant] = []
        do {
            for _ in 0..<2 {
                let directory = URL(fileURLWithPath: "/private/tmp/fusion-terminal-quit-\(UUID().uuidString)")
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
                let session = try await NativeTerminalSession.launch(helper: helper, directory: directory, identity: .init())
                let participant = Participant(session: session, directory: directory)
                participants.append(participant) // Adopt before any further await or throw.
                try await until { await session.snapshot().state == .running }
                try await session.write(Data("PS1='QUIT> '; stty -echo; printf '\\nQUIT_READY\\n'\n".utf8), identity: session.identity)
                try await read(session, marker: "\r\nQUIT_READY\r\n")
            }
            try await body(participants[0], participants[1])
        } catch {
            for participant in participants {
                participant.holdGate?.release(); participant.rollbackGate?.release()
                try? await participant.session.stop(identity: participant.session.identity)
                try? await until { await participant.session.snapshot().state == .exited }
            }
            throw error
        }
        for participant in participants {
            try await participant.session.stop(identity: participant.session.identity)
            try await until { await participant.session.snapshot().state == .exited }
        }
    }

    private func coordinator(_ first: Participant, _ second: Participant) -> NativeQuitCoordinator {
        let coordinator = NativeQuitCoordinator { _, answer in answer(.dontSave) }
        for (index, participant) in [first, second].enumerated() {
            let id = UUID(uuidString: "00000000-0000-0000-0000-00000000000\(index + 1)")!
            coordinator.register(id: id, owner: participant) { participant.prepare() }
        }
        return coordinator
    }

    func testFailedSecondHoldRestoresBothRealQueuesOnlyAfterAwaitedRollback() async throws {
        try await withPair { first, second in
            second.holdResult = false
            first.rollbackGate = Gate()
            let coordinator = self.coordinator(first, second)
            var replies: [Bool] = []
            XCTAssertEqual(coordinator.requestTermination { replies.append($0) }, .terminateLater)
            try await self.until { first.rollbackGate?.entered == true }
            for participant in [first, second] {
                let snapshot = await participant.session.snapshot()
                XCTAssertEqual(snapshot.state, .running)
                XCTAssertEqual(snapshot.inputHoldAttemptID, participant.attempt)
                XCTAssertEqual(snapshot.pendingInputBytes, participant.queued.count)
                XCTAssertFalse(snapshot.inputFrozen)
                XCTAssertTrue(participant.uiFrozen)
                XCTAssertEqual(participant.drains, 0)
                XCTAssertFalse(FileManager.default.fileExists(atPath: participant.result.path))
            }
            XCTAssertTrue(replies.isEmpty)
            XCTAssertEqual(coordinator.requestTermination { _ in XCTFail("duplicate reply") }, .terminateLater)
            first.rollbackGate?.release()
            try await self.until { replies == [false] }
            for participant in [first, second] {
                try await self.read(participant.session, marker: "QUEUED_QUIT_DONE\r\n")
                XCTAssertEqual(try Data(contentsOf: participant.result), Data("café 🌱\n".utf8))
                XCTAssertFalse(participant.uiFrozen)
                let snapshot = await participant.session.snapshot()
                XCTAssertNil(snapshot.inputHoldAttemptID)
                XCTAssertFalse(snapshot.inputFrozen)
                XCTAssertEqual(snapshot.state, .running)
            }
            XCTAssertEqual(coordinator.state, .idle)
        }
    }

    func testRevisionChangeDuringRealHoldPreservesBothSessionsWithoutStop() async throws {
        try await withPair { first, second in
            second.holdGate = Gate()
            let coordinator = self.coordinator(first, second)
            var replies: [Bool] = []
            _ = coordinator.requestTermination { replies.append($0) }
            try await self.until { second.holdGate?.entered == true }
            first.revision += 1
            second.holdGate?.release()
            try await self.until { replies == [false] }
            for participant in [first, second] {
                XCTAssertEqual(participant.drains, 0)
                try await self.read(participant.session, marker: "QUEUED_QUIT_DONE\r\n")
                XCTAssertEqual(try Data(contentsOf: participant.result), Data("café 🌱\n".utf8))
                let snapshot = await participant.session.snapshot()
                XCTAssertEqual(snapshot.state, .running)
                XCTAssertNil(snapshot.inputHoldAttemptID)
                XCTAssertFalse(snapshot.inputFrozen)
            }
        }
    }

    func testSuccessfulQuitWaitsForBothRealHoldsThenStopsWithoutLateThaw() async throws {
        try await withPair { first, second in
            second.holdGate = Gate()
            first.beforeDrain = {
                for participant in [first, second] {
                    let snapshot = await participant.session.snapshot()
                    XCTAssertEqual(snapshot.inputHoldAttemptID, participant.attempt)
                    XCTAssertEqual(snapshot.state, .running)
                }
            }
            let coordinator = self.coordinator(first, second)
            var replies: [Bool] = []
            _ = coordinator.requestTermination { replies.append($0) }
            try await self.until { second.holdGate?.entered == true }
            XCTAssertEqual(first.drains, 0); XCTAssertEqual(second.drains, 0)
            XCTAssertTrue(replies.isEmpty)
            second.holdGate?.release()
            try await self.until { replies == [true] }
            for participant in [first, second] {
                let snapshot = await participant.session.snapshot()
                XCTAssertEqual(snapshot.state, .exited)
                XCTAssertTrue(snapshot.inputFrozen)
                XCTAssertEqual(snapshot.pendingInputBytes, 0)
                XCTAssertNil(snapshot.inputHoldAttemptID)
                XCTAssertFalse(FileManager.default.fileExists(atPath: participant.result.path))
                XCTAssertEqual(participant.finishes, 0)
                do {
                    try await participant.session.releaseInputHold(identity: participant.session.identity, attemptID: participant.attempt)
                    XCTFail("late release accepted")
                } catch NativeTerminalSession.Failure.inputHoldMismatch { }
            }
            coordinator.applicationWillTerminate()
            XCTAssertEqual(first.finishes, 1); XCTAssertEqual(second.finishes, 1)
            first.beforeDrain = nil // Release the test assertion's participant captures.
        }
    }

    @MainActor private final class Gate {
        var entered = false
        private var continuation: CheckedContinuation<Void, Never>?
        func wait() async { entered = true; await withCheckedContinuation { continuation = $0 } }
        func release() { let pending = continuation; continuation = nil; pending?.resume() }
    }

    // Test composition of the production coordinator and session actor APIs.
    // This is not a production registry, UI or installed terminal claim.
    @MainActor private final class Participant {
        let session: NativeTerminalSession
        let directory: URL
        var attempt = UUID(), revision = 0, uiFrozen = false, drains = 0, finishes = 0
        var holdResult = true
        var holdGate: Gate?, rollbackGate: Gate?
        var beforeDrain: (() async -> Void)?
        var result: URL { directory.appendingPathComponent("queued-result") }
        let queued = Data("printf '%s\\n' 'café 🌱' > queued-result; printf 'QUEUED_QUIT_DONE\\n'\n".utf8)
        init(session: NativeTerminalSession, directory: URL) { self.session = session; self.directory = directory }
        func prepare() -> NativeQuitPreparation {
            let expected = revision, token = UUID()
            attempt = token
            return NativeQuitPreparation(hasUnsavedChanges: true,
                isCurrent: { self.revision == expected },
                freeze: { self.uiFrozen = true; return true },
                cancel: { self.uiFrozen = false },
                drain: {
                    await self.beforeDrain?()
                    self.drains += 1
                    do { try await self.session.commitInputHoldForStop(identity: self.session.identity, attemptID: token) }
                    catch { return false }
                    let deadline = ProcessInfo.processInfo.systemUptime + 8
                    while ProcessInfo.processInfo.systemUptime < deadline {
                        if await self.session.snapshot().state == .exited { return true }
                        try? await Task.sleep(nanoseconds: 5_000_000)
                    }
                    return false
                }, finish: { self.finishes += 1 },
                quiesce: {
                    do { try await self.session.queueAndHoldForQuitTest(self.queued, attempt: token) }
                    catch { return false }
                    await self.holdGate?.wait()
                    return self.holdResult
                }, cancelQuiescence: {
                    await self.rollbackGate?.wait()
                    // Exact consumed/Stop-superseded attempts cannot thaw an owner.
                    try? await self.session.releaseInputHold(identity: self.session.identity, attemptID: token)
                })
        }
    }
}
