import CryptoKit
import Darwin
import Foundation
import XCTest
@testable import FusionMac

/// Real private pipes only. No vendor process, account state or model traffic.
final class NativeClaudeWorkspaceWriteTests: XCTestCase {
    func testLargeFrameTransfersExactlyWhileStdoutDrainsIndependently() async throws {
        let bytes = Self.largeFrame
        let script = """
        import hashlib, sys, time
        sys.stdout.buffer.write(b'x' * 524288)
        sys.stdout.buffer.flush()
        time.sleep(1.2)
        data = sys.stdin.buffer.read(4194304)
        sys.stdout.buffer.write(hashlib.sha256(data).hexdigest().encode() + b'\\n')
        sys.stdout.buffer.flush()
        sys.exit(0 if len(data) == 4194304 else 9)
        """
        try await withChild(script) { child in
            let deadline = ContinuousClock.now.advanced(by: .seconds(10))
            let began = ContinuousClock.now
            // The child fills stdout before consuming stdin. Writing from this
            // reader task would deadlock until the write deadline expired.
            let writer = Task {
                await Self.writeResult(child, bytes: bytes, deadline: deadline)
            }
            let output = try await Self.readToExit(child, deadline: deadline, maximumBytes: 524288 + 65)
            try await writer.value.get()
            XCTAssertGreaterThanOrEqual(began.duration(to: .now), .seconds(1))
            let digest = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
            var expected = Data(repeating: 120, count: 524288)
            expected.append(Data((digest + "\n").utf8))
            XCTAssertEqual(output, expected)
            XCTAssertEqual(child.exitCode, 0)
        }
    }

    func testProgressCancellationInterruptsSaturatedPipeWithoutProcessStop() async throws {
        let cancellation = CancellationProbe()
        try await withChild(Self.readPrefixThenWait) { child in
            let writer = Task {
                await Self.writeResult(child, bytes: Self.largeFrame,
                    deadline: .now.advanced(by: .seconds(10)), checkProgress: { try cancellation.check() })
            }
            try await Self.waitForPrefix(child)
            let cancelledAt = ContinuousClock.now
            cancellation.cancel()
            let result = await writer.value
            Self.assertFailure(result, equals: ProbeError.cancelled)
            XCTAssertLessThan(cancelledAt.duration(to: .now), .seconds(2))
            // This proves the synchronous progress check interrupts an active
            // write; withChild still owns and drains the exact process afterward.
            XCTAssertFalse(child.isStopping)
        }
    }

    func testClosedInputReportsWriteFailureWithoutSIGPIPE() async throws {
        try await withChild("import os, time\nos.close(0)\nos.write(1, b'prefix\\n')\ntime.sleep(30)") { child in
            try await Self.waitForPrefix(child)
            let result = await Self.writeResult(child, bytes: Self.largeFrame,
                deadline: .now.advanced(by: .seconds(3)))
            Self.assertFailure(result, equals: NativeClaudeAccountError.writeFailed)
            XCTAssertFalse(child.isStopping)
        }
    }

    func testFixedDeadlineIsNotRefilledBySuccessfulPartialWrites() async throws {
        let script = """
        import os, time
        os.write(1, b'prefix\\n')
        while True:
            if not os.read(0, 4096):
                break
            time.sleep(0.02)
        """
        try await withChild(script) { child in
            try await Self.waitForPrefix(child)
            let began = ContinuousClock.now
            let result = await Self.writeResult(child, bytes: Self.largeFrame,
                deadline: began.advanced(by: .milliseconds(400)))
            Self.assertFailure(result, equals: NativeClaudeAccountError.writeFailed)
            XCTAssertGreaterThanOrEqual(began.duration(to: .now), .milliseconds(350))
            XCTAssertLessThan(began.duration(to: .now), .seconds(2))
        }
    }

    func testDeadlineAppliesWhileAnotherWriterOwnsTheLock() async throws {
        let cancellation = CancellationProbe()
        try await withChild(Self.readPrefixThenWait) { child in
            let owner = Task {
                await Self.writeResult(child, bytes: Self.largeFrame,
                    deadline: .now.advanced(by: .seconds(10)), checkProgress: { try cancellation.check() })
            }
            try await Self.waitForPrefix(child)
            // The owner is saturated with an incomplete large frame. The new
            // caller must not wait for its lock before starting this deadline.
            let began = ContinuousClock.now
            let waiting = await Self.writeResult(child, bytes: Data("later\n".utf8),
                deadline: began.advanced(by: .milliseconds(150)))
            Self.assertFailure(waiting, equals: NativeClaudeAccountError.writeFailed)
            XCTAssertLessThan(began.duration(to: .now), .seconds(2))
            cancellation.cancel()
            let ownerResult = await owner.value
            Self.assertFailure(ownerResult, equals: ProbeError.cancelled)
        }
    }

    func testLegacyWrapperStillTimesOutWithoutWorkspaceProgressCheck() async throws {
        try await withChild(Self.readPrefixThenWait) { child in
            let began = ContinuousClock.now
            let result: Result<Void, Error> = await withCheckedContinuation { continuation in
                DispatchQueue(label: "FusionClaudeLegacyWriteFixture").async {
                    continuation.resume(returning: Result { try child.write(Self.largeFrame) })
                }
            }
            Self.assertFailure(result, equals: NativeClaudeAccountError.writeFailed)
            XCTAssertGreaterThanOrEqual(began.duration(to: .now), .milliseconds(900))
            XCTAssertLessThan(began.duration(to: .now), .seconds(3))
        }
    }

    func testMemoryPublicationDoesNotWaitForGenerationWhenTheChildStopsReading() async throws {
        try await withChild(Self.readPrefixThenWait) { child in
            let publication = try NativeComposerMemoryPublication()
            // A single 128 KB note fits an expanded Darwin pipe on this Mac.
            // Six admitted notes fill it while this child reads only the first 4 KB.
            let notes = (0..<6).map { index in
                NativeRuntimeComposerAttachment(name: "fixture-\(index).md", mediaType: "text/markdown",
                    bytes: Data(repeating: 65, count: NativeComposerAttachment.Limits.maxTextBytes))
            }
            let request = try NativeRuntimeGenerateRequest(prompt: "Use the synthetic notes.",
                provider: .init(kind: .claude, providerId: "claude", modelId: "default", baseUrl: ""),
                attachments: notes, attachmentPublication: publication, subscriptionConnectionID: UUID().uuidString)
            let input = try NativeClaudeTextProtocol.composeInput(request)
            let fence = try NativeWorkspacePublicationFence(grantID: UUID().uuidString.lowercased())
            let transport = try NativeClaudeWorkspaceTransport(process: child,
                admission: .init(fence: fence, deadline: .now.advanced(by: .seconds(10))))
            try transport.startReading()
            let writer = Task { () -> Result<Void, Error> in
                do {
                    try await transport.sendInput(input, memoryPublication: publication)
                    return .success(())
                } catch { return .failure(error) }
            }
            do {
                let prefix = try await transport.nextFrame()
                XCTAssertEqual(prefix, Data("prefix".utf8))
                let began = ContinuousClock.now
                await MainActor.run { publication.revoke() }
                let result = await writer.value
                XCTAssertLessThan(began.duration(to: .now), .seconds(4))
                XCTAssertFalse(publication.isCurrent)
                Self.assertFailure(result, equals: NativeClaudeAccountError.writeFailed)
            } catch {
                _ = await transport.cancelAndDrain()
                _ = await writer.value
                throw error
            }
            let drained = await transport.cancelAndDrain()
            XCTAssertTrue(drained)
        }
    }

    private static let readPrefixThenWait = """
    import os, sys, time
    data = sys.stdin.buffer.read(4096)
    os.write(1, b'prefix\\n' if len(data) == 4096 else b'bad\\n')
    time.sleep(30)
    """

    private static var largeFrame: Data {
        let block = Data((0...255).map { UInt8($0) })
        var bytes = Data(capacity: 4_194_304)
        for _ in 0..<16384 { bytes.append(block) }
        return bytes
    }

    private static func writeResult(_ child: NativeClaudeAccountProcess, bytes: Data,
                                    deadline: ContinuousClock.Instant,
                                    checkProgress: @escaping @Sendable () throws -> Void = {}) async -> Result<Void, Error> {
        await withCheckedContinuation { continuation in
            DispatchQueue(label: "FusionClaudeWorkspaceWriteFixture").async {
                continuation.resume(returning: Result {
                    try child.write(bytes, deadline: deadline, checkProgress: checkProgress)
                })
            }
        }
    }

    private static func waitForPrefix(_ child: NativeClaudeAccountProcess) async throws {
        var output = Data()
        let deadline = ContinuousClock.now.advanced(by: .seconds(3))
        while !output.contains(10) {
            guard ContinuousClock.now < deadline, !child.hasExited else { throw ProbeError.missingPrefix }
            if let bytes = try child.readAvailable() { output.append(bytes) }
            guard output.count <= 64 else { throw ProbeError.unexpectedOutput }
            try await Task.sleep(for: .milliseconds(2))
        }
        guard output == Data("prefix\n".utf8) else { throw ProbeError.unexpectedOutput }
    }

    private static func readToExit(_ child: NativeClaudeAccountProcess, deadline: ContinuousClock.Instant,
                                   maximumBytes: Int) async throws -> Data {
        var output = Data()
        while true {
            guard ContinuousClock.now < deadline else { throw ProbeError.timedOut }
            _ = child.exitCode // Refresh even while a helper retains stdout.
            if let bytes = try child.readAvailable() {
                output.append(bytes)
                guard output.count <= maximumBytes else { throw ProbeError.unexpectedOutput }
            } else if child.hasExited { return output }
            try await Task.sleep(for: .milliseconds(1))
        }
    }

    private func withChild(_ script: String,
                           body: (NativeClaudeAccountProcess) async throws -> Void) async throws {
        let root = URL(fileURLWithPath: "/private/tmp/ClaudeWorkspaceWriteTests-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false,
            attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: root) }
        let child = try NativeClaudeAccountProcess(executable: URL(fileURLWithPath: "/usr/bin/python3"),
            arguments: ["-c", script], directory: root,
            environment: ["HOME": root.path, "TMPDIR": root.path, "PATH": "/usr/bin:/bin", "LANG": "en_US.UTF-8"])
        do {
            try await body(child)
            let drained = await child.drain()
            XCTAssertTrue(drained)
        } catch {
            let drained = await child.drain()
            XCTAssertTrue(drained)
            throw error
        }
    }

    private static func assertFailure<E: Error & Equatable>(_ result: Result<Void, Error>, equals expected: E,
                                                           file: StaticString = #filePath, line: UInt = #line) {
        switch result {
        case .success: XCTFail("The write unexpectedly completed", file: file, line: line)
        case .failure(let error): XCTAssertEqual(error as? E, expected, file: file, line: line)
        }
    }

    private enum ProbeError: Error, Equatable { case cancelled, missingPrefix, unexpectedOutput, timedOut }
    private final class CancellationProbe: @unchecked Sendable {
        private let lock = NSLock()
        private var cancelled = false
        func cancel() { lock.withLock { cancelled = true } }
        func check() throws { if lock.withLock({ cancelled }) { throw ProbeError.cancelled } }
    }
}
