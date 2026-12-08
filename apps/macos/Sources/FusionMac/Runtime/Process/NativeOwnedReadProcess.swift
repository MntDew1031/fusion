import Darwin
import Foundation

/// Internal transport, not a command tool or repository authorization boundary.
/// Its caller owns executable/argv/environment authority, sandbox policy and the
/// already-open cwd/root lifetime. Only NativeOwnedProcessState waits/signals.
final class NativeOwnedReadProcess: @unchecked Sendable {
    enum Stream: Sendable, Equatable { case stdout, stderr }
    enum LaunchError: Error, Equatable { case invalidRequest, cancelled, timedOut, reusedAdmission, launchFailed }
    enum Termination: Sendable, Equatable {
        case exited, cancelled, timedOut, outputLimit(Stream), readFailed(Stream), ownershipUnknown
    }
    enum Cleanup: Sendable, Equatable { case running, stopping, incomplete, ownershipUnknown, settled }
    struct Limits: Sendable {
        var stdoutBytes = 4 * 1024 * 1024
        var stderrBytes = 32 * 1024
        var cleanupTimeout: Duration = .seconds(5)
        static let production = Self()
        fileprivate func validate() throws {
            guard (0...Self.production.stdoutBytes).contains(stdoutBytes),
                  (0...Self.production.stderrBytes).contains(stderrBytes),
                  cleanupTimeout > .zero, cleanupTimeout <= Self.production.cleanupTimeout else {
                throw LaunchError.invalidRequest
            }
        }
    }
    struct Snapshot: Sendable, Equatable {
        let admissionID: UUID
        let termination: Termination?
        let cleanup: Cleanup
        let process: NativeOwnedProcessState.SettlementObservation
        let stdoutEOF: Bool
        let stderrEOF: Bool
        let readersClosed: Bool
        let stdoutBytes: Int
        let stderrBytes: Int
        let observedStdoutBytes: UInt64
        let observedStderrBytes: UInt64
    }
    struct Capture: Sendable {
        let snapshot: Snapshot
        let exitCode: Int32?
        /// Bounded raw prefixes on failure; never parse an incomplete/limited
        /// capture as a complete process response. No decoding occurs here.
        let stdout: Data
        let stderr: Data
    }
    enum Outcome: Sendable {
        /// Physical transport settlement only. A failed read may settle with
        /// false EOF flags. A caller accepting a complete response must require
        /// .exited, exit zero, both EOFs, closed readers and confirmed ownership,
        /// plus its own stderr/parser/current-authority policy.
        case settled(Capture)
        /// Cached initial cleanup attempt; later settlement is in snapshot.
        /// This value does not release the retained process/root lifetime.
        case incomplete(Capture)
    }

    /// One operation, one original deadline. Cancellation before the serialized
    /// spawn admission rejects launch; after spawn the returned owner is kept.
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

    /// Explicit test seam. Internal visibility is not a security boundary;
    /// production callers must use launch(), which always uses live defaults.
    /// The observer may dup a writer for a fixture but must not close/transfer
    /// the transport's descriptor. All observers run before spawning.
    struct TestHooks: Sendable {
        var observeWriterBeforeSpawn: (@Sendable (Stream, Int32) throws -> Void)?
        var waitForExit: @Sendable (pid_t, UnsafeMutablePointer<siginfo_t>) -> Int32 = {
            waitid(P_PID, id_t($0), $1, WEXITED | WNOHANG | WNOWAIT)
        }
        // Nonthrowing syscall injection only; it cannot discard a spawned owner.
        var readBytes: @Sendable (Stream, Int32, UnsafeMutableRawPointer?, Int) -> Int = { _, fd, bytes, count in
            Darwin.read(fd, bytes, count)
        }
        var reap: @Sendable (pid_t, UnsafeMutablePointer<Int32>) -> pid_t = { waitpid($0, $1, WNOHANG) }
        var signalGroup: @Sendable (pid_t, Int32) -> Int32 = { kill(-$0, $1) }
    }

    static func launch(executable: URL, arguments: [String], cwdDescriptor: Int32,
                       environment: [String: String], lifetime: any Sendable,
                       admission: Admission, limits: Limits = .production,
                       onOutput: (@Sendable (Stream, Data) -> Void)? = nil) throws -> NativeOwnedReadProcess {
        try launchForTesting(executable: executable, arguments: arguments, cwdDescriptor: cwdDescriptor,
            environment: environment, lifetime: lifetime, admission: admission, limits: limits, hooks: .init(), onOutput: onOutput)
    }

    static func launchForTesting(executable: URL, arguments: [String], cwdDescriptor: Int32,
                                 environment: [String: String], lifetime: any Sendable,
                                 admission: Admission, limits: Limits = .production,
                                 hooks: TestHooks, onOutput: (@Sendable (Stream, Data) -> Void)? = nil) throws -> NativeOwnedReadProcess {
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
        let stdout = Pipe(), stderr = Pipe()
        let outFD = stdout.fileHandleForReading.fileDescriptor, errFD = stderr.fileHandleForReading.fileDescriptor
        for fd in [outFD, errFD] {
            let flags = fcntl(fd, F_GETFL)
            guard flags >= 0, fcntl(fd, F_SETFL, flags | O_NONBLOCK) == 0 else { throw LaunchError.launchFailed }
        }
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
              "/dev/null".withCString({ posix_spawn_file_actions_addopen(&actions, STDIN_FILENO, $0, O_RDONLY, 0) }) == 0,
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
        try? stdout.fileHandleForWriting.close(); try? stderr.fileHandleForWriting.close()
        let process = NativeOwnedReadProcess(ownership: ownership, stdout: stdout.fileHandleForReading,
            stderr: stderr.fileHandleForReading, admission: admission, limits: limits, readBytes: hooks.readBytes, onOutput: onOutput)
        process.queue.async { [process] in process.begin() }
        return process
    }

    private let ownership: NativeOwnedProcessState
    private let onOutput: (@Sendable (Stream, Data) -> Void)?
    private let admission: Admission
    private let limits: Limits
    private let readBytes: @Sendable (Stream, Int32, UnsafeMutableRawPointer?, Int) -> Int
    private let queue = DispatchQueue(label: "Fusion.OwnedReadProcess")
    private let snapshotLock = NSLock()
    private var published: Snapshot
    private let promise: ReadProcessPromise
    private let outcomeTask: Task<Outcome, Never>
    // All mutable fields below belong exclusively to queue after init.
    private let stdoutHandle: FileHandle
    private let stderrHandle: FileHandle
    private var stdoutSource: DispatchSourceRead?
    private var stderrSource: DispatchSourceRead?
    private var timer: DispatchSourceTimer?
    private var out = Data(), err = Data()
    private var outObserved: UInt64 = 0, errObserved: UInt64 = 0
    private var outEOF = false, errEOF = false, outClosed = false, errClosed = false
    private var outCancelling = false, errCancelling = false
    private var termination: Termination?
    private var cleanupDeadline: ContinuousClock.Instant?
    private var killAt: ContinuousClock.Instant?
    private var delivered = false
    private var processObservation = NativeOwnedProcessState.SettlementObservation.pending
    private var cleanup = Cleanup.running

    private init(ownership: NativeOwnedProcessState, stdout: FileHandle, stderr: FileHandle,
                 admission: Admission, limits: Limits,
                 readBytes: @escaping @Sendable (Stream, Int32, UnsafeMutableRawPointer?, Int) -> Int,
                 onOutput: (@Sendable (Stream, Data) -> Void)?) {
        self.ownership = ownership; self.admission = admission; self.limits = limits; self.readBytes = readBytes
        self.onOutput = onOutput
        stdoutHandle = stdout; stderrHandle = stderr
        let promise = ReadProcessPromise(); self.promise = promise
        outcomeTask = Task { await promise.wait() }
        published = Snapshot(admissionID: admission.id, termination: nil, cleanup: .running, process: .pending,
            stdoutEOF: false, stderrEOF: false, readersClosed: false, stdoutBytes: 0, stderrBytes: 0,
            observedStdoutBytes: 0, observedStderrBytes: 0)
    }

    var snapshot: Snapshot { snapshotLock.withLock { published } }
    func retainsLifetime<T: AnyObject & Sendable>(_ expected: T) -> Bool { ownership.retainsLifetime(expected) }
    func cancel() {
        admission.cancel()
        queue.async { [self] in evaluate() }
    }
    /// Concurrent callers await the same cached outcome. Cancelling any waiter
    /// cancels this operation; it never abandons the pump or its root lifetime.
    func result() async -> Outcome {
        await withTaskCancellationHandler { await outcomeTask.value } onCancel: { self.cancel() }
    }

    private func begin() {
        stdoutSource = makeSource(.stdout, handle: stdoutHandle)
        stderrSource = makeSource(.stderr, handle: stderrHandle)
        let timer = DispatchSource.makeTimerSource(queue: queue)
        // This is the retained supervisor until actual cleanup, including after
        // an initial incomplete result. No separate reaper is created.
        timer.setEventHandler { [self] in evaluate() }
        timer.schedule(deadline: .now(), repeating: .milliseconds(25))
        self.timer = timer
        timer.resume()
        evaluate()
    }
    private func makeSource(_ stream: Stream, handle: FileHandle) -> DispatchSourceRead {
        let source = DispatchSource.makeReadSource(fileDescriptor: handle.fileDescriptor, queue: queue)
        source.setEventHandler { [weak self] in self?.read(stream) }
        // The close belongs to the cancelled source, not cancel() or a caller;
        // its descriptor cannot be reused while a dispatched handler owns it.
        source.setCancelHandler { [weak self, handle] in
            try? handle.close()
            self?.didClose(stream)
        }
        source.resume()
        return source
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
                append(buffer.prefix(count), to: stream)
            } else if count == 0 {
                if stream == .stdout { outEOF = true } else { errEOF = true }
                closeSource(stream)
                break
            } else if errno == EAGAIN { break }
            else if errno == EINTR { break }
            else {
                fail(.readFailed(stream)); closeSource(stream); break
            }
        }
        evaluate()
    }
    private func append(_ bytes: ArraySlice<UInt8>, to stream: Stream) {
        let count = UInt64(bytes.count)
        if stream == .stdout {
            let sum = outObserved.addingReportingOverflow(count); outObserved = sum.overflow ? .max : sum.partialValue
            let room = limits.stdoutBytes - out.count
            if !delivered {
                let accepted = bytes.prefix(room); out.append(contentsOf: accepted)
                if !accepted.isEmpty { onOutput?(.stdout, Data(accepted)) }
            }
            if bytes.count > room { fail(.outputLimit(.stdout)) }
        } else {
            let sum = errObserved.addingReportingOverflow(count); errObserved = sum.overflow ? .max : sum.partialValue
            let room = limits.stderrBytes - err.count
            if !delivered {
                let accepted = bytes.prefix(room); err.append(contentsOf: accepted)
                if !accepted.isEmpty { onOutput?(.stderr, Data(accepted)) }
            }
            if bytes.count > room { fail(.outputLimit(.stderr)) }
        }
    }
    private func closeSource(_ stream: Stream) {
        if stream == .stdout {
            guard !outCancelling else { return }; outCancelling = true; stdoutSource?.cancel()
        } else {
            guard !errCancelling else { return }; errCancelling = true; stderrSource?.cancel()
        }
    }
    private func didClose(_ stream: Stream) {
        if stream == .stdout { outClosed = true; stdoutSource = nil }
        else { errClosed = true; stderrSource = nil }
        evaluate()
    }
    private func fail(_ reason: Termination) {
        guard termination == nil else { return }
        termination = reason
        let now = ContinuousClock.now
        cleanupDeadline = now.advanced(by: limits.cleanupTimeout)
        killAt = now.advanced(by: .milliseconds(150))
        cleanup = .stopping
        ownership.stop()
    }
    private func evaluate() {
        if cleanup == .settled { return }
        if admission.cancellationRequested { fail(.cancelled) }
        if ContinuousClock.now >= admission.deadline { fail(.timedOut) }
        processObservation = ownership.settlementObservation
        if processObservation == .ownershipUnknown { fail(.ownershipUnknown) }
        if processObservation == .pending, let killAt, ContinuousClock.now >= killAt {
            // EINTR can withhold a signal without losing ownership. Retry only
            // through the original-child primitive; keep the cleanup deadline.
            self.killAt = .now.advanced(by: .milliseconds(150))
            ownership.killIfRunning()
            processObservation = ownership.settlementObservation
        }
        // Failed I/O may close without EOF. Physical cleanup is still safe, but
        // only real EOF on both streams can produce the .exited termination.
        if outClosed, errClosed, processObservation == .confirmed,
           (outEOF && errEOF) || termination != nil {
            if termination == nil { termination = .exited }
            cleanup = .settled
            publish()
            if !delivered { delivered = true; promise.resolve(.settled(capture())) }
            timer?.setEventHandler {}; timer?.cancel(); timer = nil
            return
        }
        if processObservation == .ownershipUnknown { cleanup = .ownershipUnknown }
        if let deadline = cleanupDeadline, ContinuousClock.now >= deadline, !delivered {
            if processObservation != .ownershipUnknown { cleanup = .incomplete }
            publish()
            delivered = true; promise.resolve(.incomplete(capture()))
            // Keep exact owner/FDs/root lifetime. Unknown state never signals;
            // valid pending state may settle later. Retrying result() cannot
            // restart the admission or extend this cleanup deadline.
            timer?.schedule(deadline: .now() + .seconds(1), repeating: .seconds(1))
            return
        }
        publish()
    }
    private func publish() {
        let value = Snapshot(admissionID: admission.id, termination: termination, cleanup: cleanup, process: processObservation,
            stdoutEOF: outEOF, stderrEOF: errEOF, readersClosed: outClosed && errClosed,
            stdoutBytes: out.count, stderrBytes: err.count, observedStdoutBytes: outObserved, observedStderrBytes: errObserved)
        snapshotLock.withLock { published = value }
    }
    private func capture() -> Capture {
        Capture(snapshot: snapshot, exitCode: processObservation == .confirmed ? ownership.exitCode : nil, stdout: out, stderr: err)
    }
}

/// Exactly one task waits here; result() shares that task rather than keeping an
/// unbounded application-owned continuation list. Resolve is idempotent.
private final class ReadProcessPromise: @unchecked Sendable {
    private let lock = NSLock()
    private var value: NativeOwnedReadProcess.Outcome?
    private var waiter: CheckedContinuation<NativeOwnedReadProcess.Outcome, Never>?
    func wait() async -> NativeOwnedReadProcess.Outcome {
        await withCheckedContinuation { continuation in
            lock.withLock {
                if let value { continuation.resume(returning: value) }
                else { precondition(waiter == nil); waiter = continuation }
            }
        }
    }
    func resolve(_ value: NativeOwnedReadProcess.Outcome) {
        let waiter = lock.withLock {
            guard self.value == nil else { return Optional<CheckedContinuation<NativeOwnedReadProcess.Outcome, Never>>.none }
            self.value = value
            let waiter = self.waiter; self.waiter = nil
            return waiter
        }
        waiter?.resume(returning: value)
    }
}
