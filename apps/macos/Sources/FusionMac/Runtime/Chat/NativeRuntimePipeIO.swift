import Darwin
import Foundation

/// Bounded parent-side pipe I/O for `NativeRuntimeProcessSupervisor`.
///
/// The caller gives this object exclusive ownership of both parent handles.
/// The single reader calls `closeReadAfterReaderExit()` only after its read loop
/// has returned. Writers and `closeWrite()` may race because one lock serializes
/// every write and the close. Nobody may close either descriptor with
/// `Darwin.close`; keeping close operations on the retained `FileHandle`s keeps
/// a stale descriptor number from being used after the kernel recycles it.
final class NativeRuntimePipeIO: @unchecked Sendable {
    private static let maximumWriteTimeout: Duration = .seconds(5)
    private static let pollSliceMilliseconds: Int32 = 10
    private static let readChunkBytes = 16 * 1024

    private let readHandle: FileHandle
    private let writeHandle: FileHandle
    private let writeChunkLimit: Int
    private let writeTimeout: Duration
    private let readLock = NSLock()
    private let writeLock = NSLock()
    private var readClosed = false
    private var writeClosed = false
    private var readCloseConfirmed = false
    private var writeCloseConfirmed = false

    convenience init(
        readHandle: FileHandle,
        writeHandle: FileHandle,
        writeTimeout: Duration = .milliseconds(750)
    ) throws {
        try self.init(
            readHandle: readHandle,
            writeHandle: writeHandle,
            writeChunkLimit: .max,
            writeTimeout: writeTimeout
        )
    }

    /// Test-only shaping keeps short-write coverage deterministic while still
    /// exercising real nonblocking pipes and the production offset loop.
    init(
        readHandle: FileHandle,
        writeHandle: FileHandle,
        writeChunkLimit: Int,
        writeTimeout: Duration = .milliseconds(750)
    ) throws {
        guard writeChunkLimit > 0,
              writeTimeout > .zero,
              writeTimeout <= Self.maximumWriteTimeout else {
            throw NativeRuntimeError.launchFailed
        }
        let readDescriptor = readHandle.fileDescriptor
        let writeDescriptor = writeHandle.fileDescriptor
        guard readDescriptor >= 0,
              writeDescriptor >= 0,
              Self.makeNonblocking(readDescriptor),
              Self.makeNonblocking(writeDescriptor),
              Darwin.fcntl(writeDescriptor, F_SETNOSIGPIPE, 1) == 0 else {
            throw NativeRuntimeError.launchFailed
        }
        self.readHandle = readHandle
        self.writeHandle = writeHandle
        self.writeChunkLimit = writeChunkLimit
        self.writeTimeout = writeTimeout
    }

    /// Writes exactly one complete frame or throws. The one deadline covers
    /// lock admission, partial progress, zero progress, EINTR, and EAGAIN.
    /// Cancellation never restarts bytes already accepted by the pipe.
    func write(
        _ data: Data,
        isCancelled: @Sendable () -> Bool
    ) throws {
        let deadline = ContinuousClock.now.advanced(by: writeTimeout)
        try acquireWriteLock(until: deadline, isCancelled: isCancelled)
        defer { writeLock.unlock() }

        guard !isCancelled() else { throw NativeRuntimeError.cancelled }
        guard !writeClosed else { throw NativeRuntimeError.writeFailed }
        guard !data.isEmpty else { return }
        let descriptor = writeHandle.fileDescriptor
        guard descriptor >= 0 else { throw NativeRuntimeError.writeFailed }

        try data.withUnsafeBytes { bytes in
            guard let baseAddress = bytes.baseAddress else { return }
            var offset = 0
            while offset < bytes.count {
                try checkWriteDeadline(deadline, isCancelled: isCancelled)
                let requested = min(bytes.count - offset, writeChunkLimit)
                let count = Darwin.write(
                    descriptor,
                    baseAddress.advanced(by: offset),
                    requested
                )
                let failure = errno
                if count > 0 {
                    offset += count
                } else if count == 0 || failure == EAGAIN || failure == EWOULDBLOCK {
                    try waitUntilWritable(
                        descriptor,
                        deadline: deadline,
                        isCancelled: isCancelled
                    )
                } else if failure == EINTR {
                    // Retry only the unwritten suffix; the original deadline is
                    // deliberately unchanged.
                    continue
                } else {
                    throw NativeRuntimeError.writeFailed
                }
            }
        }
    }

    /// Returns one bounded chunk, `nil` only for an observed zero-byte read
    /// (exact EOF), and otherwise waits in short nonblocking poll intervals so
    /// cancellation remains observable.
    func readChunk(
        isCancelled: @Sendable () -> Bool
    ) throws -> Data? {
        readLock.lock()
        defer { readLock.unlock() }

        guard !isCancelled() else { throw NativeRuntimeError.cancelled }
        guard !readClosed else { throw Self.readFailure }
        let descriptor = readHandle.fileDescriptor
        guard descriptor >= 0 else { throw Self.readFailure }
        var buffer = [UInt8](repeating: 0, count: Self.readChunkBytes)

        while true {
            guard !isCancelled() else { throw NativeRuntimeError.cancelled }
            let count = buffer.withUnsafeMutableBytes {
                Darwin.read(descriptor, $0.baseAddress, $0.count)
            }
            let failure = errno
            if count > 0 {
                return Data(buffer.prefix(count))
            }
            if count == 0 {
                return nil
            }
            if failure == EINTR {
                continue
            }
            guard failure == EAGAIN || failure == EWOULDBLOCK else {
                throw Self.readFailure
            }
            try waitUntilReadable(descriptor, isCancelled: isCancelled)
        }
    }

    /// The reader is the sole close owner for this side and calls this only
    /// after its task leaves the read loop. The lock makes accidental overlap
    /// wait for an in-flight `readChunk` to return instead of closing its fd.
    func closeReadAfterReaderExit() {
        readLock.withLock {
            guard !readClosed else { return }
            readClosed = true
            do { try readHandle.close(); readCloseConfirmed = true } catch {}
        }
    }

    /// Serialized with all writes. Once this returns no writer can use the old
    /// descriptor value, even if the kernel later reuses that integer.
    func closeWrite() {
        writeLock.withLock {
            guard !writeClosed else { return }
            writeClosed = true
            do { try writeHandle.close(); writeCloseConfirmed = true } catch {}
        }
    }

    var readCleanupState: NativeRuntimeCleanupState {
        readLock.withLock {
            Self.endpointCleanupState(closed: readClosed, confirmed: readCloseConfirmed)
        }
    }

    var writeCleanupState: NativeRuntimeCleanupState {
        writeLock.withLock {
            Self.endpointCleanupState(closed: writeClosed, confirmed: writeCloseConfirmed)
        }
    }

    /// Observe only after the reader and all writers have joined. A failed close
    /// is retained as unknown ownership, never silently upgraded to settlement.
    var cleanupState: NativeRuntimeCleanupState {
        let read = readCleanupState
        let write = writeCleanupState
        if read == .ownershipUnknown || write == .ownershipUnknown { return .ownershipUnknown }
        return read == .settled && write == .settled ? .settled : .pending
    }

    private static func endpointCleanupState(closed: Bool, confirmed: Bool) -> NativeRuntimeCleanupState {
        if closed && !confirmed { return .ownershipUnknown }
        return confirmed ? .settled : .pending
    }

    private static var readFailure: NativeRuntimeError {
        .runtimeFailure(code: "runtime-read-failed", message: "")
    }

    private static func makeNonblocking(_ descriptor: Int32) -> Bool {
        let flags = Darwin.fcntl(descriptor, F_GETFL)
        return flags >= 0 && Darwin.fcntl(descriptor, F_SETFL, flags | O_NONBLOCK) == 0
    }

    private func acquireWriteLock(
        until deadline: ContinuousClock.Instant,
        isCancelled: @Sendable () -> Bool
    ) throws {
        while !writeLock.try() {
            try checkWriteDeadline(deadline, isCancelled: isCancelled)
            Darwin.usleep(1_000)
        }
    }

    private func checkWriteDeadline(
        _ deadline: ContinuousClock.Instant,
        isCancelled: @Sendable () -> Bool
    ) throws {
        guard !isCancelled() else { throw NativeRuntimeError.cancelled }
        guard ContinuousClock.now < deadline else { throw NativeRuntimeError.timedOut }
    }

    private func waitUntilWritable(
        _ descriptor: Int32,
        deadline: ContinuousClock.Instant,
        isCancelled: @Sendable () -> Bool
    ) throws {
        while true {
            try checkWriteDeadline(deadline, isCancelled: isCancelled)
            var event = pollfd(fd: descriptor, events: Int16(POLLOUT), revents: 0)
            let result = Darwin.poll(
                &event,
                1,
                Self.pollTimeoutMilliseconds(until: deadline)
            )
            let failure = errno
            if result > 0 {
                guard event.revents & Int16(POLLNVAL) == 0 else {
                    throw NativeRuntimeError.writeFailed
                }
                return
            }
            if result == 0 || failure == EINTR {
                continue
            }
            throw NativeRuntimeError.writeFailed
        }
    }

    private func waitUntilReadable(
        _ descriptor: Int32,
        isCancelled: @Sendable () -> Bool
    ) throws {
        while true {
            guard !isCancelled() else { throw NativeRuntimeError.cancelled }
            var event = pollfd(fd: descriptor, events: Int16(POLLIN), revents: 0)
            let result = Darwin.poll(&event, 1, Self.pollSliceMilliseconds)
            let failure = errno
            if result > 0 {
                guard event.revents & Int16(POLLNVAL) == 0 else {
                    throw Self.readFailure
                }
                // POLLHUP may accompany the final bytes. Let read(2) decide
                // whether this is buffered data or exact EOF.
                return
            }
            if result == 0 || failure == EINTR {
                continue
            }
            throw Self.readFailure
        }
    }

    private static func pollTimeoutMilliseconds(
        until deadline: ContinuousClock.Instant
    ) -> Int32 {
        let remaining = ContinuousClock.now.duration(to: deadline)
        guard remaining > .zero else { return 0 }
        let components = remaining.components
        let wholeMilliseconds = components.seconds * 1_000
            + components.attoseconds / 1_000_000_000_000_000
        return Int32(max(1, min(Int64(pollSliceMilliseconds), wholeMilliseconds)))
    }
}
