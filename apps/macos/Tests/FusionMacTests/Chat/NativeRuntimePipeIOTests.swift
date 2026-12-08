import Darwin
import Foundation
import XCTest
@testable import FusionMac

final class NativeRuntimePipeIOTests: XCTestCase {
    func testCompleteFramesPreserveBytesAndOrderAcrossShortWrites() async throws {
        let fixture = try PipeIOFixture(writeChunkLimit: 137)
        defer { fixture.close() }
        let first = Data((0..<131_077).map { UInt8(truncatingIfNeeded: $0) })
        let second = Data(repeating: 0xA5, count: 96_001)
        let expected = first + second

        let reader = Task.detached { try readExactly(expected.count, from: fixture.outputReader) }
        try fixture.io.write(Data(), isCancelled: { false })
        try fixture.io.write(first, isCancelled: { false })
        try fixture.io.write(second, isCancelled: { false })
        fixture.io.closeWrite()

        let received = try await reader.value
        XCTAssertEqual(received, expected)
    }

    func testBlockedWriterTimesOutWithinFixedBound() throws {
        let fixture = try PipeIOFixture()
        defer { fixture.close() }
        let started = ContinuousClock.now

        XCTAssertThrowsError(
            try fixture.io.write(Data(repeating: 0x42, count: 2 * 1024 * 1024), isCancelled: { false })
        ) {
            XCTAssertEqual($0 as? NativeRuntimeError, .timedOut)
        }
        let elapsed = started.duration(to: .now)
        XCTAssertGreaterThanOrEqual(elapsed, .milliseconds(650))
        XCTAssertLessThan(elapsed, .seconds(2))
    }

    func testExplicitWriteTimeoutBoundsBlockedWriter() throws {
        let fixture = try PipeIOFixture(writeTimeout: .milliseconds(30))
        defer { fixture.close() }
        let started = ContinuousClock.now

        XCTAssertThrowsError(
            try fixture.io.write(Data(repeating: 0x42, count: 2 * 1024 * 1024), isCancelled: { false })
        ) {
            XCTAssertEqual($0 as? NativeRuntimeError, .timedOut)
        }
        let elapsed = started.duration(to: .now)
        XCTAssertGreaterThanOrEqual(elapsed, .milliseconds(20))
        XCTAssertLessThan(elapsed, .milliseconds(500))
    }

    func testInvalidWriteTimeoutConfigurationIsRejected() {
        for timeout in [Duration.zero, .milliseconds(-1), .milliseconds(5_001)] {
            XCTAssertThrowsError(try PipeIOFixture(writeTimeout: timeout)) {
                XCTAssertEqual($0 as? NativeRuntimeError, .launchFailed)
            }
        }
    }

    func testBlockedWriterObservesCancellationAfterPartialProgress() throws {
        let fixture = try PipeIOFixture(writeChunkLimit: 1024)
        defer { fixture.close() }
        let cancellation = PipeIOCancellation()
        let started = ContinuousClock.now

        XCTAssertThrowsError(
            try fixture.io.write(
                Data(repeating: 0x43, count: 2 * 1024 * 1024),
                isCancelled: {
                    if cancellation.observe() >= 12 { cancellation.cancel() }
                    return cancellation.isCancelled
                }
            )
        ) {
            XCTAssertEqual($0 as? NativeRuntimeError, .cancelled)
        }
        XCTAssertLessThan(started.duration(to: .now), .seconds(1))

        let accepted = drainAvailable(from: fixture.outputReader)
        XCTAssertFalse(accepted.isEmpty)
        XCTAssertLessThan(accepted.count, 2 * 1024 * 1024)
        XCTAssertEqual(accepted, Data(repeating: 0x43, count: accepted.count))
    }

    func testConcurrentWriterAdmissionAndCloseRemainSerialized() async throws {
        let fixture = try PipeIOFixture(writeChunkLimit: 1024)
        defer { fixture.close() }
        let ownerCancellation = PipeIOCancellation()
        let owner = Task.detached { () -> Result<Void, Error> in
            Result {
                try fixture.io.write(
                    Data(repeating: 0x51, count: 2 * 1024 * 1024),
                    isCancelled: {
                        _ = ownerCancellation.observe()
                        return ownerCancellation.isCancelled
                    }
                )
            }
        }
        // The third observation follows the first write attempt, so this is
        // concrete evidence that the owner holds the writer lock.
        try await waitUntil { ownerCancellation.observationCount >= 3 }

        let waitingProbe = PipeIOOperationProbe()
        let waitingWriter = Task.detached { () -> Result<Void, Error> in
            waitingProbe.markStarted()
            let result = Result {
                try fixture.io.write(Data([0x52]), isCancelled: { false })
            }
            waitingProbe.markCompleted()
            return result
        }
        let closeProbe = PipeIOOperationProbe()
        let closer = Task.detached {
            closeProbe.markStarted()
            fixture.io.closeWrite()
            closeProbe.markCompleted()
        }
        try await waitUntil { waitingProbe.started && closeProbe.started }
        XCTAssertFalse(waitingProbe.completed)
        XCTAssertFalse(closeProbe.completed)

        ownerCancellation.cancel()
        let ownerResult = await owner.value
        assertFailure(ownerResult, equals: .cancelled)
        let waitingResult = await waitingWriter.value
        _ = await closer.value
        switch waitingResult {
        case .success:
            break
        case .failure(let error):
            let runtimeError = error as? NativeRuntimeError
            XCTAssertTrue(runtimeError == .writeFailed || runtimeError == .timedOut)
        }
        XCTAssertTrue(waitingProbe.completed)
        XCTAssertTrue(closeProbe.completed)
        XCTAssertThrowsError(
            try fixture.io.write(Data([0x53]), isCancelled: { false })
        ) {
            XCTAssertEqual($0 as? NativeRuntimeError, .writeFailed)
        }
    }

    func testReadReturnsBoundedChunksThenExactEOF() async throws {
        let fixture = try PipeIOFixture()
        defer { fixture.close() }
        let payload = Data(repeating: 0x7E, count: 20 * 1024)
        let writer = Task.detached {
            try fixture.inputWriter.write(contentsOf: payload)
            try fixture.inputWriter.close()
        }

        var received = Data()
        while let chunk = try fixture.io.readChunk(isCancelled: { false }) {
            XCTAssertLessThanOrEqual(chunk.count, 16 * 1024)
            received.append(chunk)
        }
        try await writer.value
        XCTAssertEqual(received, payload)
        fixture.io.closeReadAfterReaderExit()
        XCTAssertThrowsError(
            try fixture.io.readChunk(isCancelled: { false })
        ) {
            XCTAssertEqual(
                $0 as? NativeRuntimeError,
                .runtimeFailure(code: "runtime-read-failed", message: "")
            )
        }
    }

    func testBlockedReadObservesCancellationWithoutPeerActivity() async throws {
        let fixture = try PipeIOFixture()
        defer { fixture.close() }
        let cancellation = PipeIOCancellation()
        let reader = Task.detached { () -> Result<Data?, Error> in
            Result {
                try fixture.io.readChunk(isCancelled: {
                    _ = cancellation.observe()
                    return cancellation.isCancelled
                })
            }
        }
        // Checks one and two happen before the first read(2). Check three is
        // inside the poll loop and check four follows one full 10 ms poll, so
        // cancellation here proves a blocked reader wakes without peer I/O.
        try await waitUntil { cancellation.observationCount >= 4 }
        cancellation.cancel()

        switch await reader.value {
        case .success:
            XCTFail("The blocked read unexpectedly succeeded")
        case .failure(let error):
            XCTAssertEqual(error as? NativeRuntimeError, .cancelled)
        }
        fixture.io.closeReadAfterReaderExit()
    }

    func testClosedPeerWriteFailsWithoutSIGPIPE() throws {
        let fixture = try PipeIOFixture()
        defer { fixture.close() }
        try fixture.outputReader.close()

        XCTAssertThrowsError(
            try fixture.io.write(Data(repeating: 0x44, count: 64 * 1024), isCancelled: { false })
        ) {
            XCTAssertEqual($0 as? NativeRuntimeError, .writeFailed)
        }
        // Reaching this point proves F_SETNOSIGPIPE converted the closed peer
        // into an ordinary EPIPE failure instead of terminating the test host.
    }

    func testEndpointCleanupStatesTransitionIndependently() throws {
        let writeFirst = try PipeIOFixture()
        defer { writeFirst.close() }
        XCTAssertEqual(writeFirst.io.readCleanupState, .pending)
        XCTAssertEqual(writeFirst.io.writeCleanupState, .pending)
        XCTAssertEqual(writeFirst.io.cleanupState, .pending)

        writeFirst.io.closeWrite()
        writeFirst.io.closeWrite()
        XCTAssertEqual(writeFirst.io.readCleanupState, .pending)
        XCTAssertEqual(writeFirst.io.writeCleanupState, .settled)
        XCTAssertEqual(writeFirst.io.cleanupState, .pending)

        writeFirst.io.closeReadAfterReaderExit()
        writeFirst.io.closeReadAfterReaderExit()
        XCTAssertEqual(writeFirst.io.readCleanupState, .settled)
        XCTAssertEqual(writeFirst.io.writeCleanupState, .settled)
        XCTAssertEqual(writeFirst.io.cleanupState, .settled)

        let readFirst = try PipeIOFixture()
        defer { readFirst.close() }
        readFirst.io.closeReadAfterReaderExit()
        XCTAssertEqual(readFirst.io.readCleanupState, .settled)
        XCTAssertEqual(readFirst.io.writeCleanupState, .pending)
        XCTAssertEqual(readFirst.io.cleanupState, .pending)
        readFirst.io.closeWrite()
        XCTAssertEqual(readFirst.io.cleanupState, .settled)
    }
}

private final class PipeIOFixture: @unchecked Sendable {
    let input = Pipe()
    let output = Pipe()
    let io: NativeRuntimePipeIO

    var inputWriter: FileHandle { input.fileHandleForWriting }
    var outputReader: FileHandle { output.fileHandleForReading }

    init(writeChunkLimit: Int = .max, writeTimeout: Duration = .milliseconds(750)) throws {
        io = try NativeRuntimePipeIO(
            readHandle: input.fileHandleForReading,
            writeHandle: output.fileHandleForWriting,
            writeChunkLimit: writeChunkLimit,
            writeTimeout: writeTimeout
        )
    }

    func close() {
        io.closeWrite()
        io.closeReadAfterReaderExit()
        try? input.fileHandleForWriting.close()
        try? output.fileHandleForReading.close()
    }
}

private final class PipeIOCancellation: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelled: Bool
    private var observations = 0

    init(cancelled: Bool = false) { self.cancelled = cancelled }
    var isCancelled: Bool { lock.withLock { cancelled } }
    var observationCount: Int { lock.withLock { observations } }
    func cancel() { lock.withLock { cancelled = true } }
    func observe() -> Int {
        lock.withLock {
            observations += 1
            return observations
        }
    }
}

private final class PipeIOOperationProbe: @unchecked Sendable {
    private let lock = NSLock()
    private var didStart = false
    private var didComplete = false

    var started: Bool { lock.withLock { didStart } }
    var completed: Bool { lock.withLock { didComplete } }
    func markStarted() { lock.withLock { didStart = true } }
    func markCompleted() { lock.withLock { didComplete = true } }
}

private func assertFailure(
    _ result: Result<Void, Error>,
    equals expected: NativeRuntimeError,
    file: StaticString = #filePath,
    line: UInt = #line
) {
    switch result {
    case .success:
        XCTFail("The operation unexpectedly succeeded", file: file, line: line)
    case .failure(let error):
        XCTAssertEqual(error as? NativeRuntimeError, expected, file: file, line: line)
    }
}

private func waitUntil(
    _ condition: @escaping @Sendable () -> Bool
) async throws {
    let deadline = ContinuousClock.now.advanced(by: .seconds(1))
    while !condition() {
        guard ContinuousClock.now < deadline else {
            throw NativeRuntimeError.timedOut
        }
        await Task.yield()
    }
}

private func readExactly(_ byteCount: Int, from handle: FileHandle) throws -> Data {
    var result = Data()
    var buffer = [UInt8](repeating: 0, count: 4096)
    while result.count < byteCount {
        let count = buffer.withUnsafeMutableBytes {
            Darwin.read(handle.fileDescriptor, $0.baseAddress, min($0.count, byteCount - result.count))
        }
        if count > 0 {
            result.append(contentsOf: buffer.prefix(count))
        } else if count == 0 {
            break
        } else if errno != EINTR {
            throw NativeRuntimeError.runtimeFailure(code: "test-read-failed", message: "")
        }
    }
    return result
}

private func drainAvailable(from handle: FileHandle) -> Data {
    let descriptor = handle.fileDescriptor
    let flags = Darwin.fcntl(descriptor, F_GETFL)
    guard flags >= 0,
          Darwin.fcntl(descriptor, F_SETFL, flags | O_NONBLOCK) == 0 else { return Data() }
    var result = Data()
    var buffer = [UInt8](repeating: 0, count: 4096)
    while true {
        let count = buffer.withUnsafeMutableBytes {
            Darwin.read(descriptor, $0.baseAddress, $0.count)
        }
        if count > 0 {
            result.append(contentsOf: buffer.prefix(count))
        } else if count < 0, errno == EINTR {
            continue
        } else {
            return result
        }
    }
}
