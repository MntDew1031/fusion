import Darwin
import Foundation
import XCTest
@testable import FusionMac

final class NativeClaudeWorkspaceTransportTests: XCTestCase {
    func testInputWriteEvidenceUsesExistingAdmittedWriterAndExcludesControl() async throws {
        for cancelBeforeInput in [false, true] {
            let request = try NativeRuntimeGenerateRequest(prompt: "fixture",
                provider: .init(kind: .claude, providerId: "claude", modelId: "default", baseUrl: ""),
                subscriptionConnectionID: UUID().uuidString, reasoningEffort: "low")
            let evidence = try XCTUnwrap(NativeSubscriptionDispatchRecord.capture(request))
            try await withTransport("import sys\nfor line in sys.stdin:\n sys.stdout.write(line); sys.stdout.flush()",
                dispatchEvidence: evidence) { transport, _, _ in
                try transport.startReading()
                try await transport.sendControl(Data("{}\n".utf8))
                _ = try await transport.nextFrame()
                XCTAssertEqual(evidence.snapshot.inputWrite, .notAttempted)
                if cancelBeforeInput {
                    transport.cancelAdmission()
                    _ = await self.failure { try await transport.sendInput(Data("{}\n".utf8)) }
                    XCTAssertEqual(evidence.snapshot.inputWrite, .notAttempted)
                } else {
                    try await transport.sendInput(Data("{}\n".utf8))
                    _ = try await transport.nextFrame()
                    XCTAssertEqual(evidence.snapshot.inputWrite, .completedLocally)
                }
            }
        }
    }
    func testNativeApprovalOutlivesOriginalGenerationDeadlineAndThenPublishes() async throws {
        let budget = try NativeSubscriptionRunBudget(remaining: .seconds(1))
        defer { budget.cancel() }
        let script = """
        import os, sys
        os.write(1, b'{"ready":true}\\n')
        incoming = sys.stdin.buffer.readline()
        os.write(1, incoming)
        """
        try await withTransport(script, budget: budget) { transport, _, admission in
            try transport.startReading()
            let ready = try await transport.nextFrame()
            XCTAssertEqual(ready, Data(#"{"ready":true}"#.utf8))
            let token = UUID()
            try budget.beginCall(callID: "native-review", token: token, toolName: "createFile")
            try budget.beginApproval(callID: "native-review", token: token)
            let remaining = try budget.remainingGeneration()
            try await Task.sleep(for: .milliseconds(1100))
            XCTAssertEqual(try budget.remainingGeneration(), remaining)
            try admission.check()
            try budget.endApproval(callID: "native-review", token: token)
            try budget.endCall(callID: "native-review", token: token)
            let prepared = try reply(admission: admission)
            try await transport.publish(prepared.reply, admission: prepared.ticket)
            let echoed = try await transport.nextFrame()
            XCTAssertEqual(echoed, Data(prepared.reply.bytes.dropLast()))
            XCTAssertTrue(prepared.ticket.wasUsed)
            _ = try await transport.finishNaturally()
            try budget.finish()
            XCTAssertTrue(admission.fence.authorize(grantID: admission.fence.grantID))
        }
    }

    func testApprovalDoesNotRefillGenerationAndExpiryWakesReader() async throws {
        let budget = try NativeSubscriptionRunBudget(remaining: .seconds(1))
        defer { budget.cancel() }
        try await withTransport("import os, time; os.write(1, b'{}\\n'); time.sleep(30)", budget: budget) { transport, _, admission in
            try transport.startReading()
            _ = try await transport.nextFrame()
            let token = UUID()
            try budget.beginCall(callID: "review", token: token, toolName: "createFile")
            try budget.beginApproval(callID: "review", token: token)
            let remaining = try budget.remainingGeneration()
            try await Task.sleep(for: .milliseconds(1100))
            try budget.endApproval(callID: "review", token: token)
            try budget.endCall(callID: "review", token: token)
            XCTAssertLessThanOrEqual(try budget.remainingGeneration(), remaining)
            let resumedAt = ContinuousClock.now
            let error = await failure { try await transport.nextFrame() }
            XCTAssertEqual(error as? NativeSubscriptionToolError, .limit)
            XCTAssertLessThan(resumedAt.duration(to: .now), .seconds(2))
            XCTAssertFalse(admission.fence.authorize(grantID: admission.fence.grantID))
        }
    }

    func testCancellationDuringApprovalClosesPublicationAndDrains() async throws {
        let budget = try NativeSubscriptionRunBudget(remaining: .seconds(10))
        defer { budget.cancel() }
        try await withTransport("import os, time; os.write(1, b'{}\\n'); time.sleep(30)", budget: budget) { transport, process, admission in
            try transport.startReading()
            _ = try await transport.nextFrame()
            let token = UUID()
            try budget.beginCall(callID: "review", token: token, toolName: "createFile")
            try budget.beginApproval(callID: "review", token: token)
            let prepared = try reply(admission: admission)
            transport.cancelAdmission()
            XCTAssertThrowsError(try budget.endApproval(callID: "review", token: token))
            _ = await failure { try await transport.publish(prepared.reply, admission: prepared.ticket) }
            XCTAssertFalse(prepared.ticket.wasUsed)
            let drained = await transport.cancelAndDrain()
            XCTAssertTrue(drained)
            XCTAssertTrue(process.hasExited)
            XCTAssertFalse(admission.fence.authorize(grantID: admission.fence.grantID))
        }
    }

    func testDuplexPipesDrainStdoutWhileLargeInputWaitsForDelayedReader() async throws {
        let script = """
        import json, os, sys, time
        frame = json.dumps({"type":"fixture","value":"x" * 16384}, separators=(",", ":")).encode() + b"\\n"
        for _ in range(16):
            os.write(1, frame)
        time.sleep(1.1)
        incoming = sys.stdin.buffer.readline()
        result = json.dumps({"type":"received","bytes":len(incoming)}, separators=(",", ":")).encode() + b"\\n"
        os.write(1, result)
        """
        let input = largeInput()
        let limits = NativeClaudeWorkspaceTransport.Limits(frameBytes: 600_000, stdoutBytes: 1_000_000,
            stdinBytes: 700_000, mailboxBytes: 600_000, mailboxFrames: 32,
            controlBytes: 1_024, controlFrames: 2, nonToolInputBytes: 600_000)

        try await withTransport(script, limits: limits) { transport, _, _ in
            try transport.startReading()
            let began = ContinuousClock.now
            let sending = Task { try await transport.sendInput(input) }
            var stdoutBytes = 0
            for _ in 0..<16 {
                let next = try await transport.nextFrame()
                let frame = try XCTUnwrap(next)
                try NativeSubscriptionStrictJSON.validate(frame)
                stdoutBytes += frame.count + 1
            }
            try await sending.value
            XCTAssertGreaterThanOrEqual(began.duration(to: .now), .seconds(1))

            let next = try await transport.nextFrame()
            let receipt = try XCTUnwrap(next)
            stdoutBytes += receipt.count + 1
            let object = try XCTUnwrap(JSONSerialization.jsonObject(with: receipt) as? [String: Any])
            XCTAssertEqual(object["type"] as? String, "received")
            XCTAssertEqual(object["bytes"] as? Int, input.count)

            let metrics = try await transport.finishNaturally()
            XCTAssertEqual(metrics, .init(stdoutBytes: stdoutBytes, stdinBytes: input.count, frames: 17))
        }
    }

    func testExactMaximumFrameExcludesLFAndReportsRealEOF() async throws {
        let script = #"import os; os.write(1, b'{\"v\":\"' + b'x' * 119 + b'\"}\n')"#
        let limits = NativeClaudeWorkspaceTransport.Limits(frameBytes: 128, stdoutBytes: 256,
            stdinBytes: 256, mailboxBytes: 256, mailboxFrames: 2,
            controlBytes: 128, controlFrames: 1, nonToolInputBytes: 128)
        try await withTransport(script, limits: limits) { transport, _, _ in
            try transport.startReading()
            let next = try await transport.nextFrame()
            let frame = try XCTUnwrap(next)
            XCTAssertEqual(frame.count, 127)
            let eof = try await transport.nextFrame()
            XCTAssertNil(eof)
            let metrics = try await transport.finishNaturally()
            XCTAssertEqual(metrics, .init(stdoutBytes: 128, stdinBytes: 0, frames: 1))
        }
    }

    func testOversizedFrameAndUnterminatedEOFTailFailClosed() async throws {
        let limits = NativeClaudeWorkspaceTransport.Limits(frameBytes: 128, stdoutBytes: 512,
            stdinBytes: 256, mailboxBytes: 256, mailboxFrames: 2,
            controlBytes: 128, controlFrames: 1, nonToolInputBytes: 128)
        for script in [
            #"import os; os.write(1, b'{\"v\":\"' + b'x' * 120 + b'\"}\n')"#,
            #"import os; os.write(1, b'{\"unterminated\":true}')"#
        ] {
            try await withTransport(script, limits: limits) { transport, _, _ in
                try transport.startReading()
                let error = await failure { try await transport.nextFrame() }
                XCTAssertEqual(error as? NativeSubscriptionToolError, .transfer)
            }
        }
    }

    func testMailboxOverflowFailsInsteadOfAccumulatingUnconsumedFrames() async throws {
        let limits = NativeClaudeWorkspaceTransport.Limits(frameBytes: 128, stdoutBytes: 512,
            stdinBytes: 256, mailboxBytes: 128, mailboxFrames: 1,
            controlBytes: 128, controlFrames: 1, nonToolInputBytes: 128)
        try await withTransport(#"import os; os.write(1, b'{}\n{}\n')"#, limits: limits) { transport, child, _ in
            try transport.startReading()
            let deadline = ContinuousClock.now.advanced(by: .seconds(3))
            // Wait for observable rejection, not a guessed Python startup delay.
            // Reading early would legitimately free the one-frame mailbox slot.
            while !child.isStopping, ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(2))
            }
            XCTAssertTrue(child.isStopping)
            let error = await failure { try await transport.nextFrame() }
            XCTAssertEqual(error as? NativeSubscriptionToolError, .transfer)
        }
    }

    func testFrameMailboxOverflowStillRejectsWhileInputWriteIsInFlight() async throws {
        let script = """
        import os, time
        if not os.read(0, 1):
            raise RuntimeError("Input did not start")
        os.write(1, b'{}\\n' * 140)
        time.sleep(30)
        """
        let budget = try NativeSubscriptionRunBudget(remaining: .seconds(2))
        defer { budget.cancel() }
        try await withTransport(script, budget: budget) { transport, _, _ in
            try transport.startReading()
            // The producer reads one byte only, so this write cannot complete.
            _ = await failure { try await transport.sendInput(largeInput()) }
            XCTAssertEqual(transport.recordedFailure as? NativeSubscriptionToolError, .transfer)
        }
    }

    func testPostInputBurstDrainsPastTheFrameMailboxInOrder() async throws {
        let script = """
        import os, sys
        sys.stdin.buffer.readline()
        burst = "".join('{"index":%d}\\n' % index for index in range(140))
        os.write(1, burst.encode())
        """
        try await withTransport(script) { transport, child, _ in
            try transport.startReading()
            try await transport.sendInput(Data("{}\n".utf8))
            let deadline = ContinuousClock.now.advanced(by: .seconds(3))
            while child.exitCode == nil, ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(2))
            }
            XCTAssertNotNil(child.exitCode, "The producer must finish writing before consumption")
            // Allow the already-written burst to reach the mailbox before consuming it.
            try await Task.sleep(for: .milliseconds(100))
            for index in 0..<140 {
                let frame = try await transport.nextFrame()
                XCTAssertEqual(frame, Data("{\"index\":\(index)}".utf8))
            }
            let eof = try await transport.nextFrame()
            XCTAssertNil(eof)
            let metrics = try await transport.finishNaturally()
            XCTAssertEqual(metrics.frames, 140)
        }
    }

    func testCancellationDrainsAReaderBackpressuredByThePostInputFrameMailbox() async throws {
        let limits = NativeClaudeWorkspaceTransport.Limits(mailboxFrames: 1)
        let script = """
        import os, sys, time
        sys.stdin.buffer.readline()
        os.write(1, b'{"n":1}\\n{"n":2}\\n{"n":3}\\n')
        time.sleep(30)
        """
        try await withTransport(script, limits: limits) { transport, child, admission in
            try transport.startReading()
            let firstFrame = Task { try await transport.nextFrame() }
            try await transport.sendInput(Data("{}\n".utf8))
            let first = try await firstFrame.value
            XCTAssertEqual(first, Data(#"{"n":1}"#.utf8))
            // One frame can be queued and the final frame must wait for capacity.
            try await Task.sleep(for: .milliseconds(100))
            XCTAssertFalse(child.isStopping)
            XCTAssertNil(transport.recordedFailure)
            transport.cancelAdmission()
            let error = await failure { try await transport.nextFrame() }
            XCTAssertEqual(error as? NativeClaudeAccountError, .cancelled)
            let drained = await transport.cancelAndDrain()
            XCTAssertTrue(drained)
            XCTAssertTrue(child.hasExited)
            XCTAssertFalse(admission.fence.authorize(grantID: admission.fence.grantID))
        }
    }

    func testCancellationWakesWaitingReader() async throws {
        try await withTransport("import time; time.sleep(30)") { transport, _, _ in
            try transport.startReading()
            let waiting = Task { try await transport.nextFrame() }
            try await Task.sleep(for: .milliseconds(50))
            transport.cancelAdmission()
            switch await waiting.result {
            case .success: XCTFail("Cancellation returned a frame")
            case .failure(let error): XCTAssertEqual(error as? NativeClaudeAccountError, .cancelled)
            }
        }
    }

    func testCancellationRejectsSaturatedInputAndQueuedToolWithoutConsumingTicket() async throws {
        let limits = NativeClaudeWorkspaceTransport.Limits(frameBytes: 600_000, stdoutBytes: 1_024,
            stdinBytes: 700_000, mailboxBytes: 1_024, mailboxFrames: 2,
            controlBytes: 1_024, controlFrames: 1, nonToolInputBytes: 600_000)
        let input = largeInput()

        try await withTransport("import time; time.sleep(30)", limits: limits) { transport, _, admission in
            try transport.startReading()
            let inputWrite = Task { try await transport.sendInput(input) }
            try await Task.sleep(for: .milliseconds(75))
            let prepared = try reply(admission: admission)
            let toolWrite = Task { try await transport.publish(prepared.reply, admission: prepared.ticket) }
            try await Task.sleep(for: .milliseconds(50))
            transport.cancelAdmission()

            if case .success = await inputWrite.result { XCTFail("Saturated input survived cancellation") }
            if case .success = await toolWrite.result { XCTFail("Queued tool reply survived cancellation") }
            XCTAssertFalse(prepared.ticket.wasUsed)
        }
    }

    func testNaturalFinishRetainsGroupUntilDelayedStdoutAndRealEOF() async throws {
        let script = """
        import os, time
        child = os.fork()
        if child == 0:
            time.sleep(.15)
            os.write(1, b'{"type":"late"}\\n')
            os._exit(0)
        os.waitpid(child, 0)
        """
        try await withTransport(script) { transport, _, _ in
            try transport.startReading()
            let began = ContinuousClock.now
            let late = try await transport.nextFrame()
            XCTAssertEqual(late, Data(#"{"type":"late"}"#.utf8))
            XCTAssertGreaterThanOrEqual(began.duration(to: .now), .milliseconds(100))
            let eof = try await transport.nextFrame()
            XCTAssertNil(eof)
            let metrics = try await transport.finishNaturally()
            XCTAssertEqual(metrics, .init(stdoutBytes: 16, stdinBytes: 0, frames: 1))
        }
    }

    func testDestructorDrainAfterNaturalFinishPreservesPublicationFence() async throws {
        try await withTransport("pass") { transport, process, admission in
            try transport.startReading()
            let eof = try await transport.nextFrame()
            XCTAssertNil(eof)
            _ = try await transport.finishNaturally()
            XCTAssertEqual(process.exitCode, 0)
            XCTAssertTrue(admission.fence.authorize(grantID: admission.fence.grantID))

            let drained = await transport.cancelAndDrain()
            XCTAssertTrue(drained)
            XCTAssertTrue(admission.fence.authorize(grantID: admission.fence.grantID))
        }
    }

    func testNonzeroExitIsRejectedAfterValidTerminalFrame() async throws {
        try await withTransport(#"import os,sys; os.write(1,b'{\"type\":\"terminal\"}\n'); sys.exit(7)"#) { transport, process, _ in
            try transport.startReading()
            let terminal = try await transport.nextFrame()
            XCTAssertEqual(terminal, Data(#"{"type":"terminal"}"#.utf8))
            let eof = try await transport.nextFrame()
            XCTAssertNil(eof)
            let error = await failure { try await transport.finishNaturally() }
            XCTAssertEqual(error as? NativeClaudeAccountError, .childExited)
            XCTAssertEqual(process.exitCode, 7)
        }
    }

    func testConcurrentCancellationJoinsOneDrainAttempt() async throws {
        try await withTransport("import time; time.sleep(30)") { transport, process, _ in
            try transport.startReading()
            let results = await withTaskGroup(of: Bool.self, returning: [Bool].self) { group in
                for _ in 0..<8 { group.addTask { await transport.cancelAndDrain() } }
                var values = [Bool]()
                for await value in group { values.append(value) }
                return values
            }
            XCTAssertEqual(results.count, 8)
            XCTAssertTrue(results.allSatisfy { $0 })
            XCTAssertTrue(process.hasExited)
        }
    }

    func testFailedCoalescedDrainRetainsProcessForSuccessfulRetry() async throws {
        let gate = ExitObservationGate()
        try await withTransport("import time; time.sleep(30)", waitForExit: { pid, info in
            gate.observe(pid: pid, info: info)
        }) { transport, process, _ in
            try transport.startReading()
            let release = Task {
                try await Task.sleep(for: .milliseconds(2_300))
                gate.release()
            }
            async let first = transport.cancelAndDrain()
            async let joined = transport.cancelAndDrain()
            let initialResults = await (first, joined)
            XCTAssertFalse(initialResults.0)
            XCTAssertFalse(initialResults.1)
            _ = try await release.value

            let retried = await transport.cancelAndDrain()
            XCTAssertTrue(retried)
            XCTAssertTrue(process.hasExited)
        }
    }

    private func withTransport(
        _ script: String,
        limits: NativeClaudeWorkspaceTransport.Limits = .production,
        budget: NativeSubscriptionRunBudget? = nil,
        dispatchEvidence: NativeSubscriptionDispatchRecord? = nil,
        waitForExit: @escaping @Sendable (pid_t, UnsafeMutablePointer<siginfo_t>) -> Int32 = {
            waitid(P_PID, id_t($0), $1, WEXITED | WNOHANG | WNOWAIT)
        },
        body: (NativeClaudeWorkspaceTransport, NativeClaudeAccountProcess,
               NativeSubscriptionCancellationAdmission) async throws -> Void
    ) async throws {
        let directory = URL(fileURLWithPath: "/private/tmp/FusionClaudeWorkspaceTransport-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false,
            attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: directory) }
        let process = try NativeClaudeAccountProcess(executable: URL(fileURLWithPath: "/usr/bin/python3"),
            arguments: ["-c", script], directory: directory,
            environment: ["HOME": directory.path, "TMPDIR": directory.path,
                          "PATH": "/usr/bin:/bin", "LANG": "en_US.UTF-8"],
            waitForExit: waitForExit)
        let configuration = try NativeWorkspaceConfiguration(
            grantID: UUID().uuidString.lowercased(), tools: ["readFile"])
        let fence = NativeWorkspacePublicationFence(configuration: configuration)
        let admission = budget.map { NativeSubscriptionCancellationAdmission(fence: fence, budget: $0) }
            ?? NativeSubscriptionCancellationAdmission(fence: fence, deadline: .now.advanced(by: .seconds(10)))
        let transport = try NativeClaudeWorkspaceTransport(process: process, admission: admission, limits: limits, dispatchEvidence: dispatchEvidence)
        do {
            try await body(transport, process, admission)
            let drained = await transport.cancelAndDrain()
            XCTAssertTrue(drained)
        } catch {
            let drained = await transport.cancelAndDrain()
            XCTAssertTrue(drained)
            throw error
        }
    }

    private func failure<T>(_ operation: () async throws -> T) async -> Error? {
        do {
            _ = try await operation()
            XCTFail("Operation unexpectedly succeeded")
            return nil
        } catch { return error }
    }

    private func largeInput() -> Data {
        var bytes = Data(#"{"input":""#.utf8)
        bytes.append(Data(repeating: 120, count: 524_000))
        bytes.append(Data(#""}"#.utf8)); bytes.append(10)
        return bytes
    }

    private func reply(admission: NativeSubscriptionCancellationAdmission) throws
        -> (reply: NativeSubscriptionPreparedReply, ticket: NativeSubscriptionPublicationAdmission) {
        let configuration = try NativeWorkspaceConfiguration(
            grantID: admission.fence.grantID, tools: ["readFile"])
        let call = NativeWorkspaceToolCall(callID: UUID().uuidString.lowercased(),
            grantID: configuration.grantId, toolName: "readFile", arguments: .init(path: "fixture.txt"))
        let result = NativeWorkspaceToolResult(success: false, output: "Fixture unavailable",
            publicationFence: admission.fence)
        let projection = try NativeSubscriptionToolProjection.make(call: call, result: result,
            configuration: configuration, expectedPublicationFence: admission.fence,
            strategy: .nativeReceiptText)
        let identity = NativeSubscriptionVendorCallIdentity(scope: .claude(session: UUID()), rpc: .integer(1),
            call: try .init("call"), message: try .init("message"), outerControl: try .init("outer"))
        return (try .encode(identity: identity, projection: projection),
                .init(cancellation: admission))
    }
}

private final class ExitObservationGate: @unchecked Sendable {
    private let lock = NSLock()
    private var released = false

    func release() { lock.withLock { released = true } }

    func observe(pid: pid_t, info: UnsafeMutablePointer<siginfo_t>) -> Int32 {
        guard lock.withLock({ released }) else { info.pointee.si_pid = 0; return 0 }
        return waitid(P_PID, id_t(pid), info, WEXITED | WNOHANG | WNOWAIT)
    }
}
