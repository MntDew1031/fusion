import FusionLanguageServiceProtocol
import Darwin
import Foundation

/// Persistent, bounded transport for a caller-authorized helper. This is not a
/// launcher policy or model tool: the caller supplies the reviewed executable,
/// environment, sandbox and retained grant/cache. No production caller yet.
/// Only NativeOwnedProcessState waits or signals the adopted child.
final class NativeOwnedDuplexProcess: @unchecked Sendable {
    enum Stream: Sendable, Equatable { case stdout, stderr }
    enum LaunchError: Error, Equatable { case invalidRequest, cancelled, timedOut, reusedAdmission, launchFailed }
    enum SendError: Error, Equatable { case stopped, invalidPayload, backpressure }
    enum Termination: Sendable, Equatable {
        case exited, cancelled, inputClosed, writeFailed, readFailed(Stream)
        case malformedFrame, backpressure, stderrLimit, ownershipUnknown
    }
    enum Cleanup: Sendable, Equatable { case running, stopping, incomplete, ownershipUnknown, settled }
    struct Limits: Sendable {
        var queuedFrames = 8
        /// Shared by pending wire frames and unread decoded payloads. A single
        /// partially decoded frame has the separate codec bound of 16 MiB.
        var queuedBytes = 32 * 1024 * 1024
        var stderrBytes = 32 * 1024
        var cleanupTimeout: Duration = .seconds(5)
        var maximumPayloadBytes = NativeLanguageServiceFrameCodec.maximumPayloadBytes
        var maximumSendPayloadBytes = NativeLanguageServiceFrameCodec.maximumPayloadBytes
        static let production = Self()
        fileprivate func validate() throws {
            guard (1...256).contains(queuedFrames),
                  (1...Self.production.queuedBytes).contains(queuedBytes),
                  (0...Self.production.stderrBytes).contains(stderrBytes),
                  cleanupTimeout > .zero, cleanupTimeout <= Self.production.cleanupTimeout,
                  (1...NativeLanguageServiceFrameCodec.maximumPayloadBytes).contains(maximumPayloadBytes),
                  (1...NativeLanguageServiceFrameCodec.maximumPayloadBytes).contains(maximumSendPayloadBytes) else {
                throw LaunchError.invalidRequest
            }
        }
    }
    struct Snapshot: Sendable, Equatable {
        let admissionID: UUID
        let termination: Termination?
        let cleanup: Cleanup
        let process: NativeOwnedProcessState.SettlementObservation
        let exitCode: Int32?
        let stdinClosed: Bool
        let stdoutEOF: Bool
        let stderrEOF: Bool
        let readersClosed: Bool
        let queuedOutputFrames: Int
        let queuedOutputBytes: Int
        let queuedInputFrames: Int
        let queuedInputBytes: Int
        let stderr: Data
    }

    /// Deadline covers launch admission only. A healthy session has no implicit
    /// operation deadline; the document owner enforces init/request deadlines.
    final class Admission: @unchecked Sendable {
        let id = UUID()
        let deadline: ContinuousClock.Instant
        private let lock = NSLock()
        private var cancelled = false
        private var claimed = false
        init(deadline: ContinuousClock.Instant) { self.deadline = deadline }
        func cancel() { lock.withLock { cancelled = true } }
        fileprivate var cancellationRequested: Bool { lock.withLock { cancelled } }
        fileprivate func check() throws {
            try lock.withLock {
                guard !cancelled else { throw LaunchError.cancelled }
                guard ContinuousClock.now < deadline else { throw LaunchError.timedOut }
            }
        }
        fileprivate func spawn(_ operation: () -> (Int32, pid_t)) throws -> pid_t {
            try lock.withLock {
                guard !claimed else { throw LaunchError.reusedAdmission }
                guard !cancelled else { throw LaunchError.cancelled }
                guard ContinuousClock.now < deadline else { throw LaunchError.timedOut }
                claimed = true
                let (result, pid) = operation()
                guard result == 0, pid > 0 else { throw LaunchError.launchFailed }
                return pid
            }
        }
    }

    struct TestHooks: Sendable {
        var observeWriterBeforeSpawn: (@Sendable (Stream, Int32) throws -> Void)?
        var waitForExit: @Sendable (pid_t, UnsafeMutablePointer<siginfo_t>) -> Int32 = {
            waitid(P_PID, id_t($0), $1, WEXITED | WNOHANG | WNOWAIT)
        }
        var readBytes: @Sendable (Stream, Int32, UnsafeMutableRawPointer?, Int) -> Int = { _, fd, bytes, count in
            Darwin.read(fd, bytes, count)
        }
        var writeBytes: @Sendable (Int32, UnsafeRawPointer?, Int) -> Int = { Darwin.write($0, $1, $2) }
        var reap: @Sendable (pid_t, UnsafeMutablePointer<Int32>) -> pid_t = { waitpid($0, $1, WNOHANG) }
        var signalGroup: @Sendable (pid_t, Int32) -> Int32 = { kill(-$0, $1) }
    }

    static func launch(executable: URL, arguments: [String], cwdDescriptor: Int32,
                       environment: [String: String], lifetime: any Sendable,
                       admission: Admission, limits: Limits = .production) throws -> NativeOwnedDuplexProcess {
        try launchForTesting(executable: executable, arguments: arguments, cwdDescriptor: cwdDescriptor,
            environment: environment, lifetime: lifetime, admission: admission, limits: limits, hooks: .init())
    }

    static func launchForTesting(executable: URL, arguments: [String], cwdDescriptor: Int32,
                                 environment: [String: String], lifetime: any Sendable,
                                 admission: Admission, limits: Limits = .production,
                                 hooks: TestHooks) throws -> NativeOwnedDuplexProcess {
        try limits.validate()
        try admission.check()
        guard executable.isFileURL, executable.host == nil || executable.host == "",
              executable.query == nil, executable.fragment == nil, executable.path.hasPrefix("/"),
              !executable.path.contains("\0"), executable.path.utf8.count <= 4096,
              arguments.count <= 128,
              arguments.allSatisfy({ !$0.contains("\0") && $0.utf8.count <= 4096 }),
              arguments.reduce(0, { $0 + $1.utf8.count }) <= 64 * 1024,
              environment.count <= 64,
              environment.allSatisfy({ key, value in
                  !key.isEmpty && key.utf8.count <= 128 && !key.contains("=") && !key.contains("\0") &&
                  !value.contains("\0") && value.utf8.count <= 4096
              }), environment.reduce(0, { $0 + $1.key.utf8.count + $1.value.utf8.count + 2 }) <= 64 * 1024 else {
            throw LaunchError.invalidRequest
        }
        // Dup first: all checks and child cwd bind the same retained descriptor,
        // even if its caller subsequently closes/reuses the original integer.
        let cwd = fcntl(cwdDescriptor, F_DUPFD_CLOEXEC, 3)
        guard cwd >= 3 else { throw LaunchError.invalidRequest }
        defer { Darwin.close(cwd) }
        var metadata = stat()
        guard fstat(cwd, &metadata) == 0, metadata.st_mode & S_IFMT == S_IFDIR else { throw LaunchError.invalidRequest }
        let stdin = Pipe(), stdout = Pipe(), stderr = Pipe()
        let outFD = stdout.fileHandleForReading.fileDescriptor, errFD = stderr.fileHandleForReading.fileDescriptor
        let inFD = stdin.fileHandleForWriting.fileDescriptor
        for fd in [inFD, outFD, errFD] {
            let flags = fcntl(fd, F_GETFL)
            guard flags >= 0, fcntl(fd, F_SETFL, flags | O_NONBLOCK) == 0 else { throw LaunchError.launchFailed }
        }
        guard fcntl(inFD, F_SETNOSIGPIPE, 1) == 0 else { throw LaunchError.launchFailed }
        let inReader = fcntl(stdin.fileHandleForReading.fileDescriptor, F_DUPFD_CLOEXEC, 3)
        guard inReader >= 3 else { throw LaunchError.launchFailed }
        defer { Darwin.close(inReader) }
        let outWriter = fcntl(stdout.fileHandleForWriting.fileDescriptor, F_DUPFD_CLOEXEC, 3)
        let errWriter = fcntl(stderr.fileHandleForWriting.fileDescriptor, F_DUPFD_CLOEXEC, 3)
        guard outWriter >= 3, errWriter >= 3 else {
            if outWriter >= 0 { Darwin.close(outWriter) }; if errWriter >= 0 { Darwin.close(errWriter) }
            throw LaunchError.launchFailed
        }
        defer { Darwin.close(outWriter); Darwin.close(errWriter) }
        var actions: posix_spawn_file_actions_t?
        var attributes: posix_spawnattr_t?
        guard posix_spawn_file_actions_init(&actions) == 0 else { throw LaunchError.launchFailed }
        defer { posix_spawn_file_actions_destroy(&actions) }
        guard posix_spawnattr_init(&attributes) == 0 else { throw LaunchError.launchFailed }
        defer { posix_spawnattr_destroy(&attributes) }
        guard posix_spawnattr_setflags(&attributes, Int16(POSIX_SPAWN_CLOEXEC_DEFAULT | POSIX_SPAWN_SETPGROUP)) == 0,
              posix_spawnattr_setpgroup(&attributes, 0) == 0,
              posix_spawn_file_actions_adddup2(&actions, inReader, STDIN_FILENO) == 0,
              posix_spawn_file_actions_addclose(&actions, inReader) == 0,
              posix_spawn_file_actions_adddup2(&actions, outWriter, STDOUT_FILENO) == 0,
              posix_spawn_file_actions_adddup2(&actions, errWriter, STDERR_FILENO) == 0,
              posix_spawn_file_actions_addclose(&actions, outWriter) == 0,
              posix_spawn_file_actions_addclose(&actions, errWriter) == 0,
              posix_spawn_file_actions_addfchdir_np(&actions, cwd) == 0,
              posix_spawn_file_actions_addclose(&actions, cwd) == 0 else { throw LaunchError.launchFailed }
        var argv = ([executable.path] + arguments).map { strdup($0) }
        guard argv.allSatisfy({ $0 != nil }) else { argv.forEach { free($0) }; throw LaunchError.launchFailed }
        defer { argv.forEach { free($0) } }
        argv.append(nil)
        // Shape validation above is not environment authority. The reviewed
        // launcher supplies a closed allowlist; never inherit the app's values.
        var env = environment.sorted { $0.key < $1.key }.map { strdup("\($0.key)=\($0.value)") }
        guard env.allSatisfy({ $0 != nil }) else { env.forEach { free($0) }; throw LaunchError.launchFailed }
        defer { env.forEach { free($0) } }
        env.append(nil)
        try hooks.observeWriterBeforeSpawn?(.stdout, stdout.fileHandleForWriting.fileDescriptor)
        try hooks.observeWriterBeforeSpawn?(.stderr, stderr.fileHandleForWriting.fileDescriptor)
        let child = try admission.spawn {
            var child: pid_t = 0
            let result = executable.path.withCString { path in
                argv.withUnsafeMutableBufferPointer { argv in
                    env.withUnsafeMutableBufferPointer { env in
                        posix_spawn(&child, path, &actions, &attributes, argv.baseAddress!, env.baseAddress!)
                    }
                }
            }
            return (result, child)
        }
        // No throwing/suspending action after spawn can discard this owner.
        let ownership = NativeOwnedProcessState(adoptingUnreapedPID: child, lifetime: lifetime,
            waitForExit: hooks.waitForExit, reap: hooks.reap, signalGroup: hooks.signalGroup)
        try? stdin.fileHandleForReading.close()
        try? stdout.fileHandleForWriting.close(); try? stderr.fileHandleForWriting.close()
        let process = NativeOwnedDuplexProcess(ownership: ownership, stdin: stdin.fileHandleForWriting, stdout: stdout.fileHandleForReading,
            stderr: stderr.fileHandleForReading, admission: admission, limits: limits, readBytes: hooks.readBytes, writeBytes: hooks.writeBytes)
        process.queue.async { [process] in process.begin() }
        return process
    }

    private let ownership: NativeOwnedProcessState
    private let admission: Admission
    private let limits: Limits
    private let readBytes: @Sendable (Stream, Int32, UnsafeMutableRawPointer?, Int) -> Int
    private let writeBytes: @Sendable (Int32, UnsafeRawPointer?, Int) -> Int
    private let queue = DispatchQueue(label: "Fusion.OwnedDuplexProcess")
    private let stdinHandle: FileHandle, stdoutHandle: FileHandle, stderrHandle: FileHandle
    // Queue confinement includes public submission/consumption. No async block
    // or continuation is allocated per frame and no user callback runs on queue.
    private var writer: DispatchSourceWrite?
    private var writerSuspended = true, writerCancelling = false, inClosed = false
    private var stdoutSource: DispatchSourceRead?, stderrSource: DispatchSourceRead?
    private var timer: DispatchSourceTimer?
    private var outgoing: [Data] = [], incoming: [Data] = []
    private var outgoingBytes = 0, incomingBytes = 0, writeOffset = 0
    private var decoder = NativeLanguageServiceFrameCodec()!
    private var err = Data()
    private var outEOF = false, errEOF = false, outClosed = false, errClosed = false
    private var outCancelling = false, errCancelling = false
    private var termination: Termination?
    private var cleanup = Cleanup.running
    private var processObservation = NativeOwnedProcessState.SettlementObservation.pending
    private var cleanupDeadline: ContinuousClock.Instant?, killAt: ContinuousClock.Instant?

    private init(ownership: NativeOwnedProcessState, stdin: FileHandle, stdout: FileHandle,
                 stderr: FileHandle, admission: Admission, limits: Limits,
                 readBytes: @escaping @Sendable (Stream, Int32, UnsafeMutableRawPointer?, Int) -> Int,
                 writeBytes: @escaping @Sendable (Int32, UnsafeRawPointer?, Int) -> Int) {
        self.ownership = ownership; self.admission = admission; self.limits = limits
        self.readBytes = readBytes; self.writeBytes = writeBytes
        decoder = NativeLanguageServiceFrameCodec(maximumPayloadBytes: limits.maximumPayloadBytes)!
        stdinHandle = stdin; stdoutHandle = stdout; stderrHandle = stderr
    }

    var snapshot: Snapshot { queue.sync { snapshotOnQueue() } }
    func retainsLifetime<T: AnyObject & Sendable>(_ expected: T) -> Bool { ownership.retainsLifetime(expected) }

    /// Only bounded synchronous admission. The session calls this from its own
    /// executor, never by spawning a Task for every keystroke. Encoding happens
    /// after queue capacity admission, so the transport has no hidden backlog.
    func send(_ payload: Data) throws {
        try queue.sync {
            guard termination == nil, !admission.cancellationRequested else { throw SendError.stopped }
            guard !payload.isEmpty, payload.count <= limits.maximumSendPayloadBytes else {
                throw SendError.invalidPayload
            }
            guard outgoing.count < limits.queuedFrames,
                  payload.count + 4 <= limits.queuedBytes - outgoingBytes - incomingBytes else {
                fail(.backpressure); evaluate(); throw SendError.backpressure
            }
            let frame = try NativeLanguageServiceFrameCodec(maximumPayloadBytes: limits.maximumSendPayloadBytes)!.encode(payload)
            outgoing.append(frame); outgoingBytes += frame.count
            if writerSuspended, !writerCancelling { writerSuspended = false; writer?.resume() }
        }
    }

    /// Poll from the bounded session supervisor. Removal transfers bytes to the
    /// caller; that caller must also bound retained replies and validate identity.
    func takeNextFrame() -> Data? {
        queue.sync {
            guard !incoming.isEmpty else { return nil }
            let frame = incoming.removeFirst(); incomingBytes -= frame.count
            return frame
        }
    }

    func cancel() {
        admission.cancel()
        // Serialize the admission freeze with send and the I/O pump. Returning
        // cannot leave new frame submissions or stdin writes pending admission.
        // The session invokes public methods off this private I/O queue.
        queue.sync {
            guard cleanup != .settled else { return }
            fail(.cancelled); evaluate()
        }
    }

    private func begin() {
        stdoutSource = makeSource(.stdout, handle: stdoutHandle)
        stderrSource = makeSource(.stderr, handle: stderrHandle)
        let writer = DispatchSource.makeWriteSource(fileDescriptor: stdinHandle.fileDescriptor, queue: queue)
        writer.setEventHandler { [weak self] in self?.write() }
        writer.setCancelHandler { [weak self, stdinHandle] in
            try? stdinHandle.close()
            self?.inClosed = true; self?.writer = nil; self?.evaluate()
        }
        self.writer = writer // Initially suspended; send resumes it once.
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.setEventHandler { [self] in evaluate() } // Retained through actual settlement.
        timer.schedule(deadline: .now(), repeating: .milliseconds(25))
        self.timer = timer; timer.resume()
        evaluate()
    }

    private func makeSource(_ stream: Stream, handle: FileHandle) -> DispatchSourceRead {
        let source = DispatchSource.makeReadSource(fileDescriptor: handle.fileDescriptor, queue: queue)
        source.setEventHandler { [weak self] in self?.read(stream) }
        source.setCancelHandler { [weak self, handle] in
            try? handle.close()
            if stream == .stdout { self?.outClosed = true; self?.stdoutSource = nil }
            else { self?.errClosed = true; self?.stderrSource = nil }
            self?.evaluate()
        }
        source.resume(); return source
    }

    private func write() {
        guard !writerCancelling else { return }
        if admission.cancellationRequested { fail(.cancelled); evaluate(); return }
        var work = 0
        while !outgoing.isEmpty, work < 64 * 1024 {
            let frame = outgoing[0]
            let count = frame.withUnsafeBytes { bytes in
                writeBytes(stdinHandle.fileDescriptor, bytes.baseAddress!.advanced(by: writeOffset),
                           min(frame.count - writeOffset, 64 * 1024 - work))
            }
            if count > 0 {
                writeOffset += count; work += count
                if writeOffset == frame.count {
                    outgoingBytes -= frame.count; outgoing.removeFirst(); writeOffset = 0
                }
            } else if count < 0, errno == EAGAIN || errno == EINTR { break }
            else { fail(count < 0 && errno == EPIPE ? .inputClosed : .writeFailed); break }
        }
        if outgoing.isEmpty, !writerCancelling, !writerSuspended {
            writerSuspended = true; writer?.suspend()
        }
        evaluate()
    }

    private func read(_ stream: Stream) {
        guard stream == .stdout ? !outCancelling : !errCancelling else { return }
        let fd = stream == .stdout ? stdoutHandle.fileDescriptor : stderrHandle.fileDescriptor
        var buffer = [UInt8](repeating: 0, count: 16 * 1024)
        var work = 0
        while work < 64 * 1024 {
            let count = buffer.withUnsafeMutableBytes { readBytes(stream, fd, $0.baseAddress, $0.count) }
            if count > 0 {
                work += count
                if stream == .stdout {
                    if termination == nil || termination == .exited {
                        do {
                            let frames = try decoder.append(Data(buffer.prefix(count)))
                            for frame in frames {
                                guard incoming.count < limits.queuedFrames,
                                      frame.count <= limits.queuedBytes - incomingBytes - outgoingBytes else {
                                    fail(.backpressure); break
                                }
                                incoming.append(frame); incomingBytes += frame.count
                            }
                        } catch { fail(.malformedFrame) }
                    }
                } else {
                    let room = limits.stderrBytes - err.count
                    err.append(contentsOf: buffer.prefix(min(room, count)))
                    if count > room { fail(.stderrLimit) }
                }
            } else if count == 0 {
                if stream == .stdout {
                    outEOF = true
                    if termination == nil || termination == .exited {
                        do { try decoder.finish() } catch { fail(.malformedFrame) }
                    }
                } else { errEOF = true }
                closeReader(stream); break
            } else if errno == EAGAIN || errno == EINTR { break }
            else { fail(.readFailed(stream)); closeReader(stream); break }
        }
        evaluate()
    }

    private func closeReader(_ stream: Stream) {
        if stream == .stdout {
            guard !outCancelling else { return }; outCancelling = true; stdoutSource?.cancel()
        } else {
            guard !errCancelling else { return }; errCancelling = true; stderrSource?.cancel()
        }
    }
    private func closeWriter() {
        guard !writerCancelling else { return }; writerCancelling = true
        writer?.cancel()
        if writerSuspended { writerSuspended = false; writer?.resume() }
        outgoing.removeAll(); outgoingBytes = 0; writeOffset = 0
    }
    private func fail(_ reason: Termination) {
        guard termination == nil || termination == .exited else { return }
        termination = reason; cleanup = .stopping
        cleanupDeadline = ContinuousClock.now.advanced(by: limits.cleanupTimeout)
        killAt = ContinuousClock.now.advanced(by: .milliseconds(150))
        closeWriter()
        // Failed transport replies cannot be mistaken for complete current data.
        incoming.removeAll(); incomingBytes = 0
        decoder = NativeLanguageServiceFrameCodec(maximumPayloadBytes: limits.maximumPayloadBytes)!
        ownership.stop()
    }
    private func evaluate() {
        guard cleanup != .settled else { return }
        if admission.cancellationRequested { fail(.cancelled) }
        processObservation = ownership.settlementObservation
        if processObservation == .ownershipUnknown { fail(.ownershipUnknown) }
        if processObservation == .confirmed, termination == nil {
            // Start a drain deadline even if another descriptor holder delays EOF.
            termination = .exited; cleanup = .stopping
            cleanupDeadline = ContinuousClock.now.advanced(by: limits.cleanupTimeout)
            closeWriter()
        }
        if processObservation == .pending, let killAt, ContinuousClock.now >= killAt {
            // A retryable wait interruption may prevent killIfRunning from
            // sending any signal. Keep escalation eligible until physical exit,
            // rate-limited even when pipe callbacks evaluate more often than
            // the timer. Every attempt revalidates the original unreaped child;
            // unknown ownership never authorizes a signal.
            self.killAt = ContinuousClock.now.advanced(by: .milliseconds(150))
            ownership.killIfRunning()
            processObservation = ownership.settlementObservation
        }
        if inClosed, outClosed, errClosed, processObservation == .confirmed {
            cleanup = .settled
            timer?.setEventHandler {}; timer?.cancel(); timer = nil
            return
        }
        if processObservation == .ownershipUnknown { cleanup = .ownershipUnknown }
        else if let cleanupDeadline, ContinuousClock.now >= cleanupDeadline { cleanup = .incomplete }
        // Do not free the owner or descriptors on timeout/unknown ownership.
        // A later real pipe close/child observation can settle this exact owner.
        if cleanup == .incomplete || cleanup == .ownershipUnknown {
            timer?.schedule(deadline: .now() + .seconds(1), repeating: .seconds(1))
        }
    }
    private func snapshotOnQueue() -> Snapshot {
        Snapshot(admissionID: admission.id, termination: termination, cleanup: cleanup,
            process: processObservation, exitCode: processObservation == .confirmed ? ownership.exitCode : nil,
            stdinClosed: inClosed, stdoutEOF: outEOF, stderrEOF: errEOF, readersClosed: outClosed && errClosed,
            queuedOutputFrames: outgoing.count, queuedOutputBytes: outgoingBytes,
            queuedInputFrames: incoming.count, queuedInputBytes: incomingBytes, stderr: err)
    }
}
